# Medicine Reminder Application

[![Flutter](https://img.shields.io/badge/Flutter-3.38.10-blue.svg)](https://flutter.dev/)
[![Dart](https://img.shields.io/badge/Dart-3.10.8-blue.svg)](https://dart.dev/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

A Flutter medicine scheduling application with Firebase Authentication, on-device SQLite storage, local reminders, adherence history, and optional AI assistance through a separately deployed Django REST Framework proxy. Medication data is local to the device; it is not synchronized to Firebase or another cloud database.

## Features

- Firebase email/password authentication, email verification, password reset and Google Sign-In
- Daily, weekly, monthly and as-needed medicine schedules with dose history and a 30-minute grace period
- Local notifications, snooze/taken actions, low-stock tracking and adherence insights
- Optional medicine explanations, medication assistant and prescription scanning through the authenticated AI backend
- Light and dark themes

**Platform status:** Android is the primary target and has a debug build path. iOS support requires Firebase setup and real-device notification/camera testing. Web, Windows, macOS and Linux are not currently verified; Linux Firebase options are not configured and the production SQLite layer is mobile-oriented. Do not treat the README's previous all-platform claim as supported.

## Technologies Used

- **Framework**: Flutter (Dart)
- **Backend Services**:
  - Firebase Authentication
  - Firebase Core
- **Database**: SQLite with sqflite
- **Notifications**: flutter_local_notifications
- **AI Backend**: Django REST Framework proxy with Firebase ID-token verification; OpenRouter/Gemini provider keys stay on the server
- **State Management**: Provider
- **Other Libraries**:
  - shared_preferences
  - path_provider
  - intl (for date/time formatting)
  - http
  - flutter_timezone and timezone

## Prerequisites

Before running this project, ensure you have the following installed:

- [Flutter SDK](https://flutter.dev/docs/get-started/install) (version 3.8.1 or higher)
- [Dart SDK](https://dart.dev/get-dart) (version 3.8.1 or higher)
- Android Studio or VS Code with Flutter extensions
- For Android development: Android SDK and emulator/device
- For iOS development: Xcode (macOS only)

## Installation & Setup

1. Install Flutter stable (CI currently pins 3.38.10), Android SDK and Java 17.
2. Run `flutter pub get` in the repository root.
3. Configure a Firebase project. Enable Email/Password and Google providers. Add the Android app using the configured application ID and SHA fingerprints; download `google-services.json` to `android/app/`. Configure `lib/firebase_options.dart` from your own Firebase project, and set up iOS bundle identifiers/provider credentials if building for iOS. Never add service-account credentials to the Flutter app.
4. For Android emulator testing, run the AI backend as described below, then start Flutter with `flutter run --dart-define=AI_BACKEND_URL=http://10.0.2.2:8000`. Replace the URL with a reachable HTTPS endpoint on a physical device. Sign-in, notification, exact-alarm and camera behavior need real-device testing.

## AI Backend

The Flutter app sends Firebase ID-token-authenticated requests to `AI_BACKEND_URL`; provider credentials are never passed with `--dart-define`, stored in SharedPreferences, or bundled in `.env`. AI requests transmit user prompts and, after in-app consent, medication context or prescription images to the configured backend and its selected provider.

For local development, create a Python virtual environment and install the proxy dependencies:

```bash
python -m venv .venv
# Windows: .venv\\Scripts\\activate
# macOS/Linux: source .venv/bin/activate
python -m pip install -r backend/requirements.txt
```

`backend/.env.proxy.example` documents the variables but Django does not load it automatically. Set `DJANGO_DEBUG=true`, a local-only `DJANGO_SECRET_KEY`, `FIREBASE_PROJECT_ID`, and provider keys in the backend process environment. Firebase Admin uses Application Default Credentials; authenticate with the Firebase project’s server-side service identity locally. The default local database is `backend/db.sqlite3`; when overriding `DJANGO_DB_PATH` from the repository root, use a root-relative or absolute path. Then run:

```bash
python backend/run_proxy.py migrate
python backend/run_proxy.py createcachetable medtime_ai_proxy_cache
python backend/run_proxy.py runserver 127.0.0.1:8000
```

`AI_BACKEND_URL` is a compile-time Flutter define; a root `.env` file does not configure it. Set it on every local run/build with `--dart-define=AI_BACKEND_URL=<reachable-backend-url>`. For a small single-instance deployment, the AI gateway uses SQLite for daily quotas and Django's database cache for request throttling, so no PostgreSQL or Redis service is required. The SQLite database must live on persistent storage, and this setup is not intended for horizontally scaled backend instances. Production still requires HTTPS, Firebase Admin credentials from a secret manager, explicit allowed hosts, provider quotas, and privacy/retention review. See [PRODUCTION_READINESS.md](PRODUCTION_READINESS.md).

## 📱 Usage

1. **Sign Up/Login**: Create an account or log in with existing credentials
2. **Add Medications**: Input medicine details, dosage, and schedule
3. **Set Reminders**: Configure notification times and frequencies
4. **Track Refills**: Monitor stock levels and set refill reminders
5. **View History**: Check medication adherence and logs
6. **AI Assistance**: Get informational medicine explanations or ask about local schedule data when the authenticated AI backend is configured

## Building for Production

### Android Debug APK
```bash
flutter build apk --debug --dart-define=AI_BACKEND_URL=https://your-backend.example
```

The Android debug APK CI artifact also requires the `AI_BACKEND_URL` repository variable; CI now stops instead of producing an APK with a missing backend endpoint. The signed Android release-candidate workflow is `.github/workflows/release-android-production.yml`. It requires `ANDROID_APPLICATION_ID` and `AI_BACKEND_URL` repository variables plus `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`, and `GOOGLE_SERVICES_JSON_BASE64` secrets. The Firebase JSON package must match the configured application ID. No production IDs, credentials, or deployment URLs are supplied by this repository. The workflow uploads a release candidate artifact and does not publish it to the Play Store.

## Testing

Run the test suite:
```bash
flutter test
```

Run the backend proxy checks (inside the activated backend virtual environment):

```bash
python backend/run_proxy.py check
python backend/run_proxy.py test medtime_proxy.ai_proxy
```

## Contributing

We welcome contributions! Please follow these steps:

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/amazing-feature`)
3. Commit your changes (`git commit -m 'Add some amazing feature'`)
4. Push to the branch (`git push origin feature/amazing-feature`)
5. Open a Pull Request

## Development Team

- **Wahab Ejaz** 
- **Abuzar** 
- **Zaraar**

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## Acknowledgments

- [Flutter](https://flutter.dev/) for the amazing cross-platform framework
- [Firebase](https://firebase.google.com/) for authentication and backend services
- The configured AI provider(s), accessed only through the authenticated backend
- [Flutter Community](https://flutter.dev/community) for excellent packages and support

## 📞 Support

If you have any questions or need help, please open an issue on GitHub or contact the development team.

---

Never put provider API keys in the Flutter app, `--dart-define`, app assets, or client preferences. Keep provider credentials in the backend deployment's secret manager.
