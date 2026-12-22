import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/ai_agent_service.dart';
import '../../services/ai_chat_history_service.dart';
import '../../services/ai_service.dart';
import '../../services/notification_service.dart';
import '../../services/reminder_scheduler.dart';
import '../../widgets/ai_config_dialog.dart';

/// Conversational AI Medication Assistant.
///
/// Reads live SQLite medicines, today's schedules, adherence, and stock via
/// [AiAgentService], answers medicine questions, executes agentic actions
/// (adding medicines, marking doses taken, updating stock, removing medicines),
/// and persists conversation history per user across navigation.
class AiAssistantScreen extends StatefulWidget {
  final String? initialPrompt;

  const AiAssistantScreen({super.key, this.initialPrompt});

  @override
  State<AiAssistantScreen> createState() => _AiAssistantScreenState();
}

class _AiAssistantScreenState extends State<AiAssistantScreen> {
  static const AiChatMessage _welcomeMessage = AiChatMessage(
    role: 'assistant',
    text:
        'Hi! I am your AI Medication Assistant. Ask me about any medicine, '
        'check today\'s schedule, tell me to add a new medicine (for example: '
        '"Add Panadol 500mg daily at 09:00"), update stock, or mark a dose as taken.',
  );

  static const List<String> _quickPrompts = [
    'Am I on schedule today?',
    'Add Panadol 500mg daily at 09:00',
    'What is my next dose?',
    'Mark my next dose as taken',
    'Any low stock refills?',
  ];

  final TextEditingController _inputController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final AIService _aiService = AIService();
  final AiChatHistoryService _historyService = AiChatHistoryService();

  late final AiAgentService _agentService;
  AiAppContext? _appContext;
  bool _loadingContext = true;
  bool _isSending = false;
  bool _didModifySchedule = false;
  bool _hasDataTransferConsent = false;

  final List<AiChatMessage> _messages = [_welcomeMessage];

  @override
  void initState() {
    super.initState();
    final notificationService = Provider.of<NotificationService>(
      context,
      listen: false,
    );
    _agentService = AiAgentService(
      scheduler: ReminderScheduler(notificationService: notificationService),
    );
    _initializeAssistant();
  }

  @override
  void dispose() {
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _initializeAssistant() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid != null) {
      final savedMessages = await _historyService.loadMessages(uid);
      final savedConsent = await _historyService.hasTransferConsent(uid);
      if (mounted) {
        setState(() {
          _hasDataTransferConsent = savedConsent;
          _messages
            ..clear()
            ..add(_welcomeMessage)
            ..addAll(savedMessages);
        });
        if (savedMessages.isNotEmpty) {
          _scrollToBottom();
        }
      }
    }
    await _refreshContext();
    final prompt = widget.initialPrompt?.trim();
    if (prompt != null && prompt.isNotEmpty && mounted) {
      _inputController.text = prompt;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _sendMessage(prompt);
        }
      });
    }
  }

  Future<void> _persistConversation(String uid) async {
    // Store all user/assistant turns after the static welcome message.
    final toSave = _messages.length > 1
        ? _messages.sublist(1)
        : const <AiChatMessage>[];
    await _historyService.saveMessages(uid, toSave);
  }

  Future<void> _confirmClearChat() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || _messages.length <= 1 || _isSending) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Clear chat history?'),
        content: const Text(
          'This will clear your saved conversation messages with the AI Assistant on this device. Your scheduled medicines will not be affected.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Clear chat'),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      await _historyService.clearHistory(uid);
      if (!mounted) return;
      setState(() {
        _messages
          ..clear()
          ..add(_welcomeMessage);
      });
    }
  }

  Future<void> _refreshContext() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      if (mounted) setState(() => _loadingContext = false);
      return;
    }
    if (mounted) setState(() => _loadingContext = true);
    try {
      final ctx = await _agentService.loadContext(uid);
      if (mounted) {
        setState(() {
          _appContext = ctx;
          _loadingContext = false;
        });
      }
    } catch (_) {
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
      await _historyService.setTransferConsent(uid, true);
    }

    _inputController.clear();

    setState(() {
      _messages.add(AiChatMessage(role: 'user', text: text));
      _isSending = true;
    });
    await _persistConversation(uid);
    _scrollToBottom();

    try {
      final ctx = _appContext ?? await _agentService.loadContext(uid);
      // Exclude the initial static welcome banner and the current user message
      final priorTurns = _messages.length > 2
          ? _messages.sublist(1, _messages.length - 1)
          : const <AiChatMessage>[];
      final startIdx = priorTurns.length > 10 ? priorTurns.length - 10 : 0;
      final chatHistory = priorTurns
          .sublist(startIdx)
          .map((m) => {'role': m.role, 'content': m.text})
          .toList();

      final response = await _aiService.chatWithAssistant(
        userMessage: text,
        appContext: ctx,
        history: chatHistory,
      );

      String? actionNote;
      var actionSucceeded = true;
      if (response.actions.isNotEmpty) {
        final result = await _agentService.executeActions(
          uid: uid,
          actions: response.actions,
        );
        actionNote = result.message;
        actionSucceeded = result.success;
        if (result.success) {
          _didModifySchedule = true;
          await _refreshContext();
        }
      }

      if (!mounted) return;
      setState(() {
        _messages.add(
          AiChatMessage(
            role: 'assistant',
            text: response.reply.isEmpty && actionNote != null
                ? actionNote
                : response.reply,
            actionNote: response.reply.isNotEmpty ? actionNote : null,
            actionSucceeded: actionSucceeded,
          ),
        );
        _isSending = false;
      });
      await _persistConversation(uid);
      _scrollToBottom();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _messages.add(
          AiChatMessage(
            role: 'assistant',
            text: 'Sorry, something went wrong: $e',
          ),
        );
        _isSending = false;
      });
      await _persistConversation(uid);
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
              icon: const Icon(Icons.delete_outline),
              tooltip: 'Clear chat history',
              onPressed: _messages.length > 1 && !_isSending
                  ? _confirmClearChat
                  : null,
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
                  Icon(
                    Icons.smart_toy_outlined,
                    size: 18,
                    color: colorScheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _loadingContext
                          ? 'Reading your schedule...'
                          : (_appContext?.quickSummary ??
                                'Schedule unavailable'),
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
                    alignment: isUser
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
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
                                color: msg.actionSucceeded
                                    ? colorScheme.secondaryContainer
                                    : colorScheme.errorContainer,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    msg.actionSucceeded
                                        ? Icons.check_circle_outline
                                        : Icons.info_outline,
                                    size: 16,
                                    color: msg.actionSucceeded
                                        ? colorScheme.onSecondaryContainer
                                        : colorScheme.onErrorContainer,
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      msg.actionNote!,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: msg.actionSucceeded
                                            ? colorScheme.onSecondaryContainer
                                            : colorScheme.onErrorContainer,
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
                              hintText:
                                  'Add a medicine, mark taken, or ask a question...',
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
