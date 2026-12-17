import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Manages AI API keys with two layers:
/// 1. User-saved keys in SharedPreferences (persistent across app restarts).
/// 2. Built-in default keys injected at compile time via `--dart-define`
///    (from GitHub Actions Secrets) or `.env` during local development.
///
/// If a user enters their own key in Settings, it overrides the built-in key.
/// Clearing the custom key reverts to the built-in default key.
class AiConfigService {
  static const String _prefOpenRouterKey = 'custom_openrouter_api_key';
  static const String _prefGeminiKey = 'custom_gemini_api_key';

  // Compile-time defaults passed via:
  // flutter build apk --dart-define=OPENROUTER_API_KEY=... --dart-define=GEMINI_API_KEY=...
  static const String _dartDefineOpenRouterKey =
      String.fromEnvironment('OPENROUTER_API_KEY');
  static const String _dartDefineGeminiKey =
      String.fromEnvironment('GEMINI_API_KEY');

  static final AiConfigService _instance = AiConfigService._internal();
  factory AiConfigService() => _instance;
  AiConfigService._internal();

  String? _customOpenRouterKey;
  String? _customGeminiKey;

  /// Loads persisted user keys from SharedPreferences into memory.
  /// Call once during app startup in `main()`.
  Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    _customOpenRouterKey = _normalize(prefs.getString(_prefOpenRouterKey));
    _customGeminiKey = _normalize(prefs.getString(_prefGeminiKey));
  }

  /// Saves user-provided API keys persistently.
  /// Passing an empty string removes the custom override so the built-in key is used.
  Future<void> saveKeys({
    String? openRouterKey,
    String? geminiKey,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    if (openRouterKey != null) {
      final clean = _normalize(openRouterKey);
      _customOpenRouterKey = clean;
      if (clean == null) {
        await prefs.remove(_prefOpenRouterKey);
      } else {
        await prefs.setString(_prefOpenRouterKey, clean);
      }
    }

    if (geminiKey != null) {
      final clean = _normalize(geminiKey);
      _customGeminiKey = clean;
      if (clean == null) {
        await prefs.remove(_prefGeminiKey);
      } else {
        await prefs.setString(_prefGeminiKey, clean);
      }
    }
  }

  /// Resets in-memory cache (primarily for unit tests).
  void resetCacheForTest() {
    _customOpenRouterKey = null;
    _customGeminiKey = null;
  }

  String? get customOpenRouterKey => _customOpenRouterKey;
  String? get customGeminiKey => _customGeminiKey;

  bool get hasCustomOpenRouterKey => _customOpenRouterKey != null;
  bool get hasCustomGeminiKey => _customGeminiKey != null;

  bool get hasBuiltInOpenRouterKey => _builtInOpenRouterKey() != null;
  bool get hasBuiltInGeminiKey => _builtInGeminiKey() != null;

  /// Effective OpenRouter key: custom override -> `--dart-define` -> `.env`.
  String? get openRouterApiKey =>
      _customOpenRouterKey ?? _builtInOpenRouterKey();

  /// Effective Gemini key: custom override -> `--dart-define` -> `.env`.
  String? get geminiApiKey => _customGeminiKey ?? _builtInGeminiKey();

  String? _builtInOpenRouterKey() {
    final fromDefine = _normalize(_dartDefineOpenRouterKey);
    if (fromDefine != null) return fromDefine;
    if (dotenv.isInitialized) {
      return _normalize(dotenv.env['OPENROUTER_API_KEY']);
    }
    return null;
  }

  String? _builtInGeminiKey() {
    final fromDefine = _normalize(_dartDefineGeminiKey);
    if (fromDefine != null) return fromDefine;
    if (dotenv.isInitialized) {
      return _normalize(dotenv.env['GEMINI_API_KEY']);
    }
    return null;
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
