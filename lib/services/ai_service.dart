import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data';

import 'package:google_generative_ai/google_generative_ai.dart';
import 'package:http/http.dart' as http;

import '../models/scanned_prescription_model.dart';
import 'ai_agent_service.dart';
import 'ai_config_service.dart';

/// Represents a structured action requested by the AI Assistant agent.
class AiAgentAction {
  final String type; // e.g. 'mark_dose_taken'
  final int? scheduleId;
  final String? medicineName;

  const AiAgentAction({
    required this.type,
    this.scheduleId,
    this.medicineName,
  });
}

/// Response returned by [AIService.chatWithAssistant].
class AiChatResponse {
  final String reply;
  final AiAgentAction? action;
  final bool usedFallback;

  const AiChatResponse({
    required this.reply,
    this.action,
    this.usedFallback = false,
  });
}

/// AI Service powering:
/// 1. Medicine explanations (OpenRouter)
/// 2. Agentic AI Medication Assistant (OpenRouter + live SQLite context + actions)
/// 3. AI Prescription Scanner + Pakistani PKR Price Estimator (Gemini Vision or OpenRouter Vision)
///
/// SETUP:
/// Add keys to a `.env` file in the project root (do not commit `.env`):
///   OPENROUTER_API_KEY=your_openrouter_key
///   GEMINI_API_KEY=your_gemini_key   (optional: used for prescription image scanning if set)
class AIService {
  static const String _openRouterUrl = 'https://openrouter.ai/api/v1/chat/completions';
  static const String _openRouterChatModel = 'deepseek/deepseek-chat';
  static const List<String> _openRouterVisionModels = [
    'nvidia/nemotron-3.5-super-vl:free',
    'google/gemma-4-31b-it:free',
    'google/gemma-4-26b-a4b-it:free',
    'openrouter/free',
  ];
  static const String _geminiVisionModel = 'gemini-2.5-flash';

  final String? _openRouterOverride;
  final String? _geminiOverride;
  final AiConfigService _configService;
  final http.Client _client;

  AIService({
    String? openRouterApiKey,
    String? geminiApiKey,
    AiConfigService? configService,
    http.Client? client,
  })  : _openRouterOverride = openRouterApiKey,
        _geminiOverride = geminiApiKey,
        _configService = configService ?? AiConfigService(),
        _client = client ?? http.Client();

  String? get _openRouterKey =>
      _openRouterOverride ?? _configService.openRouterApiKey;

  String? get _geminiKey => _geminiOverride ?? _configService.geminiApiKey;

  bool get _hasOpenRouterKey {
    final key = _openRouterKey;
    return key != null &&
        key.isNotEmpty &&
        key != 'YOUR_OPENROUTER_API_KEY_HERE';
  }

  bool get _hasGeminiKey {
    final key = _geminiKey;
    return key != null &&
        key.isNotEmpty &&
        key != 'YOUR_GEMINI_API_KEY_HERE';
  }

  // ---------------------------------------------------------------------------
  // 1. Existing Medicine Explanation (used in MedicineDetailScreen)
  // ---------------------------------------------------------------------------

