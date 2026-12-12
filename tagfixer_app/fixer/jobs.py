from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
import threading

from django.db import close_old_connections, connections, transaction

from . import catalog, embedded, music, shazam
from .matching import (
    compatible,
    identity_variants,
    is_generic_artist,
    rank_key,
    reference_duration,
    sanitize_identity,
)
from .models import Candidate, Fingerprint, Track


ACTION_LOCK = threading.Lock()
STATE_LOCK = threading.Lock()
# SQLite permits only one writer. Keep audio and network work outside this lock.
SCAN_WRITE_LOCK = threading.Lock()
SCAN_WORKERS = 3

SOURCES = ("acoustid", "shazam", "tags", "discogs", "bandcamp", "itunes")
DEFAULT_ORDER = list(SOURCES)

STATE = {
    "running": False,
    "done": 0,
    "total": 0,
    "message": {"code": "idle"},
    "playlist": "",
    "track_id": None,
    "source": None,
    "order": list(DEFAULT_ORDER),
    "combine": False,
}


def snapshot():
    with STATE_LOCK:
        return dict(STATE)


def update(**values):
    with STATE_LOCK:
        STATE.update(values)


def message(code, **params):
    return {"code": code, **params}


def start(
    playlist=None,
    track_id=None,
    source=None,
    order=None,
    manual=None,
    combine=False,
    track_ids=None,
):
    ids = tuple(track_ids) if track_ids is not None else ((track_id,) if track_id is not None else ())

    with STATE_LOCK:
        if STATE["running"]:
            return False

        if not ids and not playlist:
            return False

        if playlist is not None:
            STATE["playlist"] = playlist

        if order:
            STATE["order"] = order

        STATE.update(
            running=True,
            done=0,
            total=len(ids),
            track_id=track_id,
            source=source,
            combine=bool(combine),
            message=message("starting"),
        )

    threading.Thread(
        target=run,
        args=(playlist, track_id, source, order, manual, combine),
        kwargs={"track_ids": ids},
        daemon=True,
    ).start()

    return True


def save_track(track, **kwargs):
    with SCAN_WRITE_LOCK:
        track.save(**kwargs)


def cached_fingerprint(track):
    stat = Path(track.path).stat()

    cached = Fingerprint.objects.filter(
        pid=track.pid,
        path=track.path,
        size=stat.st_size,
        mtime_ns=stat.st_mtime_ns,
    ).first()

    if cached:
        return cached.fp, cached.duration

    fp, duration = catalog.fingerprint(track.path)

    with SCAN_WRITE_LOCK:
        Fingerprint.objects.update_or_create(
            pid=track.pid,
            defaults={
                "path": track.path,
                "size": stat.st_size,
                "mtime_ns": stat.st_mtime_ns,
                "fp": fp,
                "duration": duration,
            },
        )

    return fp, duration


def save_candidates(track, candidates):
    unique = {}

    for candidate in candidates:
        key = (
            candidate["mbid"],
            candidate.get("release_mbid"),
            candidate.get("album"),
            candidate.get("year"),
            candidate.get("disc_number"),
            candidate.get("track_number"),
        )

        previous = unique.get(key)

        if (
            previous is None
            or candidate["score"] > previous["score"]
        ):
            unique[key] = candidate

    rows = sorted(
        unique.values(),
        key=lambda candidate: rank_key(track, candidate),
    )[:12]

    with SCAN_WRITE_LOCK, transaction.atomic():
        track.candidates.all().delete()

        Candidate.objects.bulk_create([
            Candidate(track=track, data=candidate)
            for candidate in rows
        ])

    return rows


# ─── Sources ─────────────────────────────────────────────────────────────────

def _acoustid_raw(track, label, progress, note):
    """Empreinte + requête AcoustID (une seule fois par morceau)."""
    if not track.path or not Path(track.path).is_file():
        note("no_local_file")
        return []

    try:
        progress("fingerprinting", label=label)

        track.fp, track.fingerprint_duration = cached_fingerprint(track)
        save_track(track, update_fields=["fp", "fingerprint_duration"])

        progress("acoustid_lookup", label=label)

        raw = catalog.acoustid_lookup(
            track.fp, track.fingerprint_duration
        )

    except Exception as exc:
        note("acoustid_failed", detail=str(exc))
        return []

    note("acoustid_results", count=len(raw))
    return raw


