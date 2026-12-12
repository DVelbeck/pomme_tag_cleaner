import json
import shutil

from django.http import JsonResponse
from django.shortcuts import get_object_or_404, render
from django.views.decorators.csrf import ensure_csrf_cookie
from django.views.decorators.http import require_POST

from . import artwork, bandcamp_source, catalog, jobs, music, shazam
from .matching import norm, rank_key, reference_duration
from .models import Candidate, Change, Track


def payload(request):
    return json.loads(request.body or b"{}")


def api_error(code, status=409, detail=""):
    return JsonResponse(
        {
            "error": code,
            "detail": detail,
        },
        status=status,
    )


def clean_order(value):
    order = []

    for item in value if isinstance(value, list) else []:
        if item in jobs.SOURCES and item not in order:
            order.append(item)

    return order


def proposal(candidate, old):
    new = {}

    for field in music.FIELDS:
        value = candidate.get(field, "")

        if field in ("year", "disc_number", "track_number"):
            if value:
                new[field] = str(value)
            else:
                if (
                    candidate.get("album")
                    and norm(candidate["album"]) != norm(old.get("album"))
                ):
                    new[field] = ""
                else:
                    new[field] = str(old.get(field, ""))
        else:
            if value:
                new[field] = str(value)
            else:
                new[field] = str(old.get(field, ""))

    return new


@ensure_csrf_cookie
def index(request):
    return render(request, "fixer/index.html")


def capabilities(request):
    return JsonResponse({
        "shazam": shazam.available(),
        "ffmpeg": shazam.ffmpeg_path() is not None,
        "fpcalc": shutil.which("fpcalc") is not None,
        "bandcamp": bandcamp_source.available(),
    })


def playlists(request):
    try:
        return JsonResponse({
            "playlists": music.list_playlists()
        })

    except Exception as exc:
        return api_error(
            "playlist_read_error",
            status=500,
            detail=str(exc),
        )


def status(request):
    return JsonResponse(jobs.snapshot())


@require_POST
def clear_results(request):
    with jobs.ACTION_LOCK:
        if jobs.snapshot()["running"]:
            return api_error("wait_processing")

        Track.objects.all().delete()
        jobs.update(
            done=0,
            total=0,
            message=jobs.message("idle"),
            playlist="",
            track_id=None,
            source=None,
        )
        return JsonResponse({"ok": True})


@require_POST
def scan(request):
    with jobs.ACTION_LOCK:
        body = payload(request)
        started = jobs.start(
            playlist=body.get("playlist", "").strip(),
            order=clean_order(body.get("order")) or None,
            combine=bool(body.get("combine")),
        )

    return JsonResponse({"started": started})


@require_POST
def retry(request, track_id):
    with jobs.ACTION_LOCK:
        track = get_object_or_404(Track, id=track_id)

        if track.status == "applied":
            return api_error("undo_before_retry")

        body = payload(request)
        source = body.get("source")

        if source not in jobs.SOURCES:
            source = None

        started = jobs.start(track_id=track.id, source=source)

    return JsonResponse({"started": started})


@require_POST
def manual(request, track_id):
    with jobs.ACTION_LOCK:
        track = get_object_or_404(Track, id=track_id)

        if track.status == "applied":
            return api_error("undo_before_retry")

        ref = str(payload(request).get("ref", "")).strip()

        if not catalog.parse_reference(ref):
            return api_error("invalid_reference", status=400)

        started = jobs.start(track_id=track.id, manual=ref)

    return JsonResponse({"started": started})


@require_POST
def manual_batch(request):
    body = payload(request)
    ids = body.get("track_ids")
    ref = str(body.get("ref", "")).strip()

    if not isinstance(ids, list) or not ids or any(
        type(pk) is not int or not 0 < pk < 2**63 for pk in ids
    ):
        return api_error("invalid_track_selection", status=400)

    ids = list(dict.fromkeys(ids))

    if not catalog.parse_reference(ref):
        return api_error("invalid_reference", status=400)

    with jobs.ACTION_LOCK:
        tracks = Track.objects.filter(pk__in=ids, removed_from_playlist=False)
        if tracks.count() != len(ids):
            return api_error("invalid_track_selection", status=400)
        if tracks.filter(status="applied").exists():
            return api_error("undo_before_retry")

        started = jobs.start(track_ids=ids, manual=ref)

    return JsonResponse({"started": started})


