# Testing Report

**Branch:** `fix/production-readiness`  
**Verification date:** 2026-12-19

## Final Automated Results

| Check | Result | Notes |
|---|---|---|
| `flutter pub get` | PASS | Dependency resolution completed. 79 packages have newer releases outside current constraints; no bulk upgrade was attempted. |
| `flutter analyze --no-pub` | PASS | No issues found. |
| `flutter test --no-pub` | PASS | All 47 Flutter tests passed. |
| Android `flutter build apk --debug --no-pub` | PASS | Gradle built `build/app/outputs/flutter-apk/app-debug.apk`. This is a debug artifact, not a signed production release. |
| Django `python backend/run_proxy.py check` | PASS | No system check issues. |
| Django `python backend/run_proxy.py test medtime_proxy.ai_proxy` | PASS | 7 backend tests passed; Firebase/provider and upstream AI calls were mocked. |
| `python -m unittest backend.test_firebase_config` | PASS | 1 release guard test checks Firebase package/app-ID matches without printing config values. |

Backend dependencies were installed into a temporary virtual environment outside the repository. No production credentials were used.

## Flutter Coverage

- `test/reminder_scheduler_test.dart`: SQLite foreign keys/history uniqueness, timezone date storage, idempotent dose transitions, late-dose recovery, exact 30-minute grace boundary, wrong-UID rejection, recurrence planning, deletion/reset isolation, stock and notification ID spaces.
- `test/sqlite_migrations_test.dart`: upgrades from every supported database version 1–5 preserve legacy user/history/medicine/schedule rows.
- `test/database_migration_test.dart`: additional v5-to-v6 data-preservation/index check.
- `test/ai_features_test.dart`: prescription JSON/validation and unverified price labels, assistant context/action, backend auth header/request/error handling, legacy key cleanup, user data/demo behavior.
- `test/auth_and_validators_test.dart`, `test/form_validators_test.dart`: email/password/required field/stock/time validation.
- `test/widget_test.dart`: existing dose cards, empty states, progress, accessibility semantics and notification status banner.

No Firebase Auth emulator suite or app-level integration-test directory is present. The auth-named tests exercise local form validation; they do not prove Firebase registration, Google OAuth, email verification, password reset, token revocation or account-switch behavior against a real project.

## Backend Coverage

Seven tests exercise Firebase bearer-token rejection, authenticated proxy dispatch, daily quota enforcement, invalid image/MIME rejection, safe handling of provider errors, non-inference of missing prescription schedule details, and per-user throttling through the database cache. Firebase and provider calls are mocked; no external OpenRouter/Gemini calls are made. Redis, PostgreSQL, Firebase Admin credentials and production secret-manager integration were not available locally.

## Device-Dependent Tests Not Performed

No Android emulator/device or iOS device was connected. The following remain unverified on hardware:

- Android 12+ exact-alarm settings, Android 13+ notification permission, OEM battery policies, reboot recovery, force-stop behavior, notification-action callbacks, timezone change, and monthly rolling-horizon replenishment.
- iOS camera/photo permissions, local notification actions, app-launch-from-notification, and foreground/background behavior.
- Firebase email verification/reset delivery, Google Sign-In OAuth configuration, revoked-session behavior, and application-ID/provider setup.
- Live backend HTTPS routing, Firebase token verification against the production project, and upstream provider latency/rate limits/content.
- Signed Android release build, R8/minification behavior, Play policy checks, privacy disclosures and release artifact inspection.

## Test Log Notes

The host Flutter test runner logs `MissingPluginException` for `flutter_timezone` and a caught notification-plugin `LateInitializationError` during stock notification scheduling. Those platform calls are not available in the host unit-test environment and are caught by application code; the Flutter suite still passes. These logs are not evidence of Android/iOS delivery success or failure. Real-device verification is still required.
