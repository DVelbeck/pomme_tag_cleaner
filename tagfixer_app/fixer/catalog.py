import json
import os
import re
import subprocess
import threading
import time

from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from functools import lru_cache
from html.parser import HTMLParser
from urllib.parse import parse_qs, urlsplit
from . import bandcamp_source, itunes_source

import requests

from . import shazam
from .matching import (
    artist_similarity,
    clean_title,
    compatible,
    is_generic_artist,
    lead_artist,
    main_artist,
    manual_compatible,
    norm,
    pick_entry,
    same_album,
    split_artist_title,
    title_similarity,
    versions,
)


HTTP_LOCAL = threading.local()
ACOUSTID_LOCK = threading.Lock()
ACOUSTID_LAST = 0.0
ACOUSTID_INTERVAL = 0.4

MB_LOCK = threading.Lock()
MB_LAST = 0.0
MB_NEXT = 0.0
MB_CACHE = {}

TRANSIENT = {429, 502, 503, 504}


def http_session():
    if not hasattr(HTTP_LOCAL, "session"):
        HTTP_LOCAL.session = requests.Session()
    return HTTP_LOCAL.session


def clear_search_cache():
    _spotify_album.cache_clear()
    keys = [
        key
        for key in MB_CACHE
        if any(name == "query" for name, _ in key[1])
    ]

    for key in keys:
        MB_CACHE.pop(key, None)

    DG_CACHE.clear()


def retry_delay(response, default):
    value = response.headers.get("Retry-After", "")

    try:
        return max(0.0, float(value))

    except ValueError:
        try:
            when = parsedate_to_datetime(value)

            return max(
                0.0,
                (
                    when-datetime.now(timezone.utc)
                ).total_seconds(),
            )

        except (TypeError, ValueError, OverflowError):
            return default


def mb_get(entity, entity_id="", progress=None, **params):
    global MB_LAST, MB_NEXT

    contact = os.environ.get(
        "MUSICBRAINZ_CONTACT", ""
    ).strip()

    agent = (
        f"TagFixer/1.0 ({contact})"
        if contact
        else "TagFixer/1.0 (local personal music metadata cleanup)"
    )

    url = (
        f"https://musicbrainz.org/ws/2/{entity}/"
        + entity_id
    )

    params = {"fmt": "json", **params}
    cache_key = (url, tuple(sorted(params.items())))

    last_error = "MusicBrainz unavailable"

    for attempt in range(4):
        with MB_LOCK:
            if cache_key in MB_CACHE:
                return MB_CACHE[cache_key]

            wait = max(
                0,
                MB_NEXT-time.monotonic(),
                1.2-(time.monotonic()-MB_LAST),
            )

            if wait > 60:
                raise RuntimeError(
                    f"MusicBrainz requests another {int(wait)+1}s "
                    "before retrying."
                )

            if wait:
                if progress:
                    progress("mb_wait", seconds=int(wait)+1)
                time.sleep(wait)

            MB_LAST = time.monotonic()

            try:
                response = http_session().get(
                    url,
                    params=params,
                    headers={
                        "User-Agent": agent,
                        "Accept": "application/json",
                    },
                    timeout=(8, 20),
                )

            except (
                requests.Timeout,
                requests.ConnectionError,
            ) as exc:
                last_error = str(exc)
                MB_NEXT = max(
                    MB_NEXT,
                    time.monotonic()+3*(2**attempt),
                )

            else:
                if response.status_code not in TRANSIENT:
                    response.raise_for_status()
                    data = response.json()
                    MB_CACHE[cache_key] = data
                    return data

                last_error = (
                    f"MusicBrainz HTTP {response.status_code}"
                )

                MB_NEXT = max(
                    MB_NEXT,
                    time.monotonic()
                    + retry_delay(response, 3*(2**attempt)),
                )

        if progress:
            progress(
                "mb_attempt",
                attempt=attempt+1,
                total=4,
                detail=last_error,
            )

    raise RuntimeError(
        f"{last_error}. Four attempts completed."
    )


def fingerprint(path):
    result = subprocess.run(
        ["fpcalc", "-json", path],
        capture_output=True,
        text=True,
        timeout=180,
    )

    if result.returncode:
        raise RuntimeError(
            result.stderr.strip() or "fpcalc failed"
        )

    data = json.loads(result.stdout)

    return (
        data["fingerprint"],
        int(float(data["duration"])),
    )


# ─── AcoustID ──────────────────────────────────────────────────────────────────

def _acoustid_key():
    key = os.environ.get("ACOUSTID_KEY", "").strip()

    if key.startswith(("b'", 'b"')):
        key = key[2:]

    key = key.strip("'\" ")

    if not key:
        raise RuntimeError("ACOUSTID_KEY is empty")

    return key


def _acoustid_parse(data):
    best = {}

    for result in data.get("results", []):
        for recording in result.get("recordings", []):
            mbid = recording.get("id")

            if not mbid:
                continue

            releases = []

            def add_release(release, title="", kind=""):
                date = release.get("date") or {}

                releases.append({
                    "album": release.get("title") or title,
                    "album_type": kind,
                    "year": (
                        str(date.get("year") or "")
                        if isinstance(date, dict)
                        else ""
                    ),
                    "release_mbid": release.get("id", ""),
                })

            for group in recording.get(
                "releasegroups", []
            ):
                kind = "/".join(
                    [group.get("type", "")]
                    + group.get("secondarytypes", [])
                ).strip("/")

                for release in group.get("releases", []):
                    add_release(
                        release,
                        group.get("title", ""),
                        kind,
                    )

            for release in recording.get("releases", []):
                add_release(release)

            candidate = {
                "mbid": mbid,
                "name": recording.get("title", ""),
                "artist": ", ".join(
                    artist.get("name", "")
                    for artist in recording.get("artists", [])
                ),
                "duration": int(
                    recording.get("duration") or 0
                ),
                "source": "acoustid",
                "score": float(result.get("score") or 0),
                "releases": releases,
            }

            if (
                mbid not in best
                or candidate["score"] > best[mbid]["score"]
            ):
                best[mbid] = candidate

    return sorted(
        best.values(),
        key=lambda candidate: -candidate["score"],
    )