def tracks(request):
    result = []

    for track in Track.objects.prefetch_related(
        "candidates", "changes"
    ).filter(removed_from_playlist=False).order_by("id"):
        reference, source = reference_duration(track)

        candidates = sorted(
            track.candidates.all(),
            key=lambda item: rank_key(track, item.data),
        )

        top = candidates[0].data if candidates else None

        ready = bool(
            top
            and track.status in (
                "matched", "discogsmatched",
                "bandcampmatched", "itunesmatched",
            )
            and (
                (top["source"] == "acoustid" and top["score"] >= .90)
                or top["source"] in ("discogs", "bandcamp", "itunes")
            )
            and reference
            and top.get("duration")
            and abs(top["duration"] - reference) <= 3
            and not top.get("version_review")
            and not top.get("artist_review")
            and not top.get("edition_review")
            and len({
                c.data["mbid"] for c in candidates
            }) == 1
            and (
                len(candidates) == 1
                or (
                    top.get("album_matches")
                    and sum(
                        bool(c.data.get("album_matches"))
                        for c in candidates
                    ) == 1
                )
            )
        )

        rows = []

        for item in candidates:
            candidate = item.data

            diff = (
                abs(candidate["duration"] - reference)
                if reference and candidate.get("duration")
                else None
            )

            rows.append({
                **candidate,
                "id": item.id,
                "diff": diff,
                "preview": proposal(candidate, track.current),
                "artwork_url": artwork.source(candidate),
            })

        changes = sorted(
            (
                change
                for change in track.changes.all()
                if not change.reverted
            ),
            key=lambda change: change.id,
            reverse=True,
        )

        result.append({
            "id": track.id,
            "status": track.status,
            "playlist": track.playlist,
            "error": track.error,
            "notes": track.notes,
            "identity": track.identity,
            "cur": track.current,
            "duration": reference,
            "duration_source": source,
            "candidates": rows,
            "ready": ready,
            "change_id": (
                changes[0].id if changes else None
            ),
        })

    return JsonResponse({"tracks": result})


def remove_track_from_playlist(track, playlist):
    music.remove_from_playlist(playlist, track.pid)
    track.playlist = playlist
    track.removed_from_playlist = True
    track.save(update_fields=["playlist", "removed_from_playlist"])


def remove_applied_track(track, legacy_playlist):
    if track.status != "applied":
        return {"error": "apply_before_removal"}
    if track.removed_from_playlist:
        return {"ok": True}

    playlist = track.playlist
    if not playlist:
        if not isinstance(legacy_playlist, str) or not legacy_playlist.strip():
            return {"error": "missing_removal_playlist"}
        playlist = legacy_playlist
        try:
            rows = music.read_playlist(playlist)
        except Exception as exc:
            return {"error": "playlist_read_error", "detail": str(exc)}
        if not any(row["pid"] == track.pid for row in rows):
            return {"error": "track_missing_from_playlist"}

    try:
        remove_track_from_playlist(track, playlist)
    except Exception as exc:
        return {"error": "removalFailed", "detail": str(exc)}

    return {"ok": True}


@require_POST
def remove_applied(request, track_id):
    with jobs.ACTION_LOCK:
        if jobs.snapshot()["running"]:
            return api_error("wait_processing")

        track = get_object_or_404(Track, pk=track_id)
        result = remove_applied_track(track, payload(request).get("legacy_playlist"))
        if "error" in result:
            return api_error(
                result["error"],
                status=400 if result["error"] == "missing_removal_playlist" else 409,
                detail=result.get("detail", ""),
            )
        return JsonResponse(result)


@require_POST
def remove_applied_batch(request):
    body = payload(request)
    ids = body.get("track_ids")
    if not isinstance(ids, list) or not ids or any(
        type(pk) is not int or not 0 < pk < 2**63 for pk in ids
    ):
        return api_error("invalid_track_selection", status=400)

    ids = list(dict.fromkeys(ids))
    with jobs.ACTION_LOCK:
        if jobs.snapshot()["running"]:
            return api_error("wait_processing")

        tracks = Track.objects.in_bulk(ids)
        if len(tracks) != len(ids):
            return api_error("invalid_track_selection", status=400)
        if any(track.status != "applied" for track in tracks.values()):
            return api_error("apply_before_removal")

        legacy_playlist = body.get("legacy_playlist")
        return JsonResponse({
            "results": [
                {"id": pk, **remove_applied_track(tracks[pk], legacy_playlist)}
                for pk in ids
            ],
        })