def _run_acoustid(track, identity, label, progress, note, cache):
    if "acoustid" not in cache:
        cache["acoustid"] = _acoustid_raw(track, label, progress, note)

    accepted = []

    for candidate in cache["acoustid"]:
        ok, details = compatible(identity, candidate)

        if ok:
            accepted.append({**candidate, **details})

    rejected = len(cache["acoustid"]) - len(accepted)

    if rejected:
        note("identity_rejected", count=rejected)

    return accepted


def _fingerprint_fallback(track, raw):
    """
    Dernier recours : l'empreinte audio est très sûre et la durée
    cohérente, mais le texte des tags ne correspond pas. La proposition
    est conservée, marquée « à vérifier » (jamais « prête »).
    """
    reference, _ = reference_duration(track)
    rows = []

    for candidate in raw:
        if candidate.get("score", 0) < .92:
            continue

        duration = candidate.get("duration", 0)

        if reference and duration and abs(reference - duration) > 3:
            continue

        rows.append({
            **candidate,
            "identity_mismatch": True,
            "artist_review": True,
            "version_review": False,
        })

    return rows[:3]


def _shazam_audio(track, label, progress, note):
    """Reconnaissance audio Shazam (une seule fois par morceau)."""
    if not track.path or not Path(track.path).is_file():
        note("no_local_file")
        return None

    try:
        progress("shazam_listen", label=label)

        item = shazam.recognize(
            track.path,
            duration=reference_duration(track)[0],
            progress=progress,
        )

    except Exception as exc:
        note("shazam_failed", detail=str(exc))
        return None

    if not item or not item.get("name"):
        note("shazam_no_match")
        return None

    note(
        "shazam_recognized",
        label=f"{item['artist']} – {item['name']}",
    )

    return item


def _run_shazam(track, identity, label, progress, note, cache):
    """
    1. reconnaissance audio (indépendante des tags) ;
    2. à défaut, recherche texte, puis titres de l'artiste.
    """
    if not shazam.available():
        note("shazam_unavailable")
        return []

    if "shazam" not in cache:
        cache["shazam"] = _shazam_audio(
            track, label, progress, note
        )

    item = cache["shazam"]

    if item:
        try:
            progress(
                "shazam_details",
                label=f"{item['artist']} – {item['name']}",
            )

            rows = catalog.shazam_candidates(
                item, identity, progress=progress, via="audio"
            )

            if rows:
                return rows

        except Exception as exc:
            note("shazam_failed", detail=str(exc))

    if is_generic_artist(identity.get("artist")):
        note("generic_artist", source="shazam")
        return []

    progress("shazam_search", label=label)

    try:
        rows = catalog.shazam_search(identity, progress=progress)
        note("shazam_results", count=len(rows))
        return rows

    except Exception as exc:
        note("shazam_failed", detail=str(exc))
        return []


def _run_tags(identity, label, progress, note):
    progress("tag_search", label=label)

    try:
        found = catalog.search_tags(identity, progress=progress)
        note("tag_results", count=len(found))
        return found
    except Exception as exc:
        note("tag_search_failed", detail=str(exc))
        return []


def _run_discogs(identity, label, progress, note):
    progress("discogs_search", label=label)

    try:
        found = catalog.discogs_search(identity, progress=progress)
        note("discogs_results", count=len(found))
        return found
    except Exception as exc:
        note("discogs_failed", detail=str(exc))
        return []

def _run_bandcamp(identity, label, progress, note, tag=None):
    from . import bandcamp_source

    if not bandcamp_source.available():
        note("bandcamp_unavailable")
        return []

    progress("bandcamp_search", label=label)

    try:
        found = catalog.bandcamp_search(
            identity, progress=progress, tag=tag
        )
        note("bandcamp_results", count=len(found))
        return found
    except Exception as exc:
        note("bandcamp_failed", detail=str(exc))
        return []


