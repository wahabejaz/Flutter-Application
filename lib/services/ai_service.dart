import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/scanned_prescription_model.dart';
import 'ai_agent_service.dart';
import 'ai_config_service.dart';

export 'ai_agent_service.dart' show AiAgentAction;

class AiChatResponse {
  final String reply;
  final AiAgentAction? _primaryAction;
  final List<AiAgentAction> _extraActions;
  final bool usedFallback;

  const AiChatResponse({
    required this.reply,
    AiAgentAction? action,
    List<AiAgentAction> actions = const [],
    this.usedFallback = false,
  }) : _primaryAction = action,
       _extraActions = actions;

  List<AiAgentAction> get actions {
    if (_extraActions.isNotEmpty) return _extraActions;
    final primary = _primaryAction;
    return primary != null
        ? <AiAgentAction>[primary]
        : const <AiAgentAction>[];
  }

  AiAgentAction? get action =>
      _extraActions.isNotEmpty ? _extraActions.first : _primaryAction;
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
    'nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free',
    'google/gemma-4-31b-it:free',
    'google/gemma-4-26b-a4b-it:free',
    'openrouter/free',
  ];
  static const List<String> _geminiModels = [
    'gemini-3.5-flash-lite',
    'gemini-3-flash-preview',
    'gemini-3.8-flash',
  ];

  /// Detects JPEG, PNG, or WebP MIME type from file magic bytes, returning null
  /// if the bytes do not match one of those formats.
  static String? detectImageMimeType(Uint8List bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      return 'image/png';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 && // R
        bytes[1] == 0x49 && // I
        bytes[2] == 0x46 && // F
        bytes[3] == 0x46 && // F
        bytes[8] == 0x57 && // W
        bytes[9] == 0x45 && // E
        bytes[10] == 0x42 && // B
        bytes[11] == 0x50) { // P
      return 'image/webp';
    }
    return null;
  }

  static const String _medicineSafety =
      'Give general information only; do not diagnose or recommend starting, '
      'stopping, or changing treatment. Remind the user to verify advice with '
      'a licensed clinician or pharmacist. Do not invent references or certainty.';

  static const String _prescriptionPrompt = '''
Analyze this medical image (either a single medicine box/blister strip/bottle OR a doctor's prescription with one or more medicines) and return ONLY valid JSON (no markdown fences, no extra text):
{"documentType":"medicine|prescription","summary":"...","notes":"...","medicines":[{"name":"...","formula":"Active generic ingredient(s) + strength, e.g. Paracetamol 500 mg","commonUse":"Short 1-line general purpose, e.g. Pain relief and fever reduction","dosage":"e.g. 500 mg or 1 tablet","frequency":"Daily|Weekly|Monthly|As Needed|Unknown","reminderTimes":["09:00"],"reminderWeekdays":[],"durationDays":null,"quantity":null,"notes":"...","estimatedPricePkr":45,"priceUnit":"per strip (10 tablets)"}]}
Rules:
1. Set "documentType" to "medicine" if the photo shows a single medicine package/strip/bottle, or "prescription" if it is a written/printed clinical prescription or lists multiple medicines.
2. For each medicine, provide its active generic "formula" (from visible packaging text or standard pharmacological composition of the identified brand) and a brief informational "commonUse".
3. Estimate "estimatedPricePkr" as the approximate Pakistani retail pharmacy price in PKR (and set "priceUnit", e.g. "per strip (10 tablets)", "per pack (14 tablets)", "per bottle"); use 0 only if the medicine cannot be identified at all.
4. Translate visible prescription shorthand into schedule fields ONLY when written on the image: OD / 1+0+0 / once daily -> "Daily" ["09:00"]; BD / BID / 1+0+1 / twice daily -> "Daily" ["09:00","21:00"]; TDS / TID / 1+1+1 / thrice daily -> "Daily" ["08:00","14:00","20:00"]; QID -> "Daily" ["06:00","12:00","18:00","22:00"]; HS / 0+0+1 / at bedtime -> "Daily" ["22:00"]; SOS / PRN / as needed -> "As Needed" []; "x 5 days" or "5/7" -> durationDays: 5.
5. If frequency, reminder times, durationDays, or quantity are NOT stated on the image (for example on a plain blister strip), set frequency to "Unknown", reminderTimes to [], durationDays to null, and quantity to null so the app can ask the user interactively.''';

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

  /// Uses Gemini before OpenRouter whenever a Gemini key (custom or built-in)
  /// is available, unless an explicit constructor [openRouterApiKey] override
  /// was injected or the user saved a custom OpenRouter key without saving a
  /// custom Gemini key.
  bool get _preferGeminiFirst {
    if (_openRouterOverride != null && _openRouterOverride.trim().isNotEmpty) {
      return false;
    }
    if (_backendBaseUrl != null) return false;
    if (_configService.customOpenRouterKey != null &&
        _configService.customGeminiKey == null) {
      return false;
    }
    return _effectiveGeminiKey != null;
  }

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
          'You are MedTime\'s agentic medication assistant for users in Pakistan. '
          'Use the provided APP SNAPSHOT for user-specific schedule and stock facts. '
          'You can answer questions about medicine formulas, uses, and approximate Pakistani PKR prices, '
          'AND you can directly manage the user\'s schedule using [ACTION: {...}] tags.\n'
          'ACTION RULES:\n'
          '- When the user asks to add a medicine WITHOUT mentioning frequency or time yet (e.g. "I want to add Panadol"), '
          'briefly share its generic formula & approximate PKR price and ask them how often (e.g. once/twice daily), '
          'at what time(s), and for how many days they want to schedule it (do not emit an action until they answer, unless they say "add now" or "use default").\n'
          '- As soon as the user provides schedule details (in the first message OR in a follow-up reply), '
          'append ONE raw [ACTION: {...}] tag PER medicine on the final line(s) (never wrap tags in markdown code fences):\n'
          '1) Mark a pending dose as taken:\n'
          '[ACTION: {"type":"mark_dose_taken","scheduleId":<id or null>,"medicineName":"<name>"}]\n'
          '2) Add / schedule a medicine (emit multiple [ACTION: ...] lines if the user asks to add multiple medicines at once!):\n'
          '[ACTION: {"type":"add_medicine","name":"<medicine name>","dosage":"<e.g. 500mg or 1 tablet>","frequency":"Daily|Weekly|Monthly|As Needed","reminderTimes":["09:00"],"reminderWeekdays":[],"durationDays":30,"stockCount":30,"notes":""}]\n'
          '3) Update / refill stock:\n'
          '[ACTION: {"type":"update_stock","medicineName":"<name>","stockCount":<number>}]\n'
          '4) Delete / remove a medicine:\n'
          '[ACTION: {"type":"delete_medicine","medicineName":"<name>"}]\n'
          '$_medicineSafety\nAPP SNAPSHOT:\n${appContext.toPromptContext()}';

      final messages = <Map<String, dynamic>>[
        {'role': 'system', 'content': systemPrompt},
        for (final entry in history.take(12))
          {'role': entry['role'] ?? 'user', 'content': entry['content'] ?? ''},
        {'role': 'user', 'content': userMessage},
      ];

      try {
        final rawReply = await _chatDirect(messages: messages, maxTokens: 900);
        return _parseAssistantResponse(rawReply);
      } catch (error) {
        developer.log('chatWithAssistant direct error: $error', name: 'AIService');
        return _offlineAssistantFallback(userMessage, appContext);
      }
    }

    return _offlineAssistantFallback(userMessage, appContext);
  }

  AiChatResponse _parseAssistantResponse(String rawReply) {
    final blocks = _extractAllActionBlocks(rawReply);
    final parsedActions = <AiAgentAction>[];
    var cleanText = rawReply;

    for (final block in blocks.reversed) {
      cleanText = cleanText.replaceRange(block.blockStart, block.blockEnd, '');
    }
    for (final block in blocks) {
      try {
        final decoded = jsonDecode(block.jsonText);
        if (decoded is Map<String, dynamic>) {
          if (decoded['actions'] is List) {
            for (final item in decoded['actions'] as List) {
              if (item is Map) {
                final built = _buildAgentAction(
                  Map<String, dynamic>.from(item),
                );
                if (built != null) parsedActions.add(built);
              }
            }
          } else {
            final built = _buildAgentAction(decoded);
            if (built != null) parsedActions.add(built);
          }
        }
      } catch (error) {
        developer.log(
          'Failed to parse agent action JSON: $error',
          name: 'AIService',
        );
      }
    }
    cleanText = cleanText.replaceAll(RegExp(r'```(?:json)?\s*```'), '').trim();
    return AiChatResponse(reply: cleanText, actions: parsedActions);
  }

  List<({int blockStart, int blockEnd, String jsonText})>
  _extractAllActionBlocks(String text) {
    final results = <({int blockStart, int blockEnd, String jsonText})>[];
    final pattern = RegExp(r'\[ACTION:\s*\{', caseSensitive: false);
    var searchFrom = 0;

    while (searchFrom < text.length) {
      final startMatch = pattern.firstMatch(text.substring(searchFrom));
      if (startMatch == null) break;

      final absoluteStart = searchFrom + startMatch.start;
      final jsonStart = text.indexOf('{', absoluteStart);
      if (jsonStart < 0) break;

      var depth = 0;
      var inString = false;
      var escaped = false;
      var jsonEnd = -1;

      for (var i = jsonStart; i < text.length; i++) {
        final ch = text[i];
        if (inString) {
          if (escaped) {
            escaped = false;
          } else if (ch == r'\') {
            escaped = true;
          } else if (ch == '"') {
            inString = false;
          }
          continue;
        }
        if (ch == '"') {
          inString = true;
        } else if (ch == '{') {
          depth++;
        } else if (ch == '}') {
          depth--;
          if (depth == 0) {
            jsonEnd = i;
            break;
          }
        }
      }
      if (jsonEnd < 0) break;

      var blockEnd = jsonEnd + 1;
      while (blockEnd < text.length &&
          (text[blockEnd] == ' ' ||
              text[blockEnd] == '\t' ||
              text[blockEnd] == '\r' ||
              text[blockEnd] == '\n')) {
        blockEnd++;
      }
      if (blockEnd < text.length && text[blockEnd] == ']') {
        blockEnd++;
      }

      results.add((
        blockStart: absoluteStart,
        blockEnd: blockEnd,
        jsonText: text.substring(jsonStart, jsonEnd + 1),
      ));
      searchFrom = blockEnd;
    }
    return results;
  }

  AiAgentAction? _buildAgentAction(Map<String, dynamic> decoded) {
    final type = decoded['type']?.toString().trim() ?? '';
    int? parseOptionalInt(Object? value) {
      if (value is num) return value.toInt();
      if (value != null) return int.tryParse(value.toString().trim());
      return null;
    }

    final medName = (decoded['medicineName'] ?? decoded['name'])
        ?.toString()
        .trim();

    switch (type) {
      case 'mark_dose_taken':
        return AiAgentAction(
          type: 'mark_dose_taken',
          scheduleId: parseOptionalInt(decoded['scheduleId']),
          medicineName: medName,
        );
      case 'add_medicine':
        if (medName == null || medName.isEmpty) return null;
        final parsedTimes =
            AiAgentService.parseFlexibleTimes(
              decoded['reminderTimes'] ?? decoded['times'],
            ) ??
            const <String>[];
        final parsedWeekdays = AiAgentService.parseFlexibleWeekdays(
          decoded['reminderWeekdays'] ?? decoded['weekdays'],
        );
        return AiAgentAction(
          type: 'add_medicine',
          medicineName: medName,
          dosage: decoded['dosage']?.toString().trim(),
          frequency: decoded['frequency']?.toString().trim(),
          reminderTimes: parsedTimes,
          reminderWeekdays: parsedWeekdays,
          durationDays: parseOptionalInt(
            decoded['durationDays'] ?? decoded['duration'],
          ),
          stockCount: parseOptionalInt(
            decoded['stockCount'] ?? decoded['quantity'] ?? decoded['stock'],
          ),
          notes: decoded['notes']?.toString().trim(),
        );
      case 'update_stock':
        return AiAgentAction(
          type: 'update_stock',
          medicineName: medName,
          stockCount: parseOptionalInt(
            decoded['stockCount'] ?? decoded['quantity'] ?? decoded['stock'],
          ),
        );
      case 'delete_medicine':
        return AiAgentAction(
          type: 'delete_medicine',
          medicineName: medName,
        );
      default:
        return null;
    }
  }

  AiChatResponse _offlineAssistantFallback(String userMessage, AiAppContext ctx) {
    final query = userMessage.toLowerCase();

    // Offline support for adding a medicine in chat, e.g.:
    // "Add Panadol 500mg daily at 8am and 8pm for 7 days stock 14"
    final addAction = _tryParseOfflineAddMedicine(userMessage);
    if (addAction != null) {
      return AiChatResponse(
        reply: 'Adding ${addAction.medicineName} to your medication schedule.',
        action: addAction,
        usedFallback: true,
      );
    }

    // Offline support for updating stock, e.g. "Update Panadol stock to 20"
    final stockMatch = RegExp(
      r'\b(?:update|set|refill)\s+(.+?)\s+stock\s+(?:to\s+)?(\d{1,3})\b',
      caseSensitive: false,
    ).firstMatch(userMessage);
    if (stockMatch != null) {
      final name = stockMatch.group(1)!.trim();
      final count = int.tryParse(stockMatch.group(2)!);
      if (name.isNotEmpty && count != null) {
        return AiChatResponse(
          reply: 'Updating $name stock count for you.',
          action: AiAgentAction(
            type: 'update_stock',
            medicineName: name,
            stockCount: count,
          ),
          usedFallback: true,
        );
      }
    }

    // Offline support for deleting a medicine, e.g. "Delete Panadol" / "Remove Risek"
    final deleteMatch = RegExp(
      r'^\s*(?:delete|remove)\s+(?:medicine\s+|my\s+)?([a-zA-Z0-9][a-zA-Z0-9\s\-]{1,40})\s*$',
      caseSensitive: false,
    ).firstMatch(userMessage);
    if (deleteMatch != null) {
      final candidate = deleteMatch.group(1)!.trim();
      if (ctx.medicines.any(
        (m) => m.name.toLowerCase().contains(candidate.toLowerCase()),
      )) {
        return AiChatResponse(
          reply: 'Removing $candidate from your medicines.',
          action: AiAgentAction(
            type: 'delete_medicine',
            medicineName: candidate,
          ),
          usedFallback: true,
        );
      }
    }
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
          'AI is not configured. Tap Configure AI or open Settings > AI Service to add an API key. I can still answer questions about your local schedule, mark doses taken, or add medicines offline (e.g., "Add Panadol 500mg daily at 09:00").',
      usedFallback: true,
    );
  }

  AiAgentAction? _tryParseOfflineAddMedicine(String rawMessage) {
    final trimmed = rawMessage.trim();
    final prefixMatch = RegExp(
      r'^(?:please\s+)?(?:add|schedule|create|remind\s+me\s+to\s+take)\s+(?:a\s+|new\s+)?(?:medicine\s+)?(.+)$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (prefixMatch == null) return null;

    var rest = prefixMatch.group(1)!.trim();
    if (rest.isEmpty) return null;

    int? durationDays;
    final durationMatch = RegExp(
      r'\bfor\s+(\d{1,3})\s*days?\b',
      caseSensitive: false,
    ).firstMatch(rest);
    if (durationMatch != null) {
      durationDays = int.tryParse(durationMatch.group(1)!);
      rest = rest.replaceRange(durationMatch.start, durationMatch.end, ' ');
    }

    int? stockCount;
    final stockMatch = RegExp(
      r'\b(?:stock|qty|quantity)\s*(?:of|:)?\s*(\d{1,3})\b',
      caseSensitive: false,
    ).firstMatch(rest);
    if (stockMatch != null) {
      stockCount = int.tryParse(stockMatch.group(1)!);
      rest = rest.replaceRange(stockMatch.start, stockMatch.end, ' ');
    }

    String frequency = 'Daily';
    final lowerRest = rest.toLowerCase();
    if (lowerRest.contains('as needed') || lowerRest.contains('prn')) {
      frequency = 'As Needed';
    } else if (lowerRest.contains('weekly') || lowerRest.contains('every week')) {
      frequency = 'Weekly';
    } else if (lowerRest.contains('monthly') || lowerRest.contains('every month')) {
      frequency = 'Monthly';
    } else if (lowerRest.contains('twice daily') || lowerRest.contains('twice a day')) {
      frequency = 'twice daily';
    } else if (lowerRest.contains('three times daily') || lowerRest.contains('three times a day')) {
      frequency = 'three times daily';
    }

    final times = <String>[];
    final atTimesMatch = RegExp(
      r'\bat\s+([0-9:,\sandpmAMPM.]+)$',
      caseSensitive: false,
    ).firstMatch(rest.trim());
    if (atTimesMatch != null) {
      final parsed = AiAgentService.parseFlexibleTimes(atTimesMatch.group(1)!);
      if (parsed != null && parsed.isNotEmpty) {
        times.addAll(parsed);
        rest = rest.trim().substring(0, atTimesMatch.start);
      }
    } else {
      for (final m in RegExp(
        r'\b(\d{1,2}(?::\d{2})\s*(?:am|pm)?|\d{1,2}\s*(?:am|pm))\b',
        caseSensitive: false,
      ).allMatches(rest)) {
        final norm = AiAgentService.normalizeFlexibleTime(m.group(1)!);
        if (norm != null && !times.contains(norm)) times.add(norm);
      }
    }
    times.sort();

    // Strip frequency & trailing filler tokens to isolate name + dosage
    var cleaned = rest
        .replaceAll(
          RegExp(
            r'\b(?:twice\s+daily|twice\s+a\s+day|three\s+times\s+daily|three\s+times\s+a\s+day|daily|every\s+day|weekly|every\s+week|monthly|every\s+month|as\s+needed|prn)\b',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(
          RegExp(
            r'\bat\s+(\d{1,2}(?::\d{2})?\s*(?:am|pm)?)\b',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(RegExp(r'[,;]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    String? dosage;
    final dosageMatch = RegExp(
      r'\b(\d+(?:\.\d+)?\s*(?:mg|ml|mcg|g|iu|tablets?|tabs?|capsules?|caps?|drops?|puffs?|pills?|doses?))\b',
      caseSensitive: false,
    ).firstMatch(cleaned);
    if (dosageMatch != null) {
      dosage = dosageMatch.group(1)!.trim();
      cleaned = cleaned
          .replaceRange(dosageMatch.start, dosageMatch.end, ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
    }

    cleaned = cleaned
        .replaceAll(RegExp(r'\b(?:to\s+my\s+schedule|to\s+schedule|please)\b', caseSensitive: false), '')
        .trim();
    if (cleaned.isEmpty) return null;

    return AiAgentAction(
      type: 'add_medicine',
      medicineName: cleaned,
      dosage: dosage,
      frequency: frequency,
      reminderTimes: times,
      durationDays: durationDays,
      stockCount: stockCount,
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
    final effectiveMimeType = detectImageMimeType(imageBytes) ?? mimeType;
    if (!const {'image/jpeg', 'image/png', 'image/webp'}
        .contains(effectiveMimeType)) {
      throw const FormatException(
        'Only JPEG, PNG, and WebP images are supported.',
      );
    }

    if (isBackendConfigured) {
      final response = await _postBackend('prescription', {
        'image_base64': base64Encode(imageBytes),
        'mime_type': effectiveMimeType,
      });
      return _enrichScannedResult(
        parsePrescriptionJson(response['result'] as String? ?? ''),
      );
    }

    if (hasDirectProviderKey) {
      final rawResult = await _analyzePrescriptionDirect(
        imageBytes,
        mimeType: effectiveMimeType,
      );
      return _enrichScannedResult(parsePrescriptionJson(rawResult));
    }

    throw const AIBackendException(AiConfigService.backendConfigurationHint);
  }

  PrescriptionScanResult _enrichScannedResult(PrescriptionScanResult result) {
    for (final item in result.medicines) {
      if (item.formula.isEmpty) {
        final fallbackFormula = lookupMedicineFormula(item.name);
        if (fallbackFormula != null) item.formula = fallbackFormula;
      }
      if (item.commonUse.isEmpty) {
        final fallbackUse = lookupCommonUse(item.name);
        if (fallbackUse != null) item.commonUse = fallbackUse;
      }
      if (item.estimatedPricePkr <= 0) {
        final fallbackPrice = estimatePakistaniPricePkr(item.name);
        if (fallbackPrice != null && fallbackPrice > 0) {
          item.estimatedPricePkr = fallbackPrice;
          if (item.rawPriceUnit.isEmpty) {
            item.rawPriceUnit = 'typical pack/strip';
          }
          item.priceUnitLabel = ScannedMedicineItem.formatPriceLabel(
            item.estimatedPricePkr,
            item.rawPriceUnit,
          );
        }
      }
    }
    return result;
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
      medicine.priceUnitLabel = ScannedMedicineItem.formatPriceLabel(
        medicine.estimatedPricePkr,
        medicine.rawPriceUnit,
      );
    }
    return result;
  }

  static const List<({String keyword, double pkr, String formula, String use})>
  _pakistaniMedicineCatalog = [
    (
      keyword: 'panadol extra',
      pkr: 65,
      formula: 'Paracetamol 500 mg + Caffeine 65 mg',
      use: 'Stronger pain relief, migraine, and fever reduction',
    ),
    (
      keyword: 'panadol',
      pkr: 45,
      formula: 'Paracetamol 500 mg',
      use: 'Pain relief and fever reduction',
    ),
    (
      keyword: 'calpol',
      pkr: 110,
      formula: 'Paracetamol',
      use: 'Fever and mild-to-moderate pain relief',
    ),
    (
      keyword: 'paracetamol',
      pkr: 40,
      formula: 'Paracetamol 500 mg',
      use: 'Pain relief and fever reduction',
    ),
    (
      keyword: 'augmentin',
      pkr: 560,
      formula: 'Amoxicillin + Clavulanic Acid',
      use: 'Broad-spectrum antibiotic for bacterial infections',
    ),
    (
      keyword: 'amoxil',
      pkr: 240,
      formula: 'Amoxicillin',
      use: 'Antibiotic for bacterial infections',
    ),
    (
      keyword: 'amoxicillin',
      pkr: 220,
      formula: 'Amoxicillin',
      use: 'Antibiotic for bacterial infections',
    ),
    (
      keyword: 'azomax',
      pkr: 420,
      formula: 'Azithromycin',
      use: 'Macrolide antibiotic for respiratory and throat infections',
    ),
    (
      keyword: 'leflox',
      pkr: 380,
      formula: 'Levofloxacin',
      use: 'Antibiotic for bacterial infections',
    ),
    (
      keyword: 'ciproxin',
      pkr: 490,
      formula: 'Ciprofloxacin',
      use: 'Antibiotic for bacterial infections',
    ),
    (
      keyword: 'flagyl',
      pkr: 95,
      formula: 'Metronidazole 400 mg',
      use: 'Antiprotozoal and antibacterial for stomach/GI infections',
    ),
    (
      keyword: 'entamizole',
      pkr: 180,
      formula: 'Diloxanide Furoate + Metronidazole',
      use: 'Treatment of amoebiasis and gastrointestinal infections',
    ),
    (
      keyword: 'risek',
      pkr: 390,
      formula: 'Omeprazole',
      use: 'Reduces stomach acid for GERD, heartburn, and ulcers',
    ),
    (
      keyword: 'nexum',
      pkr: 520,
      formula: 'Esomeprazole',
      use: 'Acid reflux, heartburn, and gastric ulcer protection',
    ),
    (
      keyword: 'omeprazole',
      pkr: 260,
      formula: 'Omeprazole',
      use: 'Reduces stomach acid for acidity and ulcers',
    ),
    (
      keyword: 'glucophage',
      pkr: 165,
      formula: 'Metformin HCl',
      use: 'Blood sugar control in type 2 diabetes',
    ),
    (
      keyword: 'metformin',
      pkr: 150,
      formula: 'Metformin HCl',
      use: 'Blood sugar control in type 2 diabetes',
    ),
    (
      keyword: 'brufen',
      pkr: 90,
      formula: 'Ibuprofen 400 mg',
      use: 'NSAID for pain, swelling, inflammation, and fever',
    ),
    (
      keyword: 'ibuprofen',
      pkr: 85,
      formula: 'Ibuprofen',
      use: 'NSAID for pain, inflammation, and fever',
    ),
    (
      keyword: 'ponstan',
      pkr: 95,
      formula: 'Mefenamic Acid',
      use: 'Pain relief including dental, muscular, and menstrual pain',
    ),
    (
      keyword: 'disprin',
      pkr: 45,
      formula: 'Aspirin 300 mg',
      use: 'Headache, mild pain, and fever relief',
    ),
    (
      keyword: 'ascard',
      pkr: 110,
      formula: 'Enteric-Coated Aspirin 75 mg',
      use: 'Blood-thinning cardiovascular protection',
    ),
    (
      keyword: 'rigix',
      pkr: 145,
      formula: 'Cetirizine 10 mg',
      use: 'Antihistamine for allergies, sneezing, and hives',
    ),
    (
      keyword: 'softin',
      pkr: 130,
      formula: 'Loratadine 10 mg',
      use: 'Non-drowsy antihistamine for seasonal allergies',
    ),
    (
      keyword: 'arinac',
      pkr: 135,
      formula: 'Ibuprofen + Pseudoephedrine',
      use: 'Cold, flu, nasal congestion, fever, and body aches',
    ),
    (
      keyword: 'surbex',
      pkr: 430,
      formula: 'Vitamin B-Complex + Vitamin C + Zinc',
      use: 'Nutritional multivitamin and zinc supplement',
    ),
    (
      keyword: 'concor',
      pkr: 310,
      formula: 'Bisoprolol Fumarate',
      use: 'Beta-blocker for high blood pressure and heart rate control',
    ),
    (
      keyword: 'lipiget',
      pkr: 360,
      formula: 'Atorvastatin',
      use: 'Cholesterol and lipid management',
    ),
    (
      keyword: 'gravinate',
      pkr: 55,
      formula: 'Dimenhydrinate 50 mg',
      use: 'Nausea, vomiting, and motion sickness',
    ),
  ];

  /// Approximate Pakistani market retail price fallback in PKR for common brands.
  static double? estimatePakistaniPricePkr(String medicineName) {
    final lower = medicineName.trim().toLowerCase();
    if (lower.isEmpty) return null;
    for (final entry in _pakistaniMedicineCatalog) {
      if (lower.contains(entry.keyword)) return entry.pkr;
    }
    return null;
  }

  /// Fallback generic formula lookup for common Pakistani medicines.
  static String? lookupMedicineFormula(String medicineName) {
    final lower = medicineName.trim().toLowerCase();
    if (lower.isEmpty) return null;
    for (final entry in _pakistaniMedicineCatalog) {
      if (lower.contains(entry.keyword)) return entry.formula;
    }
    return null;
  }

  /// Fallback general usage lookup for common Pakistani medicines.
  static String? lookupCommonUse(String medicineName) {
    final lower = medicineName.trim().toLowerCase();
    if (lower.isEmpty) return null;
    for (final entry in _pakistaniMedicineCatalog) {
      if (lower.contains(entry.keyword)) return entry.use;
    }
    return null;
  }

  Future<String> _chatDirect({
    required List<Map<String, dynamic>> messages,
    required int maxTokens,
  }) async {
    final openRouterKey = _effectiveOpenRouterKey;
    final geminiKey = _effectiveGeminiKey;

    final systemParts = <String>[];
    final geminiContents = <Map<String, dynamic>>[];
    for (final m in messages) {
      final role = (m['role'] ?? 'user').toString().trim().toLowerCase();
      final content = (m['content'] ?? '').toString().trim();
      if (content.isEmpty) continue;
      if (role == 'system') {
        systemParts.add(content);
      } else {
        final geminiRole = role == 'assistant' || role == 'model'
            ? 'model'
            : 'user';
        if (geminiContents.isNotEmpty &&
            geminiContents.last['role'] == geminiRole) {
          final lastParts =
              geminiContents.last['parts'] as List<Map<String, dynamic>>;
          lastParts.add({'text': content});
        } else {
          geminiContents.add({
            'role': geminiRole,
            'parts': <Map<String, dynamic>>[
              {'text': content},
            ],
          });
        }
      }
    }
    // Gemini requires at least one user turn and the final turn to be 'user'
    if (geminiContents.isEmpty || geminiContents.last['role'] != 'user') {
      geminiContents.add({
        'role': 'user',
        'parts': <Map<String, dynamic>>[
          {'text': 'Please help with my medication schedule.'},
        ],
      });
    }
    final systemInstruction = systemParts.isEmpty
        ? null
        : systemParts.join('\n\n');

    AIBackendException? lastError;

    Future<String?> tryGemini() async {
      if (geminiKey == null) return null;
      return _postGeminiGenerateContent(
        apiKey: geminiKey,
        parts: const [],
        contentsOverride: geminiContents,
        systemInstruction: systemInstruction,
      );
    }

    Future<String?> tryOpenRouter() async {
      if (openRouterKey == null) return null;
      for (final model in _openRouterChatModels) {
        try {
          return await _postOpenRouterChat(
            apiKey: openRouterKey,
            model: model,
            messages: messages,
            maxTokens: maxTokens,
          );
        } on AIBackendException catch (error) {
          if (error.statusCode == 401 || error.statusCode == 403) {
            if (geminiKey == null) rethrow;
            lastError = error;
            break;
          }
          lastError = error;
          developer.log(
            'OpenRouter chat model $model failed: $error',
            name: 'AIService',
          );
        }
      }
      return null;
    }

    if (_preferGeminiFirst && geminiKey != null) {
      AIBackendException? geminiError;
      try {
        final result = await tryGemini();
        if (result != null) return result;
      } on AIBackendException catch (error) {
        geminiError = error;
        lastError = error;
        if (openRouterKey == null) rethrow;
      }
      final openRouterResult = await tryOpenRouter();
      if (openRouterResult != null) return openRouterResult;
      if (geminiError != null) throw geminiError;
    } else {
      final openRouterResult = await tryOpenRouter();
      if (openRouterResult != null) return openRouterResult;
      final geminiResult = await tryGemini();
      if (geminiResult != null) return geminiResult;
    }

    final err = lastError;
    if (err != null) throw err;
    throw const AIBackendException(AiConfigService.backendConfigurationHint);
  }

  Future<String> _analyzePrescriptionDirect(
    Uint8List imageBytes, {
    required String mimeType,
  }) async {
    final openRouterKey = _effectiveOpenRouterKey;
    final geminiKey = _effectiveGeminiKey;
    final base64Image = base64Encode(imageBytes);
    AIBackendException? lastError;

    Future<String?> tryGemini() async {
      if (geminiKey == null) return null;
      return _postGeminiGenerateContent(
        apiKey: geminiKey,
        parts: [
          {'text': _prescriptionPrompt},
          {
            'inline_data': {'mime_type': mimeType, 'data': base64Image},
          },
        ],
        jsonResponse: true,
        timeout: const Duration(seconds: 60),
      );
    }

    Future<String?> tryOpenRouter() async {
      if (openRouterKey == null) return null;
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
            maxTokens: 2048,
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
      return null;
    }

    if (_preferGeminiFirst && geminiKey != null) {
      AIBackendException? geminiError;
      try {
        final result = await tryGemini();
        if (result != null) return result;
      } on AIBackendException catch (error) {
        geminiError = error;
        lastError = error;
        if (openRouterKey == null) rethrow;
      }
      final openRouterResult = await tryOpenRouter();
      if (openRouterResult != null) return openRouterResult;
      if (geminiError != null) throw geminiError;
    } else {
      final openRouterResult = await tryOpenRouter();
      if (openRouterResult != null) return openRouterResult;
      final geminiResult = await tryGemini();
      if (geminiResult != null) return geminiResult;
    }

    final err = lastError;
    if (err != null) throw err;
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
      final detail = _extractProviderErrorDetail(
        response.body,
        secretToRedact: apiKey,
      );
      throw AIBackendException(
        detail != null
            ? 'OpenRouter returned an error (${response.statusCode}): $detail'
            : 'OpenRouter returned an error (${response.statusCode}).',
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
    List<Map<String, dynamic>>? contentsOverride,
    String? systemInstruction,
    bool jsonResponse = false,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    AIBackendException? lastError;

    for (final model in _geminiModels) {
      final uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/'
        '$model:generateContent',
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
                if (systemInstruction != null && systemInstruction.isNotEmpty)
                  'systemInstruction': {
                    'parts': [
                      {'text': systemInstruction},
                    ],
                  },
                'contents':
                    contentsOverride ??
                    [
                      {'parts': parts},
                    ],
                if (jsonResponse)
                  'generationConfig': {'responseMimeType': 'application/json'},
              }),
            )
            .timeout(timeout);
      } on TimeoutException {
        lastError = const AIBackendException(
          'Gemini AI timed out. Please try again.',
          statusCode: 504,
        );
        continue;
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
        lastError = const AIBackendException(
          'Gemini rate limit reached. Please try again later.',
          statusCode: 429,
        );
        developer.log(
          'Gemini model $model rate limited (429).',
          name: 'AIService',
        );
        continue;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final detail = _extractProviderErrorDetail(
          response.body,
          secretToRedact: apiKey,
        );
        lastError = AIBackendException(
          detail != null
              ? 'Gemini returned an error (${response.statusCode}): $detail'
              : 'Gemini returned an error (${response.statusCode}).',
          statusCode: response.statusCode,
        );
        developer.log(
          'Gemini model $model failed: $lastError',
          name: 'AIService',
        );
        if (response.statusCode == 404 || response.statusCode >= 500) {
          continue;
        }
        throw lastError;
      }

      try {
        final decoded = jsonDecode(response.body);
        final candidates = decoded is Map ? decoded['candidates'] : null;
        if (candidates is List && candidates.isNotEmpty) {
          final content = candidates[0] is Map ? candidates[0]['content'] : null;
          final responseParts = content is Map ? content['parts'] : null;
          if (responseParts is List && responseParts.isNotEmpty) {
            final nonThoughtText = responseParts
                .whereType<Map>()
                .where((part) => part['thought'] != true)
                .map((part) => part['text']?.toString() ?? '')
                .join()
                .trim();
            final text = nonThoughtText.isNotEmpty
                ? nonThoughtText
                : responseParts
                      .whereType<Map>()
                      .map((part) => part['text']?.toString() ?? '')
                      .join()
                      .trim();
            if (text.isNotEmpty) return text;
          }
        }
        lastError = const AIBackendException('Gemini returned an empty response.');
      } on FormatException {
        lastError = const AIBackendException('Gemini returned an invalid response.');
      }
    }

    throw lastError ??
        const AIBackendException('Gemini returned an unexpected error.');
  }

  /// Extracts a concise, sanitized error message from a provider response body
  /// without ever echoing API keys or raw HTML pages.
  String? _extractProviderErrorDetail(
    String body, {
    required String secretToRedact,
  }) {
    final trimmed = body.trim();
    if (trimmed.isEmpty) return null;

    String? message;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final error = decoded['error'];
        if (error is Map && error['message'] != null) {
          message = error['message'].toString();
        } else if (error != null) {
          message = error.toString();
        } else if (decoded['message'] != null) {
          message = decoded['message'].toString();
        }
      }
    } on FormatException {
      final lower = trimmed.toLowerCase();
      if (lower.startsWith('<!doctype') || lower.startsWith('<html')) {
        return 'non-JSON gateway/proxy response';
      }
      return null;
    }

    if (message == null) return null;
    var sanitized = message.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (secretToRedact.isNotEmpty) {
      sanitized = sanitized.replaceAll(secretToRedact, '[redacted]');
    }
    if (sanitized.isEmpty) return null;
    if (sanitized.length > 160) {
      sanitized = '${sanitized.substring(0, 157)}...';
    }
    return sanitized;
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
