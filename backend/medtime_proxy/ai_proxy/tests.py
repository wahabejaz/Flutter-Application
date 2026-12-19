import base64
from types import SimpleNamespace
from unittest.mock import patch

from django.core.cache import cache
from django.core.management import call_command
from django.test import override_settings
from django.test.client import RequestFactory
from rest_framework import status
from rest_framework.test import APITestCase

from .exceptions import AIProviderError
from .models import DailyAIUsage
from .throttles import FirebaseUserRateThrottle


@override_settings(
    FIREBASE_PROJECT_ID='test-project',
    AI_DAILY_QUOTA=1,
    REST_FRAMEWORK={
        'DEFAULT_AUTHENTICATION_CLASSES': ['medtime_proxy.ai_proxy.authentication.FirebaseAuthentication'],
        'DEFAULT_PERMISSION_CLASSES': ['rest_framework.permissions.IsAuthenticated'],
        'DEFAULT_THROTTLE_CLASSES': [],
        'UNAUTHENTICATED_USER': None,
        'DEFAULT_RENDERER_CLASSES': ['rest_framework.renderers.JSONRenderer'],
    },
)
class AIProxyTests(APITestCase):
    def setUp(self):
        self.auth_patches = [
            patch('medtime_proxy.ai_proxy.authentication._firebase_app', return_value=object()),
            patch(
                'medtime_proxy.ai_proxy.authentication.auth.verify_id_token',
                return_value={'uid': 'user-1', 'email': 'user@example.test'},
            ),
        ]
        for item in self.auth_patches:
            item.start()
        self.addCleanup(self._stop_auth_patches)
        self.client.credentials(HTTP_AUTHORIZATION='Bearer test-token')

    def _stop_auth_patches(self):
        for item in self.auth_patches:
            item.stop()

    def test_requires_firebase_bearer_token(self):
        self.client.credentials()
        response = self.client.post('/api/ai/explanation', {}, format='json')
        self.assertEqual(response.status_code, status.HTTP_401_UNAUTHORIZED)

    @patch('medtime_proxy.ai_proxy.views.chat', return_value='General information only.')
    def test_explanation_authenticates_and_uses_server_provider(self, provider):
        response = self.client.post(
            '/api/ai/explanation',
            {'name': 'Example', 'dosage': 'one tablet', 'frequency': 'daily'},
            format='json',
        )
        self.assertEqual(response.status_code, status.HTTP_200_OK)
        self.assertEqual(response.data['reply'], 'General information only.')
        self.assertEqual(DailyAIUsage.objects.get(firebase_uid='user-1').request_count, 1)
        provider.assert_called_once()

    @patch('medtime_proxy.ai_proxy.views.chat', return_value='OK')
    def test_daily_quota_is_enforced(self, provider):
        data = {'name': 'Example', 'dosage': 'one tablet', 'frequency': 'daily'}
        self.assertEqual(self.client.post('/api/ai/explanation', data, format='json').status_code, 200)
        self.assertEqual(self.client.post('/api/ai/explanation', data, format='json').status_code, 429)
        self.assertEqual(provider.call_count, 1)

    def test_invalid_images_and_mime_types_are_rejected(self):
        invalid = self.client.post(
            '/api/ai/prescription',
            {'image_base64': 'not base64!', 'mime_type': 'image/svg+xml'},
            format='json',
        )
        self.assertEqual(invalid.status_code, status.HTTP_400_BAD_REQUEST)

        empty = self.client.post(
            '/api/ai/prescription',
            {'image_base64': base64.b64encode(b'').decode(), 'mime_type': 'image/jpeg'},
            format='json',
        )
        self.assertEqual(empty.status_code, status.HTTP_400_BAD_REQUEST)

    @patch(
        'medtime_proxy.ai_proxy.views.analyze_prescription',
        return_value='{"medicines":[]}',
    )
    def test_prescription_prompt_does_not_infer_missing_schedule_facts(self, provider):
        response = self.client.post(
            '/api/ai/prescription',
            {
                'image_base64': base64.b64encode(b'image').decode('ascii'),
                'mime_type': 'image/jpeg',
            },
            format='json',
        )

        self.assertEqual(response.status_code, status.HTTP_200_OK)
        prompt = provider.call_args.args[2]
        self.assertIn('Never infer dosage, frequency, reminder times, weekdays', prompt)
        self.assertIn('null for durationDays/quantity', prompt)

    @patch('medtime_proxy.ai_proxy.views.chat', side_effect=AIProviderError('AI provider timed out.', status_code=504))
    def test_provider_errors_are_mapped_without_upstream_body(self, provider):
        response = self.client.post(
            '/api/ai/assistant',
            {'user_message': 'What is next?', 'context': '', 'history': []},
            format='json',
        )
        self.assertEqual(response.status_code, 504)
        self.assertEqual(response.data['detail'], 'AI provider timed out.')
        self.assertNotIn('secret', str(response.data).lower())


class FirebaseThrottleTests(APITestCase):
    def test_per_user_throttle_uses_database_cache(self):
        call_command('createcachetable', 'medtime_ai_proxy_cache', verbosity=0)
        cache.clear()
        throttle = FirebaseUserRateThrottle()
        throttle.rate = '1/hour'
        throttle.num_requests = 1
        throttle.duration = 3600
        factory = RequestFactory()
        first_user = SimpleNamespace(is_authenticated=True, uid='user-throttle-1')
        second_user = SimpleNamespace(is_authenticated=True, uid='user-throttle-2')

        first_request = factory.get('/api/ai/explanation')
        first_request.user = first_user
        second_request = factory.get('/api/ai/explanation')
        second_request.user = second_user

        self.assertTrue(throttle.allow_request(first_request, None))
        self.assertFalse(throttle.allow_request(first_request, None))
        self.assertTrue(throttle.allow_request(second_request, None))
