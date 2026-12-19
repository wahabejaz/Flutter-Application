from django.urls import include, path

urlpatterns = [path('api/ai/', include('medtime_proxy.ai_proxy.urls'))]
