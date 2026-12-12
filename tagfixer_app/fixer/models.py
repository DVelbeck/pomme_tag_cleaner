from django.db import models


class Track(models.Model):
    pid = models.CharField(max_length=32, unique=True)
    path = models.TextField(blank=True)
    playlist = models.TextField(blank=True, default="")
    removed_from_playlist = models.BooleanField(default=False)

    current = models.JSONField(default=dict)
    identity = models.JSONField(default=dict)
    embedded = models.JSONField(default=dict)

    fp = models.TextField(blank=True)
    fingerprint_duration = models.IntegerField(default=0)
    music_duration = models.IntegerField(default=0)
    file_duration = models.IntegerField(default=0)

    status = models.CharField(max_length=20, default="new")
    notes = models.JSONField(default=list)
    error = models.TextField(blank=True)


class Fingerprint(models.Model):
    pid = models.CharField(max_length=32, unique=True)
    path = models.TextField()
    size = models.BigIntegerField(default=0)
    mtime_ns = models.BigIntegerField(default=0)
    fp = models.TextField()
    duration = models.IntegerField(default=0)


class Candidate(models.Model):
    track = models.ForeignKey(
        Track,
        related_name="candidates",
        on_delete=models.CASCADE,
    )
    data = models.JSONField(default=dict)


class Change(models.Model):
    track = models.ForeignKey(
        Track,
        related_name="changes",
        on_delete=models.CASCADE,
    )
    old = models.JSONField()
    new = models.JSONField()
    at = models.DateTimeField(auto_now_add=True)
    reverted = models.BooleanField(default=False)
