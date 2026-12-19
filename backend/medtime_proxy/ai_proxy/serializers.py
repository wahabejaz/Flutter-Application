import base64
import binascii

from django.conf import settings
from rest_framework import serializers


class MedicineExplanationSerializer(serializers.Serializer):
    name = serializers.CharField(max_length=120, trim_whitespace=True)
    dosage = serializers.CharField(max_length=120, trim_whitespace=True)
    frequency = serializers.CharField(max_length=120, trim_whitespace=True)


class ChatMessageSerializer(serializers.Serializer):
    role = serializers.ChoiceField(choices=('user', 'assistant'))
    content = serializers.CharField(max_length=2000, allow_blank=False)


class AssistantSerializer(serializers.Serializer):
    user_message = serializers.CharField(max_length=2000, trim_whitespace=True)
    context = serializers.CharField(max_length=12000, allow_blank=True)
    history = ChatMessageSerializer(many=True, required=False, max_length=10)


class PrescriptionSerializer(serializers.Serializer):
    image_base64 = serializers.CharField(max_length=10 * 1024 * 1024)
    mime_type = serializers.ChoiceField(choices=('image/jpeg', 'image/png', 'image/webp'))

    def validate_image_base64(self, value):
        try:
            image = base64.b64decode(value, validate=True)
        except (binascii.Error, ValueError) as error:
            raise serializers.ValidationError('Image data is not valid base64.') from error
        if not image:
            raise serializers.ValidationError('Image must not be empty.')
        if len(image) > settings.AI_MAX_IMAGE_BYTES:
            raise serializers.ValidationError('Image exceeds the maximum supported size.')
        return value

    def validated_image(self):
        return base64.b64decode(self.validated_data['image_base64'], validate=True)
