import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/scanned_prescription_model.dart';
import 'ai_agent_service.dart';
import 'ai_config_service.dart';

class AiAgentAction {
  final String type;
  final int? scheduleId;
  final String? medicineName;

  const AiAgentAction({required this.type, this.scheduleId, this.medicineName});
}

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

class AIBackendException implements Exception {
  final String message;
  final int? statusCode;

  const AIBackendException(this.message, {this.statusCode});

  @override
  String toString() => message;
}

class AIService {
  static const int maxPrescriptionImageBytes = 6 * 1024 * 1024;
  static const String _openRouterUrl =
      'https://openrouter.ai/api/v1/chat/completions';
  static const List<String> _openRouterChatModels = [
    'deepseek/deepseek-chat',
    'google/gemma-4-31b-it:free',
    'openrouter/free',
  ];
  static const List<String> _openRouterVisionModels = [
    'nvidia/nemotron-3.5-super-vl:free',
    'google/gemma-4-31b-it:free',
    'google/gemma-4-26b-a4b-it:free',
    'openrouter/free',
  ];
  static const String _geminiVisionModel = 'gemini-2.5-flash';

  static const String _medicineSafety =
      'Give general information only; do not diagnose or recommend starting, '
      'stopping, or changing treatment. Remind the user to verify advice with '
      'a licensed clinician or pharmacist. Do not invent references or certainty.';

  static const String _prescriptionPrompt = '''
Analyze this medical prescription, medicine packaging, blister pack, or bottle label image carefully and return ONLY valid JSON (no markdown fences, no extra text):
{"summary":"...","notes":"...","medicines":[{"name":"...","dosage":"...","frequency":"Daily|Weekly|Monthly|As Needed|Unknown","reminderTimes":["08:00"],"reminderWeekdays":[1],"durationDays":null,"quantity":null,"notes":"...","estimatedPricePkr":0,"priceUnitLabel":"No verified price source"}]}
Extract only legible text from the prescription or packaging. Never infer dosage, frequency, reminder times, weekdays, treatment duration, or quantity if they are not clearly visible. Use valid 24-hour HH:mm values and ISO weekdays where Monday=1 through Sunday=7. If a value is absent or unreadable, use "Unknown" for frequency, [] for reminderTimes/reminderWeekdays, and null for durationDays/quantity. Never calculate quantity from duration or reminder frequency. Do not invent market prices: set estimatedPricePkr to 0 and label it "No verified price source" unless the image itself includes a price. The user must confirm every extracted value against the original prescription or packaging before use.''';

  final http.Client _client;
  final Future<String?> Function()? _idTokenProvider;
  final String? _backendBaseUrl;
  final String? _openRouterOverride;
  final String? _geminiOverride;
  final AiConfigService _configService;

  AIService({
    http.Client? client,
    Future<String?> Function()? idTokenProvider,
    String? backendBaseUrl,
    String? openRouterApiKey,
    String? geminiApiKey,
    AiConfigService? configService,
  }) : _client = client ?? http.Client(),
       _idTokenProvider = idTokenProvider,
       _backendBaseUrl = backendBaseUrl,
       _openRouterOverride = openRouterApiKey,
       _geminiOverride = geminiApiKey,
       _configService = configService ?? AiConfigService();

  String get _effectiveBackendUrl =>
      (_backendBaseUrl ?? _configService.effectiveBackendUrl).trim();

  bool get isBackendConfigured => _effectiveBackendUrl.isNotEmpty;

  String? get _effectiveOpenRouterKey {
    if (_openRouterOverride != null) {
      final trimmed = _openRouterOverride.trim();
      return trimmed.isEmpty ? null : trimmed;
    }
    if (_backendBaseUrl != null) return null;
    return _configService.openRouterApiKey;
  }

  String? get _effectiveGeminiKey {
    if (_geminiOverride != null) {
      final trimmed = _geminiOverride.trim();
      return trimmed.isEmpty ? null : trimmed;
    }
    if (_backendBaseUrl != null) return null;
    return _configService.geminiApiKey;
  }