def _acoustid_request(**fields):
    global ACOUSTID_LAST

    with ACOUSTID_LOCK:
        wait = ACOUSTID_INTERVAL - (time.monotonic() - ACOUSTID_LAST)
        if wait > 0:
            time.sleep(wait)
        ACOUSTID_LAST = time.monotonic()
        response = http_session().post(
            "https://api.acoustid.org/v2/lookup",
            data={
                "client": _acoustid_key(),
                "meta": "recordings releasegroups releases tracks",
                **fields,
            },
            timeout=(8, 30),
        )

    response.raise_for_status()
    data = response.json()

    if data.get("status") != "ok":
        raise RuntimeError(
            f"AcoustID: {data.get('error', data)}"
        )

    return _acoustid_parse(data)


def acoustid_lookup(fp, duration):
    return _acoustid_request(duration=duration, fingerprint=fp)


def acoustid_lookup_id(trackid):
    return _acoustid_request(trackid=trackid)


def basic_candidates(candidate, identity):
    """Candidats sans détails d'édition (AcoustID / MusicBrainz)."""
    base = {
        key: value
        for key, value in candidate.items()
        if key != "releases"
    }

    base.update({
        "album": "",
        "album_type": "",
        "year": "",
        "disc_number": "",
        "track_number": "",
        "release_mbid": "",
        "album_matches": False,
    })

    wanted = identity.get("album")

    rows = [
        {
            **base,
            **release,
            "album_matches": same_album(
                wanted, release.get("album")
            ),
        }
        for release in candidate.get("releases", [])
    ]

    rows.sort(
        key=lambda item: (
            not item["album_matches"],
            item["year"] or "9999",
        )
    )

    return rows[:6] or [base]


def credit(items):
    return "".join(
        (
            item.get("name")
            or item.get("artist", {}).get("name", "")
        ) + item.get("joinphrase", "")
        for item in items or []
        if isinstance(item, dict)
    ).strip()


def quoted(value):
    return '"' + re.sub(r'([+\-!(){}\[\]^"~*?:\\/&|])', r'\\\1', value) + '"'


def search_tags(identity, progress=None):
    # Sans artiste exploitable, une recherche texte serait du bruit.
    if is_generic_artist(identity.get("artist")):
        return []

    title = clean_title(identity["name"]) or identity["name"]

    data = mb_get(
        "recording",
        query=(
            f"recording:{quoted(title)} "
            f"AND artist:{quoted(main_artist(identity['artist']))}"
        ),
        limit=25,
        progress=progress,
    )

    rows = []

    for recording in data.get("recordings", []):
        candidate = {
            "mbid": recording["id"],
            "name": recording.get("title", ""),
            "artist": credit(
                recording.get("artist-credit")
            ),
            "duration": round(
                (recording.get("length") or 0)/1000
            ),
            "source": "tags",
            "score": (
                float(recording.get("score") or 0)/100
            ),
        }

        ok, details = compatible(identity, candidate)

        if ok:
            rows.append({**candidate, **details})

    return rows


def enrich(
    candidate,
    identity,
    progress=None,
    check=compatible,
    limit=3,
):
    recording = mb_get(
        "recording",
        candidate["mbid"],
        inc="artists+releases+release-groups",
        progress=progress,
    )

    base = {
        key: value
        for key, value in candidate.items()
        if key != "releases"
    }

    base.update({
        "name": (
            recording.get("title") or candidate["name"]
        ),
        "artist": (
            credit(recording.get("artist-credit"))
            or candidate["artist"]
        ),
        "duration": (
            round((recording.get("length") or 0)/1000)
            or candidate["duration"]
        ),
    })

    ok, details = check(identity, base)

    if not ok:
        return []

    base.update(details)
    wanted = identity.get("album")

    releases = sorted(
        recording.get("releases", []),
        key=lambda release: (
            0 if same_album(wanted, release.get("title")) else 1,
            0 if release.get("status") == "Official" else 1,
            release.get("date") or "9999",
            release.get("id", ""),
        ),
    )

    rows = []

    for stub in releases[:limit]:
        release = mb_get(
            "release",
            stub["id"],
            inc="recordings+release-groups+artist-credits",
            progress=progress,
        )

        group = release.get("release-group") or {}

        kind = "/".join(
            [group.get("primary-type", "")]
            + group.get("secondary-types", [])
        ).strip("/")

        date = release.get("date", "")
        album = release.get("title", "")

        for medium in release.get("media", []):
            for track in medium.get("tracks", []):
                rec = track.get("recording") or {}

                if rec.get("id") != candidate["mbid"]:
                    continue

                item = {
                    **base,
                    "name": (
                        track.get("title") or base["name"]
                    ),
                    "artist": (
                        credit(track.get("artist-credit"))
                        or base["artist"]
                    ),
                }

                ok, details = check(identity, item)

                if not ok:
                    continue

                rows.append({
                    **item,
                    **details,
                    "album": album,
                    "album_type": kind,
                    "year": (
                        date[:4]
                        if re.match(r"^\d{4}", date)
                        else ""
                    ),
                    "disc_number": str(
                        medium.get("position") or ""
                    ),
                    "track_number": str(
                        track.get("position") or ""
                    ),
                    "release_mbid": release["id"],
                    "album_matches": same_album(wanted, album),
                    "duration": (
                        round(
                            (
                                track.get("length")
                                or rec.get("length")
                                or 0
                            )/1000
                        )
                        or base["duration"]
                    ),
                })

    return rows


# ─── Shazam ────────────────────────────────────────────────────────────────────

def _tag_details(identity, row):
    """
    Compare un résultat Shazam aux tags du fichier. Un résultat audio
    est conservé même si le texte diffère, mais marqué « à vérifier ».
    """
    ok, details = compatible(identity, row)

    if ok:
        return {**details, "identity_mismatch": False}

    _, details = compatible(
        identity, {**row, "identity_mismatch": True}
    )

    return {
        **details,
        "identity_mismatch": True,
        "artist_review": True,
    }


def _shazam_musicbrainz(item, identity, base, progress):
    """
    ISRC fourni par Shazam → enregistrements MusicBrainz → éditions
    complètes (album, année, disque, piste, durée).
    """
    wanted = identity.get("album") or item.get("album") or ""

    reference = {
        **identity,
        "name": item["name"],
        "artist": item["artist"],
        "album": wanted,
    }

    data = mb_get(
        "recording",
        query=f"isrc:{item['isrc']}",
        limit=5,
        progress=progress,
    )

    rows = []

    for recording in data.get("recordings", [])[:2]:
        candidate = {
            "mbid": recording["id"],
            "name": recording.get("title", ""),
            "artist": credit(recording.get("artist-credit")),
            "duration": round((recording.get("length") or 0)/1000),
            "source": "shazam",
            "score": base["score"],
        }

        for row in enrich(candidate, reference, progress=progress):
            rows.append({
                **row,
                **_tag_details(identity, row),
                "url": "",
                "isrc": item["isrc"],
                "via": base["via"],
            })

    return rows


