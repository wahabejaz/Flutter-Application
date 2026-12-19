from django.conf import settings
from django.db import transaction
from django.utils import timezone
from rest_framework.exceptions import Throttled

from .models import DailyAIUsage


def consume_daily_quota(firebase_uid: str) -> None:
    with transaction.atomic():
        usage, _ = DailyAIUsage.objects.select_for_update().get_or_create(
            firebase_uid=firebase_uid,
            day=timezone.localdate(),
        )
        if usage.request_count >= settings.AI_DAILY_QUOTA:
            raise Throttled(detail='Daily AI request quota reached.')
        usage.request_count += 1
        usage.save(update_fields=['request_count'])
