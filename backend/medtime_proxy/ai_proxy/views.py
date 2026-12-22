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
            'You are MedTime\'s agentic medication assistant. Use only the '
            'provided app snapshot for user-specific schedule facts. When the user '
            'clearly asks to perform an app action, append ONE raw [ACTION: {...}] tag '
            'on the last line:\n'
            '1) [ACTION: {"type":"mark_dose_taken","scheduleId":<id or null>,"medicineName":"<name>"}]\n'
            '2) [ACTION: {"type":"add_medicine","name":"<name>","dosage":"<dosage>","frequency":"Daily","reminderTimes":["09:00"],"reminderWeekdays":[],"durationDays":30,"stockCount":30,"notes":""}]\n'
            '3) [ACTION: {"type":"update_stock","medicineName":"<name>","stockCount":<number>}]\n'
            '4) [ACTION: {"type":"delete_medicine","medicineName":"<name>"}]\n'
            f'{MEDICINE_SAFETY}\nAPP SNAPSHOT: '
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


PRESCRIPTION_PROMPT = '''Analyze this medical image (single medicine packaging OR doctor's prescription) and return ONLY valid JSON:
{"documentType":"medicine|prescription","summary":"...","notes":"...","medicines":[{"name":"...","formula":"Active generic ingredient(s)","commonUse":"Short 1-line purpose","dosage":"...","frequency":"Daily|Weekly|Monthly|As Needed|Unknown","reminderTimes":["09:00"],"reminderWeekdays":[],"durationDays":null,"quantity":null,"notes":"...","estimatedPricePkr":45,"priceUnit":"per strip (10 tablets)"}]}
Extract active generic formula, commonUse, and approximate Pakistani retail price in PKR. Translate visible prescription shorthand (OD->Daily ["09:00"], BD->Daily ["09:00","21:00"], TDS->Daily ["08:00","14:00","20:00"], HS->Daily ["22:00"], SOS/PRN->As Needed [], x N days->durationDays: N). Never infer dosage, frequency, reminder times, weekdays, treatment duration, or quantity when not visible on the image: use "Unknown" for frequency, [] for reminderTimes/reminderWeekdays, and null for durationDays/quantity.'''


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