  Future<String> generateMedicineExplanation({
    required String name,
    required String dosage,
    required String frequency,
  }) async {
    if (!_hasOpenRouterKey) {
      return _localFallback(name) ??
          'AI explanations are unavailable without a configured API key. Ask a pharmacist or clinician about this medicine.';
    }

    try {
      final prompt =
          'What is $name ($dosage, taken $frequency) used for in medicine? '
          'Provide a brief, clear explanation of its medical purposes. Keep it to 2-3 sentences.';

      final text = await _postOpenRouterChat(
        model: _openRouterChatModel,
        messages: [
          {'role': 'user', 'content': prompt},
        ],
        maxTokens: 200,
      );

      if (text.isEmpty) {
        return _localFallback(name) ?? 'No explanation returned by AI.';
      }
      return text;
    } catch (e) {
      developer.log('generateMedicineExplanation error: $e', name: 'AIService');
      final fallback = _localFallback(name);
      if (fallback != null) {
        return '$fallback\n\n(Note: AI service unavailable — using offline summary)';
      }
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // 2. Agentic AI Medication Assistant
  // ---------------------------------------------------------------------------

  /// Sends a user message along with live [appContext] and chat [history].
  ///
  /// The model can answer general medicine questions, check whether the user
  /// is on schedule, and emit an `[ACTION: {...}]` block to mark a dose taken.
  Future<AiChatResponse> chatWithAssistant({
    required String userMessage,
    required AiAppContext appContext,
    List<Map<String, String>> history = const [],
  }) async {
    if (!_hasOpenRouterKey) {
      return _offlineAssistantFallback(userMessage, appContext);
    }

    final systemPrompt = '''
You are a helpful, concise AI Medication Assistant inside a Medicine Reminder app.
You can:
1. Answer questions about any medicine, its general uses, and common precautions (always remind users to consult a doctor/pharmacist for medical advice).
2. Read the user's live app data below to tell them if they are on schedule, what is pending or missed today, their adherence streak, and any low-stock refills.
3. Act as an agent to mark a pending dose as taken when the user asks (e.g. "I took my Panadol", "Mark morning dose as taken").
   - ONLY when the user clearly asks to mark a dose as taken, append this exact tag on a new line at the end of your reply:
     [ACTION: {"type": "mark_dose_taken", "scheduleId": <int or null>, "medicineName": "<name or empty>"}]
   - Match the scheduleId from the USER APP DATA SNAPSHOT below if possible.

${appContext.toPromptContext()}
''';

    final messages = <Map<String, dynamic>>[
      {'role': 'system', 'content': systemPrompt},
      for (final m in history.take(10))
        {'role': m['role'] ?? 'user', 'content': m['content'] ?? ''},
      {'role': 'user', 'content': userMessage},
    ];

    try {
      final rawReply = await _postOpenRouterChat(
        model: _openRouterChatModel,
        messages: messages,
        maxTokens: 450,
      );
      return _parseAssistantResponse(rawReply);
    } catch (e) {
      developer.log('chatWithAssistant error: $e', name: 'AIService');
      return _offlineAssistantFallback(userMessage, appContext);
    }
  }

  /// Extracts an optional `[ACTION: {...}]` tag from the assistant's reply.
  AiChatResponse _parseAssistantResponse(String rawReply) {
    final actionRegex = RegExp(r'\[ACTION:\s*(\{.*?\})\s*\]', dotAll: true);
    final match = actionRegex.firstMatch(rawReply);

    AiAgentAction? action;
    var cleanText = rawReply;

    if (match != null) {
      cleanText = rawReply.replaceRange(match.start, match.end, '').trim();
      try {
        final decoded = jsonDecode(match.group(1)!);
        if (decoded is Map<String, dynamic> && decoded['type'] == 'mark_dose_taken') {
          action = AiAgentAction(
            type: 'mark_dose_taken',
            scheduleId: decoded['scheduleId'] is num
                ? (decoded['scheduleId'] as num).toInt()
                : null,
            medicineName: decoded['medicineName']?.toString(),
          );
        }
      } catch (e) {
        developer.log('Failed to parse agent action JSON: $e', name: 'AIService');
      }
    }

    return AiChatResponse(reply: cleanText, action: action);
  }

  /// Offline/no-API-key fallback so the assistant still works for demos.
  AiChatResponse _offlineAssistantFallback(
    String userMessage,
    AiAppContext ctx,
  ) {
    final q = userMessage.toLowerCase();

    // Detect "mark ... taken" intent offline
    if ((q.contains('mark') || q.contains('took') || q.contains('taken')) &&
        (q.contains('dose') || q.contains('medicine') || ctx.pendingDoses.any((d) => q.contains(d.medicineName.toLowerCase())))) {
      String? matchedName;
      for (final d in ctx.pendingDoses) {
        if (q.contains(d.medicineName.toLowerCase())) {
          matchedName = d.medicineName;
          break;
        }
      }
      return AiChatResponse(
        reply: 'Let me update that pending dose for you.',
        action: AiAgentAction(
          type: 'mark_dose_taken',
          medicineName: matchedName,
        ),
        usedFallback: true,
      );
    }

    // Schedule / status queries
    if (q.contains('schedule') || q.contains('today') || q.contains('status') || q.contains('next') || q.contains('missed')) {
      if (ctx.todayDoses.isEmpty) {
        return const AiChatResponse(
          reply: 'You have no doses scheduled for today. You can add medicines manually or scan a prescription!',
          usedFallback: true,
        );
      }
      final next = ctx.pendingDoses.isNotEmpty ? ctx.pendingDoses.first : null;
      final onTrack = ctx.todayMissedCount == 0;
      final buffer = StringBuffer()
        ..writeln(onTrack ? 'You are on schedule today!' : 'You have ${ctx.todayMissedCount} missed dose(s) today.')
        ..writeln('Today: ${ctx.todayTakenCount} taken, ${ctx.todayPendingCount} pending, ${ctx.todayMissedCount} missed.')
        ..writeln('7-day adherence: ${ctx.adherence7DayPercent}% (${ctx.streakDays}-day streak).');
      if (next != null) {
        buffer.write('Next pending dose: ${next.medicineName} (${next.dosage}) at ${next.scheduledTime}.');
      }
      return AiChatResponse(reply: buffer.toString(), usedFallback: true);
    }

    // Stock / refill queries
    if (q.contains('stock') || q.contains('refill') || q.contains('left')) {
      if (ctx.lowStockMedicines.isEmpty) {
        return const AiChatResponse(
          reply: 'All of your medicines currently have more than 5 doses in stock.',
          usedFallback: true,
        );
      }
      final list = ctx.lowStockMedicines.map((m) => '${m.name} (${m.stockCount} left)').join(', ');
      return AiChatResponse(
        reply: 'Low stock alert: $list. Consider refilling soon.',
        usedFallback: true,
      );
    }

    // Common medicine lookup
    final fallbackInfo = _localFallback(userMessage);
    if (fallbackInfo != null) {
      return AiChatResponse(
        reply: '$fallbackInfo\n\n(Offline mode — add OPENROUTER_API_KEY in .env for full AI answers.)',
        usedFallback: true,
      );
    }

    return AiChatResponse(
      reply: 'Offline mode active (${ctx.quickSummary}). Add OPENROUTER_API_KEY in .env to ask general medicine questions, or ask me about today\'s schedule, low stock, or to mark a dose as taken.',
      usedFallback: true,
    );
  }

  // ---------------------------------------------------------------------------
  // 3. AI Prescription Scanner + Pakistani Market PKR Estimator
  // ---------------------------------------------------------------------------

  static const String _prescriptionPrompt = '''
Analyze this medical prescription image carefully.
Extract every prescribed medicine and estimate its typical retail price in the Pakistani market in PKR (Pakistani Rupees).

Return ONLY valid JSON (no markdown fences, no extra text) using this exact structure:
{
  "summary": "Brief 1-sentence summary of the prescription",
  "notes": "Any general instructions on the prescription (e.g. take after meals)",
  "medicines": [
    {
      "name": "Medicine name (e.g. Augmentin 625mg)",
      "dosage": "Dosage per intake (e.g. 1 tablet)",
      "frequency": "Daily or Weekly or As Needed",
      "reminderTimes": ["08:00", "20:00"],
      "durationDays": 7,
      "quantity": 14,
      "notes": "e.g. After meal",
      "estimatedPricePkr": 450,
      "priceUnitLabel": "per pack / course in Pakistan"
    }
  ]
}
Rules:
- reminderTimes must be 24-hour HH:mm strings (e.g. BD/twice daily -> ["08:00", "20:00"], TDS/thrice daily -> ["08:00", "14:00", "20:00"], OD/once daily -> ["09:00"]).
- estimatedPricePkr must be a realistic number in PKR for Pakistan.
''';

  /// Analyzes a prescription image by trying OpenRouter Vision first
  /// (if `OPENROUTER_API_KEY` is set) and falling back to Gemini Vision
  /// (if `GEMINI_API_KEY` is set) when OpenRouter fails or is unavailable.
  Future<PrescriptionScanResult> analyzePrescriptionImage(
    Uint8List imageBytes, {
    String mimeType = 'image/jpeg',
  }) async {
    if (!_hasOpenRouterKey && !_hasGeminiKey) {
      throw StateError(
        'No AI API key configured. Add OPENROUTER_API_KEY or GEMINI_API_KEY to your .env file to scan prescriptions.',
      );
    }

    // 1. Try OpenRouter Vision first
    if (_hasOpenRouterKey) {
      try {
        final rawJsonText = await _analyzeWithOpenRouterVision(imageBytes, mimeType);
        return parsePrescriptionJson(rawJsonText);
      } catch (e) {
        developer.log(
          'OpenRouter Vision failed, checking Gemini fallback: $e',
          name: 'AIService',
        );
        if (!_hasGeminiKey) rethrow;
      }
    }

    // 2. Fallback to Gemini Vision
    final rawJsonText = await _analyzeWithGeminiVision(imageBytes, mimeType);
    return parsePrescriptionJson(rawJsonText);
  }

  Future<String> _analyzeWithGeminiVision(
    Uint8List imageBytes,
    String mimeType,
  ) async {
    final model = GenerativeModel(
      model: _geminiVisionModel,
      apiKey: _geminiKey!,
    );
    final response = await model.generateContent([
      Content.multi([
        TextPart(_prescriptionPrompt),
        DataPart(mimeType, imageBytes),
      ]),
    ]).timeout(const Duration(seconds: 45));

    return (response.text ?? '').trim();
  }

  Future<String> _analyzeWithOpenRouterVision(
    Uint8List imageBytes,
    String mimeType,
  ) async {
    final base64Image = base64Encode(imageBytes);
    final dataUri = 'data:$mimeType;base64,$base64Image';
    final messages = [
      {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': _prescriptionPrompt},
          {
            'type': 'image_url',
            'image_url': {'url': dataUri},
          },
        ],
      },
    ];

    Object? lastError;
    for (final model in _openRouterVisionModels) {
      try {
        final result = await _postOpenRouterChat(
          model: model,
          messages: messages,
          maxTokens: 1200,
        );
        if (result.isNotEmpty) return result;
      } catch (e) {
        lastError = e;
        developer.log(
          'OpenRouter vision model $model failed: $e',
          name: 'AIService',
        );
      }
    }
    throw Exception('All OpenRouter vision models failed: $lastError');
  }

  /// Parses raw model output (stripping markdown fences if present) into [PrescriptionScanResult].
  /// Also fills missing PKR estimates from [_pakistaniPriceFallback] when available.
  PrescriptionScanResult parsePrescriptionJson(String rawText) {
    var cleaned = rawText.trim();
    final fenceMatch = RegExp(r'```(?:json)?\s*([\s\S]*?)\s*```').firstMatch(cleaned);
    if (fenceMatch != null) {
      cleaned = fenceMatch.group(1)!.trim();
    } else {
      final start = cleaned.indexOf('{');
      final end = cleaned.lastIndexOf('}');
      if (start != -1 && end > start) {
        cleaned = cleaned.substring(start, end + 1);
      }
    }

    final decoded = jsonDecode(cleaned);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Prescription response was not a JSON object');
    }

    final result = PrescriptionScanResult.fromJson(decoded);
    for (final item in result.medicines) {
      if (item.estimatedPricePkr <= 0) {
        final fallbackPrice = estimatePakistaniPricePkr(item.name);
        if (fallbackPrice != null) {
          item.estimatedPricePkr = fallbackPrice;
        }
      }
    }
    return result;
  }

