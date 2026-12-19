import 'package:shared_preferences/shared_preferences.dart';

/// Provides the public backend endpoint. Provider credentials remain server-side.
class AiConfigService {
  static const String backendBaseUrl = String.fromEnvironment('AI_BACKEND_URL');
  static const String backendConfigurationHint =
      'AI backend URL is missing from this build. Run or build Flutter with '
      '--dart-define=AI_BACKEND_URL=<reachable-backend-url>.';
  static const String _legacyOpenRouterKey = 'custom_openrouter_api_key';
  static const String _legacyGeminiKey = 'custom_gemini_api_key';

  static final AiConfigService _instance = AiConfigService._internal();
  factory AiConfigService() => _instance;
  AiConfigService._internal();

  bool get isBackendConfigured => backendBaseUrl.trim().isNotEmpty;

  Future<void> initialize() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.remove(_legacyOpenRouterKey);
    await preferences.remove(_legacyGeminiKey);
  }
}