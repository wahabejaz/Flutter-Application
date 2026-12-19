from django.db import models


class DailyAIUsage(models.Model):
    firebase_uid = models.CharField(max_length=128)
    day = models.DateField()
    request_count = models.PositiveIntegerField(default=0)

    class Meta:
        constraints = [
            models.UniqueConstraint(
                fields=('firebase_uid', 'day'),
                name='unique_ai_usage_per_user_day',
            ),
        ]