def _run_itunes(identity, label, progress, note, tag=None):
    progress("itunes_search", label=label)

    try:
        found = catalog.itunes_search(
            identity, progress=progress, tag=tag
        )
        note("itunes_results", count=len(found))
        return found
    except Exception as exc:
        note("itunes_failed", detail=str(exc))
        return []

def search_sources(
    track, identity, sources, label, progress, note, cache,
    combine=False,
):
    """
    Parcourt les sources dans l'ordre.
    combine=False : s'arrête au premier résultat.
    combine=True  : interroge toutes les sources et fusionne.
    """
    generic = is_generic_artist(identity.get("artist"))
    collected = []

    for src in sources:
        # MusicBrainz exige un artiste ; Discogs peut chercher
        # par album + titre quand l'album est connu.
        if (
            (src == "tags" and generic)
            or (src == "discogs" and generic and not identity.get("album"))
        ):
            note("generic_artist", source=src)
            continue

        if src == "acoustid":
            found = _run_acoustid(
                track, identity, label, progress, note, cache
            )
            if found:
                note("acoustid_accepted", count=len(found))
        elif src == "shazam":
            found = _run_shazam(
                track, identity, label, progress, note, cache
            )
        elif src == "bandcamp":
            found = _run_bandcamp(identity, label, progress, note)
        elif src == "itunes":
            found = _run_itunes(identity, label, progress, note)
        elif src == "tags":
            found = _run_tags(identity, label, progress, note)
        elif src == "discogs":
            found = _run_discogs(identity, label, progress, note)
        else:
            continue

        if found:
            limited = found[:8] if src == "shazam" else found[:4]

            if not combine:
                return limited

            collected.extend(limited)

    return collected


def _enrich_candidates(identity, found, progress, note):
    """Complète les candidats MusicBrainz/AcoustID avec les éditions."""
    rows = []
    enrichment_failed = False

    for candidate in found:
        # Discogs et Shazam fournissent déjà album, année, etc.
        # Bandcamp et iTunes fournissent déjà les métadonnées
        if candidate.get("source") in ("discogs", "shazam", "bandcamp", "itunes"):
            rows.append(candidate)
            continue

        basic = catalog.basic_candidates(candidate, identity)

        if enrichment_failed:
            rows.extend(basic)
            continue

        try:
            progress("enrichment", label=(
                f"{identity['artist']} – {identity['name']}"
            ))

            enriched = catalog.enrich(
                candidate,
                identity,
                progress=progress,
            )

            rows.extend(enriched or basic)

        except Exception as exc:
            rows.extend(basic)
            enrichment_failed = True
            note("enrichment_failed", detail=str(exc))

    return rows


def _process_manual(track, ref, progress, note):
    """Résout une référence sans confondre échec réseau et absence de résultat."""
    progress("manual_lookup", ref=ref)
    try:
        rows = catalog.manual_candidates(ref, track.identity, progress=progress)
    except Exception as exc:
        note("manual_failed", detail=str(exc))
        track.status = "review" if track.candidates.exists() else "error"
        track.error = str(exc)
        save_track(track)
        return

    if rows:
        save_candidates(track, rows)
        note("manual_found", count=len(rows))
        track.status = "review"
    else:
        note("manual_no_match")
        track.status = "review" if track.candidates.exists() else "nomatch"
    track.error = ""
    save_track(track)


