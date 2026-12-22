import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Serializable chat message persisted per authenticated user for the AI
/// Medication Assistant.
class AiChatMessage {
  final String role; // 'user' or 'assistant'
  final String text;
  final String? actionNote;
  final bool actionSucceeded;

  const AiChatMessage({
    required this.role,
    required this.text,
    this.actionNote,
    this.actionSucceeded = true,
  });

  Map<String, dynamic> toJson() => {
    'role': role,
    'text': text,
    if (actionNote != null) 'actionNote': actionNote,
    'actionSucceeded': actionSucceeded,
  };

  factory AiChatMessage.fromJson(Map<String, dynamic> json) {
    return AiChatMessage(
      role: (json['role'] ?? 'assistant').toString(),
      text: (json['text'] ?? '').toString(),
      actionNote: json['actionNote']?.toString(),
      actionSucceeded: json['actionSucceeded'] is bool
          ? json['actionSucceeded'] as bool
          : true,
    );
  }
}

/// Persists AI Assistant conversation history and data-transfer consent per
/// Firebase user UID on the device so backing out of the chat screen does not
/// erase the conversation.
class AiChatHistoryService {
  static const int maxStoredMessages = 60;
  static const String _messagesPrefix = 'ai_chat_messages_';
  static const String _consentPrefix = 'ai_chat_consent_';

  static final AiChatHistoryService _instance =
      AiChatHistoryService._internal();
  factory AiChatHistoryService() => _instance;
  AiChatHistoryService._internal();

  Future<List<AiChatMessage>> loadMessages(String uid) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return const [];
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('$_messagesPrefix$cleanUid');
    if (raw == null || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((entry) => AiChatMessage.fromJson(Map<String, dynamic>.from(entry)))
          .where((msg) => msg.text.trim().isNotEmpty || (msg.actionNote?.trim().isNotEmpty ?? false))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveMessages(String uid, List<AiChatMessage> messages) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final trimmed = messages.length > maxStoredMessages
        ? messages.sublist(messages.length - maxStoredMessages)
        : messages;
    await prefs.setString(
      '$_messagesPrefix$cleanUid',
      jsonEncode(trimmed.map((m) => m.toJson()).toList()),
    );
  }

  Future<void> clearHistory(String uid) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_messagesPrefix$cleanUid');
  }

  Future<bool> hasTransferConsent(String uid) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return false;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('$_consentPrefix$cleanUid') ?? false;
  }

  Future<void> setTransferConsent(String uid, bool consented) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('$_consentPrefix$cleanUid', consented);
  }
}
