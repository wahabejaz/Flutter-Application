from django.urls import path

from .views import AssistantView, ExplanationView, PrescriptionView

urlpatterns = [
    path('explanation', ExplanationView.as_view(), name='ai-explanation'),
    path('assistant', AssistantView.as_view(), name='ai-assistant'),
    path('prescription', PrescriptionView.as_view(), name='ai-prescription'),
]