  /// Typical Pakistani retail price fallback (PKR) for common medicines.
  static double? estimatePakistaniPricePkr(String medicineName) {
    final key = medicineName.toLowerCase();
    const prices = <String, double>{
      'panadol': 35,
      'paracetamol': 35,
      'augmentin': 450,
      'amoxicillin': 180,
      'risek': 280,
      'omeprazole': 160,
      'glucophage': 190,
      'metformin': 150,
      'brufen': 120,
      'ibuprofen': 110,
      'flagyl': 95,
      'disprin': 40,
      'calpol': 130,
      'azomax': 320,
      'lipitor': 480,
    };
    for (final entry in prices.entries) {
      if (key.contains(entry.key)) return entry.value;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Shared OpenRouter HTTP Helper
  // ---------------------------------------------------------------------------

  Future<String> _postOpenRouterChat({
    required String model,
    required List<Map<String, dynamic>> messages,
    int maxTokens = 400,
  }) async {
    final url = Uri.parse(_openRouterUrl);
    final headers = {
      'Authorization': 'Bearer $_openRouterKey',
      'Content-Type': 'application/json',
    };
    final body = jsonEncode({
      'model': model,
      'messages': messages,
      'temperature': 0.3,
      'max_tokens': maxTokens,
    });

    final response = await _client
        .post(url, headers: headers, body: body)
        .timeout(
          const Duration(seconds: 35),
          onTimeout: () => throw TimeoutException('AI service took too long to respond'),
        );

    if (response.statusCode != 200) {
      throw Exception('OpenRouter API error (${response.statusCode}): ${response.body}');
    }

    final data = jsonDecode(response.body);
    if (data['error'] != null) {
      throw Exception('OpenRouter error: ${data['error']['message'] ?? data['error']}');
    }

    final choices = data['choices'];
    if (choices is List && choices.isNotEmpty) {
      final msg = choices[0]['message'];
      if (msg is Map && msg['content'] != null) {
        return msg['content'].toString().trim();
      }
      if (choices[0]['text'] != null) {
        return choices[0]['text'].toString().trim();
      }
    }
    return '';
  }

  String? _localFallback(String name) {
    final key = name.trim().toLowerCase();
    final map = <String, String>{
      'paracetamol': 'Paracetamol (acetaminophen) is commonly used to relieve pain and reduce fever.',
      'acetaminophen': 'Acetaminophen (paracetamol) is commonly used to relieve pain and reduce fever.',
      'panadol': 'Panadol is a brand of paracetamol used for pain relief and fever reduction.',
      'ibuprofen': 'Ibuprofen is an NSAID commonly used for pain, inflammation, and fever.',
      'amoxicillin': 'Amoxicillin is an antibiotic used to treat bacterial infections.',
      'augmentin': 'Augmentin (amoxicillin/clavulanate) is an antibiotic used to treat bacterial infections.',
      'lisinopril': 'Lisinopril is prescribed to treat high blood pressure and heart failure.',
      'metformin': 'Metformin is used to help control blood sugar levels in type 2 diabetes.',
      'glucophage': 'Glucophage (metformin) helps control blood sugar in type 2 diabetes.',
      'risek': 'Risek (omeprazole) reduces stomach acid and is used for acidity, heartburn, and ulcers.',
    };

    for (final entry in map.entries) {
      if (key.contains(entry.key)) return entry.value;
    }
    return null;
  }
}
