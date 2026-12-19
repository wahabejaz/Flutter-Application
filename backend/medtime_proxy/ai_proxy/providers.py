import base64

import requests
from django.conf import settings

from .exceptions import AIProviderError

VISION_MODELS = (
    'nvidia/nemotron-3.5-super-vl:free',
    'google/gemma-4-31b-it:free',
    'openrouter/free',
)


def _request_openrouter(messages, *, model, max_tokens):
    if not settings.OPENROUTER_API_KEY:
        raise AIProviderError('AI service is not configured.', status_code=503)
    try:
        response = requests.post(
            settings.OPENROUTER_BASE_URL,
            headers={
                'Authorization': f'Bearer {settings.OPENROUTER_API_KEY}',
                'Content-Type': 'application/json',
            },
            json={'model': model, 'messages': messages, 'temperature': 0.3, 'max_tokens': max_tokens},
            timeout=(4, 35),
        )
    except requests.Timeout as error:
        raise AIProviderError('AI provider timed out.', status_code=504) from error
    except requests.RequestException as error:
        raise AIProviderError('AI provider is temporarily unavailable.') from error
    if response.status_code == 429:
        raise AIProviderError('AI provider is rate limiting requests.', status_code=429)
    if response.status_code >= 500:
        raise AIProviderError('AI provider is temporarily unavailable.')
    if response.status_code != 200:
        raise AIProviderError('AI provider rejected the request.')
    try:
        content = response.json()['choices'][0]['message']['content']
    except (ValueError, KeyError, IndexError, TypeError) as error:
        raise AIProviderError('AI provider returned an invalid response.') from error
    if isinstance(content, list):
        content = ''.join(part.get('text', '') for part in content if isinstance(part, dict))
    if not isinstance(content, str) or not content.strip():
        raise AIProviderError('AI provider returned an empty response.')
    return content.strip()


def chat(messages, *, max_tokens):
    return _request_openrouter(messages, model=settings.OPENROUTER_CHAT_MODEL, max_tokens=max_tokens)


def _openrouter_vision(image_bytes, mime_type, prompt):
    data_uri = f'data:{mime_type};base64,{base64.b64encode(image_bytes).decode("ascii")}'
    message = {
        'role': 'user',
        'content': [
            {'type': 'text', 'text': prompt},
            {'type': 'image_url', 'image_url': {'url': data_uri}},
        ],
    }
    last_error = None
    for model in VISION_MODELS:
        try:
            return _request_openrouter([message], model=model, max_tokens=1200)
        except AIProviderError as error:
            last_error = error
            if error.status_code in (429, 504):
                break
    raise last_error or AIProviderError('No vision provider is configured.', status_code=503)


def _gemini_vision(image_bytes, mime_type, prompt):
    if not settings.GEMINI_API_KEY:
        raise AIProviderError('Gemini fallback is not configured.', status_code=503)
    url = (
        'https://generativelanguage.googleapis.com/v1beta/models/'
        f'{settings.GEMINI_VISION_MODEL}:generateContent'
    )
    try:
        response = requests.post(
            url,
            headers={'x-goog-api-key': settings.GEMINI_API_KEY, 'Content-Type': 'application/json'},
            json={'contents': [{'parts': [
                {'text': prompt},
                {'inline_data': {'mime_type': mime_type, 'data': base64.b64encode(image_bytes).decode('ascii')}},
            ]}]},
            timeout=(4, 45),
        )
    except requests.Timeout as error:
        raise AIProviderError('Gemini provider timed out.', status_code=504) from error
    except requests.RequestException as error:
        raise AIProviderError('Gemini provider is temporarily unavailable.') from error
    if response.status_code == 429:
        raise AIProviderError('Gemini provider is rate limiting requests.', status_code=429)
    if response.status_code != 200:
        raise AIProviderError('Gemini provider rejected the request.')
    try:
        text = response.json()['candidates'][0]['content']['parts'][0]['text']
    except (ValueError, KeyError, IndexError, TypeError) as error:
        raise AIProviderError('Gemini provider returned an invalid response.') from error
    if not isinstance(text, str) or not text.strip():
        raise AIProviderError('Gemini provider returned an empty response.')
    return text.strip()


def analyze_prescription(image_bytes, mime_type, prompt):
    try:
        return _openrouter_vision(image_bytes, mime_type, prompt)
    except AIProviderError as openrouter_error:
        if not settings.GEMINI_API_KEY:
            raise openrouter_error
        return _gemini_vision(image_bytes, mime_type, prompt)