  bool get hasDirectProviderKey =>
      _effectiveOpenRouterKey != null || _effectiveGeminiKey != null;

  bool get isAiConfigured => isBackendConfigured || hasDirectProviderKey;

  Future<String> generateMedicineExplanation({
    required String name,
    required String dosage,
    required String frequency,
  }) async {
    if (isBackendConfigured) {
      final response = await _postBackend('explanation', {
        'name': name,
        'dosage': dosage,
        'frequency': frequency,
      });
      return response['reply'] as String? ?? 'No explanation returned by AI.';
    }

    if (hasDirectProviderKey) {
      final prompt =
          'Explain common uses of $name ($dosage, $frequency) in 2-3 concise '
          'sentences. $_medicineSafety';
      try {
        return await _chatDirect(
          messages: [
            {'role': 'user', 'content': prompt},
          ],
          maxTokens: 240,
        );
      } catch (error) {
        developer.log(
          'generateMedicineExplanation direct error: $error',
          name: 'AIService',
        );
        final fallback = _localFallback(name);
        if (fallback != null) {
          return '$fallback\n\n(Note: AI service unavailable — using offline summary)';
        }
        rethrow;
      }
    }

    return _localFallback(name) ??
        'AI explanations are unavailable. Configure an API key in Settings > AI Service or ask a pharmacist or clinician.';
  }

  Future<AiChatResponse> chatWithAssistant({
    required String userMessage,
    required AiAppContext appContext,
    List<Map<String, String>> history = const [],
  }) async {
    if (isBackendConfigured) {
      try {
        final response = await _postBackend('assistant', {
          'user_message': userMessage,
          'context': appContext.toPromptContext(),
          'history': history.take(10).toList(),
        });
        return _parseAssistantResponse(response['reply'] as String? ?? '');
      } catch (error) {
        developer.log('chatWithAssistant backend error: $error', name: 'AIService');
        return _offlineAssistantFallback(userMessage, appContext);
      }
    }

    if (hasDirectProviderKey) {
      final systemPrompt =
          'You are an informational medication reminder assistant. Use only the '
          'provided app snapshot for user-specific schedule facts. If the user '
          'clearly asks to mark a dose taken, append '
          '[ACTION: {"type":"mark_dose_taken", "scheduleId": <id or null>, '
          '"medicineName":"<name or empty>"}] as the last line. '
          '$_medicineSafety\nAPP SNAPSHOT:\n${appContext.toPromptContext()}';

      final messages = <Map<String, dynamic>>[
        {'role': 'system', 'content': systemPrompt},
        for (final entry in history.take(10))
          {'role': entry['role'] ?? 'user', 'content': entry['content'] ?? ''},
        {'role': 'user', 'content': userMessage},
      ];

      try {
        final rawReply = await _chatDirect(messages: messages, maxTokens: 500);
        return _parseAssistantResponse(rawReply);
      } catch (error) {
        developer.log('chatWithAssistant direct error: $error', name: 'AIService');
        return _offlineAssistantFallback(userMessage, appContext);
      }
    }

    return _offlineAssistantFallback(userMessage, appContext);
  }

  AiChatResponse _parseAssistantResponse(String rawReply) {
    final actionRegex = RegExp(r'\[ACTION:\s*(\{.*?\})\s*\]', dotAll: true);
    final match = actionRegex.firstMatch(rawReply);
    AiAgentAction? action;
    var cleanText = rawReply;
    if (match != null) {
      cleanText = rawReply.replaceRange(match.start, match.end, '').trim();
      try {
        final decoded = jsonDecode(match.group(1)!);
        if (decoded is Map<String, dynamic> &&
            decoded['type'] == 'mark_dose_taken') {
          action = AiAgentAction(
            type: 'mark_dose_taken',
            scheduleId: decoded['scheduleId'] is num
                ? (decoded['scheduleId'] as num).toInt()
                : null,
            medicineName: decoded['medicineName']?.toString(),
          );
        }
      } catch (error) {
        developer.log(
          'Failed to parse agent action JSON: $error',
          name: 'AIService',
        );
      }
    }
    return AiChatResponse(reply: cleanText, action: action);
  }

