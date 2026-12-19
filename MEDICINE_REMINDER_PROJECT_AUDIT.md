# Medicine Reminder Project Audit

**Audit date:** 2026-12-18  
**Scope:** Current `main` checkout and available local/remote Git refs. This was a read-only source audit plus non-destructive diagnostics. The only intended repository change is this new report.

## 1. Executive Summary

The project is a substantial Flutter prototype with Firebase Authentication, a local SQLite medication store, recurring reminder scheduling, local notifications, adherence screens, and two AI integrations. It is **not ready for a production release** until the P0/P1 items in the roadmap are addressed and device-level validation is completed.

Positive verification from this checkout:

- `flutter analyze --no-pub`: no issues.
- `flutter test --no-pub`: all 28 tests pass.
- `flutter pub get --dry-run`: no dependency changes would be required; the already-modified lockfile was not rewritten.
- Android `:app:assembleDebug`: successful. The Flutter wrapper build was interrupted by terminal job control, then Gradle completed the same debug APK build successfully.
- No Android device/emulator was connected, so authentication, notification delivery, camera access, and live AI requests were not run on-device.

Release blockers include client-side AI API keys being compiled into the downloadable APK when CI secrets are configured, incomplete cross-account scoping in local data access/maintenance, a packaged `.env` loading mismatch, unverified notification behavior, and debug-only CI distribution. One deterministic platform failure is present: the Linux Firebase-options branch throws `UnsupportedError`.

### Final Counts

| Measure | Count |
|---|---:|
| Features assessed | 19 |
| Fully complete | 0 |
| Partially complete | 14 |
| Needs runtime/backend testing | 4 |
| Incomplete | 1 |
| Confirmed issues/config gaps | 2 |
| Potential risks requiring validation or remediation | 10 |

“Complete” here means the requested user-visible feature is implemented and appropriately verified, not merely that a screen or service exists.

## 2. Project Architecture

### Application startup and navigation