def shazam_candidates(
    item, identity, progress=None, via="audio", expand=True
):
    """
    Propositions à partir d'une piste Shazam. Les lignes issues de
    MusicBrainz (via ISRC) passent d'abord, la ligne Shazam seule suit.
    via : audio | search | artist | id
    """
    base = {
        "mbid": "sz_" + (item.get("key") or "0"),
        "name": item.get("name", ""),
        "artist": item.get("artist", ""),
        "duration": int(item.get("duration") or 0),
        "source": "shazam",
        "score": 1.0 if via in ("audio", "id") else 0.5,
        "album": item.get("album", ""),
        "album_type": item.get("label", ""),
        "year": item.get("year", ""),
        "disc_number": item.get("disc_number", ""),
        "track_number": item.get("track_number", ""),
        "release_mbid": "",
        "album_matches": same_album(
            identity.get("album"), item.get("album")
        ),
        "url": item.get("url", ""),
        "isrc": item.get("isrc", ""),
        "via": via,
    }

    base.update(_tag_details(identity, base))

    rows = []

    if expand and item.get("isrc"):
        try:
            rows = _shazam_musicbrainz(item, identity, base, progress)
        except Exception:
            rows = []

    return rows + [base]


def shazam_search(identity, progress=None):
    """
    Recherche texte Shazam : search_track, puis (à défaut) les titres
    principaux de l'artiste.
    """
    artist = identity.get("artist", "")
    title = identity.get("name", "")

    if is_generic_artist(artist) or not title:
        return []

    lead = main_artist(artist)
    query = f"{lead} {clean_title(title) or title}"

    def usable(hit):
        ok, _ = compatible(identity, {
            "name": hit.get("name"),
            "artist": hit.get("artist"),
        })
        return ok

    via = "search"

    items = [
        hit for hit in shazam.search_tracks(query, limit=6)
        if usable(hit)
    ][:2]

    if not items:
        via = "artist"

        try:
            for found in shazam.search_artists(lead, limit=2):
                tops = [
                    top
                    for top in shazam.artist_top_tracks(found["id"])
                    if usable(top)
                ]

                if tops:
                    items = tops[:2]
                    break

        except Exception:
            items = []

    rows = []

    for hit in items:
        if via == "search" and hit.get("key"):
            try:
                detail = shazam.track_about(hit["key"]) or {}
                hit = {
                    **hit,
                    **{k: v for k, v in detail.items() if v},
                }
            except Exception:
                pass

        rows.extend(
            shazam_candidates(
                hit, identity, progress=progress, via=via
            )
        )

    return rows


# ─── Discogs ───────────────────────────────────────────────────────────────────

DG_LOCK = threading.Lock()
DG_LAST = 0.0
DG_NEXT = 0.0
DG_CACHE = {}

# Discogs autorise 60 requêtes par minute avec un token.
DG_INTERVAL = 1.0


def _dg_token():
    token = os.environ.get("DISCOGS_TOKEN", "").strip()
    if token.startswith(("b'", 'b"')):
        token = token[2:]
    return token.strip("'\" ")


def _dg_headers():
    token = _dg_token()
    if not token:
        raise RuntimeError("DISCOGS_TOKEN is empty")
    return {
        "User-Agent": "TagFixer/1.0 (local personal music metadata cleanup)",
        "Authorization": f"Discogs token={token}",
    }


def dg_get(path, progress=None, **params):
    """GET a Discogs API endpoint with rate-limiting and caching."""
    global DG_LAST, DG_NEXT

    url = f"https://api.discogs.com{path}"
    cache_key = (url, tuple(sorted(params.items())))

    last_error = "Discogs unavailable"

    for attempt in range(3):
        with DG_LOCK:
            if cache_key in DG_CACHE:
                return DG_CACHE[cache_key]

            wait = max(
                0,
                DG_NEXT - time.monotonic(),
                DG_INTERVAL - (time.monotonic() - DG_LAST),
            )

            if wait > 60:
                raise RuntimeError(
                    f"Discogs: another {int(wait)+1}s before retrying."
                )

            if wait:
                if progress:
                    progress("dg_wait", seconds=int(wait)+1)
                time.sleep(wait)

            DG_LAST = time.monotonic()

            try:
                response = http_session().get(
                    url,
                    params=params,
                    headers=_dg_headers(),
                    timeout=(8, 20),
                )

            except (
                requests.Timeout,
                requests.ConnectionError,
            ) as exc:
                last_error = str(exc)
                DG_NEXT = max(
                    DG_NEXT,
                    time.monotonic() + 2 * (2 ** attempt),
                )

            else:
                if response.status_code not in TRANSIENT:
                    response.raise_for_status()
                    data = response.json()
                    DG_CACHE[cache_key] = data
                    return data

                last_error = f"Discogs HTTP {response.status_code}"
                DG_NEXT = max(
                    DG_NEXT,
                    time.monotonic()
                    + retry_delay(response, 2 * (2 ** attempt)),
                )

        if progress:
            progress(
                "dg_attempt",
                attempt=attempt + 1,
                total=3,
                detail=last_error,
            )

    raise RuntimeError(f"{last_error}. Three attempts completed.")


def _dg_duration(value):
    """Convert 'mm:ss' or 'h:mm:ss' to seconds."""
    if not value:
        return 0

    parts = str(value).split(":")

    try:
        if len(parts) == 2:
            return int(parts[0]) * 60 + int(float(parts[1]))
        if len(parts) == 3:
            return (
                int(parts[0]) * 3600
                + int(parts[1]) * 60
                + int(float(parts[2]))
            )
    except (ValueError, IndexError):
        pass

    return 0


def _dg_name(name):
    """'Sidders (2)' → 'Sidders' ; 'Beatles, The' → 'The Beatles'."""
    name = re.sub(r"\s*$\d+$\s*$", "", str(name or "")).strip()
    match = re.match(r"^(.*),\s*The$", name)
    return f"The {match.group(1)}" if match else name


