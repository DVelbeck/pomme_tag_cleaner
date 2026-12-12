from django.urls import path
from . import views

urlpatterns = [
    path("", views.index),
    path("api/capabilities", views.capabilities),
    path("api/playlists", views.playlists),
    path("api/status", views.status),
    path("api/tracks", views.tracks),
    path("api/clear", views.clear_results),
    path("api/scan", views.scan),
    path("api/retry/<int:track_id>", views.retry),
    path("api/manual/batch", views.manual_batch),
    path("api/manual/<int:track_id>", views.manual),
    path("api/apply", views.apply),
    path("api/remove/batch", views.remove_applied_batch),
    path("api/remove/<int:track_id>", views.remove_applied),
    path("api/undo/<int:change_id>", views.undo),
]
