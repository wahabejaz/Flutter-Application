# Prescription Scanner Fix Report

## Findings

- `AI_BACKEND_URL` is a Dart compile-time define; a root `.env` file does not configure the scanner endpoint. Missing configuration previously failed only when the scan request was submitted.
- The picker treated every non-PNG file as JPEG, so WebP and unsupported extensions could be mislabeled.
- The client did not reject oversized images before encoding/upload.
- Missing AI fields were converted into a daily schedule, a seven-day duration, and a synthetic stock quantity. The vision prompt also presented sample values that could encourage inferred details.
- The review editor did not expose frequency, duration, quantity, notes, or weekly weekdays.

## Changes

- Added actionable missing/invalid backend URL errors and safe status-specific messages for rejected images, authentication, rate limiting, and upstream provider failures.
- The client accepts JPEG, PNG, and WebP only; it checks for empty files and enforces the backend's 6 MiB image limit before sending.
- Updated the backend vision prompt: it must not infer dosage, frequency, times, weekdays, duration, or quantity. Missing values use `Unknown`, empty lists, or `null`.
- `ScannedMedicineItem` preserves missing duration/quantity as null, missing frequency as `Unknown`, and missing schedules as empty. It no longer fabricates quantity from duration/times.
- Review editing now supports frequency, reminder times, weekly weekdays, duration, stock quantity, notes, and price. Empty/invalid fields block saving with an actionable review message.
- Save validation checks required fields, supported frequency, valid/unique/bounded times, explicit weekly weekdays, duration (1–365 days), and stock (0–500). Frequency intervals are mapped to the same values used by manual medicine entry. Saved rows remain in app SQLite and reminder scheduling remains local.
- Save/selection controls are disabled while the selected items are being persisted. Existing compensating cleanup removes newly inserted rows and notifications if scheduling fails.

## Tests

- Flutter tests verify missing fields are not inferred, missing backend URL guidance, oversized image rejection, and refusal to save without confirmed duration/stock or weekly weekdays.
- Django tests verify the prompt prohibits inferred prescription facts and existing tests continue to check image MIME/base64 validation and safe provider errors.
- Complete test command results are recorded in `TESTING_REPORT.md`.

## External verification still needed

No backend URL was supplied/configured for this build, and no live provider call was made. Camera/gallery behavior and image recognition accuracy require testing with the deployed HTTPS endpoint and a physical device. AI extraction and price estimates remain unverified; users must compare every field with the original prescription and a qualified professional.
