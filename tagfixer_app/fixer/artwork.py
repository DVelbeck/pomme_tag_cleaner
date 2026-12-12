import base64
from io import BytesIO

import mutagen
from mutagen.flac import FLAC, Picture
from mutagen.id3 import APIC, ID3
from mutagen.mp4 import MP4, MP4Cover
from PIL import Image

from . import catalog


def source(candidate):
    if candidate.get("artwork"):
        return candidate["artwork"]
    release = str(candidate.get("release_mbid") or "")
    if catalog.re.fullmatch(catalog.UUID_RE, release, catalog.re.I):
        return f"https://coverartarchive.org/release/{release}/front-500"
    return ""


def download(url, fallback=True):
    with catalog.http_session().get(url, stream=True, timeout=(8, 25)) as response:
        if response.status_code == 404:
            response.close()
            match = catalog.re.fullmatch(
                r"https://coverartarchive.org/release/(" + catalog.UUID_RE + r")/front-500",
                url,
            )
            if fallback and match:
                release = catalog.mb_get("release", match[1], inc="release-groups")
                group = (release.get("release-group") or {}).get("id", "")
                if catalog.re.fullmatch(catalog.UUID_RE, group, catalog.re.I):
                    return download(
                        f"https://coverartarchive.org/release-group/{group}/front-500",
                        fallback=False,
                    )
            return None
        response.raise_for_status()
        data = bytearray()
        for chunk in response.iter_content(65536):
            data.extend(chunk)
            if len(data) > 15 * 1024 * 1024:
                raise ValueError("Artwork exceeds 15 MB")
    with Image.open(BytesIO(data)) as image:
        image.load()
        image.thumbnail((2000, 2000))
        output = BytesIO()
        image.convert("RGB").save(output, format="JPEG", quality=92)
    return output.getvalue()


def snapshot(path):
    audio = mutagen.File(path)
    if audio is None:
        raise ValueError("Unsupported artwork file format")
    if isinstance(audio, MP4):
        return {"kind": "mp4", "pictures": [
            {"data": base64.b64encode(bytes(p)).decode(), "format": int(p.imageformat)}
            for p in (audio.tags or {}).get("covr", [])
        ]}
    if isinstance(audio, FLAC):
        return {"kind": "flac", "pictures": [
            base64.b64encode(p.write()).decode() for p in audio.pictures
        ]}
    if isinstance(audio.tags, ID3) or path.lower().endswith((".mp3", ".aif", ".aiff", ".wav")):
        return {"kind": "id3", "pictures": [
            {"data": base64.b64encode(p.data).decode(), "mime": p.mime,
             "type": int(p.type), "desc": p.desc, "encoding": int(p.encoding)}
            for p in (audio.tags.getall("APIC") if audio.tags else [])
        ]}
    raise ValueError("Artwork supports MP3, M4A/MP4, FLAC, AIFF and WAV")


def restore(path, state):
    audio = mutagen.File(path)
    if audio.tags is None:
        audio.add_tags()
    if state["kind"] == "mp4" and isinstance(audio, MP4):
        audio.tags.pop("covr", None)
        if state["pictures"]:
            audio.tags["covr"] = [
                MP4Cover(base64.b64decode(p["data"]), imageformat=p["format"])
                for p in state["pictures"]
            ]
    elif state["kind"] == "flac" and isinstance(audio, FLAC):
        audio.clear_pictures()
        for data in state["pictures"]:
            audio.add_picture(Picture(base64.b64decode(data)))
    elif state["kind"] == "id3" and isinstance(audio.tags, ID3):
        audio.tags.delall("APIC")
        for p in state["pictures"]:
            audio.tags.add(APIC(
                encoding=p["encoding"], mime=p["mime"], type=p["type"],
                desc=p["desc"], data=base64.b64decode(p["data"]),
            ))
    else:
        raise ValueError("File format has changed")
    audio.save()


def write(path, data, previous):
    encoded = base64.b64encode(data).decode()
    if previous["kind"] == "mp4":
        pictures = [{"data": encoded, "format": int(MP4Cover.FORMAT_JPEG)}]
    elif previous["kind"] == "flac":
        picture = Picture()
        picture.type, picture.mime, picture.data = 3, "image/jpeg", data
        with Image.open(BytesIO(data)) as image:
            picture.width, picture.height = image.size
        picture.depth = 24
        pictures = [base64.b64encode(picture.write()).decode()]
    else:
        pictures = [{"data": encoded, "mime": "image/jpeg", "type": 3, "desc": "", "encoding": 3}]
    restore(path, {"kind": previous["kind"], "pictures": pictures})
