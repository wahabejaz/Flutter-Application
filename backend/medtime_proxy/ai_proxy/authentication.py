from dataclasses import dataclass

import firebase_admin
from django.conf import settings
from firebase_admin import auth, credentials
from rest_framework.authentication import BaseAuthentication, get_authorization_header
from rest_framework.exceptions import AuthenticationFailed


@dataclass(frozen=True)
class FirebasePrincipal:
    uid: str
    email: str | None = None

    @property
    def is_authenticated(self):
        return True


def _firebase_app():
    try:
        return firebase_admin.get_app()
    except ValueError:
        if not settings.FIREBASE_PROJECT_ID:
            raise AuthenticationFailed('Firebase authentication is not configured.')
        try:
            return firebase_admin.initialize_app(
                credentials.ApplicationDefault(),
                {'projectId': settings.FIREBASE_PROJECT_ID},
            )
        except Exception as error:
            raise AuthenticationFailed('Firebase authentication is unavailable.') from error


class FirebaseAuthentication(BaseAuthentication):
    def authenticate_header(self, request):
        return 'Bearer'

    def authenticate(self, request):
        parts = get_authorization_header(request).split()
        if not parts:
            return None
        if len(parts) != 2 or parts[0].lower() != b'bearer':
            raise AuthenticationFailed('Use a Firebase ID token in the Bearer authorization header.')
        try:
            token = parts[1].decode('utf-8', errors='strict')
            claims = auth.verify_id_token(
                token,
                app=_firebase_app(),
                check_revoked=not settings.DEBUG,
            )
        except AuthenticationFailed:
            raise
        except Exception as error:
            raise AuthenticationFailed('Firebase ID token is invalid or expired.') from error
        uid = claims.get('uid')
        if not isinstance(uid, str) or not uid:
            raise AuthenticationFailed('Firebase ID token has no user identity.')
        return FirebasePrincipal(uid=uid, email=claims.get('email')), claims