  AiChatResponse _offlineAssistantFallback(String userMessage, AiAppContext ctx) {
    final query = userMessage.toLowerCase();
    if ((query.contains('mark') ||
            query.contains('took') ||
            query.contains('taken')) &&
        (query.contains('dose') ||
            query.contains('medicine') ||
            ctx.pendingDoses.any(
              (dose) => query.contains(dose.medicineName.toLowerCase()),
            ))) {
      String? matchedName;
      for (final dose in ctx.pendingDoses) {
        if (query.contains(dose.medicineName.toLowerCase())) {
          matchedName = dose.medicineName;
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
    if (query.contains('schedule') ||
        query.contains('today') ||
        query.contains('status') ||
        query.contains('next') ||
        query.contains('missed')) {
      if (ctx.todayDoses.isEmpty) {
        return const AiChatResponse(
          reply: 'You have no doses scheduled for today.',
          usedFallback: true,
        );
      }
      final next = ctx.pendingDoses.isNotEmpty ? ctx.pendingDoses.first : null;
      final summary = StringBuffer()
        ..writeln(
          ctx.todayMissedCount == 0
              ? 'You are on schedule today!'
              : 'You have ${ctx.todayMissedCount} missed dose(s) today.',
        )
        ..writeln(
          'Today: ${ctx.todayTakenCount} taken, ${ctx.todayPendingCount} pending, ${ctx.todayMissedCount} missed.',
        )
        ..writeln(
          '7-day adherence: ${ctx.adherence7DayPercent}% (${ctx.streakDays}-day streak).',
        );
      if (next != null) {
        summary.write(
          'Next pending dose: ${next.medicineName} (${next.dosage}) at ${next.scheduledTime}.',
        );
      }
      return AiChatResponse(reply: summary.toString(), usedFallback: true);
    }
    if (query.contains('stock') ||
        query.contains('refill') ||
        query.contains('left')) {
      if (ctx.lowStockMedicines.isEmpty) {
        return const AiChatResponse(
          reply: 'No medicines are currently at or below the low-stock threshold.',
          usedFallback: true,
        );
      }
      final lowStock = ctx.lowStockMedicines
          .map((medicine) => '${medicine.name} (${medicine.stockCount} left)')
          .join(', ');
      return AiChatResponse(
        reply: 'Low stock alert: $lowStock.',
        usedFallback: true,
      );
    }
    final localInfo = _localFallback(userMessage);
    return AiChatResponse(
      reply:
          localInfo ??
          'AI is not configured. Tap Configure AI or open Settings > AI Service to add an API key. I can still answer questions about your local schedule and stock.',
      usedFallback: true,
    );
  }

  Future<PrescriptionScanResult> analyzePrescriptionImage(
    Uint8List imageBytes, {
    String mimeType = 'image/jpeg',
  }) async {
    if (imageBytes.isEmpty) {
      throw const FormatException('Choose a non-empty image first.');
    }
    if (imageBytes.length > maxPrescriptionImageBytes) {
      throw const FormatException(
        'Choose a prescription image smaller than 6 MB.',
      );
    }
    if (!const {'image/jpeg', 'image/png', 'image/webp'}.contains(mimeType)) {
      throw const FormatException(
        'Only JPEG, PNG, and WebP images are supported.',
      );
    }

    if (isBackendConfigured) {
      final response = await _postBackend('prescription', {
        'image_base64': base64Encode(imageBytes),
        'mime_type': mimeType,
      });
      return parsePrescriptionJson(response['result'] as String? ?? '');
    }

    if (hasDirectProviderKey) {
      final rawResult = await _analyzePrescriptionDirect(
        imageBytes,
        mimeType: mimeType,
      );
      return parsePrescriptionJson(rawResult);
    }

    throw const AIBackendException(AiConfigService.backendConfigurationHint);
  }

  PrescriptionScanResult parsePrescriptionJson(String rawText) {
    var cleaned = rawText.trim();
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)\s*```').firstMatch(cleaned);
    if (fence != null) {
      cleaned = fence.group(1)!.trim();
    } else {
      final start = cleaned.indexOf('{');
      final end = cleaned.lastIndexOf('}');
      if (start >= 0 && end > start) cleaned = cleaned.substring(start, end + 1);
    }
    final decoded = jsonDecode(cleaned);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException(
        'Prescription response was not a JSON object.',
      );
    }
    final result = PrescriptionScanResult.fromJson(decoded);
    for (final medicine in result.medicines) {
      medicine.priceUnitLabel = medicine.estimatedPricePkr > 0
          ? 'Unverified AI estimate; confirm with a licensed pharmacy'
          : 'No verified price source';
    }
    return result;
  }

  static double? estimatePakistaniPricePkr(String medicineName) => null;

  Future<String> _chatDirect({
    required List<Map<String, dynamic>> messages,
    required int maxTokens,
  }) async {
    final openRouterKey = _effectiveOpenRouterKey;
    final geminiKey = _effectiveGeminiKey;
    Object? lastError;

    if (openRouterKey != null) {
      for (final model in _openRouterChatModels) {
        try {
          return await _postOpenRouterChat(
            apiKey: openRouterKey,
            model: model,
            messages: messages,
            maxTokens: maxTokens,
          );
        } on AIBackendException catch (error) {
          if (error.statusCode == 401 || error.statusCode == 403) rethrow;
          lastError = error;
          developer.log(
            'OpenRouter chat model $model failed: $error',
            name: 'AIService',
          );
        }
      }
    }

    if (geminiKey != null) {
      final prompt = messages
          .map((m) => '${m['role']}: ${m['content']}')
          .join('\n\n');
      return _postGeminiGenerateContent(
        apiKey: geminiKey,
        parts: [
          {'text': prompt},
        ],
      );
    }

    if (lastError is AIBackendException) throw lastError;
    throw const AIBackendException(AiConfigService.backendConfigurationHint);
  }

  Future<String> _analyzePrescriptionDirect(
    Uint8List imageBytes, {
    required String mimeType,
  }) async {
    final openRouterKey = _effectiveOpenRouterKey;
    final geminiKey = _effectiveGeminiKey;
    final base64Image = base64Encode(imageBytes);
    Object? lastError;

    if (openRouterKey != null) {
      final dataUri = 'data:$mimeType;base64,$base64Image';
      final messages = <Map<String, dynamic>>[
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
      for (final model in _openRouterVisionModels) {
        try {
          final result = await _postOpenRouterChat(
            apiKey: openRouterKey,
            model: model,
            messages: messages,
            maxTokens: 1200,
            timeout: const Duration(seconds: 60),
          );
          if (result.isNotEmpty) return result;
        } on AIBackendException catch (error) {
          if (error.statusCode == 401 || error.statusCode == 403) {
            if (geminiKey == null) rethrow;
            lastError = error;
            break;
          }
          lastError = error;
          developer.log(
            'OpenRouter vision model $model failed: $error',
            name: 'AIService',
          );
        }
      }
    }

    if (geminiKey != null) {
      return _postGeminiGenerateContent(
        apiKey: geminiKey,
        parts: [
          {'text': _prescriptionPrompt},
          {
            'inline_data': {'mime_type': mimeType, 'data': base64Image},
          },
        ],
        timeout: const Duration(seconds: 60),
      );
    }

    if (lastError is AIBackendException) throw lastError;
    throw const AIBackendException(AiConfigService.backendConfigurationHint);
  }

  Future<String> _postOpenRouterChat({
    required String apiKey,
    required String model,
    required List<Map<String, dynamic>> messages,
    required int maxTokens,
    Duration timeout = const Duration(seconds: 40),
  }) async {
    late http.Response response;
    try {
      response = await _client
          .post(
            Uri.parse(_openRouterUrl),
            headers: {
              'Authorization': 'Bearer $apiKey',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'model': model,
              'messages': messages,
              'temperature': 0.3,
              'max_tokens': maxTokens,
            }),
          )
          .timeout(timeout);
    } on TimeoutException {
      throw const AIBackendException(
        'OpenRouter AI timed out. Please try again.',
        statusCode: 504,
      );
    } on http.ClientException {
      throw const AIBackendException(
        'Could not reach OpenRouter. Check your internet connection.',
      );
    }

    if (response.statusCode == 401 || response.statusCode == 403) {
      throw AIBackendException(
        'OpenRouter API key is invalid or unauthorized. Update it in Settings > AI Service.',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode == 429) {
      throw const AIBackendException(
        'OpenRouter rate limit reached. Please try again later.',
        statusCode: 429,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AIBackendException(
        'OpenRouter returned an error (${response.statusCode}).',
        statusCode: response.statusCode,
      );
    }

    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const AIBackendException('OpenRouter returned an invalid response.');
      }
      if (decoded['error'] != null) {
        throw const AIBackendException('OpenRouter rejected the request.');
      }
      final choices = decoded['choices'];
      if (choices is List && choices.isNotEmpty) {
        final first = choices[0];
        if (first is Map) {
          final message = first['message'];
          if (message is Map && message['content'] != null) {
            final content = message['content'];
            final text = content is List
                ? content
                      .whereType<Map>()
                      .map((part) => part['text']?.toString() ?? '')
                      .join()
                      .trim()
                : content.toString().trim();
            if (text.isNotEmpty) return text;
          }
          if (first['text'] != null) {
            final text = first['text'].toString().trim();
            if (text.isNotEmpty) return text;
          }
        }
      }
      throw const AIBackendException('OpenRouter returned an empty response.');
    } on FormatException {
      throw const AIBackendException('OpenRouter returned an invalid response.');
    }
  }

  Future<String> _postGeminiGenerateContent({
    required String apiKey,
    required List<Map<String, dynamic>> parts,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final uri = Uri.parse(
      'https://generativelanguage.googleapis.com/v1beta/models/'
      '$_geminiVisionModel:generateContent',
    );
    late http.Response response;
    try {
      response = await _client
          .post(
            uri,
            headers: {
              'x-goog-api-key': apiKey,
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'contents': [
                {'parts': parts},
              ],
            }),
          )
          .timeout(timeout);
    } on TimeoutException {
      throw const AIBackendException(
        'Gemini AI timed out. Please try again.',
        statusCode: 504,
      );
    } on http.ClientException {
      throw const AIBackendException(
        'Could not reach Gemini AI. Check your internet connection.',
      );
    }

    if (response.statusCode == 401 || response.statusCode == 403) {
      throw AIBackendException(
        'Gemini API key is invalid or unauthorized. Update it in Settings > AI Service.',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode == 429) {
      throw const AIBackendException(
        'Gemini rate limit reached. Please try again later.',
        statusCode: 429,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw AIBackendException(
        'Gemini returned an error (${response.statusCode}).',
        statusCode: response.statusCode,
      );
    }

    try {
      final decoded = jsonDecode(response.body);
      final candidates = decoded is Map ? decoded['candidates'] : null;
      if (candidates is List && candidates.isNotEmpty) {
        final content = candidates[0] is Map ? candidates[0]['content'] : null;
        final responseParts = content is Map ? content['parts'] : null;
        if (responseParts is List && responseParts.isNotEmpty) {
          final text = responseParts
              .whereType<Map>()
              .map((part) => part['text']?.toString() ?? '')
              .join()
              .trim();
          if (text.isNotEmpty) return text;
        }
      }
      throw const AIBackendException('Gemini returned an empty response.');
    } on FormatException {
      throw const AIBackendException('Gemini returned an invalid response.');
    }
  }

  Future<Map<String, dynamic>> _postBackend(
    String endpoint,
    Map<String, dynamic> body,
  ) async {
    final baseUrl = _effectiveBackendUrl;
    if (baseUrl.isEmpty) {
      throw const AIBackendException(AiConfigService.backendConfigurationHint);
    }
    late final Uri uri;
    try {
      final backendUri = Uri.parse(baseUrl);
      if (!backendUri.hasAuthority ||
          backendUri.host.isEmpty ||
          !const {'http', 'https'}.contains(backendUri.scheme) ||
          backendUri.userInfo.isNotEmpty) {
        throw const FormatException('Invalid backend URL');
      }
      uri = backendUri.resolve('/api/ai/$endpoint');
    } on FormatException {
      throw const AIBackendException(
        'AI backend URL is invalid. Configure a valid http:// or https:// endpoint.',
      );
    }
    if (kReleaseMode && uri.scheme != 'https') {
      throw const AIBackendException(
        'The AI backend must use HTTPS in release builds.',
      );
    }
    final token = _idTokenProvider != null
        ? await _idTokenProvider()
        : await FirebaseAuth.instance.currentUser?.getIdToken();
    if (token == null || token.isEmpty) {
      throw const AIBackendException(
        'Sign in before using AI services.',
        statusCode: 401,
      );
    }
    late http.Response response;
    final requestTimeout = endpoint == 'prescription'
        ? const Duration(minutes: 3)
        : const Duration(seconds: 55);
    try {
      response = await _client
          .post(
            uri,
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
            },
            body: jsonEncode(body),
          )
          .timeout(requestTimeout);
    } on TimeoutException {
      throw const AIBackendException(
        'AI service timed out. Please try again.',
      );
    } on http.ClientException {
      throw const AIBackendException(
        'Could not reach the AI service. Check your connection.',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = switch (response.statusCode) {
        400 when endpoint == 'prescription' =>
          'The image could not be processed. Use a clear JPEG, PNG, or WebP image under 6 MB.',
        401 => 'Your session expired. Sign in again to use AI services.',
        413 =>
          'The prescription image is too large. Choose an image under 6 MB.',
        429 => 'AI request limit reached. Please try again later.',
        502 =>
          'The AI provider is temporarily unavailable. Please try again later.',
        503 => 'The AI provider is not configured on the backend.',
        504 => 'The AI provider timed out. Please try again.',
        _ => 'AI service returned an error (${response.statusCode}).',
      };
      throw AIBackendException(message, statusCode: response.statusCode);
    }
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) return decoded;
    } on FormatException {
      throw const AIBackendException(
        'AI service returned an invalid response.',
      );
    }
    throw const AIBackendException('AI service returned an invalid response.');
  }

  String? _localFallback(String name) {
    final key = name.trim().toLowerCase();
    const summaries = <String, String>{
      'paracetamol':
          'Paracetamol (acetaminophen) is commonly used to relieve pain and reduce fever.',
      'acetaminophen':
          'Acetaminophen (paracetamol) is commonly used to relieve pain and reduce fever.',
      'panadol':
          'Panadol is a brand of paracetamol used for pain relief and fever reduction.',
      'ibuprofen':
          'Ibuprofen is an NSAID commonly used for pain, inflammation, and fever.',
      'amoxicillin':
          'Amoxicillin is an antibiotic used to treat bacterial infections.',
      'augmentin':
          'Augmentin (amoxicillin/clavulanate) is an antibiotic used to treat bacterial infections.',
      'lisinopril':
          'Lisinopril is prescribed to treat high blood pressure and heart failure.',
      'metformin':
          'Metformin is used to help control blood sugar levels in type 2 diabetes.',
      'glucophage':
          'Glucophage (metformin) helps control blood sugar in type 2 diabetes.',
      'risek':
          'Risek (omeprazole) reduces stomach acid and is used for acidity, heartburn, and ulcers.',
    };
    for (final entry in summaries.entries) {
      if (key.contains(entry.key)) return entry.value;
    }
    return null;
  }
}
