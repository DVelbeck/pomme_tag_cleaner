"""
Source Apple Music / iTunes via l'iTunes Search API et Lookup API.
Gratuit, sans clé, sans compte. ~20 requêtes/minute.

Endpoints :
  Search :  https://itunes.apple.com/search?term=...&media=music&entity=song
  Lookup :  https://itunes.apple.com/lookup?id=...
"""
import re
import threading
import time
from urllib.parse import urlparse, parse_qs

import requests

from . import catalog

LOCK = threading.Lock()
LAST = 0.0
INTERVAL = 3.0  # ~20 req/min → 3 s entre deux appels


def _call(url, params=None):
    """GET avec rate-limiting."""
    global LAST

    with LOCK:
        wait = INTERVAL - (time.monotonic() - LAST)

        if wait > 0:
            time.sleep(wait)

        try:
            response = catalog.http_session().get(
                url,
                params=params or {},
                headers={"User-Agent": "TagFixer/1.0 (local music metadata)"},
                timeout=(8, 20),
            )
            response.raise_for_status()
            return response.json()
        finally:
            LAST = time.monotonic()


def _item_to_dict(item):
    """Convertit un résultat iTunes en dict compatible avec le script."""
    kind = item.get("kind", "")

    # "song" ou "music-track" = piste ; "album" ou "collection" = album
    is_track = kind in ("song", "music-track", "music-video")

    year = ""
    release_date = item.get("releaseDate", "")
    if release_date:
        match = re.match(r"(\d{4})", release_date)
        year = match.group(1) if match else ""

    genres = item.get("genres", []) or []

    return {
        "mbid": f"it_{item.get('trackId', item.get('collectionId', ''))}",
        "name": item.get("trackName", item.get("collectionName", "")),
        "artist": item.get("artistName", ""),
        "album": item.get("collectionName", "") if is_track else "",
        "album_type": "/".join(genres[:3]),
        "year": year,
        "disc_number": str(item.get("discNumber", "")) if is_track else "",
        "track_number": str(item.get("trackNumber", "")) if is_track else "",
        "duration": round(
            (item.get("trackTimeMillis", 0) or 0) / 1000
        ) if is_track else 0,
        "source": "itunes",
        "score": 0.0,
        "url": item.get("trackViewUrl", item.get("collectionViewUrl", "")),
        "artwork": (
            item.get("artworkUrl100", "").replace("100x100", "600x600")
        ),
        "release_mbid": f"itunes_{item.get('collectionId', '')}",
        "genres": genres,
        "preview_url": item.get("previewUrl", ""),
    }


def search(term, entity="song", limit=25, country="US"):
    """
    Recherche iTunes/Apple Music par mot-clé.
    entity: "song", "album", "musicArtist"
    """
    data = _call(
        "https://itunes.apple.com/search",
        params={
            "term": term,
            "media": "music",
            "entity": entity,
            "limit": min(limit, 200),
            "country": country,
        },
    )

    results = data.get("results", [])
    return [_item_to_dict(item) for item in results]


def lookup(item_id, entity=None):
    """
    Lookup iTunes/Apple Music par ID numérique.
    Si entity est "song", retourne la piste + son album.
    Sinon retourne l'album + sa tracklist.
    """
    params = {"id": item_id}

    if entity:
        params["entity"] = entity

    data = _call("https://itunes.apple.com/lookup", params=params)

    results = data.get("results", [])

    if not results:
        raise RuntimeError(f"iTunes ID {item_id} not found")

    return [_item_to_dict(item) for item in results]


def parse_apple_music_url(url):
    """
    Parse une URL Apple Music et retourne (type, item_id).
    type: "track" ou "album"

    Exemples :
      https://music.apple.com/us/album/lover/1468058165?i=1468058169
        → ("track", "1468058169")
      https://music.apple.com/us/album/lover/1468058165
        → ("album", "1468058165")
      https://music.apple.com/us/song/song-name/1468058169
        → ("track", "1468058169")
      https://music.apple.com/us/artist/artist-name/123456
        → ("artist", "123456")
    """
    url = str(url or "").strip()

    if not url:
        return None

    parsed = urlparse(url)

    if parsed.hostname not in ("music.apple.com", "itunes.apple.com"):
        return None

    # Vérifier ?i= (track ID dans une URL d'album)
    query = parse_qs(parsed.query)

    if "i" in query:
        track_id = query["i"][0]

        if re.fullmatch(r"\d+", track_id):
            return "track", track_id

    # Identify the resource type before its optional slug and numeric ID.
    path_parts = [p for p in parsed.path.split("/") if p]

    if not path_parts:
        return None

    last = path_parts[-1]

    if re.fullmatch(r"\d+", last):
        if any(part in ("song", "track") for part in path_parts[:-1]):
            return "track", last
        if any(part in ("artist", "artisten") for part in path_parts[:-1]):
            return "artist", last
        return "album", last

    return None


def fetch_by_url(url):
    """
    Récupère les métadonnées depuis une URL Apple Music.
    Retourne une liste de dicts (piste + éventuellement album).
    """
    parsed = parse_apple_music_url(url)

    if not parsed:
        raise RuntimeError(f"Not a valid Apple Music URL: {url}")

    kind, item_id = parsed

    if kind == "track":
        # Lookup de la piste (retourne aussi l'album parent)
        results = lookup(item_id)

        # Le lookup d'un track ID retourne souvent [track, album, artist]
        tracks = [r for r in results if r.get("name")]
        return tracks[:3]

    elif kind == "album":
        # Lookup de l'album avec sa tracklist
        results = lookup(item_id, entity="song")
        return results[:30]

    elif kind == "artist":
        # Lookup de l'artiste (retourne ses albums)
        results = lookup(item_id)
        return results[:10]

    return []
