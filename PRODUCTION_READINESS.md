# Production Readiness

**Status: Not production-ready.** Code-side remediation is in place, but release depends on real Firebase, backend, provider, signing, privacy and device-validation steps below. No deployment, publishing, or credential changes were performed.

## Completed in This Branch

- Flutter AI clients no longer hold OpenRouter/Gemini provider keys or use `--dart-define` provider keys.
- Authenticated AI calls use Firebase ID tokens; backend verifies tokens and applies input validation, user rate limiting, daily quota, timeouts and safe provider errors.
- Production backend configuration rejects debug fallback settings and requires a persistent SQLite path, explicit allowed hosts, Firebase project ID and the OpenRouter credential used by assistant/explanation requests.
- Medicine DAO operations and scheduler transitions require the current UID. Account switch/sign-out clear scheduled local notification requests; only current-account reminders are reconstructed.
- SQLite v6 migration adds non-destructive indexes and preserves existing records. No reset/recreate migration was used.
- Monthly reminders schedule a rolling six-occurrence horizon and are replenished from action callbacks; startup/resume reconciliation and timezone refresh are implemented.
- Scanner/auth/manual forms use common validation; scanner requires image-transfer consent and a second save confirmation.
- Debug APK CI no longer publishes a release. Signed release-candidate workflow validates the Firebase Android package ID against the configured application ID.
- iOS picker usage descriptions, shared refill threshold, debug-only demo seeder, backend tests and migration/account-isolation tests are present.

## Required Before Deployment

### Firebase

1. Create/register the production Android application using the chosen reverse-DNS `ANDROID_APPLICATION_ID`; the current example ID is deliberately retained until this exists.
2. Add the exact package ID and signing SHA-1/SHA-256 fingerprints in Firebase Console; download the matching `google-services.json`.
3. Set `GOOGLE_SERVICES_JSON_BASE64` in GitHub Actions secrets. The release workflow decodes it only for the job and rejects package-ID mismatch.
4. Populate `lib/firebase_options.dart` from the production Firebase project for supported platforms; it currently contains the existing project configuration and must be reviewed against the new app ID. No production config was fabricated.
5. Enable Email/Password and Google providers, configure OAuth consent/client IDs, and verify password-reset/email-verification templates and authorized domains.
6. Configure a Firebase Admin service identity for backend token verification using Application Default Credentials or the host’s workload identity. Do not copy service-account JSON into source or the Flutter app.

### Backend

1. Deploy `backend/medtime_proxy` on a maintained HTTPS-capable Python host; supported launch entry point is `backend/run_proxy.py` with `DJANGO_SETTINGS_MODULE=medtime_proxy.settings`.
2. Set `DJANGO_DEBUG=false`, a random `DJANGO_SECRET_KEY`, `DJANGO_ALLOWED_HOSTS`, `FIREBASE_PROJECT_ID`, and `DJANGO_DB_PATH` to a persistent writable SQLite file. Run `python backend/run_proxy.py migrate` and `python backend/run_proxy.py createcachetable medtime_ai_proxy_cache` on that deployment before serving requests.
3. This SQLite plus Django `DatabaseCache` configuration is for a single backend instance with persistent local storage. Do not horizontally scale it across hosts or use ephemeral filesystem storage. A multi-instance deployment needs a deliberate move to a shared database and cache, plus corresponding dependency and concurrency validation.
4. If a previous deployment has PostgreSQL `DailyAIUsage` rows, back up/export them before switching. Create the SQLite schema, import the saved quota rows, verify counts, and retain the original backup. The app database table stores only Firebase UID, date, and AI request count; no deployed database was inspected as part of this work.
5. Set `OPENROUTER_API_KEY` in the backend deployment secret manager; it is required in production for assistant/explanation requests. `GEMINI_API_KEY` is optional and used for the prescription vision fallback. Configure `OPENROUTER_CHAT_MODEL`, `GEMINI_VISION_MODEL`, `AI_RATE_LIMIT`, and `AI_DAILY_QUOTA` to reviewed product limits.
6. Configure TLS, monitoring, SQLite backups, provider account restrictions, spend caps and abuse monitoring. Redact prompts/images/tokens from application logs; do not log request bodies or Authorization headers.
7. Set GitHub repository variable `AI_BACKEND_URL` to the real HTTPS endpoint. Do not add a placeholder or private address to production builds.

### Android Signing and Release

1. Generate/choose a production keystore and retain its backup securely outside the repository. Configure GitHub secrets `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, and `ANDROID_KEY_PASSWORD`.
2. Set repository variable `ANDROID_APPLICATION_ID` to the Firebase-registered reverse-DNS ID; workflow intentionally rejects `com.example.medicine_reminder_app`.
3. Confirm `GOOGLE_SERVICES_JSON_BASE64` package name equals the application ID. Confirm backend endpoint uses HTTPS.
4. Run tag/manual release-candidate workflow; inspect the signed artifact, native permissions, app icon/splash, package metadata, minification behavior and dependency licenses before manual Play Console submission.
5. Do not call this Play Store ready until signing custody, Play policies/data-safety disclosure, privacy policy, target SDK policy, accessibility, device tests and release review are complete. No automatic release publication is configured.

### Privacy and Security

- Publish a privacy policy describing local health data, Firebase authentication, AI prompt/medication/image transfer, provider subprocessors, retention, deletion and support contact.
- Obtain explicit consent (implemented for assistant and prescription scanning) and verify that consent UX meets the applicable legal requirements and is revisited when provider/retention terms change.
- Perform a security review of logs, deployment networking, proxy headers, rate limits, SQLite filesystem access and provider quotas. Do not enable DRF browsable API or debug mode in production.
- Review whether SQLite encryption and local account-retention policy are required. Sign-out preserves local health records but cancels alarms; document this behavior and provide a user-controlled account-data deletion process.
- Review all AI-generated outputs with medical-safety stakeholders. AI extraction, dosage/frequency and any prices are not verified clinical/pharmacy facts.

## Platform Status and Manual Validation

- Flutter static analysis, tests and Android debug build must be recorded against the final implementation before release; a signed release has not been built because production credentials/configuration are unavailable.
- iOS permission descriptions are present, but camera, photo, notification authorization/actions and background behavior require a physical iOS device.
- Linux Firebase options are unsupported; desktop/web SQLite support is not configured. Do not list these as supported until a platform-specific database/auth implementation and tests exist.
- Android exact alarms, Android 13+ notification permission, reboot recovery, timezone change, notification actions, app force-stop and monthly horizon replenishment require real-device tests across representative Android versions/OEMs.
- Google Sign-In, email verification, password reset and expired-session behavior require Firebase Emulator/real Firebase integration validation.

## Release Gate

Release only when all required GitHub variables/secrets are configured, production backend checks and tests pass, current Firebase registrations match the app ID, signed artifact inspection passes, privacy/security reviews are complete, and device test evidence is recorded. The automated workflow currently produces an artifact only; it does not deploy infrastructure or publish to Google Play.
