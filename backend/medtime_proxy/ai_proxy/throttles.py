from rest_framework.throttling import SimpleRateThrottle


class FirebaseUserRateThrottle(SimpleRateThrottle):
    scope = 'ai'

    def get_cache_key(self, request, view):
        principal = request.user
        if not getattr(principal, 'is_authenticated', False):
            return None
        return self.cache_format % {'scope': self.scope, 'ident': principal.uid}
