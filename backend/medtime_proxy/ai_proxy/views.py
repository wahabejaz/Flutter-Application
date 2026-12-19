import json

from rest_framework import status
from rest_framework.response import Response
from rest_framework.views import APIView

from .exceptions import AIProviderError
from .providers import analyze_prescription, chat
from .quotas import consume_daily_quota
from .serializers import AssistantSerializer, MedicineExplanationSerializer, PrescriptionSerializer

MEDICINE_SAFETY = (
    'Give general information only; do not diagnose or recommend starting, stopping, or '
    'changing treatment. Remind the user to verify advice with a licensed clinician or '
    'pharmacist. Do not invent references or certainty.'
)


class AIProxyView(APIView):
    def handle_provider_error(self, error):
        return Response({'detail': str(error)}, status=error.status_code)

    def consume_quota(self, request):
        consume_daily_quota(request.user.uid)


class ExplanationView(AIProxyView):
    def post(self, request):
        serializer = MedicineExplanationSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        self.consume_quota(request)
        values = serializer.validated_data
        prompt = (
            f"Explain common uses of {values['name']} ({values['dosage']}, "
            f"{values['frequency']}) in 2-3 concise sentences. {MEDICINE_SAFETY}"
        )
        try:
            reply = chat([{'role': 'user', 'content': prompt}], max_tokens=240)
        except AIProviderError as error:
            return self.handle_provider_error(error)
        return Response({'reply': reply}, status=status.HTTP_200_OK)


class AssistantView(AIProxyView):
    def post(self, request):
        serializer = AssistantSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        self.consume_quota(request)
        values = serializer.validated_data
        context = values['context']
        try:
            context_data = json.loads(context) if context else {}
        except json.JSONDecodeError:
            context_data = {'snapshot': context}
        system_prompt = (
            'You are an informational medication reminder assistant. Use only the '
            'provided app snapshot for user-specific schedule facts. If the user clearly '
            'asks to mark a dose taken, append [ACTION: {"type":"mark_dose_taken", '
            '"scheduleId": <id or null>, "medicineName":"<name or empty>"}] as the '
            f'last line. {MEDICINE_SAFETY}\nAPP SNAPSHOT: '
            + json.dumps(context_data, ensure_ascii=True)[:12000]
        )
        messages = [{'role': 'system', 'content': system_prompt}]
        messages.extend(values.get('history', [])[-10:])
        messages.append({'role': 'user', 'content': values['user_message']})
        try:
            reply = chat(messages, max_tokens=500)
        except AIProviderError as error:
            return self.handle_provider_error(error)
        return Response({'reply': reply}, status=status.HTTP_200_OK)


PRESCRIPTION_PROMPT = '''Analyze the prescription image and return only JSON:
{"summary":"...","notes":"...","medicines":[{"name":"...","dosage":"...","frequency":"Daily|Weekly|Monthly|As Needed|Unknown","reminderTimes":["08:00"],"reminderWeekdays":[1],"durationDays":null,"quantity":null,"notes":"...","estimatedPricePkr":0,"priceUnitLabel":"No verified price source"}]}
Extract only legible text. Never infer dosage, frequency, reminder times, weekdays, treatment duration, or quantity. Use valid 24-hour HH:mm values and ISO weekdays where Monday=1 through Sunday=7. If a value is absent or unreadable, use "Unknown" for frequency, [] for reminderTimes/reminderWeekdays, and null for durationDays/quantity. Never calculate quantity from duration or reminder frequency. Do not invent market prices: set estimatedPricePkr to 0 and label it "No verified price source" unless the image itself includes a price. The user must confirm every extracted value against the original prescription before use.'''


class PrescriptionView(AIProxyView):
    def post(self, request):
        serializer = PrescriptionSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        self.consume_quota(request)
        values = serializer.validated_data
        try:
            result = analyze_prescription(
                serializer.validated_image(), values['mime_type'], PRESCRIPTION_PROMPT
            )
        except AIProviderError as error:
            return self.handle_provider_error(error)
        return Response({'result': result}, status=status.HTTP_200_OK)