- [`lib/main.dart`](lib/main.dart#L15) initializes Flutter, attempts to load dotenv, initializes Firebase, configures notifications, launches reminder maintenance in a microtask, initializes theme and AI-key configuration, then runs `MultiProvider`.
- `ThemeService` is a `ChangeNotifierProvider`; `NotificationService` is provided as a singleton. Most other services are instantiated directly rather than injected.
- [`lib/routes/app_routes.dart`](lib/routes/app_routes.dart#L1) contains named routes. [`lib/routes/route_generator.dart`](lib/routes/route_generator.dart#L26) applies authentication/email-verification checks and constructs screens.
- Splash routes first-time users through onboarding; otherwise it routes signed-in users to home or email verification. The authenticated home route opens `MainShellScreen`, which hosts Today, Calendar, Medicines/Refills, Insights/History, and Profile in an `IndexedStack`.

### Data and service boundaries

- [`lib/services/db/sqlite_service.dart`](lib/services/db/sqlite_service.dart#L7) owns a singleton SQLite database, schema version 5, migrations, foreign keys, and `users`, `medicines`, `schedules`, and `history` tables.
- [`lib/services/db/medicine_dao.dart`](lib/services/db/medicine_dao.dart#L6) provides medicine reads/writes. There is no separate history DAO; screens and services issue SQL directly.
- Firebase Auth is used for identity only. Medication, schedule, history, and local user profile records remain on-device in SQLite; no cloud medicine sync or backup service was found.
- [`lib/services/reminder_scheduler.dart`](lib/services/reminder_scheduler.dart#L14) coordinates occurrence planning, schedule rows, notification scheduling, dose transitions, stock decrements, history rows, snooze, and missed-dose detection. [`lib/services/schedule_planner.dart`](lib/services/schedule_planner.dart#L5) computes daily, weekly, monthly, and as-needed occurrences.
- [`lib/services/notification_service.dart`](lib/services/notification_service.dart#L43) wraps `flutter_local_notifications`, timezone selection, permission requests, recurring reminders, action callbacks, and status/debug reporting.
- AI is split between [`lib/services/ai_service.dart`](lib/services/ai_service.dart#L48), which talks to OpenRouter/Gemini and parses model output, [`lib/services/ai_agent_service.dart`](lib/services/ai_agent_service.dart#L120), which reads the current UID’s SQLite data and applies dose actions, and [`lib/services/ai_config_service.dart`](lib/services/ai_config_service.dart#L11), which resolves API keys.
- `Provider` is used in the app root for theme/notification access and in screens to construct schedulers; it is not a general application state-management layer.

### Android build/runtime configuration

- [`android/app/src/main/AndroidManifest.xml`](android/app/src/main/AndroidManifest.xml#L2) declares internet, boot, vibration, notification, and exact-alarm permissions and notification receivers.
- [`android/app/build.gradle.kts`](android/app/build.gradle.kts#L8) enables Java 11 desugaring, Android Gradle Plugin 8.9.1 is configured in [`android/settings.gradle.kts`](android/settings.gradle.kts#L15), and Gradle wrapper is 8.12.
- Release minification/resource shrinking are enabled, but the repository/CI does not demonstrate a release-signed build. CI builds and publishes a **debug** APK.
- A custom `BootReceiver` posts a “tap to restore reminders” notification; actual reminder scheduling relies on app startup/plugin behavior rather than this receiver invoking Flutter scheduling code.

### Dependencies and purposes

Declared in [`pubspec.yaml`](pubspec.yaml#L10):

| Dependency | Purpose in this project |
|---|---|
| `firebase_core`, `firebase_auth` | Firebase initialization and user authentication |
| `google_sign_in` | Google OAuth sign-in |
| `sqflite`, `path_provider`, `path` | SQLite storage and database file path |
| `flutter_local_notifications`, `timezone`, `flutter_timezone` | Local alarms, timezone-aware scheduling, device timezone |
| `shared_preferences` | Theme preference, AI key overrides, onboarding state |
| `provider` | Theme and notification service access |
| `google_generative_ai`, `http` | Gemini Vision and OpenRouter HTTP requests |
| `flutter_dotenv` | Intended local `.env` key loading; current asset setup is incomplete |
| `intl` | Date/time formatting |
| `google_fonts` | Manrope/Space Grotesk typography |
| `fl_chart` | Adherence chart |
| `image_picker` | Prescription camera/gallery image selection |
| `flutter_animate` | No source import/reference found; appears unused |
| `cupertino_icons` | No direct source usage found; likely template dependency |
| `flutter_test`, `flutter_lints` | Widget/unit tests and lint rules |
| `sqflite_common_ffi` | SQLite test database on desktop host |
| `flutter_launcher_icons` | Launcher icon generation |

`flutter pub get --dry-run` resolved the existing lockfile successfully. It reported 81 packages with newer versions incompatible with the current constraints; this is not itself a dependency-resolution failure. Review upgrade availability deliberately rather than mass-upgrading during the audit.

## 3. Complete File and Module Inventory

### Application Dart files (65 under `lib/`)

- Bootstrap/config: [`lib/main.dart`](lib/main.dart), [`lib/firebase_options.dart`](lib/firebase_options.dart); `lib/config/app_colors.dart`, `lib/config/app_constants.dart` (empty), `lib/config/app_text.dart` (empty), `lib/config/app_theme.dart`.
- Models: `lib/models/medicine_model.dart`, `lib/models/schedule_model.dart`, `lib/models/histroy_model.dart` (filename typo retained), `lib/models/user_model.dart`, `lib/models/scanned_prescription_model.dart`.
- Routing: `lib/routes/app_routes.dart`, `lib/routes/route_generator.dart`.
- Auth screens: `lib/screens/auth/signin_screen.dart`, `signup_screen.dart`, `forgot_password_screen.dart`, `verify_email_screen.dart`.
- Onboarding/splash: `lib/screens/onboarding/onboarding_controller.dart`, `onboarding_screen1.dart`, `onboarding_screen2.dart`, `onboarding_screen3.dart`; `lib/screens/splash/splash_screen.dart`.
- Home/medicine screens: `lib/screens/home/main_shell_screen.dart`, `home_screen.dart`, `add_medicine_screen.dart`, `edit_medicine_screen.dart`, `medicine_detail_screen.dart`, `medicine_hub_screen.dart`, `refill_tracker/refill_tracker_screen.dart`, `insights_screen.dart`, `ai_assistant_screen.dart`, `prescription_scanner_screen.dart`.
- Schedule/history/profile: `lib/screens/schedule/schedule_screen.dart`, `lib/screens/history/history_screen.dart`, `lib/screens/profile/profile_screen.dart`, `edit_profile_screen.dart`, `settings_screen.dart`.
- Services: `lib/services/auth_service.dart`, `theme_service.dart`, `user_data_service.dart`, `notification_service.dart`, `reminder_scheduler.dart`, `schedule_planner.dart`, `ai_service.dart`, `ai_agent_service.dart`, `ai_config_service.dart`; database services `lib/services/db/sqlite_service.dart` and `medicine_dao.dart`.
- Utilities: `lib/utils/date_time_helpers.dart`; `lib/utils/helpers.dart` and `validators.dart` are empty.
- Widgets: `lib/widgets/app_button.dart`, `app_textfield.dart`, `dose_tile.dart`, `empty_state.dart`, `health_banner.dart`, `medicine_card.dart` (empty), `next_dose_card.dart`, `progress_circle.dart`, `progress_strip.dart`, `quick_action_button.dart` (empty), `status_chip.dart`, `status_pill.dart`, `timeline_section.dart`, `today_widgets.dart`.

### Tests, platform files, and project docs

- Tests: [`test/reminder_scheduler_test.dart`](test/reminder_scheduler_test.dart), [`test/ai_features_test.dart`](test/ai_features_test.dart), [`test/widget_test.dart`](test/widget_test.dart). No `integration_test/` suite exists.
- Android: `android/app/src/main/AndroidManifest.xml`, `android/app/src/main/kotlin/com/example/medicine_reminder_app/MainActivity.kt`, `BootReceiver.kt`, Gradle files, wrapper, and Firebase client configuration. No Firebase config values are reproduced here.
- iOS: `ios/Runner/Info.plist`, `ios/Runner/AppDelegate.swift`, Xcode project/workspace and generated Flutter/plugin files.
- Desktop/web scaffolding exists; current code/config does not establish support for all targets claimed in the README.
- CI: `.github/workflows/flutter-ci.yml` and `.github/workflows/gitfast-review.yml`.
- Docs/config: `README.md`, `APP_ASSESSMENT.md`, `analysis_options.yaml`, `pubspec.yaml`, `pubspec.lock`, `.gitignore`.

### Duplicated, empty, stale, or unused surfaces

- Empty source files: `lib/config/app_constants.dart`, `lib/config/app_text.dart`, `lib/utils/helpers.dart`, `lib/utils/validators.dart`, `lib/widgets/medicine_card.dart`, and `lib/widgets/quick_action_button.dart`.
- `AppButton`, `AppTextField`, and `ProgressCircle` have no app call sites found. `StatusChip` is a thin alias around `StatusPill` and has no external call site. These are likely legacy UI components; verify outside `lib/` before any future deletion.
- `APP_ASSESSMENT.md` says database/auth/notification services and models are empty and estimates ~40% completion, which contradicts the present source and tests; treat it as obsolete.
- Data reset is exposed from both Profile and Settings. Demo data replacement is also exposed from Profile and destructively replaces the active user’s data after a confirmation.

## 4. GitHub Contribution Analysis

- Current branch: `main`; `origin/main` points at the same `eaf7c73` HEAD. The local `master` is an ancestor at `8cc8fda`; `main` is 31 commits ahead and `master` has no unique commits relative to `main`.
- All commits visible in local and fetched remote refs use one author identity (identity/email details intentionally omitted). The README lists additional teammates, but the available Git objects do not attribute any commits to them. Therefore, the requested second-developer contribution/integration cannot be verified from this clone. No merge commits were found; absence of merge commits does not establish whether direct pushes or squash merges were used.
- Recent feature/contribution commits include `3617ee3` (agentic assistant and prescription scanner), `5ad76f2` (AI key configuration and settings), `eac5bf7` (vision model fallback), and `eaf7c73` (demo data loader). CI/build commits include `0e29958`, `bd32906`, `4d2d43e`, `1450cb3`, and `2813d63`.
- Recent files from the AI feature commit include `ai_agent_service.dart`, `prescription_scanner_screen.dart`, `scanned_prescription_model.dart`, routes, assistant screen, and AI tests. The newest demo-data commit changes `main_shell_screen.dart`, `profile_screen.dart`, `user_data_service.dart`, and `ai_features_test.dart`.
- No merge conflict markers were found in the inspected source. No concurrent alternative implementations of SQLite or notifications were found; the reset UI and some older widgets are overlapping/unused surfaces.
- The current worktree was already dirty before this audit: staged README heading change; unstaged `pubspec.lock` and generated Linux/macOS/Windows plugin registrant changes. They remain unchanged. The dry-run and Android build did not alter this tracked state.

## 5. Feature Completion Matrix

| Feature | Status | Evidence and remaining gap |
|---|---|---|
| Email/password registration and login | PARTIALLY COMPLETE | Firebase calls and validators exist in `AuthService`/auth screens; no auth emulator or live Firebase flow tests. |
| Google Sign-In | NEEDS TESTING | OAuth credential flow exists in `AuthService`; provider enablement, OAuth client IDs/SHA fingerprints, cancellation and account-link behavior were not validated on a device. |
| Email verification | PARTIALLY COMPLETE | Signup sends verification mail, sign-in/splash/routes check `emailVerified`, and verify screen reloads user. No Firebase integration tests; verification is not a backend authorization boundary for local data. |
| Password reset | NEEDS TESTING | Firebase reset call and UI exist; no live reset-email/deep-link flow test. |
| Medicine add/edit/delete | PARTIALLY COMPLETE | UI, DAO, validation, notification cancellation and DB writes exist. Writes/reads by primary key do not consistently enforce UID ownership; scheduling failures can leave saved medicine with no reminders. |
| Recurrence scheduling | PARTIALLY COMPLETE | Daily/weekly/monthly/as-needed planning and weekday handling exist; planner unit tests pass. No end-to-end alarm verification; monthly notification is one-shot and is re-armed only after app activity. |
| SQLite storage and migrations | PARTIALLY COMPLETE | Schema v5, foreign keys, uniqueness, transactions and user filters exist; test coverage exercises core transitions but not migration from every prior schema or on-device upgrade. |
| Local notification scheduling/delivery | NEEDS TESTING | Android/iOS plugin configuration, permissions, timezones and actions exist; no actual device delivery/reboot/time-change tests. |
| Taken/missed/snooze and 30-minute grace | PARTIALLY COMPLETE | Idempotent taken/missed transitions, history, stock decrement, late recovery and 30-minute sweep exist. Tests do not exercise grace-period boundary timing or background state. |
| AI medicine explanation | NEEDS TESTING | OpenRouter request and offline name-based fallbacks exist; no live API, medical quality, timeout/HTTP error, or unsupported-medicine UX test. |
| AI medication assistant/actions | PARTIALLY COMPLETE | SQLite context, prompt, action parsing, UID-context matching and tests exist. No live model or hostile/malformed response tests; privacy/medical safety controls are limited. |
| AI prescription scanner and PKR estimate | PARTIALLY COMPLETE | Camera/gallery, OpenRouter/Gemini vision, JSON parsing, editable results and save path exist. No live image/model tests; result quality and prices are not verified; model output can become reminders. |
| Refill tracking | PARTIALLY COMPLETE | User-scoped list and manual stock edits exist. Threshold differs across screens/notifications and no refill purchase or supply projection exists. |
| Schedule, history and insights | PARTIALLY COMPLETE | Calendar, history filters, charts and streaks exist. No screen-level DB/state tests; queries depend on generated schedule rows and local dates. |
| Settings (theme, notifications, reset, AI keys, demo data) | PARTIALLY COMPLETE | Controls exist and demo/reset DB behavior has some tests. Settings/auth UI and notification permission states are not integration-tested; demo loader is destructive and visible in normal UI. |
| User profile and session management | PARTIALLY COMPLETE | Firebase sign-out and local display name/profile records exist. Local records persist after sign-out; edit-profile can load stale local name and account ownership is not enforced uniformly. |
| Validation and error handling | PARTIALLY COMPLETE | Basic form checks, scheduling exceptions, and snackbars exist. Email checks are weak, scanner edit times are not fully range-validated, and several async screens have inconsistent mounted/error handling. |
| Dark/light themes, accessibility and responsive UI | PARTIALLY COMPLETE | Material themes, Today theme extension, semantics and selected widget tests exist. Several older screens hardcode light colors; whole-app contrast, large text, narrow screens and screen-reader flows are unverified. |
| Cross-platform support/release packaging | INCOMPLETE | Android debug build succeeds. Linux Firebase options throw; SQLite setup is sqflite-centric and not configured for web/Windows/Linux; iOS picker permission descriptions are absent; CI does not build/sign a release artifact. |

## 6. Confirmed Errors and Runtime Issues

1. **Deterministic Linux startup failure (code-confirmed, not device-reproduced).** `DefaultFirebaseOptions.currentPlatform` explicitly throws `UnsupportedError` for Linux in [`lib/firebase_options.dart`](lib/firebase_options.dart#L31). This conflicts with the README’s all-platform claim. The audit environment did not run the app on Linux.
2. **`.env` loading/configuration gap (code/config-confirmed).** `main()` calls default `dotenv.load()` in [`lib/main.dart`](lib/main.dart#L19), but [`pubspec.yaml`](pubspec.yaml#L50) only bundles `assets/icons/` and `assets/images/`, not `.env`. The load exception is swallowed. Thus local `.env` keys are not available in a packaged Flutter asset bundle unless supplied through another mechanism; README instructions imply otherwise.
3. **No confirmed Dart compile/analyzer/test failure.** Analyzer passes, all 28 tests pass, and Android debug Gradle build passes. Test logs include missing native timezone plugin/notification plugin behavior in the host test environment, caught by test code paths; this is not evidence that Android notification delivery fails.
4. **No app runtime session was available.** `flutter doctor -v` found Windows, Chrome and Edge but no connected Android device/emulator. Live Firebase, Google OAuth, iOS camera, notification delivery and external AI behavior remain unverified.

## 7. Potential Bugs and Technical Risks

These are code/config risks, not claims of reproduced production incidents.

1. **Client AI secrets can be extracted from published APKs.** CI passes GitHub AI secrets as `--dart-define` during APK compilation and then publishes the APK. If populated, those credentials are embedded in a client binary and should be considered exposed to APK recipients.
2. **Cross-account local-data scoping is incomplete.** `getAllMedicines(uid)` is scoped, but `getMedicineById`, update, stock update and delete use IDs without UID predicates in [`lib/services/db/medicine_dao.dart`](lib/services/db/medicine_dao.dart#L21). A forged/stale route ID can access a prior local account’s record. Startup `rescheduleAllNotifications`, `refreshUpcomingSchedules`, and `markOverdueSchedulesAsMissed` scan all stored users’ data in [`lib/services/reminder_scheduler.dart`](lib/services/reminder_scheduler.dart#L320); sign-out leaves those records locally present.
3. **Monthly reminders are not a repeating platform alarm.** The planner schedules one monthly `firstFire`; re-arming occurs when a monthly notification is tapped or the app is opened/rescheduled. If the user does not reopen the app, later monthly reminders may not be queued.
4. **Medicine persistence and reminder scheduling are not one transaction.** Add/edit/scanner flows write medicine rows before scheduling. On permission/platform failure, user data may be saved while the required schedules/alarms are absent; retry behavior and repair UX are not explicit.
5. **Stock thresholds disagree.** Home/notifications use `<=5`, while the refill list includes `<10`; a medicine with 6–9 units appears in refill tracking but is not flagged by notification/other UI. See [`lib/screens/home/refill_tracker/refill_tracker_screen.dart`](lib/screens/home/refill_tracker/refill_tracker_screen.dart#L38) and [`lib/services/reminder_scheduler.dart`](lib/services/reminder_scheduler.dart#L416).
6. **iOS camera/photo permission descriptions are absent.** `image_picker` is used, but `ios/Runner/Info.plist` contains no `NSCameraUsageDescription` or `NSPhotoLibraryUsageDescription`. Validate the permission prompt on a real iOS device; access can fail at runtime without the usage strings.
7. **Dark theme is inconsistent.** Newer Today components use `TodayColors`, but auth/profile/history/detail/add/edit and other screens use fixed white backgrounds or `AppColors.textPrimary`; dark mode can retain light surfaces/text combinations despite the theme setting.
8. **AI requests contain personal medication context and prescription images.** The assistant sends medicine names, dose schedules, adherence and stock to OpenRouter; scanner sends prescription images to OpenRouter/Gemini. No visible consent/data-retention controls or server-side minimization were found. AI explanations and model-derived schedule/price data can be inaccurate despite disclaimers.
9. **Demo-data feature can replace real user data.** Profile exposes `seedOneMonthDemoData`, which calls `clearCurrentUserData` first and overwrites that UID’s medicines/history/schedules. It is guarded by confirmation, not by a debug/build gate.
10. **Release readiness is not demonstrated.** The app ID remains `com.example.medicine_reminder_app`; CI publishes a debug APK; no release signing material or signed release workflow was validated. Gradle also reports deprecated features incompatible with Gradle 9 and Android SDK XML version warnings, although current debug build succeeds.

## 8. Security Audit

- **High severity: API-key distribution.** `--dart-define` is compile-time configuration, not secret storage. CI’s published debug APK can disclose the OpenRouter/Gemini keys if the secrets are populated. Remove provider secrets from clients, use a backend proxy with authentication, quotas and provider-side restrictions, and rotate any key included in an artifact already distributed.
- **Local data at rest.** SQLite stores medication names, dosage, schedules, history and profile data without database encryption. App sandboxing helps but does not protect against rooted/compromised devices or backups. Decide the threat model; use platform-protected encryption if required and document retention.
- **UID is a logical filter, not an authorization boundary.** Queries and maintenance must enforce the current UID consistently. Route-level sign-in checks alone do not authorize a medicine ID.
- **AI key storage.** User overrides are saved in ordinary `SharedPreferences` by `AiConfigService`; this is not an encrypted credential store. Prefer platform secure storage and explain that any client-held provider key can still be extracted.
- **Firebase client config.** Firebase client API keys/config are expected in mobile apps and are not equivalent to service-account credentials. Do not treat them as secret; restrict API-key use where possible and enforce Firebase Auth/provider configuration. No service-account/private key was inspected or reproduced. The repository has an Android Firebase config file and generated platform options; values are intentionally omitted.
- **Privacy/medical safety.** Establish explicit consent before sending identifiable prescription/medication data to model providers, minimize retained/transmitted fields, publish privacy/retention terms, and clearly label AI-generated information/prices as non-clinical estimates. Do not use AI output as a substitute for verified prescriptions.
- **Input/query safety.** SQL queries shown use parameter arguments in reviewed paths, reducing SQL injection risk. Validation remains mostly client-side and does not establish clinical correctness or prevent malformed model-generated schedules.
- **Environment file hygiene.** `.env` is ignored by `.gitignore`; its contents were not read or displayed, and Git does not track it in this checkout. Do not publish it in app assets or logs.

## 9. Testing Status

### Existing automated coverage

- `test/reminder_scheduler_test.dart`: 12 tests for SQLite constraints, date matching, taken/missed transitions, recurrence planner, deletion, user reset, stock and notification ID namespaces.
- `test/ai_features_test.dart`: 6 tests for prescription JSON/price fallback, assistant context/action, offline chat, AI key persistence and demo data seeding.
- `test/widget_test.dart`: 10 widget tests for dose cards, empty states, progress, status semantics and notification-permission banner.
- No integration/device tests, Firebase Auth mocks/emulator tests, notification delivery tests, migration-from-old-schema tests, camera tests, or release build tests exist.

### Diagnostic results

- `flutter doctor -v`: Flutter stable 3.38.9/Dart 3.10.8. Android SDK is installed, but Flutter warns the SDK path contains a space in the Windows user directory. Android debug build nevertheless passed. Visual Studio is absent (only blocks Windows desktop compilation). No Android device/emulator was connected.
- `flutter pub get --dry-run`: no dependency changes; 81 newer versions are unavailable under current constraints.
- `flutter analyze --no-pub`: no issues.
- `flutter test --no-pub`: 28 passed.
- Android Gradle `:app:assembleDebug`: `BUILD SUCCESSFUL`; Gradle reports deprecated features for Gradle 9 compatibility and Android SDK XML-version warnings.
- Runtime launch/log review: not performed because no Android target was connected; Chrome/desktop execution is not a valid proxy for the sqflite/mobile notification stack.

### Critical recommended test cases

- Auth: signup sends one verification email; unverified sign-in stays gated; reload after verification unlocks; sign-out/expired auth protects every route; reset-password email and error cases; Google success/cancel/provider-disabled/account-link flows.
- SQLite/CRUD: two users with overlapping/stale IDs cannot read/update/delete one another’s medicines; current-user reset preserves another user’s records **and alarms**; migration from each supported prior schema; add/edit failures leave a repairable consistent state.
- Scheduler: daily/weekly/monthly boundaries, start/end dates, leap month, DST/timezone change, duplicate time, same-time concurrent transitions, and exact 29:59/30:00/30:01 grace behavior.
- Notifications: Android 12+ exact alarm, Android 13+ notification permission, denied/revoked permission, inexact fallback, app force-stop/reboot, timezone change, notification tap/action in foreground/background/terminated states, snooze and monthly rearm; corresponding iOS authorization/action/cold-launch checks.
- AI: missing key, invalid key, timeout, non-200/provider rate limit, malformed JSON, invalid/overflow time values, empty/ambiguous prescription, model action for another user, medication context privacy consent, and prompt/model output that must not silently change a schedule.
- UI: dark/light all screens, high text scaling, narrow phone, keyboard/scroll behavior, screen-reader semantics, and destructive data confirmation.

## 10. Incomplete Implementations

- **Linux:** current Firebase options explicitly throw during startup; no Linux Firebase configuration exists.
- **Web/Windows/Linux data layer:** production database setup uses `sqflite`/`getApplicationDocumentsDirectory`; `sqflite_common_ffi` is dev-only and no production web database adapter is present. README cross-platform claims exceed demonstrated support.
- **Production release:** no signed release build/CI gate is present; workflow builds a debug APK and publishes it as a release artifact.
- **Firebase-backed data:** authentication is remote, but all medicine data stays local; reinstall/new device does not sync or restore data.
- **AI API-key delivery:** local `.env` flow is not packaged; compile-time secrets are unsafe for distribution; per-user SharedPreferences keys are plaintext preferences.
- **iOS image picker:** usage strings absent and camera/photo flows untested.
- **Automated auth/notification integration:** core platform-dependent journeys remain untested.
- **Input validation:** shared `validators.dart` is empty; fields use local ad-hoc checks. Scanner edit accepts regex-shaped times without checking hour/minute ranges before saving.
- **AI price estimates:** static fallback map has no source, market date, pharmacy/pack normalization, or uncertainty calculation; values should not be represented as dependable retail quotes.

## 11. Recommended New Features

These are product additions, not fixes required to complete the currently present flows:

- Cloud backup/sync and an explicit export/import path, with conflict handling and user-controlled deletion.
- Secure medication-data export and account/data deletion lifecycle, including clear explanation of local data retained after sign-out.
- Reminder delivery diagnostics and a user-visible recovery flow for denied permissions, OS restrictions, and unscheduled doses.
- Medication safety workflow: user confirmation against the original prescription, source attribution, and pharmacist/clinician review prompts before AI-generated schedules are activated.
- Accessibility/reliability improvements: locale-aware time/date presentation, configurable reminder lead time and refill threshold, and accessible charts.

## 12. Prioritized Development Roadmap

### P0 — Critical security/release blockers

1. **Remove provider secrets from distributed clients.** Replace `--dart-define` API keys with a backend proxy, provider quotas and abuse controls; rotate any key present in already-distributed APKs. Modules: `.github/workflows/flutter-ci.yml`, `lib/services/ai_config_service.dart`, `lib/services/ai_service.dart`. Prerequisite: backend hosting/auth design.
2. **Enforce per-user data ownership.** Pass authenticated UID into detail/update/delete/stock actions and every scheduler maintenance query; scope schedules by medicine owner; test account switching. Modules: `lib/services/db/medicine_dao.dart`, `lib/services/reminder_scheduler.dart`, `lib/screens/home/medicine_detail_screen.dart`, `lib/screens/home/refill_tracker/refill_tracker_screen.dart`, auth lifecycle. Prerequisite: clarify whether multiple accounts may share one install.

### P1 — Required for dependable medication reminders

1. **Validate real device notification behavior.** Add Android/iOS device tests for permissions, exact/inexact schedules, reboot, timezone, action callbacks and monthly recurrence. Fix iOS privacy usage strings. Modules: `notification_service.dart`, `reminder_scheduler.dart`, Android manifest, `ios/Runner/Info.plist`.
2. **Repair key configuration.** Decide on local-only developer keys versus backend keys; if retaining dotenv locally, bundle/use it only for development safely and do not ship provider credentials. Align `README.md`, `pubspec.yaml`, `main.dart`, and `AiConfigService`.
3. **Make schedule persistence recoverable.** Use transactional/compensating operations and a visible retry/reconciliation path when database save succeeds but notification scheduling fails. Add scheduled-dose uniqueness and failure tests. Modules: add/edit screens, `MedicineDAO`, `ReminderScheduler`, schema migrations.
4. **Implement durable monthly recurrence.** Use a reliable next-occurrence strategy and re-arm after delivery/startup without depending on the user tapping the notification. Test app-off and missed-notification paths.
5. **Test and harden identity flows.** Firebase emulator or injectable auth service for signup, email verification, Google OAuth, password reset, and route protection. Validate Firebase provider/SHA/OAuth setup per platform.
6. **Handle image-picker permissions.** Add iOS camera/photo usage strings and test camera/gallery access/cancel/denied states on devices.

### P2 — Quality and production readiness

1. **Create signed release pipeline.** Replace example application ID, configure protected signing outside source control, build/test release variants, publish only reviewed production artifacts, and remove public debug APK release behavior.
2. **Complete theme and form quality.** Replace hardcoded light colors with theme tokens, centralize input validators, validate scanner times and positive/valid values, and test accessibility/layout.
3. **Align refill and stock rules.** Define one configurable threshold and use it in home, refill tracker, AI context, and notifications.
4. **Guard demo data.** Move demo replacement behind debug/QA gating or make it a non-destructive opt-in separate from user data.
5. **Expand persistence tests.** Cover schema migration paths, app restart, multi-account data isolation, schedule reconciliation, and migration rollback/error handling.
6. **Update documentation and remove dead surfaces.** Replace stale `APP_ASSESSMENT.md`/README setup and platform claims; verify then remove empty/unused files/dependencies in a separately approved cleanup.

### P3 — Optional improvements

- Encrypted local storage based on the privacy threat model, cloud sync/export, and retention controls.
- AI provider governance: consent, model/source disclosure, response feedback, cost/quota reporting and independent medical-content review.
- Analytics/crash reporting only after a privacy review and user consent where required.

## 13. Recommended Next Steps

1. Address P0 client-key exposure and per-user authorization before distributing another APK.
2. Decide supported release platforms; Android appears the most complete. Remove unsupported platform claims or implement/test the required Firebase and database adapters.
3. Add Firebase emulator/auth tests and real Android notification tests, followed by iOS picker/notification tests if iOS remains a supported target.
4. Fix local `.env` setup and README instructions, resolve scheduling failure recovery and monthly rearming, then build a signed release candidate.
5. Keep the existing dirty worktree changes separate: this audit did not stage, revert, or alter them.

## Final Summary

- **Total features identified:** 19.
- **Fully completed:** 0.
- **Partially completed:** 14.
- **Incomplete:** 1.
- **Needs testing:** 4.
- **Confirmed issues/config gaps:** 2 (Linux Firebase startup path; dotenv not bundled for default asset loading).
- **Confirmed analyzer/test/build failures:** 0.
- **Potential risks:** 10, enumerated in Section 7.
- **Recommended improvements:** 2 P0, 6 P1, 6 P2, and 3 P3 groups above.
