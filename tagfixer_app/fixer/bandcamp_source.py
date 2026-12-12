"""
Source Bandcamp via py_bandcamp (scraper, pas d'API publique).
Gratuit, sans clé. La recherche par mot-clé nécessite le [stealth] extra
(curl_cffi) à cause du challenge Fastly ; le tag/genre et la lecture de
pages album/piste fonctionnent sans.
"""
import re
import threading
import time

try:
    from py_bandcamp import BandCamp
except Exception:
    BandCamp = None


LOCK = threading.Lock()
LAST = 0.0
INTERVAL = 2.0  # secondes entre deux appels (scraper, pas d'API)


def available():
    return BandCamp is not None


def _call(factory):
    """Exécute une fonction py_bandcamp avec rate-limiting."""
    global LAST

    if BandCamp is None:
        raise RuntimeError("py_bandcamp is not installed")

    with LOCK:
        wait = INTERVAL - (time.monotonic() - LAST)

        if wait > 0:
            time.sleep(wait)

        try:
            return factory()
        finally:
            LAST = time.monotonic()


def _release_to_dict(release, source="bandcamp"):
    """Convertit un mediavocab Release en dict compatible avec le script."""
    artist = ""

    if release.work.credits:
        artist = release.work.credits[0].entity.name or ""

    year = ""
    if release.release_date:
        match = re.match(r"(\d{4})", str(release.release_date))
        year = match.group(1) if match else ""

    genres = []
    if release.work.content_genres:
        for g in release.work.content_genres:
            if isinstance(g, str):
                genres.append(g)
            elif hasattr(g, "value"):
                genres.append(str(g.value))

    external = getattr(release, "external_ids", {}) or {}

    return {
        "mbid": f"bc_{external.get('bandcamp_track_id', '') or external.get('bandcamp_album_id', '')}",
        "name": release.work.title or "",
        "artist": artist,
        "album": "",
        "album_type": "/".join(genres[:3]),
        "year": year,
        "disc_number": "",
        "track_number": "",
        "duration": int(release.work.runtime or 0),
        "source": source,
        "score": 0.0,
        "url": release.uri or "",
        "artwork": release.image or "",
        "release_mbid": f"bandcamp_{external.get('bandcamp_album_id', '')}",
        "genres": genres,
    }


def search_tracks(query, limit=8):
    """Recherche de pistes par mot-clé (nécessite [stealth])."""
    def _do():
        results = []
        for release in BandCamp.search_tracks(query):
            results.append(release)
            if len(results) >= limit:
                break
        return results

    releases = _call(_do)
    return [_release_to_dict(r) for r in releases if r.work.title]


def search_albums(query, limit=5):
    """Recherche d'albums par mot-clé (nécessite [stealth])."""
    def _do():
        results = []
        for release in BandCamp.search_albums(query):
            results.append(release)
            if len(results) >= limit:
                break
        return results

    releases = _call(_do)
    return [_release_to_dict(r) for r in releases if r.work.title]


def search_tag(tag, limit=10):
    """
    Parcourt par tag/genre (fonctionne SANS [stealth]).
    Retourne les albums/pistes tagués.
    """
    def _do():
        results = []
        for release in BandCamp.search_tag(
            tag, albums=True, tracks=False, max_pages=2
        ):
            results.append(release)
            if len(results) >= limit:
                break
        return results

    releases = _call(_do)
    return [_release_to_dict(r) for r in releases if r.work.title]


def fetch_album(url):
    """
    Récupère un album complet (tracklist incluse) depuis son URL Bandcamp.
    Retourne (album_dict, list_of_track_dicts).
    """
    def _do():
        return BandCamp.album_to_release(url, include_tracklist=True)

    release = _call(_do)

    if not release or not release.work:
        raise RuntimeError(f"Bandcamp album not found: {url}")

    album = _release_to_dict(release)
    album["name"] = release.work.title or ""

    tracks = []
    tracklist = release.work.tracklist

    if tracklist:
        for appearance in tracklist:
            track_dict = {
                "name": appearance.work.title or "",
                "artist": album["artist"],
                "album": album["name"],
                "duration": int(appearance.work.runtime or 0),
                "track_number": str(appearance.position or ""),
                "disc_number": "1",
            }
            tracks.append(track_dict)

    return album, tracks


def fetch_track(url):
    """Récupère les métadonnées d'une piste depuis son URL Bandcamp."""
    def _do():
        return BandCamp.track_to_release(url)

    release = _call(_do)

    if not release or not release.work:
        raise RuntimeError(f"Bandcamp track not found: {url}")

    return _release_to_dict(release)
