# Architecture Simplification Report

## Summary

The active Django service is a small authenticated AI gateway. It is not the medicine database and does not replace Flutter's local SQLite storage. The gateway now uses one persistent SQLite database for its small quota table and Django's database cache for DRF throttling. This removes PostgreSQL and Redis as required services for a single-instance deployment.

## Active request path

```mermaid
flowchart LR
  subgraph Device["Flutter application"]
    Screens["Assistant / explanation / prescription scanner"]
    AIService["AIService"]
    Firebase["Firebase Authentication"]
    LocalDB["App SQLite: medicines, schedules, history"]
    Notifications["Local OS notifications"]
    Screens --> AIService
    Screens --> LocalDB
    LocalDB --> Notifications
    Firebase -->|"Firebase ID token"| AIService
  end

  AIService -->|"HTTPS + Bearer ID token; health data only after consent"| Django
  subgraph Gateway["Single Django instance"]
    Django["run_proxy.py → medtime_proxy.settings"]
    Auth["FirebaseAuthentication"]
    Serializer["DRF serializers"]
    Throttle["FirebaseUserRateThrottle"]
    Cache["Django DatabaseCache table"]
    Quota["DailyAIUsage"]
    SQLite["Persistent backend SQLite"]
    Django --> Auth
    Django --> Serializer
    Django --> Throttle
    Throttle --> Cache
    Django --> Quota
    Quota --> SQLite
    Cache --> SQLite
  end

  Django -->|"server-side provider credentials"| OpenRouter["OpenRouter"]
  Django -. "optional prescription-vision fallback" .-> Gemini["Gemini"]
  OpenRouter --> Django
  Gemini --> Django
  Django --> AIService
```

The mobile app stores medicines, schedules, history, and notification scheduling state locally. Django receives only requests for AI features; its `DailyAIUsage` table stores a Firebase UID, date, and request count. DRF throttling state is in the Django cache table.

## Backend simplifications

- `backend/run_proxy.py` selects `medtime_proxy.settings`; `backend/medtime_proxy/` is the active Django project.
- `backend/requirements.txt` is the single dependency manifest: Django, Django REST Framework, Firebase Admin, and Requests. PostgreSQL and Redis client packages are not required.
- `backend/medtime_proxy/settings.py` uses SQLite and `django.core.cache.backends.db.DatabaseCache`. Set `DJANGO_DB_PATH` to a persistent writable file in production.
- Provision the quota schema with `python backend/run_proxy.py migrate` and the throttle cache table with `python backend/run_proxy.py createcachetable medtime_ai_proxy_cache`.
- OpenRouter credentials stay in the backend environment/secret manager. OpenRouter is required for assistant and explanation requests; Gemini is optional as the prescription-vision fallback.
- HTTPS hosting, Firebase Admin credentials, persistent storage, model/provider access, and configured hosts remain production requirements. Flutter needs a real `AI_BACKEND_URL` compile-time define.

## Deployment boundary

SQLite plus `DatabaseCache` is intended for one backend instance with durable local storage. It is not a shared database/cache for multiple hosts. If deployment requires horizontal scaling, move quota and cache state to supported shared services and re-test transactional quota limits and throttling before scaling.

If a deployed service already contains PostgreSQL `DailyAIUsage` rows, back up/export them before switching. Create the SQLite schema, import the saved quota rows, verify counts, and retain the original backup. No deployed database or existing quota records were inspected here.

## Remaining cleanup

The worktree contains additional source trees at `backend/ai_proxy/` and `backend/medtime_backend/`. The active `run_proxy.py` points to `medtime_proxy.settings`, and no active settings reference to the adjacent package trees was found. Those trees were retained because they are populated existing worktree content; review their ownership and any external deployment references before deleting them.

## Verification

The Django configuration check and backend unit tests passed using a temporary virtual environment and mocked Firebase/provider calls. No live backend deployment, provider request, secret setup, or production database migration was performed.