@require_POST
def apply(request):
    with jobs.ACTION_LOCK:
        if jobs.snapshot()["running"]:
            return api_error("wait_processing")

        body = payload(request)
        results = []
        remove = bool(body.get("remove_from_playlist"))
        legacy_playlist = body.get("legacy_playlist")
        legacy_members = None
        legacy_error = None

        for item in body.get("items", []):
            change = None

            try:
                track = Track.objects.get(id=item["track_id"])

                candidate = Candidate.objects.get(
                    id=item["candidate_id"],
                    track=track,
                )

                if track.status == "applied":
                    results.append({
                        "id": track.id,
                        "ok": False,
                        "error": "already_applied",
                    })
                    continue

                playlist = track.playlist
                if remove and not playlist:
                    if not isinstance(legacy_playlist, str) or not legacy_playlist.strip():
                        results.append({
                            "id": track.id,
                            "ok": False,
                            "error": "missing_removal_playlist",
                        })
                        continue

                    if legacy_members is None and legacy_error is None:
                        try:
                            legacy_members = {
                                row["pid"] for row in music.read_playlist(legacy_playlist)
                            }
                        except Exception as exc:
                            legacy_error = str(exc) or type(exc).__name__

                    if legacy_error is not None:
                        results.append({
                            "id": track.id,
                            "ok": False,
                            "error": "playlist_read_error",
                            "detail": legacy_error,
                        })
                        continue

                    if track.pid not in legacy_members:
                        results.append({
                            "id": track.id,
                            "ok": False,
                            "error": "track_missing_from_playlist",
                        })
                        continue

                    playlist = legacy_playlist

                old = music.read_tags(track.pid)

                if item.get("expected_current") != old:
                    track.current = old
                    track.save(update_fields=["current"])
                    results.append({
                        "id": track.id,
                        "ok": False,
                        "error": "tags_changed",
                    })
                    continue

                new = proposal(candidate.data, old)

                if item.get("approved_new") != new:
                    results.append({
                        "id": track.id,
                        "ok": False,
                        "error": "proposal_changed",
                    })
                    continue

                cover_data = None
                cover_error = ""
                cover_unavailable = False
                saved_old = dict(old)
                if item.get("update_artwork"):
                    cover_url = artwork.source(candidate.data)
                    if not cover_url or item.get("artwork_url") != cover_url:
                        raise ValueError("Artwork source changed. Reopen the preview.")
                    try:
                        cover_data = artwork.download(cover_url)
                        if cover_data is None:
                            cover_unavailable = True
                        else:
                            track.path = music.file_path(track.pid)
                            saved_old["_artwork"] = {
                                "path": track.path,
                                "state": artwork.snapshot(track.path),
                            }
                    except Exception as exc:
                        cover_data = None
                        cover_error = str(exc)

                change = Change.objects.create(
                    track=track,
                    old=saved_old,
                    new=new,
                )

                music.write_tags(track.pid, new)
                row = {"id": track.id, "ok": True}
                if cover_unavailable:
                    row["artwork_unavailable"] = True
                if cover_data is not None:
                    try:
                        track.path = music.file_path(track.pid)
                        artwork.write(track.path, cover_data, saved_old["_artwork"]["state"])
                    except Exception as exc:
                        cover_error = str(exc)
                if cover_error:
                    row["artwork_error"] = cover_error

                track.current = new
                track.status = "applied"
                track.save()

                if remove:
                    try:
                        remove_track_from_playlist(track, playlist)
                    except Exception as exc:
                        row["remove_error"] = str(exc)

                results.append(row)

            except Exception as exc:
                results.append({
                    "id": item.get("track_id"),
                    "ok": False,
                    "error": "apply_failed",
                    "detail": str(exc),
                    "change_id": (
                        change.id if change else None
                    ),
                })

        return JsonResponse({"results": results})


@require_POST
def undo(request, change_id):
    with jobs.ACTION_LOCK:
        if jobs.snapshot()["running"]:
            return api_error("wait_processing")

        change = get_object_or_404(Change, id=change_id)

        if change.reverted:
            return JsonResponse({"ok": True})

        if Change.objects.filter(
            track=change.track,
            reverted=False,
            id__gt=change.id,
        ).exists():
            return api_error("undo_latest_first")

        try:
            old = {key: value for key, value in change.old.items() if key != "_artwork"}
            music.write_tags(change.track.pid, old)
            if "_artwork" in change.old:
                backup = change.old["_artwork"]
                change.track.path = music.file_path(change.track.pid)
                artwork.restore(change.track.path, backup["state"])

            change.track.current = old
            change.track.status = "review"
            change.track.save()

            change.reverted = True
            change.save()

            return JsonResponse({"ok": True})

        except Exception as exc:
            return api_error(
                "undo_failed",
                status=500,
                detail=str(exc),
            )
