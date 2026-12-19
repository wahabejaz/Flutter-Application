import os
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parents[1]
DEBUG = os.getenv('DJANGO_DEBUG', 'false').lower() == 'true'
SECRET_KEY = os.getenv('DJANGO_SECRET_KEY') or (
    'local-development-only-change-before-deploy' if DEBUG else ''
)
if not SECRET_KEY:
    raise RuntimeError('DJANGO_SECRET_KEY must be configured outside development.')

ALLOWED_HOSTS = [
    host.strip()
    for host in os.getenv('DJANGO_ALLOWED_HOSTS', 'localhost,127.0.0.1,testserver').split(',')
    if host.strip()
]
INSTALLED_APPS = [
    'django.contrib.auth',
    'django.contrib.contenttypes',
    'rest_framework',
    'medtime_proxy.ai_proxy',
]
MIDDLEWARE = [
    'django.middleware.security.SecurityMiddleware',
    'django.middleware.common.CommonMiddleware',
]
ROOT_URLCONF = 'medtime_proxy.urls'
TEMPLATES = []
WSGI_APPLICATION = 'medtime_proxy.wsgi.application'
ASGI_APPLICATION = 'medtime_proxy.asgi.application'
DATABASE_PATH = os.getenv('DJANGO_DB_PATH', '')
if not DEBUG and not DATABASE_PATH:
    raise RuntimeError(
        'DJANGO_DB_PATH must point to persistent storage in production.'
    )
DATABASES = {
    'default': {
        'ENGINE': 'django.db.backends.sqlite3',
        'NAME': DATABASE_PATH or str(BASE_DIR / 'db.sqlite3'),
        'OPTIONS': {'timeout': 20},
    }
}
LANGUAGE_CODE = 'en-us'
TIME_ZONE = 'UTC'
USE_I18N = True
USE_TZ = True
DEFAULT_AUTO_FIELD = 'django.db.models.BigAutoField'

FIREBASE_PROJECT_ID = os.getenv('FIREBASE_PROJECT_ID', '')
OPENROUTER_API_KEY = os.getenv('OPENROUTER_API_KEY', '')
OPENROUTER_BASE_URL = 'https://openrouter.ai/api/v1/chat/completions'
OPENROUTER_CHAT_MODEL = os.getenv('OPENROUTER_CHAT_MODEL', 'deepseek/deepseek-chat')
GEMINI_API_KEY = os.getenv('GEMINI_API_KEY', '')
GEMINI_VISION_MODEL = os.getenv('GEMINI_VISION_MODEL', 'gemini-2.5-flash')
AI_DAILY_QUOTA = int(os.getenv('AI_DAILY_QUOTA', '100'))
AI_MAX_IMAGE_BYTES = 6 * 1024 * 1024
DATA_UPLOAD_MAX_MEMORY_SIZE = int(os.getenv('DATA_UPLOAD_MAX_MEMORY_SIZE', '9000000'))
FILE_UPLOAD_MAX_MEMORY_SIZE = int(os.getenv('FILE_UPLOAD_MAX_MEMORY_SIZE', '9000000'))

REST_FRAMEWORK = {
    'DEFAULT_AUTHENTICATION_CLASSES': ['medtime_proxy.ai_proxy.authentication.FirebaseAuthentication'],
    'DEFAULT_PERMISSION_CLASSES': ['rest_framework.permissions.IsAuthenticated'],
    'DEFAULT_THROTTLE_CLASSES': ['medtime_proxy.ai_proxy.throttles.FirebaseUserRateThrottle'],
    'DEFAULT_THROTTLE_RATES': {'ai': os.getenv('AI_RATE_LIMIT', '20/hour')},
    'UNAUTHENTICATED_USER': None,
    'DEFAULT_RENDERER_CLASSES': ['rest_framework.renderers.JSONRenderer'],
}
CACHES = {
    'default': {
        'BACKEND': 'django.core.cache.backends.db.DatabaseCache',
        'LOCATION': 'medtime_ai_proxy_cache',
    }
}

if not DEBUG:
    if not os.getenv('DJANGO_ALLOWED_HOSTS'):
        raise RuntimeError('DJANGO_ALLOWED_HOSTS must be set in production.')
    if not FIREBASE_PROJECT_ID:
        raise RuntimeError('FIREBASE_PROJECT_ID must be set in production.')
    if not OPENROUTER_API_KEY:
        raise RuntimeError(
            'OPENROUTER_API_KEY is required for assistant and explanation requests.'
        )
    SECURE_PROXY_SSL_HEADER = ('HTTP_X_FORWARDED_PROTO', 'https')
    SECURE_CONTENT_TYPE_NOSNIFF = True
    SESSION_COOKIE_SECURE = True
    CSRF_COOKIE_SECURE = True
