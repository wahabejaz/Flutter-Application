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

  final http.Client _client;
  final Future<String?> Function()? _idTokenProvider;
  final String? _backendBaseUrl;

  AIService({
    http.Client? client,
    Future<String?> Function()? idTokenProvider,
    String? backendBaseUrl,
  }) : _client = client ?? http.Client(),
       _idTokenProvider = idTokenProvider,
       _backendBaseUrl = backendBaseUrl;

  bool get isBackendConfigured =>
      (_backendBaseUrl ?? AiConfigService.backendBaseUrl).trim().isNotEmpty;

  Future<String> generateMedicineExplanation({
    required String name,
    required String dosage,
    required String frequency,
  }) async {
    if (!isBackendConfigured) {
      return _localFallback(name) ??
          'AI explanations are unavailable. Ask a pharmacist or clinician about this medicine.';
    }
    final response = await _postBackend('explanation', {
      'name': name,
      'dosage': dosage,
      'frequency': frequency,
    });
    return response['reply'] as String? ?? 'No explanation returned by AI.';
  }

  Future<AiChatResponse> chatWithAssistant({
    required String userMessage,
    required AiAppContext appContext,
    List<Map<String, String>> history = const [],
  }) async {
    if (!isBackendConfigured) {
      return _offlineAssistantFallback(userMessage, appContext);
    }
    try {
      final response = await _postBackend('assistant', {
        'user_message': userMessage,
        'context': appContext.toPromptContext(),
        'history': history.take(10).toList(),
      });
      return _parseAssistantResponse(response['reply'] as String? ?? '');
    } catch (error) {
      developer.log('chatWithAssistant error: $error', name: 'AIService');
      return _offlineAssistantFallback(userMessage, appContext);
    }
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
        developer.log('Failed to parse agent action JSON: $error', name: 'AIService');
      }
    }
    return AiChatResponse(reply: cleanText, action: action);
  }

  AiChatResponse _offlineAssistantFallback(String userMessage, AiAppContext ctx) {
    final query = userMessage.toLowerCase();
    if ((query.contains('mark') || query.contains('took') || query.contains('taken')) &&
        (query.contains('dose') || query.contains('medicine') ||
            ctx.pendingDoses.any((dose) => query.contains(dose.medicineName.toLowerCase())))) {
      String? matchedName;
      for (final dose in ctx.pendingDoses) {
        if (query.contains(dose.medicineName.toLowerCase())) {
          matchedName = dose.medicineName;
          break;
        }
      }
      return AiChatResponse(
        reply: 'Let me update that pending dose for you.',
        action: AiAgentAction(type: 'mark_dose_taken', medicineName: matchedName),
        usedFallback: true,
      );
    }
    if (query.contains('schedule') || query.contains('today') ||
        query.contains('status') || query.contains('next') || query.contains('missed')) {
      if (ctx.todayDoses.isEmpty) {
        return const AiChatResponse(
          reply: 'You have no doses scheduled for today.',
          usedFallback: true,
        );
      }
      final next = ctx.pendingDoses.isNotEmpty ? ctx.pendingDoses.first : null;
      final summary = StringBuffer()
        ..writeln(ctx.todayMissedCount == 0
            ? 'You are on schedule today!'
            : 'You have ${ctx.todayMissedCount} missed dose(s) today.')
        ..writeln('Today: ${ctx.todayTakenCount} taken, ${ctx.todayPendingCount} pending, ${ctx.todayMissedCount} missed.')
        ..writeln('7-day adherence: ${ctx.adherence7DayPercent}% (${ctx.streakDays}-day streak).');
      if (next != null) {
        summary.write('Next pending dose: ${next.medicineName} (${next.dosage}) at ${next.scheduledTime}.');
      }
      return AiChatResponse(reply: summary.toString(), usedFallback: true);
    }
    if (query.contains('stock') || query.contains('refill') || query.contains('left')) {
      if (ctx.lowStockMedicines.isEmpty) {
        return const AiChatResponse(
          reply: 'No medicines are currently at or below the low-stock threshold.',
          usedFallback: true,
        );
      }
      final lowStock = ctx.lowStockMedicines
          .map((medicine) => '${medicine.name} (${medicine.stockCount} left)')
          .join(', ');
      return AiChatResponse(reply: 'Low stock alert: $lowStock.', usedFallback: true);
    }
    final localInfo = _localFallback(userMessage);
    return AiChatResponse(
      reply: localInfo ??
          'AI is not configured. I can still answer questions about your local schedule and stock.',
      usedFallback: true,
    );
  }

  Future<PrescriptionScanResult> analyzePrescriptionImage(
    Uint8List imageBytes, {
    String mimeType = 'image/jpeg',
  }) async {
    if (imageBytes.isEmpty) throw const FormatException('Choose a non-empty image first.');
    if (imageBytes.length > maxPrescriptionImageBytes) {
      throw const FormatException('Choose a prescription image smaller than 6 MB.');
    }
    if (!const {'image/jpeg', 'image/png', 'image/webp'}.contains(mimeType)) {
      throw const FormatException('Only JPEG, PNG, and WebP images are supported.');
    }
    if (!isBackendConfigured) {
      throw const AIBackendException(
        AiConfigService.backendConfigurationHint,
      );
    }
    final response = await _postBackend('prescription', {
      'image_base64': base64Encode(imageBytes),
      'mime_type': mimeType,
    });
    return parsePrescriptionJson(response['result'] as String? ?? '');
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
      throw const FormatException('Prescription response was not a JSON object.');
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

  Future<Map<String, dynamic>> _postBackend(
    String endpoint,
    Map<String, dynamic> body,
  ) async {
    final baseUrl = (_backendBaseUrl ?? AiConfigService.backendBaseUrl).trim();
    if (baseUrl.isEmpty) {
      throw const AIBackendException(
        AiConfigService.backendConfigurationHint,
      );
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
      throw const AIBackendException('The AI backend must use HTTPS in release builds.');
    }
    final token = _idTokenProvider != null
        ? await _idTokenProvider()
        : await FirebaseAuth.instance.currentUser?.getIdToken();
    if (token == null || token.isEmpty) {
      throw const AIBackendException('Sign in before using AI services.', statusCode: 401);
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
      throw const AIBackendException('AI service timed out. Please try again.');
    } on http.ClientException {
      throw const AIBackendException('Could not reach the AI service. Check your connection.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = switch (response.statusCode) {
        400 when endpoint == 'prescription' =>
          'The image could not be processed. Use a clear JPEG, PNG, or WebP image under 6 MB.',
        401 => 'Your session expired. Sign in again to use AI services.',
        413 => 'The prescription image is too large. Choose an image under 6 MB.',
        429 => 'AI request limit reached. Please try again later.',
        502 => 'The AI provider is temporarily unavailable. Please try again later.',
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
      throw const AIBackendException('AI service returned an invalid response.');
    }
    throw const AIBackendException('AI service returned an invalid response.');
  }

  String? _localFallback(String name) {
    final key = name.trim().toLowerCase();
    const summaries = <String, String>{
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
    for (final entry in summaries.entries) {
      if (key.contains(entry.key)) return entry.value;
    }
    return null;
  }
}