def process(
    track, retry=False, source=None, order=None, manual=None,
    combine=False,
):
    """
    source: None (use order), "acoustid", "shazam", "tags", or "discogs"
    order: list like ["acoustid", "shazam", "tags", "discogs"]
    manual: lien ou identifiant fourni par l'utilisateur
    combine: interroge toutes les sources au lieu de s'arrêter à la 1re
    """
    notes = []

    def note(code, **params):
        notes.append(message(code, **params))
        track.notes = list(notes)
        save_track(track, update_fields=["notes"])

    def progress(code, **params):
        update(
            message=message(code, **params),
            track_id=track.id,
        )

    track.status = "processing"
    track.error = ""
    track.notes = []
    save_track(track)

    if retry:
        try:
            track.current = music.read_tags(track.pid)
        except Exception as exc:
            note("music_read_failed", detail=str(exc))

    try:
        tags, track.file_duration = embedded.read(track.path)
    except Exception as exc:
        tags = {}
        note("file_read_failed", detail=str(exc))

    track.embedded = tags

    track.identity = {
        key: tags.get(key) or track.current.get(key, "")
        for key in music.FIELDS
    }

    # Corrige les tags mal formatés (artiste + titre concaténés,
    # "Various Artists", guillemets, numéros de piste…)
    if sanitize_identity(track.identity):
        note("tags_sanitized")

    save_track(track)

    if manual:
        _process_manual(track, manual, progress, note)
        return

    if not track.identity["name"]:
        track.status = (
            "review" if track.candidates.exists() else "nomatch"
        )
        note("identity_required")
        save_track(track)
        return

    if source:
        sources = [source]
        combine = False
    else:
        sources = order or DEFAULT_ORDER

    variants = identity_variants(track.identity)
    cache = {}
    all_found = []
    used = variants[0]

    for index, identity in enumerate(variants):
        label = f"{identity['artist']} – {identity['name']}"

        if index:
            note("identity_alternative", label=label)

        all_found = search_sources(
            track, identity, sources, label, progress, note, cache,
            combine=combine,
        )

        if all_found:
            used = identity
            break

    if combine and all_found:
        note("combined", count=len(all_found))

    # Dernier recours : empreinte très sûre malgré des tags différents
    if (
        not all_found
        and "acoustid" in sources
        and cache.get("acoustid")
    ):
        all_found = _fingerprint_fallback(track, cache["acoustid"])

        if all_found:
            note("fingerprint_only", count=len(all_found))

    track.identity = used

    rows = _enrich_candidates(used, all_found, progress, note)

    if rows:
        rows = save_candidates(track, rows)

        top_source = rows[0].get("source", "")
        if top_source == "acoustid":
            track.status = "matched"
        elif top_source == "discogs":
            track.status = "discogsmatched"
        elif top_source == "shazam":
            track.status = "shazammatched"
        elif top_source == "bandcamp":
            track.status = "bandcampmatched"
        elif top_source == "itunes":
            track.status = "itunesmatched"
        else:
            track.status = "tagmatched"
        track.error = ""

    else:
        track.status = (
            "review" if track.candidates.exists() else "nomatch"
        )
        track.error = ""

        if track.candidates.exists():
            note("previous_unconfirmed")

    track.notes = notes
    save_track(track)


def process_track(track, **options):
    try:
        process(track, **options)
    except Exception as exc:
        track.status = "review" if track.candidates.exists() else "error"
        track.error = str(exc)
        save_track(track)
    finally:
        connections.close_all()


def run(
    playlist, track_id, source=None, order=None, manual=None,
    combine=False, *, track_ids=None,
):
    close_old_connections()

    try:
        ids = track_ids if track_ids is not None else ((track_id,) if track_id is not None else ())
        if ids:
            tracks = Track.objects.in_bulk(ids)
            todo = [tracks[pk] for pk in ids]
            catalog.clear_search_cache()

        else:
            update(message=message("reading_playlist"))

            rows = music.read_playlist(playlist)

            with transaction.atomic():
                Track.objects.all().delete()

                for row in rows:
                    Track.objects.update_or_create(
                        pid=row["pid"],
                        defaults={**row, "playlist": playlist},
                    )

            todo = list(Track.objects.order_by("id"))

        update(total=len(todo))

        options = {
            "retry": bool(ids),
            "source": source,
            "order": order,
            "manual": manual,
            "combine": combine,
        }

        if ids and len(todo) == 1:
            process_track(todo[0], **options)
            update(done=1)
        else:
            with ThreadPoolExecutor(max_workers=SCAN_WORKERS) as workers:
                futures = [workers.submit(process_track, track, **options) for track in todo]

                for done, future in enumerate(as_completed(futures), 1):
                    future.result()
                    update(done=done)

        update(
            message=message(
                "retry_complete"
                if ids
                else "scan_complete"
            )
        )

    except Exception as exc:
        update(
            message=message(
                "job_failed",
                detail=str(exc),
            )
        )

    finally:
        update(running=False, track_id=None, source=None)
        close_old_connections()
