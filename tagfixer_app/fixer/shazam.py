"""
Enveloppe synchrone autour de ShazamIO (librairie asynchrone, non
officielle). Ce module n'importe rien d'autre de l'application.

Fonctions ShazamIO utilisées :
  recognize         reconnaissance audio (sur plusieurs extraits)
  track_about       détails d'une piste (album, année, ISRC…)
  search_track      recherche texte de pistes
  search_artist     recherche texte d'artistes
  artist_top_tracks titres principaux d'un artiste
"""
import asyncio
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
from pathlib import Path

try:
    from shazamio import Shazam
except Exception:  # librairie absente ou incompatible
    Shazam = None


LOCK = threading.Lock()
LAST = 0.0
INTERVAL = 1.5   # secondes entre deux appels (API non officielle)
TIMEOUT = 60
SEGMENT = 12     # durée d'un extrait envoyé à Shazam (secondes)

YEAR = re.compile(r"(?:19|20)\d{2}")


def available():
    return Shazam is not None


def ffmpeg_path():
    found = shutil.which("ffmpeg")

    if found:
        return found

    for candidate in (
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
    ):
        if os.access(candidate, os.X_OK):
            return candidate

    return None


def _client():
    language = (
        os.environ.get("SHAZAM_LANGUAGE", "en-US").strip() or "en-US"
    )

    try:
        return Shazam(language=language)
    except TypeError:
        return Shazam()


def _call(factory):
    """Exécute une coroutine ShazamIO depuis du code synchrone."""
    global LAST

    if Shazam is None:
        raise RuntimeError("ShazamIO is not installed")

    with LOCK:
        wait = INTERVAL - (time.monotonic() - LAST)

        if wait > 0:
            time.sleep(wait)

        async def main():
            return await asyncio.wait_for(factory(_client()), TIMEOUT)

        try:
            return asyncio.run(main())
        finally:
            LAST = time.monotonic()


# ─── Lecture des réponses ────────────────────────────────────────────────────

def parse_track(track):
    """Réponse Shazam (recognize / track_about / search) → dict simple."""
    track = track or {}
    meta = {}

    for section in track.get("sections") or []:
        if str(section.get("type", "")).upper() != "SONG":
            continue

        for entry in section.get("metadata") or []:
            title = str(entry.get("title", "")).strip().casefold()
            meta[title] = str(entry.get("text", "")).strip()

    released = meta.get("released") or meta.get("sortie") or ""
    year = YEAR.search(released)
    share = track.get("share") or {}

    return {
        "key": str(track.get("key") or ""),
        "name": str(track.get("title") or "").strip(),
        "artist": str(track.get("subtitle") or "").strip(),
        "album": meta.get("album", ""),
        "label": meta.get("label", ""),
        "year": year.group() if year else "",
        "isrc": str(track.get("isrc") or ""),
        "genre": str((track.get("genres") or {}).get("primary") or ""),
        "duration": 0,
        "disc_number": "",
        "track_number": "",
        "url": str(track.get("url") or share.get("href") or ""),
    }


def _parse_catalog_item(item):
    """Entrée au format catalogue (attributes) ou piste Shazam."""
    attributes = item.get("attributes")

    if not isinstance(attributes, dict):
        return parse_track(item)

    year = YEAR.search(str(attributes.get("releaseDate") or ""))

    return {
        "key": str(item.get("id") or ""),
        "name": str(attributes.get("name") or "").strip(),
        "artist": str(attributes.get("artistName") or "").strip(),
        "album": str(attributes.get("albumName") or "").strip(),
        "label": str(attributes.get("recordLabel") or "").strip(),
        "year": year.group() if year else "",
        "isrc": str(attributes.get("isrc") or ""),
        "genre": "",
        "duration": round(
            (attributes.get("durationInMillis") or 0) / 1000
        ),
        "disc_number": str(attributes.get("discNumber") or ""),
        "track_number": str(attributes.get("trackNumber") or ""),
        "url": str(attributes.get("url") or ""),
    }