def _dg_credit(artists):
    """
    Crédit complet avec jonctions :
    [{'name': 'Calvin Harris', 'join': 'Ft.'}, {'name': 'Ayah Marar'}]
      → 'Calvin Harris feat. Ayah Marar'
    """
    artists = [a for a in artists or [] if isinstance(a, dict)]
    out = ""

    for index, artist in enumerate(artists):
        out += _dg_name(artist.get("name", ""))

        if index == len(artists) - 1:
            break

        join = str(artist.get("join") or "").strip()

        if join in ("", ","):
            out += ", "
        else:
            join = re.sub(
                r"^(?:ft|feat|featuring)\.?$",
                "feat.",
                join,
                flags=re.I,
            )
            out += f" {join} "

    return out.strip()


def _dg_positions(tracklist):
    """
    Calcule (disque, piste) pour chaque entrée de la tracklist.
      "3"        → disque 1, piste 3
      "2-5"/"2.5"→ disque 2, piste 5
      "A","AA","B1" (vinyle) → faces A+B = disque 1, C+D = disque 2…
                               piste = rang dans le disque
    Les titres de section (heading) sont ignorés.
    """
    result = {}
    counters = {}

    for index, item in enumerate(tracklist):
        if item.get("type_", "track") != "track":
            continue

        position = str(item.get("position") or "").strip()

        match = re.match(r"^(\d+)\s*[-.]\s*(\d+)$", position)

        if match:
            disc, number = int(match.group(1)), int(match.group(2))
            counters[disc] = number

        elif re.fullmatch(r"\d+", position):
            disc, number = 1, int(position)
            counters[disc] = number

        else:
            side = re.match(r"^([A-Za-z])", position)
            disc = (
                (ord(side.group(1).upper()) - ord("A")) // 2 + 1
                if side else 1
            )
            counters[disc] = counters.get(disc, 0) + 1
            number = counters[disc]

        result[index] = (str(disc), str(number))

    return result


def _discogs_entries(identity, release):
    """Toutes les pistes d'une édition Discogs, prêtes à comparer."""
    release_id = release.get("id")
    title = release.get("title", "")
    year = str(release.get("year") or "")

    if not year:
        match = re.match(r"^\d{4}", str(release.get("released") or ""))
        year = match.group() if match else ""

    formats = ", ".join(
        f.get("name", "") for f in release.get("formats", [])
    )

    release_artists = _dg_credit(release.get("artists"))
    tracklist = release.get("tracklist", [])
    positions = _dg_positions(tracklist)
    wanted_album = identity.get("album")

    entries = []

    for index, track in enumerate(tracklist):
        if index not in positions:
            continue

        track_credit = _dg_credit(track.get("artists"))

        # Compilation « Various » dont la piste n'indique pas l'artiste
        unknown = not track_credit and is_generic_artist(release_artists)

        disc, number = positions[index]

        entries.append({
            "artwork": next((image.get("uri", "") for image in release.get("images", []) if image.get("type") == "primary"), ""),
            "mbid": f"dg_{release_id}_{index}",
            "name": track.get("title", ""),
            "artist": track_credit or release_artists,
            "artist_unknown": unknown,
            "duration": _dg_duration(track.get("duration")),
            "source": "discogs",
            "score": 0.0,
            "album": title,
            "album_type": formats,
            "year": year,
            "disc_number": disc,
            "track_number": number,
            "release_mbid": f"discogs_{release_id}",
            "album_matches": same_album(wanted_album, title),
        })

    return entries


def _discogs_match(identity, release, check=compatible, positional=False):
    """Cherche dans une édition la piste correspondant à l'identité."""
    return pick_entry(
        identity,
        _discogs_entries(identity, release),
        check=check,
        positional=positional,
    )


def discogs_search(identity, progress=None):
    """
    Recherche Discogs par piste. Trois requêtes, de la plus précise à la
    plus large, la première qui donne un résultat compatible l'emporte :
      1. artiste + album + piste
      2. album + piste (sans artiste : trouve les compilations « Various »)
      3. artiste + piste
    """
    artist = identity.get("artist", "")
    title = identity.get("name", "")
    album = identity.get("album", "")

    generic = is_generic_artist(artist)

    if not title or (generic and not album):
        return []

    track_query = clean_title(title) or title
    lead = lead_artist(artist)

    queries = []

    if album and not generic:
        queries.append({
            "artist": lead,
            "release_title": album,
            "track": track_query,
        })

    if album:
        queries.append({
            "release_title": album,
            "track": track_query,
        })

    if not generic:
        queries.append({"artist": lead, "track": track_query})

    rows = []
    visited = set()

    for params in queries:
        data = dg_get(
            "/database/search",
            progress=progress,
            type="release",
            per_page=8,
            **params,
        )

        for stub in data.get("results", [])[:5]:
            release_id = stub.get("id")

            if not release_id or release_id in visited:
                continue

            visited.add(release_id)

            try:
                release = dg_get(
                    f"/releases/{release_id}",
                    progress=progress,
                )
            except Exception:
                continue

            row = _discogs_match(identity, release)

            if row:
                rows.append(row)

        if rows:
            break

    return rows


# ─── Référence manuelle (identifiant ou lien) ─────────────────────────────────

UUID_RE = (
    r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
)


def _parse_discogs_reference(text):
    """Valide un ID court ou une URL Discogs, sans requête réseau."""
    from html import unescape
    from urllib.parse import unquote, urlsplit

    value = unescape(str(text or "")).strip().strip('<>"\' ')
    short = value
    if short.startswith("[") and short.endswith("]"):
        short = short[1:-1].strip()

    match = re.fullmatch(
        r"(?:(?:discogs|dg)\s*[:#]?\s*)?([rm])\s*([1-9]\d*)",
        short, re.I,
    )
    if match:
        return (
            "discogs_master" if match.group(1).lower() == "m" else "discogs_release",
            match.group(2),
        )

    match = re.fullmatch(r"(?:discogs|dg)\s*[:#]?\s*([1-9]\d*)", short, re.I)
    if match:
        return "discogs_release", match.group(1)
    if re.fullmatch(r"[1-9]\d*", short):
        return "discogs_release", short

    url = value
    if re.match(r"^(?:(?:www|api|m)\.)?discogs\.com/", url, re.I):
        url = "https://" + url
    try:
        parsed = urlsplit(url)
    except ValueError:
        return None
    if parsed.scheme.lower() not in ("http", "https"):
        return None
    if (parsed.hostname or "").lower() not in {
        "discogs.com", "www.discogs.com", "api.discogs.com", "m.discogs.com"
    }:
        return None
    match = re.fullmatch(
        r"/(?:[a-z]{2}(?:[-_][a-z]{2})?/)?(release|master)s?/([1-9]\d*)(?:-[^/]+)?/?",
        unquote(parsed.path), re.I,
    )
    if match:
        return f"discogs_{match.group(1).lower()}", match.group(2)
    return None


