import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/ai_agent_service.dart';
import '../../services/ai_service.dart';
import '../../services/notification_service.dart';
import '../../services/reminder_scheduler.dart';
import '../../widgets/ai_config_dialog.dart';

/// Chat message model for [AiAssistantScreen].
class _ChatMessage {
  final String role; // 'user' or 'assistant'
  final String text;
  final String? actionNote; // Shown when the agent executes an action

  const _ChatMessage({
    required this.role,
    required this.text,
    this.actionNote,
  });
}

/// Conversational AI Medication Assistant.
///
/// Reads live SQLite medicines, today's schedules, adherence, and stock via
/// [AiAgentService], answers medicine questions, and can mark pending doses
/// as taken when asked.
class AiAssistantScreen extends StatefulWidget {
  const AiAssistantScreen({super.key});

  @override
  State<AiAssistantScreen> createState() => _AiAssistantScreenState();
}

class _AiAssistantScreenState extends State<AiAssistantScreen> {
  final TextEditingController _inputController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final AIService _aiService = AIService();

  late final AiAgentService _agentService;
  AiAppContext? _appContext;
  bool _loadingContext = true;
  bool _isSending = false;
  bool _didModifySchedule = false;
  bool _hasDataTransferConsent = false;

  final List<_ChatMessage> _messages = [
    const _ChatMessage(
      role: 'assistant',
      text: 'Hi! I am your AI Medication Assistant. Ask me about any medicine, '
          'check if you are on schedule today, or tell me to mark a pending dose as taken.',
    ),
  ];

  static const List<String> _quickPrompts = [
    'Am I on schedule today?',
    'What is my next dose?',
    'Mark my next dose as taken',
    'Any low stock refills?',
  ];

  @override
  void initState() {
    super.initState();
    final notificationService = Provider.of<NotificationService>(context, listen: false);
    _agentService = AiAgentService(
      scheduler: ReminderScheduler(notificationService: notificationService),
    );
    _refreshContext();
  }

  @override
  void dispose() {
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _refreshContext() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      if (mounted) setState(() => _loadingContext = false);
      return;
    }
    setState(() => _loadingContext = true);
    try {
      final ctx = await _agentService.loadContext(uid);
      if (mounted) {
        setState(() {
          _appContext = ctx;
          _loadingContext = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _loadingContext = false);
      }
    }
  }

  Future<void> _sendMessage([String? presetText]) async {
    final text = (presetText ?? _inputController.text).trim();
    if (text.isEmpty || _isSending) return;

    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;

    if (_aiService.isAiConfigured && !_hasDataTransferConsent) {
      final consent = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Send medication context to AI?'),
          content: const Text(
            'Your message and current medicine names, schedules, adherence, and stock will be sent to the configured AI service for a response. Do not include information you do not want processed. AI responses are informational, not medical advice.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Continue'),
            ),
          ],
        ),
      );
      if (consent != true || !mounted) return;
      _hasDataTransferConsent = true;
    }

    if (presetText == null) _inputController.clear();

    setState(() {
      _messages.add(_ChatMessage(role: 'user', text: text));
      _isSending = true;
    });
    _scrollToBottom();

    try {
      final ctx = _appContext ?? await _agentService.loadContext(uid);
      final chatHistory = _messages
          .where((m) => m != _messages.last)
          .map((m) => {'role': m.role, 'content': m.text})
          .toList();

      final response = await _aiService.chatWithAssistant(
        userMessage: text,
        appContext: ctx,
        history: chatHistory,
      );

      String? actionNote;
      if (response.action != null && response.action!.type == 'mark_dose_taken') {
        final result = await _agentService.markPendingDoseAsTaken(
          uid: uid,
          scheduleId: response.action!.scheduleId,
          medicineName: response.action!.medicineName,
        );
        actionNote = result.message;
        if (result.success) {
          _didModifySchedule = true;
          await _refreshContext();
        }
      }

      if (!mounted) return;
      setState(() {
        _messages.add(
          _ChatMessage(
            role: 'assistant',
            text: response.reply.isEmpty && actionNote != null
                ? actionNote
                : response.reply,
            actionNote: response.reply.isNotEmpty ? actionNote : null,
          ),
        );
        _isSending = false;
      });
      _scrollToBottom();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _messages.add(
          _ChatMessage(
            role: 'assistant',
            text: 'Sorry, something went wrong: $e',
          ),
        );
        _isSending = false;
      });
      _scrollToBottom();
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          Navigator.of(context).pop(_didModifySchedule);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('AI Medication Assistant'),
          actions: [
            IconButton(
              icon: const Icon(Icons.key_outlined),
              tooltip: 'Configure AI',
              onPressed: () => showAiConfigDialog(context),
            ),
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Refresh schedule data',
              onPressed: _refreshContext,
            ),
          ],
        ),
        body: Column(
          children: [
            // Live app-context status bar
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              color: colorScheme.primaryContainer.withValues(alpha: 0.45),
              child: Row(
                children: [
                  Icon(Icons.smart_toy_outlined, size: 18, color: colorScheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _loadingContext
                          ? 'Reading your schedule...'
                          : (_appContext?.quickSummary ?? 'Schedule unavailable'),
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                            color: colorScheme.onSurface,
                          ),
                    ),
                  ),
                ],
              ),
            ),

            // Chat messages
            Expanded(
              child: ListView.builder(
                controller: _scrollController,
                padding: const EdgeInsets.all(16),
                itemCount: _messages.length + (_isSending ? 1 : 0),
                itemBuilder: (context, index) {
                  if (_isSending && index == _messages.length) {
                    return Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(width: 10),
                            Text(
                              'Thinking...',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    );
                  }

                  final msg = _messages[index];
                  final isUser = msg.role == 'user';
                  return Align(
                    alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(12),
                      constraints: BoxConstraints(
                        maxWidth: MediaQuery.of(context).size.width * 0.8,
                      ),
                      decoration: BoxDecoration(
                        color: isUser
                            ? colorScheme.primary
                            : colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            msg.text,
                            style: TextStyle(
                              color: isUser
                                  ? colorScheme.onPrimary
                                  : colorScheme.onSurface,
                            ),
                          ),
                          if (msg.actionNote != null) ...[
                            const SizedBox(height: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: colorScheme.secondaryContainer,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.check_circle_outline,
                                    size: 16,
                                    color: colorScheme.onSecondaryContainer,
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      msg.actionNote!,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: colorScheme.onSecondaryContainer,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),

            // Quick prompt chips
            SizedBox(
              height: 44,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                itemCount: _quickPrompts.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final prompt = _quickPrompts[index];
                  return ActionChip(
                    label: Text(prompt),
                    onPressed: _isSending ? null : () => _sendMessage(prompt),
                  );
                },
              ),
            ),

            // Disclaimer + input box
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                child: Column(
                  children: [
                    Text(
                      'AI responses are for informational purposes only — not medical advice.',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            fontSize: 11,
                            color: colorScheme.onSurfaceVariant,
                          ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _inputController,
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => _sendMessage(),
                            decoration: InputDecoration(
                              hintText: 'Ask about a medicine or your schedule...',
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filled(
                          onPressed: _isSending ? null : () => _sendMessage(),
                          icon: const Icon(Icons.send),
                          tooltip: 'Send',
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