# ─── Reconnaissance audio ────────────────────────────────────────────────────

def _segments_setting():
    try:
        return max(
            0, min(3, int(os.environ.get("SHAZAM_SEGMENTS", "3")))
        )
    except ValueError:
        return 3


def segment_starts(duration, count=3, length=SEGMENT):
    """
    Débuts (en secondes) des extraits à envoyer : milieu, puis premier
    quart, puis troisième quart. Vide si le morceau est court (< 45 s)
    ou si les extraits sont désactivés.
    """
    if not duration or duration <= 45 or count <= 1:
        return []

    starts = []

    for fraction in (.5, .25, .75)[:count]:
        start = duration * fraction - length / 2
        start = max(0, min(start, duration - length))
        starts.append(round(start, 1))

    return starts


async def _recognize(shazam, path):
    function = (
        getattr(shazam, "recognize", None)
        or getattr(shazam, "recognize_song")
    )

    return await function(path)


def _recognize_file(path):
    data = _call(lambda shazam: _recognize(shazam, str(path)))
    track = (data or {}).get("track")

    return parse_track(track) if track else None


def recognize(path, duration=0, progress=None):
    """
    Reconnaissance audio. Avec ffmpeg, jusqu'à 3 extraits de 12 s sont
    essayés tour à tour ; sinon le fichier entier est envoyé.
    Retourne un dict ou None.
    """
    starts = segment_starts(duration, _segments_setting())
    ffmpeg = ffmpeg_path() if starts else None
    queried = 0
    last_error = None

    if ffmpeg:
        with tempfile.TemporaryDirectory(prefix="tagfixer-") as tmp:
            for index, start in enumerate(starts, 1):
                out = Path(tmp) / f"segment{index}.wav"

                if progress:
                    progress(
                        "shazam_segment",
                        index=index,
                        total=len(starts),
                    )

                try:
                    result = subprocess.run(
                        [
                            ffmpeg, "-v", "error", "-y",
                            "-ss", str(start),
                            "-t", str(SEGMENT),
                            "-i", str(path),
                            "-vn", "-ac", "1", "-ar", "44100",
                            str(out),
                        ],
                        capture_output=True,
                        timeout=60,
                    )

                    if result.returncode or not out.exists():
                        continue

                    item = _recognize_file(out)
                    queried += 1

                except Exception as exc:
                    last_error = exc
                    continue

                if item:
                    return item

    # Au moins un extrait a bien été interrogé sans résultat : inutile
    # de renvoyer le fichier entier.
    if queried:
        return None

    try:
        return _recognize_file(path)
    except Exception:
        if last_error is not None:
            raise last_error
        raise


# ─── Autres fonctions ShazamIO ───────────────────────────────────────────────

def track_about(key):
    data = _call(lambda shazam: shazam.track_about(track_id=int(key)))
    return parse_track(data) if data else None


def search_tracks(query, limit=5):
    data = _call(
        lambda shazam: shazam.search_track(query=query, limit=limit)
    )

    hits = ((data or {}).get("tracks") or {}).get("hits") or []

    return [
        parse_track(hit["track"])
        for hit in hits
        if isinstance(hit, dict) and hit.get("track")
    ]


def search_artists(query, limit=3):
    data = _call(
        lambda shazam: shazam.search_artist(query=query, limit=limit)
    )

    hits = ((data or {}).get("artists") or {}).get("hits") or []
    rows = []

    for hit in hits:
        artist = (hit or {}).get("artist") or {}
        identifier = artist.get("adamid") or artist.get("id")

        if identifier:
            rows.append({
                "id": str(identifier),
                "name": str(artist.get("name") or ""),
            })

    return rows


def artist_top_tracks(artist_id):
    data = _call(
        lambda shazam: shazam.artist_top_tracks(int(artist_id))
    )

    data = data or {}
    items = data.get("data") or data.get("tracks") or []

    return [
        _parse_catalog_item(item)
        for item in items
        if isinstance(item, dict)
    ]