def _parse_bandcamp_reference(text):
    from urllib.parse import urlsplit, urlunsplit
    value = str(text or "").strip().strip('<>"\' ')
    if re.match(r"^[a-z0-9-]+\.bandcamp\.com/", value, re.I):
        value = "https://" + value
    try:
        parsed = urlsplit(value)
    except ValueError:
        return None
    host = (parsed.hostname or "").lower()
    if parsed.scheme not in ("http", "https") or not re.fullmatch(r"[a-z0-9-]+\.bandcamp\.com", host):
        return None
    match = re.fullmatch(r"/(album|track)/([^/]+)/?", parsed.path)
    if match:
        return "bandcamp_" + match.group(1), urlunsplit((parsed.scheme, host, parsed.path, parsed.query, ""))
    return None


def parse_reference(text):
    """Reconnaît une référence explicite sans contacter de service externe."""
    text = str(text or "").strip()
    if not text:
        return None

    try:
        video_url = urlsplit(text)
    except ValueError:
        return None
    if video_url.scheme in ("http", "https") and video_url.hostname == "open.spotify.com":
        match = re.fullmatch(
            r"/(?:intl-[a-zA-Z-]+/)?(?:embed/)?(track|album)/([A-Za-z0-9]{22})/?",
            video_url.path,
        )
        return (f"spotify_{match[1]}", match[2]) if match else None
    spotify_uri = re.fullmatch(r"spotify:(track|album):([A-Za-z0-9]{22})", text)
    if spotify_uri:
        return f"spotify_{spotify_uri[1]}", spotify_uri[2]
    if video_url.scheme in ("http", "https") and video_url.hostname in (
        "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be",
    ):
        path = video_url.path.strip("/").split("/")
        if video_url.hostname == "youtu.be":
            video_id = path[0] if len(path) == 1 else ""
        elif path == ["watch"]:
            video_id = parse_qs(video_url.query).get("v", [""])[0]
        elif len(path) == 2 and path[0] in ("shorts", "embed", "live"):
            video_id = path[1]
        else:
            video_id = ""
        return ("youtube_video", video_id) if re.fullmatch(r"[A-Za-z0-9_-]{11}", video_id) else None

    parsed = _parse_discogs_reference(text)
    if parsed:
        return parsed
    parsed = _parse_bandcamp_reference(text)
    if parsed:
        return parsed

    apple = itunes_source.parse_apple_music_url(text)
    if apple:
        kind, item_id = apple
        return f"itunes_{kind}", item_id

    match = re.search(
        r"shazam\.com/(?:[a-z]{2}(?:-[a-z]+)?/)?(?:track|song)/(\d+)", text, re.I
    )
    if match:
        return "shazam_track", match.group(1)
    match = re.fullmatch(r"(?:shazam|sz)\s*[:#]?\s*(\d+)", text, re.I)
    if match:
        return "shazam_track", match.group(1)

    match = re.search(
        r"musicbrainz\.org/(?:ws/2/)?(recording|release)/(" + UUID_RE + ")", text, re.I
    )
    if match:
        return f"mb_{match.group(1).lower()}", match.group(2).lower()
    match = re.fullmatch(r"(?:mb|musicbrainz)\s*[:#]?\s*(" + UUID_RE + ")", text, re.I)
    if match:
        return "uuid", match.group(1).lower()

    match = re.search(r"acoustid\.org/track/(" + UUID_RE + ")", text, re.I)
    if match:
        return "acoustid_track", match.group(1).lower()
    match = re.fullmatch(r"(?:acoustid|aid)\s*[:#]?\s*(" + UUID_RE + ")", text, re.I)
    if match:
        return "acoustid_track", match.group(1).lower()
    if re.fullmatch(UUID_RE, text, re.I):
        return "uuid", text.lower()
    return None


def _mb_release_entries(release, identity):
    """Toutes les pistes d'une édition MusicBrainz."""
    group = release.get("release-group") or {}

    kind = "/".join(
        [group.get("primary-type") or ""]
        + (group.get("secondary-types") or [])
    ).strip("/")

    date = release.get("date") or ""
    album = release.get("title", "")
    default_artist = credit(release.get("artist-credit"))
    wanted = identity.get("album")

    entries = []

    for medium in release.get("media", []):
        for track in medium.get("tracks", []):
            rec = track.get("recording") or {}

            entries.append({
                "mbid": rec.get("id") or track.get("id", ""),
                "name": track.get("title") or rec.get("title", ""),
                "artist": (
                    credit(track.get("artist-credit"))
                    or credit(rec.get("artist-credit"))
                    or default_artist
                ),
                "duration": round(
                    (track.get("length") or rec.get("length") or 0)/1000
                ),
                "source": "tags",
                "score": 1.0,
                "album": album,
                "album_type": kind,
                "year": date[:4] if re.match(r"^\d{4}", date) else "",
                "disc_number": str(medium.get("position") or ""),
                "track_number": str(track.get("position") or ""),
                "release_mbid": release.get("id", ""),
                "album_matches": same_album(wanted, album),
            })

    return entries


def _manual_mb_recording(ident, identity, progress):
    candidate = {
        "mbid": ident,
        "name": "",
        "artist": "",
        "duration": 0,
        "source": "tags",
        "score": 1.0,
    }

    rows = enrich(
        candidate,
        identity,
        progress=progress,
        check=manual_compatible,
        limit=5,
    )

    if rows:
        return rows

    # Titre incompatible : on garde quand même les éditions, à vérifier.
    recording = mb_get(
        "recording",
        ident,
        inc="artists+releases+release-groups",
        progress=progress,
    )

    releases = []

    for release in recording.get("releases", []):
        date = release.get("date") or ""

        releases.append({
            "album": release.get("title", ""),
            "album_type": "",
            "year": date[:4] if re.match(r"^\d{4}", date) else "",
            "release_mbid": release.get("id", ""),
        })

    base = {
        **candidate,
        "name": recording.get("title", ""),
        "artist": credit(recording.get("artist-credit")),
        "duration": round((recording.get("length") or 0)/1000),
        "releases": releases,
    }

    return [
        {**row, "artist_review": True}
        for row in basic_candidates(base, identity)
    ]


