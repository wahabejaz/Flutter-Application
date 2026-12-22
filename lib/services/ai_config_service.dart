import 'package:shared_preferences/shared_preferences.dart';

/// Manages AI service configuration across two layers:
/// 1. Optional runtime overrides saved in SharedPreferences (Settings / Configure AI).
/// 2. Optional compile-time defaults passed via `--dart-define`:
///    - `AI_BACKEND_URL` (authenticated Django AI proxy)
///    - `OPENROUTER_API_KEY` (direct OpenRouter access)
///    - `GEMINI_API_KEY` (direct Gemini vision/chat fallback)
class AiConfigService {
  static const String backendBaseUrl = String.fromEnvironment('AI_BACKEND_URL');
  static const String dartDefineOpenRouterKey = String.fromEnvironment(
    'OPENROUTER_API_KEY',
  );
  static const String dartDefineGeminiKey = String.fromEnvironment(
    'GEMINI_API_KEY',
  );

  static const String backendConfigurationHint =
      'AI service is not configured. Tap "Configure AI" (or open Settings > '
      'AI Service) to add an OpenRouter or Gemini API key, or build with '
      '--dart-define=OPENROUTER_API_KEY=<key> or '
      '--dart-define=AI_BACKEND_URL=<reachable-backend-url>.';

  static const String _prefBackendUrl = 'custom_ai_backend_url';
  static const String _prefOpenRouterKey = 'custom_openrouter_api_key';
  static const String _prefGeminiKey = 'custom_gemini_api_key';

  static final AiConfigService _instance = AiConfigService._internal();
  factory AiConfigService() => _instance;
  AiConfigService._internal();

  String? _customBackendUrl;
  String? _customOpenRouterKey;
  String? _customGeminiKey;

  Future<void> initialize() async {
    final preferences = await SharedPreferences.getInstance();
    _customBackendUrl = _normalize(preferences.getString(_prefBackendUrl));
    _customOpenRouterKey = _normalize(
      preferences.getString(_prefOpenRouterKey),
    );
    _customGeminiKey = _normalize(preferences.getString(_prefGeminiKey));
  }

  Future<void> saveConfiguration({
    String? backendUrl,
    String? openRouterKey,
    String? geminiKey,
  }) async {
    final preferences = await SharedPreferences.getInstance();

    if (backendUrl != null) {
      final clean = _normalize(backendUrl);
      _customBackendUrl = clean;
      if (clean == null) {
        await preferences.remove(_prefBackendUrl);
      } else {
        await preferences.setString(_prefBackendUrl, clean);
      }
    }

    if (openRouterKey != null) {
      final clean = _normalize(openRouterKey);
      _customOpenRouterKey = clean;
      if (clean == null) {
        await preferences.remove(_prefOpenRouterKey);
      } else {
        await preferences.setString(_prefOpenRouterKey, clean);
      }
    }

    if (geminiKey != null) {
      final clean = _normalize(geminiKey);
      _customGeminiKey = clean;
      if (clean == null) {
        await preferences.remove(_prefGeminiKey);
      } else {
        await preferences.setString(_prefGeminiKey, clean);
      }
    }
  }

  Future<void> clearCustomConfiguration() async {
    final preferences = await SharedPreferences.getInstance();
    _customBackendUrl = null;
    _customOpenRouterKey = null;
    _customGeminiKey = null;
    await preferences.remove(_prefBackendUrl);
    await preferences.remove(_prefOpenRouterKey);
    await preferences.remove(_prefGeminiKey);
  }

  /// Clears the in-memory cache (primarily for unit tests).
  void resetCacheForTest() {
    _customBackendUrl = null;
    _customOpenRouterKey = null;
    _customGeminiKey = null;
  }

  String? get customBackendUrl => _customBackendUrl;
  String? get customOpenRouterKey => _customOpenRouterKey;
  String? get customGeminiKey => _customGeminiKey;

  bool get hasBuiltInBackendUrl => _normalize(backendBaseUrl) != null;
  bool get hasBuiltInOpenRouterKey =>
      _normalize(dartDefineOpenRouterKey) != null;
  bool get hasBuiltInGeminiKey => _normalize(dartDefineGeminiKey) != null;

  String get effectiveBackendUrl =>
      _customBackendUrl ?? _normalize(backendBaseUrl) ?? '';

  String? get openRouterApiKey =>
      _customOpenRouterKey ?? _normalize(dartDefineOpenRouterKey);

  String? get geminiApiKey =>
      _customGeminiKey ?? _normalize(dartDefineGeminiKey);

  bool get isBackendConfigured => effectiveBackendUrl.isNotEmpty;

  /// True when the user explicitly saved a Gemini key without saving a custom
  /// OpenRouter key, so direct calls should try their Gemini key before any
  /// built-in `--dart-define` OpenRouter key.
  bool get preferCustomGeminiKey =>
      _customGeminiKey != null && _customOpenRouterKey == null;

  bool get hasDirectProviderKey =>
      openRouterApiKey != null || geminiApiKey != null;

  bool get isAiConfigured => isBackendConfigured || hasDirectProviderKey;

  String get statusSummary {
    if (isBackendConfigured) {
      return 'Using AI backend endpoint';
    }
    if (_customOpenRouterKey != null || _customGeminiKey != null) {
      return 'Using your saved API key(s)';
    }
    if (hasBuiltInOpenRouterKey || hasBuiltInGeminiKey) {
      return 'Using built-in API key(s)';
    }
    return 'Not configured — tap to add API key';
  }

  static String? _normalize(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    if (trimmed.isEmpty ||
        trimmed == 'YOUR_OPENROUTER_API_KEY_HERE' ||
        trimmed == 'YOUR_GEMINI_API_KEY_HERE') {
      return null;
    }
    return trimmed;
  }
}
