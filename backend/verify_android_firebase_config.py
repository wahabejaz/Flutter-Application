import json
import re
import sys
from pathlib import Path


def verify(android_config: Path, firebase_options: Path, expected_application_id: str) -> None:
    configuration = json.loads(android_config.read_text(encoding='utf-8'))
    matching_clients = [
        client
        for client in configuration.get('client', [])
        if client.get('client_info', {}).get('android_client_info', {}).get('package_name')
        == expected_application_id
    ]
    if len(matching_clients) != 1:
        raise ValueError('google-services.json must contain exactly one client matching ANDROID_APPLICATION_ID.')

    google_app_id = matching_clients[0]['client_info'].get('mobilesdk_app_id')
    dart_source = firebase_options.read_text(encoding='utf-8')
    android_block = re.search(
        r'static\s+const\s+FirebaseOptions\s+android\s*=\s*FirebaseOptions\((.*?)\n\s*\);',
        dart_source,
        flags=re.DOTALL,
    )
    if not android_block:
        raise ValueError('Could not locate Android FirebaseOptions in lib/firebase_options.dart.')
    dart_app_id = re.search(r"appId:\s*'([^']+)'", android_block.group(1))
    if not dart_app_id or dart_app_id.group(1) != google_app_id:
        raise ValueError('Dart Firebase options and google-services.json must target the same Android Firebase app.')


if __name__ == '__main__':
    try:
        if len(sys.argv) != 2 or not sys.argv[1].strip():
            raise ValueError('Pass the configured Android application ID.')
        verify(
            Path('android/app/google-services.json'),
            Path('lib/firebase_options.dart'),
            sys.argv[1],
        )
    except (OSError, KeyError, ValueError, json.JSONDecodeError) as error:
        print(f'Firebase Android configuration check failed: {error}', file=sys.stderr)
        raise SystemExit(1) from error
    print('Firebase Android configuration matches the configured application ID.')