def _manual_edition_rows(identity, entries):
    rows = [
        row for entry in entries
        if (row := pick_entry(identity, [entry], check=manual_compatible))
    ]
    if not rows:
        # A position is useful only when the file already names this edition.
        same_edition = [entry for entry in entries if entry.get("album_matches")]
        disc = str(identity.get("disc_number") or "1")
        number = str(identity.get("track_number") or "")
        at_position = [
            entry for entry in same_edition
            if number and entry.get("disc_number") == disc
            and entry.get("track_number") == number
        ]
        if len(at_position) == 1:
            row = pick_entry(identity, at_position, check=manual_compatible, positional=True)
            rows.append(row)

    return sorted(rows, key=lambda row: (
        bool(row.get("version_review")),
        bool(row.get("artist_review")),
        -row.get("title_similarity", 0),
        -row.get("artist_similarity", 0),
    ))[:12]


def _manual_mb_release(ident, identity, progress):
    release = mb_get(
        "release",
        ident,
        inc="recordings+release-groups+artist-credits",
        progress=progress,
    )

    return _manual_edition_rows(identity, _mb_release_entries(release, identity))


def _manual_acoustid(ident, identity, progress):
    rows = []

    for candidate in acoustid_lookup_id(ident)[:3]:
        ok, details = manual_compatible(identity, candidate)

        candidate = {
            **candidate,
            **(
                details if ok
                else {"artist_review": True, "version_review": False}
            ),
        }

        basic = basic_candidates(candidate, identity)

        try:
            enriched = enrich(
                candidate,
                identity,
                progress=progress,
                check=manual_compatible,
            )
        except Exception:
            enriched = []

        rows.extend(enriched or basic)

    return rows


def _manual_discogs(kind, ident, identity, progress=None):
    """Résout la référence, puis propose les pistes compatibles de l'édition."""
    if kind not in ("discogs_release", "discogs_master"):
        raise ValueError("Unsupported Discogs reference type")
    ident = str(ident).strip()
    if not re.fullmatch(r"[1-9]\d*", ident):
        raise ValueError("Invalid Discogs identifier")

    if progress:
        progress("discogs_fetch", label=ident)

    master_id = None
    release_id = ident
    if kind == "discogs_master":
        master = dg_get(f"/masters/{ident}", progress=progress)
        master_id = ident
        release_id = str(master.get("main_release") or "")
        if not re.fullmatch(r"[1-9]\d*", release_id):
            raise RuntimeError(
                "This Discogs master has no usable main_release. "
                "Please paste the URL of a specific release."
            )

    release = dg_get(f"/releases/{release_id}", progress=progress)
    if not isinstance(release, dict) or not release.get("tracklist"):
        raise RuntimeError("Discogs release has no usable tracklist")
    if str(release.get("id") or "") != release_id:
        raise RuntimeError("Discogs returned a different release identifier")

    rows = _manual_edition_rows(identity, _discogs_entries(identity, release))
    for row in rows:
        row.update({
            "manual": True,
            "via": "id",
            "url": f"https://www.discogs.com/release/{release_id}",
            "reference_url": f"https://www.discogs.com/{'master' if master_id else 'release'}/{ident}",
            "edition_review": bool(master_id),
        })
        if master_id:
            row["master_mbid"] = f"discogs_master_{master_id}"
    return rows


def _manual_shazam(ident, identity, progress):
    item = shazam.track_about(ident)

    if not item or not item.get("name"):
        return []

    item = {**item, "key": item.get("key") or ident}

    rows = shazam_candidates(item, identity, progress=progress, via="id")
    for row in rows:
        ok, details = manual_compatible(identity, row)
        if ok:
            row.update(details, identity_mismatch=False)
    return rows

def _manual_itunes(kind, ident, identity, progress):
    """
    Résout une référence Apple Music donnée par son ID numérique
    (extrait de l'URL par parse_reference). Contrairement à itunes_fetch,
    qui attend une URL complète, cette fonction connaît le type (track /
    album / artist) et appelle lookup directement avec l'ID.
    """
    if progress:
        progress("itunes_fetch", label=ident)

    if kind == "itunes_track":
        results = itunes_source.lookup(ident)
        return [item for item in results if item["mbid"] == f"it_{ident}" and item.get("album")]
    if kind == "itunes_album":
        results = itunes_source.lookup(ident, entity="song")
        entries = [
            {**item, "album_matches": same_album(identity.get("album"), item.get("album"))}
            for item in results if item.get("track_number")
        ]
        return _manual_edition_rows(identity, entries)
    if kind == "itunes_artist":
        results = itunes_source.lookup(ident, entity="song")
        rows = []
        for item in results:
            if item.get("track_number"):
                ok, details = manual_compatible(identity, item)
                if ok:
                    rows.append({**item, **details})
        return rows
    return []


def _manual_youtube(ident, identity):
    url = f"https://www.youtube.com/watch?v={ident}"
    response = http_session().get(
        "https://www.youtube.com/oembed",
        params={"url": url, "format": "json"},
        timeout=(8, 20),
    )
    response.raise_for_status()
    video = response.json()
    title = str(video.get("title") or "").strip()
    if not title:
        raise RuntimeError("YouTube did not return a video title")

    title = re.sub(
        r"\s*(?:\(|\[)(?:official\s+(?:music\s+)?(?:video|audio|visualizer)|"
        r"(?:official\s+)?lyric(?:s)?(?:\s+video)?)(?:\)|\])\s*$",
        "", title, flags=re.I,
    ).strip() or title
    performer_credit = re.fullmatch(
        r"(.+?)\s+performed by\s+(.+)", title, flags=re.I
    )
    if performer_credit:
        name, artist = (part.strip(" \"“”") for part in performer_credit.groups())
    else:
        artist, name = split_artist_title(title) or ("", title)
    if not artist:
        channel = str(video.get("author_name") or "").strip()
        if channel.endswith(" - Topic"):
            artist = channel.removesuffix(" - Topic").strip()

    row = {
        "mbid": f"yt_{ident}",
        "name": name,
        "artist": artist,
        "source": "youtube",
        "score": 0.0,
        "duration": 0,
        "url": url,
    }
    # The same video can be submitted for several files. Propose it only
    # where its title is compatible with the individual file.
    ok, details = manual_compatible(identity, row)
    if ok and performer_credit:
        details["version_review"] = True
        details["artist_review"] = details["artist_review"] or (
            norm(artist) != norm(identity.get("artist"))
        )
    return [{**row, **details}] if ok else []


