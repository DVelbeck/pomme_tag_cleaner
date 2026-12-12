from pathlib import Path
import re

import mutagen


def first(tags, key):
    value = tags.get(key, [])

    if isinstance(value, (list, tuple)):
        return str(value[0]).strip() if value else ""

    return str(value or "").strip()


def read(path):
    if not path or not Path(path).is_file():
        return {}, 0

    audio = mutagen.File(path, easy=True)

    if audio is None:
        return {}, 0

    tags = audio.tags or {}

    year = re.match(
        r"^\d{4}",
        first(tags, "date") or first(tags, "originaldate"),
    )

    def numeric(key):
        match = re.match(r"\s*(\d+)", first(tags, key))
        if match and int(match.group(1)):
            return str(int(match.group(1)))
        return ""

    return {
        "name": first(tags, "title"),
        "artist": first(tags, "artist"),
        "album": first(tags, "album"),
        "year": year.group() if year else "",
        "disc_number": numeric("discnumber"),
        "track_number": numeric("tracknumber"),
    }, round(getattr(audio.info, "length", 0) or 0)
