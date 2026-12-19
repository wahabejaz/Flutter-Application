# Implementation Report

**Branch:** `fix/production-readiness`  
**Scope:** Remediation of the existing Flutter app and a new Django REST Framework AI proxy. No application was rebuilt from scratch, no database was reset, and no credentials were created or published.

## Executive Summary

Implemented the most actionable P0/P1 remediations from `MEDICINE_REMINDER_PROJECT_AUDIT.md`: client-side provider key paths were removed; authenticated requests now go to a server-side AI proxy; SQLite DAO and scheduler operations require the Firebase UID; reset and notification recovery are account-scoped; SQLite upgrades no longer delete duplicate user/history rows; monthly reminders use a rolling notification horizon; scanner and auth forms share validation; scanner and AI flows request consent/confirmation; and CI no longer publishes a debug APK as a release. This follow-up also replaces the proxy's PostgreSQL/Redis runtime dependencies with single-instance SQLite and Django's database cache, applies theme-aware colors to legacy screens, and requires confirmation for prescription fields the AI cannot extract.

The repository branch was already `fix/production-readiness` when work began. Existing dirty files and contributions were retained. The runnable proxy is entered through `backend/run_proxy.py` and uses `backend/medtime_proxy`; its canonical dependency file is `backend/requirements.txt`. The adjacent `backend/ai_proxy` and `backend/medtime_backend` trees contain files but were left untouched; no active `DJANGO_SETTINGS_MODULE` reference points to them. Empty placeholder backups already present in the worktree were preserved.

## Issues Addressed

| Area | Remediation |
|---|---|
| AI provider credentials | Removed direct Gemini/OpenRouter SDK/key resolution, compile-time provider keys, dotenv startup, and plaintext key-entry UI. `AIService` now posts to `AI_BACKEND_URL` with the current Firebase ID token. Legacy SharedPreferences key names are removed at startup without reading/displaying values. Release builds reject non-HTTPS AI endpoints. |
| AI backend | Added Firebase Admin token verification, DRF routes for explanation/assistant/prescription, bounded serializers/image size, safe upstream errors/timeouts, per-user throttle, transactional daily quota, OpenRouter/Gemini server-side provider adapters, and production settings checks. Daily quota data and DRF throttling now use SQLite and Django `DatabaseCache`; this is documented for one persistent backend instance. No upstream secret or response body is returned to the client. |
| Local account isolation | `MedicineDAO` detail/update/delete/stock operations require UID and filter on `id AND uid`; screens pass the authenticated UID. Scheduler maintenance, snooze, taken/missed transitions, and notification handling now scope operations to the owning UID. |
| Account switching/sign-out | AuthService clears old local notification requests on sign-out/account switch and reconciles only the active user. Startup and resume cleanup clear stale legacy notification requests before rebuilding the active user’s alarms. No local medication records are deleted on sign-out. |
| Reset | Reset cancels notification IDs for only the target user’s medicine records, then deletes that user’s dependent schedules/history/user row in one SQLite transaction. Other user records and alarms are retained. |
| SQLite migration | Bumped schema to v6. Removed migration-time `DELETE` statements and unique-index creation that could discard legacy records. Adds non-unique lookup indexes only. Tests exercise upgrades v1-v5 and row preservation. |
| Dose consistency | Scheduler and AI-agent transitions use UID-scoped pending rows, idempotent status changes, history creation and stock decrement within a transaction. The AI fallback now mirrors the scheduler history behavior. |
| Notification reliability | Monthly reminders maintain six future one-shot notifications and replenish the freed slot on a valid taken/snooze action; startup/resume reconciliation restores the horizon. Device timezone refresh runs on resume. Existing daily/weekly recurrence and as-needed behavior are retained. Schedule rows are preserved when a platform notification request fails so reconciliation can retry. |
| Validation/scanner | Added shared `AppValidators`, checks 24-hour times, duplicates, reminder-count limit, nonnegative stock, email, password and required fields. Scanner rejects unsupported MIME types and oversized images with actionable messages. Missing frequency, weekdays, duration, quantity, dosage, and schedule details are not invented; review editing supports corrections before saving to SQLite and scheduling. No market-price fallback is generated; model-provided prices are labeled unverified and zero-price entries state no verified source. |
| Dark mode | Replaced fixed light surfaces/text in auth, medicine forms/details, history, refill, profile, settings, and shared text/button widgets with the active `ColorScheme`; kept the Today screen's existing `TodayColors` identity and added contrast-aware text for user-selected medicine colors. |
| Sensitive data transfer | Assistant context, medicine explanation details, and prescription image transmission are preceded by explicit consent where they leave the device. Adding scanned medicines requires a second confirmation. Newly inserted scan rows are compensated (cancel/delete only those new rows) if saving/scheduling fails. |
| UI/platform | Profile demo-data replacement is debug-build-only. Low-stock threshold is shared. iOS camera/photo usage strings were added. |
| CI/release | Normal CI no longer supplies provider API secrets, writes a fake Firebase config, or publishes a debug APK as a GitHub Release. Added independent backend CI and a signed release-candidate workflow that requires Firebase, application ID, HTTPS backend URL, and protected keystore secrets. Existing example application ID remains the default until the real Firebase Android app is registered. |

## Main Files Changed

- Flutter app: `lib/services/ai_service.dart`, `ai_config_service.dart`, `auth_service.dart`, `notification_service.dart`, `reminder_scheduler.dart`, `ai_agent_service.dart`, `user_data_service.dart`, `db/medicine_dao.dart`, `db/sqlite_service.dart`.
- Flutter screens/models/utilities: auth, home, schedule, profile, `scanned_prescription_model.dart`, `form_validators.dart`, `app_policy.dart`.
- Tests: AI/backend client, account isolation, grace boundary, validators, schema migration tests. Empty test placeholders are retained as `.empty-placeholder` backups.
- Backend: `backend/medtime_proxy/`, `backend/requirements.txt`, `backend/run_proxy.py`, `backend/.env.proxy.example`.
- CI/build: `.github/workflows/flutter-ci.yml`, `.github/workflows/backend-ci.yml`, `.github/workflows/release-android-production.yml`, `android/app/build.gradle.kts`, `ios/Runner/Info.plist`.
- Docs: `README.md`, `IMPLEMENTATION_REPORT.md`, `TESTING_REPORT.md`, `PRODUCTION_READINESS.md`.

## Verification

See [TESTING_REPORT.md](TESTING_REPORT.md) for exact final command results and environment constraints.

## Remaining Issues

- No Firebase project credentials, AI provider credentials, production URL, signing keystore, or Android/iOS device were available. Live Firebase, Google OAuth, upstream AI behavior, camera access and real notification delivery have not been verified.
- The current `com.example.medicine_reminder_app` ID is intentionally unchanged. Register the production ID in Firebase and update OAuth fingerprints/config before setting `ANDROID_APPLICATION_ID`.
- No backend deployment, HTTPS termination, secret-manager setup, privacy policy publication, database migration from any prior PostgreSQL deployment, or release publication was performed. PostgreSQL/Redis packages and runtime settings are no longer part of the selected single-instance backend architecture.
- Android build succeeded for debug only; a signed release candidate is gated on the documented secrets and Firebase package match. This does not establish Play Store readiness.
- Populated legacy package trees under `backend/ai_proxy` and `backend/medtime_backend` remain in the worktree. They were not removed because they contain source files and are outside the active proxy entry path; they should be reviewed separately before deletion.
- Database encryption, cloud sync/backup, full Firebase Auth emulator flows, notification delivery integration tests, and physical-device visual review remain follow-up work.