def _manual_spotify(ident, identity):
    url = f"https://open.spotify.com/track/{ident}"
    response = http_session().get(
        "https://open.spotify.com/oembed",
        params={"url": url},
        timeout=(8, 20),
    )
    response.raise_for_status()
    title = str(response.json().get("title") or "").strip()
    if not title:
        raise RuntimeError("Spotify did not return a track title")

    row = {
        "mbid": f"sp_{ident}",
        "name": title,
        "source": "spotify",
        "score": 0.0,
        "duration": 0,
        "url": url,
    }
    ok, details = manual_compatible(identity, row)
    return [{**row, **details}] if ok else []


SPOTIFY_ALBUM_LOCK = threading.Lock()


class _SpotifyAlbumPage(HTMLParser):
    def __init__(self):
        super().__init__()
        self.album = {}
        self.tracks = []
        self.positions = {}
        self.position = None
        self.row = None
        self.depth = 0
        self.artist_text = None

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "meta":
            field = attrs.get("property") or attrs.get("name")
            value = attrs.get("content", "")
            if field == "og:title":
                self.album["name"] = value
            elif field == "og:image":
                self.album["artwork"] = value
            elif field == "music:release_date":
                self.album["release_date"] = value
            elif field == "music:song":
                self.position = self.positions.setdefault(value.rsplit("/", 1)[-1], {})
            elif self.position is not None and field in ("music:song:disc", "music:song:track"):
                key = "disc_number" if field.endswith(":disc") else "track_number"
                self.position[key] = value

        if tag == "div":
            if attrs.get("data-testid") == "track-row" and self.row is None:
                self.row = {"name": attrs.get("aria-label", ""), "artists": []}
            if self.row is not None:
                self.depth += 1

        if tag == "a" and self.row is not None:
            href = attrs.get("href", "")
            match = re.fullmatch(r"/track/([A-Za-z0-9]{22})", href)
            if match:
                self.row["id"] = match[1]
            elif href.startswith("/artist/"):
                self.artist_text = []

    def handle_data(self, data):
        if self.artist_text is not None:
            self.artist_text.append(data)

    def handle_endtag(self, tag):
        if tag == "a" and self.artist_text is not None:
            artist = "".join(self.artist_text).strip()
            if artist:
                self.row["artists"].append({"name": artist})
            self.artist_text = None

        if tag == "div" and self.row is not None:
            self.depth -= 1
            if self.depth == 0:
                if self.row.get("id") and self.row.get("name"):
                    self.tracks.append(self.row)
                self.row = None


def _spotify_public_album(ident):
    response = http_session().get(
        f"https://open.spotify.com/album/{ident}", timeout=(8, 20)
    )
    response.raise_for_status()
    page = _SpotifyAlbumPage()
    page.feed(response.text)
    page.close()
    if not page.album.get("name") or not page.tracks:
        raise RuntimeError("Spotify did not expose the track list on this public album page.")

    tracks = [
        {**track, **page.positions.get(track["id"], {})}
        for track in page.tracks
    ]
    return page.album, tracks


@lru_cache(maxsize=8)
def _spotify_album(ident):
    client_id = os.getenv("SPOTIFY_CLIENT_ID", "").strip()
    secret = os.getenv("SPOTIFY_CLIENT_SECRET", "").strip()
    if not client_id or not secret:
        return _spotify_public_album(ident)

    session = http_session()
    token = session.post(
        "https://accounts.spotify.com/api/token",
        auth=(client_id, secret),
        data={"grant_type": "client_credentials"},
        timeout=(8, 20),
    )
    token.raise_for_status()
    headers = {"Authorization": f"Bearer {token.json()['access_token']}"}
    market = os.getenv("SPOTIFY_MARKET", "GB").strip().upper() or "GB"
    url = f"https://api.spotify.com/v1/albums/{ident}"
    response = session.get(url, headers=headers, params={"market": market}, timeout=(8, 20))
    response.raise_for_status()
    album = response.json()
    page = album["tracks"]
    tracks = list(page["items"])
    while page.get("next"):
        response = session.get(
            f"{url}/tracks", headers=headers,
            params={"market": market, "offset": len(tracks)},
            timeout=(8, 20),
        )
        response.raise_for_status()
        page = response.json()
        if not page["items"]:
            break
        tracks.extend(page["items"])
    return album, tracks


def _manual_spotify_album(ident, identity):
    with SPOTIFY_ALBUM_LOCK:
        album, tracks = _spotify_album(ident)
    title = album["name"]
    entries = [
        {
            "artwork": album.get("artwork") or next((image["url"] for image in album.get("images", [])), ""),
            "mbid": f"sp_{track['id']}",
            "name": track["name"],
            "artist": ", ".join(artist["name"] for artist in track.get("artists", [])),
            "source": "spotify",
            "score": 0.0,
            "duration": round((track.get("duration_ms") or 0) / 1000),
            "album": title,
            "album_type": album.get("album_type", ""),
            "year": (album.get("release_date") or "")[:4],
            "disc_number": str(track.get("disc_number") or ""),
            "track_number": str(track.get("track_number") or ""),
            "album_matches": same_album(identity.get("album"), title),
            "url": f"https://open.spotify.com/track/{track['id']}",
        }
        for track in tracks if track.get("id") and track.get("name")
    ]
    return _manual_edition_rows(identity, entries)


def _manual_one(kind, ident, identity, progress):
    if kind == "youtube_video":
        return _manual_youtube(ident, identity)

    if kind == "spotify_track":
        return _manual_spotify(ident, identity)
    if kind == "spotify_album":
        return _manual_spotify_album(ident, identity)

    if kind == "shazam_track":
        return _manual_shazam(ident, identity, progress)

    if kind in ("discogs_release", "discogs_master"):
        return _manual_discogs(kind, ident, identity, progress)

    if kind == "mb_recording":
        return _manual_mb_recording(ident, identity, progress)

    if kind == "mb_release":
        return _manual_mb_release(ident, identity, progress)

    if kind == "acoustid_track":
        return _manual_acoustid(ident, identity, progress)

    # ── Bandcamp ──
    if kind in ("bandcamp_album", "bandcamp_track"):
        return bandcamp_fetch(ident, identity, progress)

    # ── Apple Music / iTunes ──
    if kind in ("itunes_track", "itunes_album", "itunes_artist"):
        return _manual_itunes(kind, ident, identity, progress)


    return []


