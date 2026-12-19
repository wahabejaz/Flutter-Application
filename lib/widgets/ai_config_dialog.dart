import 'package:flutter/material.dart';

import '../services/ai_config_service.dart';

class _AiConfigDialogResult {
  final bool reset;
  final String backendUrl;
  final String openRouterKey;
  final String geminiKey;

  const _AiConfigDialogResult({
    required this.reset,
    this.backendUrl = '',
    this.openRouterKey = '',
    this.geminiKey = '',
  });
}

/// Opens a dialog letting the user configure direct AI API keys (OpenRouter /
/// Gemini) or an optional AI backend proxy URL. Returns `true` if settings were
/// updated or reset.
Future<bool> showAiConfigDialog(BuildContext context) async {
  final config = AiConfigService();
  final result = await showDialog<_AiConfigDialogResult>(
    context: context,
    builder: (dialogContext) => _AiConfigDialog(config: config),
  );
  if (result == null) return false;

  if (result.reset) {
    await config.clearCustomConfiguration();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Custom AI configuration cleared')),
      );
    }
    return true;
  }

  await config.saveConfiguration(
    backendUrl: result.backendUrl,
    openRouterKey: result.openRouterKey,
    geminiKey: result.geminiKey,
  );
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('AI configuration saved')),
    );
  }
  return true;
}

class _AiConfigDialog extends StatefulWidget {
  final AiConfigService config;

  const _AiConfigDialog({required this.config});

  @override
  State<_AiConfigDialog> createState() => _AiConfigDialogState();
}

class _AiConfigDialogState extends State<_AiConfigDialog> {
  late final TextEditingController _openRouterController;
  late final TextEditingController _geminiController;
  late final TextEditingController _backendUrlController;
  bool _obscureOpenRouter = true;
  bool _obscureGemini = true;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    _openRouterController = TextEditingController(
      text: widget.config.customOpenRouterKey ?? '',
    );
    _geminiController = TextEditingController(
      text: widget.config.customGeminiKey ?? '',
    );
    _backendUrlController = TextEditingController(
      text: widget.config.customBackendUrl ?? '',
    );
  }

  @override
  void dispose() {
    _openRouterController.dispose();
    _geminiController.dispose();
    _backendUrlController.dispose();
    super.dispose();
  }

  void _onSave() {
    final url = _backendUrlController.text.trim();
    if (url.isNotEmpty &&
        !url.startsWith('http://') &&
        !url.startsWith('https://')) {
      setState(() {
        _validationError = 'Backend URL must start with http:// or https://';
      });
      return;
    }
    Navigator.pop(
      context,
      _AiConfigDialogResult(
        reset: false,
        backendUrl: _backendUrlController.text,
        openRouterKey: _openRouterController.text,
        geminiKey: _geminiController.text,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    return AlertDialog(
      title: const Text('Configure AI Service'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Add an OpenRouter or Gemini API key to use AI features '
              'directly, or enter an optional AI backend proxy URL. '
              'Values are saved on this device.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _openRouterController,
              obscureText: _obscureOpenRouter,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'OpenRouter API Key',
                hintText: config.hasBuiltInOpenRouterKey
                    ? 'Built-in key active (enter to override)'
                    : 'sk-or-v1-...',
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscureOpenRouter
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                  ),
                  onPressed: () => setState(
                    () => _obscureOpenRouter = !_obscureOpenRouter,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _geminiController,
              obscureText: _obscureGemini,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'Gemini API Key (Optional Vision Fallback)',
                hintText: config.hasBuiltInGeminiKey
                    ? 'Built-in key active (enter to override)'
                    : 'AIza...',
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscureGemini
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                  ),
                  onPressed: () => setState(
                    () => _obscureGemini = !_obscureGemini,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _backendUrlController,
              keyboardType: TextInputType.url,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'AI Backend URL (Optional Proxy)',
                hintText: config.hasBuiltInBackendUrl
                    ? 'Built-in URL active (enter to override)'
                    : 'https://your-backend.example',
                helperText: 'Leave blank to connect directly with API keys.',
              ),
            ),
            if (_validationError != null) ...[
              const SizedBox(height: 10),
              Text(
                _validationError!,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                  fontSize: 12,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(
            context,
            const _AiConfigDialogResult(reset: true),
          ),
          child: const Text('Reset'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _onSave,
          child: const Text('Save'),
        ),
      ],
    );
  }
}
