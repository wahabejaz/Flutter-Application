import json
import tempfile
import unittest
from pathlib import Path

from backend.verify_android_firebase_config import verify


class FirebaseConfigurationTests(unittest.TestCase):
    def test_requires_matching_package_and_firebase_app_id(self):
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            config_path = root / 'google-services.json'
            options_path = root / 'firebase_options.dart'
            app_id = '1:123:android:sample'
            config_path.write_text(json.dumps({
                'client': [{
                    'client_info': {
                        'mobilesdk_app_id': app_id,
                        'android_client_info': {'package_name': 'test.medicine.app'},
                    },
                }],
            }), encoding='utf-8')
            options_path.write_text(
                "static const FirebaseOptions android = FirebaseOptions(\n"
                f"  appId: '{app_id}',\n);\n",
                encoding='utf-8',
            )

            verify(config_path, options_path, 'test.medicine.app')
            with self.assertRaisesRegex(ValueError, 'exactly one client'):
                verify(config_path, options_path, 'other.medicine.app')
            options_path.write_text(
                "static const FirebaseOptions android = FirebaseOptions(\n"
                "  appId: '1:123:android:other',\n);\n",
                encoding='utf-8',
            )
            with self.assertRaisesRegex(ValueError, 'same Android Firebase app'):
                verify(config_path, options_path, 'test.medicine.app')


if __name__ == '__main__':
    unittest.main()