def manual_candidates(ref, identity, progress=None):
    """
    Propositions pour une référence donnée à la main. Les lignes
    retournées portent manual=True.
    """
    parsed = parse_reference(ref)

    if not parsed:
        raise ValueError("Unrecognized reference")

    kind, ident = parsed

    kinds = (
        ["mb_recording", "mb_release", "acoustid_track"]
        if kind == "uuid"
        else [kind]
    )

    last_error = None

    for current in kinds:
        try:
            rows = _manual_one(current, ident, identity, progress)
        except (requests.HTTPError, RuntimeError) as exc:
            if kind != "uuid":
                raise
            last_error = exc
            continue

        if rows:
            proposals = []
            for row in rows:
                row = dict(row)
                ok, details = manual_compatible(identity, row)
                if ok:
                    for key, value in details.items():
                        row.setdefault(key, value)
                elif not row.get("position_only"):
                    row["artist_review"] = True
                    row["version_review"] = True
                row["manual"] = True
                proposals.append(row)
            return proposals

    if last_error:
        raise last_error

    return []

# ─── Bandcamp ──────────────────────────────────────────────────────────────────

def bandcamp_search(identity, progress=None, tag=None):
    """
    Recherche Bandcamp.
    - Si `tag` est fourni : recherche par genre/tag.
    - Sinon : recherche par artiste + titre (nécessite [stealth]).
    Retourne une liste de dicts compatibles.
    """
    if not bandcamp_source.available():
        raise RuntimeError("py_bandcamp is not installed")

    artist = identity.get("artist", "")
    title = identity.get("name", "")
    album = identity.get("album", "")

    rows = []

    if tag:
        # Recherche par tag/genre (fonctionne sans [stealth])
        if progress:
            progress("bandcamp_search", label=f"tag: {tag}")

        try:
            results = bandcamp_source.search_tag(tag, limit=10)
        except Exception as exc:
            raise RuntimeError(f"Bandcamp tag search failed: {exc}")

        for item in results:
            # Filtrer : si on a un artiste, vérifier qu'il correspond
            if artist and not is_generic_artist(artist):
                if not similarity(
                    clean_title(artist), clean_title(item.get("artist"))
                ) >= .5:
                    continue

            if title and not is_generic_artist(title):
                if not similarity(
                    clean_title(title), clean_title(item.get("name"))
                ) >= .5:
                    continue

            ok, details = compatible(identity, item)

            if ok:
                item["album"] = item.get("album") or album
                rows.append({**item, **details})

        return rows

    # Recherche par artiste + titre (nécessite [stealth])
    if not title:
        return []

    if is_generic_artist(artist) and not album:
        return []

    query = f"{main_artist(artist)} {clean_title(title)}"

    if progress:
        progress("bandcamp_search", label=query)

    try:
        results = bandcamp_source.search_tracks(query, limit=8)
    except Exception as exc:
        # [stealth] absent : essayer par album
        if album:
            try:
                album_results = bandcamp_source.search_albums(
                    f"{main_artist(artist)} {album}", limit=5
                )
                for item in album_results:
                    ok, details = compatible(identity, item)
                    if ok:
                        rows.append({**item, **details})
                return rows
            except Exception:
                pass
        raise RuntimeError(f"Bandcamp search failed: {exc}")

    for item in results:
        ok, details = compatible(identity, item)

        if ok:
            item["album"] = item.get("album") or album
            rows.append({**item, **details})

    return rows


def bandcamp_fetch(url, identity, progress=None):
    """
    Récupère les métadonnées d'un album/piste Bandcamp depuis son URL.
    Retourne une liste de candidats (une par piste de l'album, ou la
    piste seule).
    """
    if not bandcamp_source.available():
        raise RuntimeError("py_bandcamp is not installed")

    if progress:
        progress("bandcamp_fetch", label=url)

    # Déterminer si c'est un album ou une piste
    if "/album/" in url:
        album, tracks = bandcamp_source.fetch_album(url)

        entries = [
            {
                **album,
                **track,
                "mbid": f"bc_t_{track['track_number']}",
                "album_matches": same_album(identity.get("album"), track.get("album")),
            }
            for track in tracks
        ]
        return _manual_edition_rows(identity, entries)

    elif "/track/" in url:
        return [bandcamp_source.fetch_track(url)]

    else:
        raise RuntimeError(
            f"Not a Bandcamp album or track URL: {url}"
        )


# ─── Apple Music / iTunes ─────────────────────────────────────────────────────

def itunes_search(identity, progress=None, tag=None):
    """
    Recherche Apple Music / iTunes.
    - Si `tag` est fourni : recherche par genre.
    - Sinon : recherche par artiste + titre.
    """
    artist = identity.get("artist", "")
    title = identity.get("name", "")
    album = identity.get("album", "")

    if tag:
        if progress:
            progress("itunes_search", label=f"genre: {tag}")

        results = itunes_source.search(tag, entity="song", limit=25)

    else:
        if not title:
            return []

        query = f"{main_artist(artist)} {clean_title(title)}"

        if progress:
            progress("itunes_search", label=query)

        results = itunes_source.search(query, entity="song", limit=25)

    rows = []

    for item in results:
        ok, details = compatible(identity, item)

        if ok:
            item["album"] = item.get("album") or album
            rows.append({**item, **details})

    return rows


def itunes_fetch(url, identity, progress=None):
    """
    Récupère les métadonnées depuis une URL Apple Music.
    """
    if progress:
        progress("itunes_fetch", label=url)

    parsed = itunes_source.parse_apple_music_url(url)

    if not parsed:
        raise RuntimeError(f"Not a valid Apple Music URL: {url}")

    kind, item_id = parsed
    rows = []

    if kind == "track":
        results = itunes_source.fetch_by_url(url)

        for item in results:
            ok, details = manual_compatible(identity, item)

            if ok:
                rows.append({**item, **details, "manual": True})

        if not rows and results:
            rows = [{
                **results[0],
                "manual": True,
                "artist_review": True,
            }]

    elif kind == "album":
        results = itunes_source.fetch_by_url(url)

        for item in results:
            ok, details = manual_compatible(identity, item)

            if ok:
                rows.append({**item, **details, "manual": True})

        if not rows and results:
            rows = [{
                **results[0],
                "manual": True,
                "artist_review": True,
            }]

    elif kind == "artist":
        results = itunes_source.fetch_by_url(url)

        for item in results:
            ok, details = manual_compatible(identity, item)

            if ok:
                rows.append({**item, **details, "manual": True})

    return rows
