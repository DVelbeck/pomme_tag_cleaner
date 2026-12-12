#!/usr/bin/env bash
set -euo pipefail

# Installation à côté de setup.sh, sans modifier une ancienne installation.

SETUP_DIR="$(cd "$(dirname "$0")" && pwd -P)"
cd "$SETUP_DIR"

if [ -e tagfixer_app ]; then
  echo "Le dossier tagfixer_app existe déjà : installation annulée."
  echo "Installation existante : lance bash tagfixer_app/start.sh pour appliquer les migrations au démarrage."
  echo "Renomme le dossier seulement si tu souhaites une nouvelle installation."
  exit 1
fi

if [ "$(uname -s)" != "Darwin" ]; then
  echo "macOS est nécessaire pour contrôler l'application Music."
  exit 1
fi

unset PYTHONHOME PYTHONPATH VIRTUAL_ENV || true

PYTHON=""

for candidate in \
  /opt/homebrew/opt/python@3.13/bin/python3.13 \
  /opt/homebrew/opt/python@3.12/bin/python3.12 \
  /opt/homebrew/opt/python@3.14/bin/python3.14 \
  /usr/local/opt/python@3.13/bin/python3.13 \
  /usr/local/opt/python@3.12/bin/python3.12 \
  /usr/local/opt/python@3.14/bin/python3.14 \
  python3.13 python3.12 python3.14 python3.11 python3.10 python3
do
  resolved="$(command -v "$candidate" 2>/dev/null || true)"
  [ -n "$resolved" ] || continue

  if "$resolved" -c '
import sys
raise SystemExit(0 if (3,10) <= sys.version_info[:2] <= (3,14) else 1)
' >/dev/null 2>&1; then
    base="$("$resolved" -c '
import sys
print(getattr(sys, "_base_executable", sys.executable))
' 2>/dev/null || true)"

    if [ -n "$base" ] && [ -x "$base" ]; then
      PYTHON="$base"
      break
    fi
  fi
done

if [ -z "$PYTHON" ]; then
  echo "Aucun Python 3.10 à 3.14 accessible n'a été trouvé."
  echo "Avec Homebrew :"
  echo "  brew install python@3.13"
  echo "Puis relance ce script."
  exit 1
fi

mkdir tagfixer_app
cd tagfixer_app
APP="$(pwd -P)"

trap 'echo ""; echo "Installation interrompue dans : $APP"; echo "Les anciennes installations n’ont pas été modifiées."' ERR

echo "Installation : $APP"
echo "Python : $PYTHON"

printf 'tagfixer-access-test\n' > .access-test

"$PYTHON" -c '
from pathlib import Path
assert Path(".access-test").read_text().strip() == "tagfixer-access-test"
'

rm .access-test

"$PYTHON" -m venv venv
VPY="$APP/venv/bin/python"

"$VPY" -m pip install --upgrade pip
"$VPY" -m pip install "Django>=5.2.8,<6" requests mutagen Pillow

# Bandcamp : source facultative. Le [stealth] extra permet la recherche
# par mot-clé (challenge Fastly). Sans lui, seul le tag/genre et la
# lecture de pages fonctionnent.
BANDCAMP_OK=0

"$VPY" -m pip install "py_bandcamp[stealth]" || \
  "$VPY" -m pip install py_bandcamp || true

if "$VPY" -c "from py_bandcamp import BandCamp" >/dev/null 2>&1; then
  BANDCAMP_OK=1
fi

# ShazamIO : source facultative. Un échec d'installation n'arrête pas
# le script ; la source Shazam sera simplement signalée « indisponible ».
# Sur Python 3.13+, pydub a besoin de audioop-lts : essayé en second.
SHAZAM_OK=0

"$VPY" -m pip install shazamio || true

for attempt in 1 2; do
  if "$VPY" -c "from shazamio import Shazam" >/dev/null 2>&1; then
    SHAZAM_OK=1
    break
  fi

  if [ "$attempt" = "1" ]; then
    echo "ShazamIO ne s'importe pas : essai avec audioop-lts (Python 3.13+)…"
    "$VPY" -m pip install audioop-lts || true
  fi
done

if [ "$SHAZAM_OK" != "1" ]; then
  echo ""
  echo "⚠️ ShazamIO n'a pas pu être installé ou importé."
  echo "   L'installation continue sans la source Shazam."
  echo ""
fi

"$VPY" -m django startproject tagfixer .
"$VPY" manage.py startapp fixer

mkdir -p fixer/templates/fixer

"$VPY" - <<'PY'
from pathlib import Path

p = Path("tagfixer/settings.py")
s = p.read_text(encoding="utf-8")

s = s.replace(
    "'django.contrib.staticfiles',",
    "'django.contrib.staticfiles',\n    'fixer',",
    1,
)

s += """
ALLOWED_HOSTS = ["127.0.0.1", "localhost"]
DATABASES["default"]["OPTIONS"] = {"timeout": 30}
"""

p.write_text(s, encoding="utf-8")
PY

cat > tagfixer/urls.py <<'EOF'
from django.urls import include, path

urlpatterns = [path("", include("fixer.urls"))]
EOF

cat > fixer/models.py <<'EOF'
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
EOF

cat > fixer/migrations/0001_initial.py <<'EOF'
# Generated by Django 5.2.18 on 2026-10-24 23:35

import django.db.models.deletion
from django.db import migrations, models


class Migration(migrations.Migration):

    initial = True

    dependencies = [
    ]

    operations = [
        migrations.CreateModel(
            name='Fingerprint',
            fields=[
                ('id', models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name='ID')),
                ('pid', models.CharField(max_length=32, unique=True)),
                ('path', models.TextField()),
                ('size', models.BigIntegerField(default=0)),
                ('mtime_ns', models.BigIntegerField(default=0)),
                ('fp', models.TextField()),
                ('duration', models.IntegerField(default=0)),
            ],
        ),
        migrations.CreateModel(
            name='Track',
            fields=[
                ('id', models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name='ID')),
                ('pid', models.CharField(max_length=32, unique=True)),
                ('path', models.TextField(blank=True)),
                ('current', models.JSONField(default=dict)),
                ('identity', models.JSONField(default=dict)),
                ('embedded', models.JSONField(default=dict)),
                ('fp', models.TextField(blank=True)),
                ('fingerprint_duration', models.IntegerField(default=0)),
                ('music_duration', models.IntegerField(default=0)),
                ('file_duration', models.IntegerField(default=0)),
                ('status', models.CharField(default='new', max_length=20)),
                ('notes', models.JSONField(default=list)),
                ('error', models.TextField(blank=True)),
            ],
        ),
        migrations.CreateModel(
            name='Change',
            fields=[
                ('id', models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name='ID')),
                ('old', models.JSONField()),
                ('new', models.JSONField()),
                ('at', models.DateTimeField(auto_now_add=True)),
                ('reverted', models.BooleanField(default=False)),
                ('track', models.ForeignKey(on_delete=django.db.models.deletion.CASCADE, related_name='changes', to='fixer.track')),
            ],
        ),
        migrations.CreateModel(
            name='Candidate',
            fields=[
                ('id', models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name='ID')),
                ('data', models.JSONField(default=dict)),
                ('track', models.ForeignKey(on_delete=django.db.models.deletion.CASCADE, related_name='candidates', to='fixer.track')),
            ],
        ),
    ]
EOF

cat > fixer/migrations/0002_track_playlist.py <<'EOF'
# Generated by Django 5.2.18 on 2026-11-13 23:44

from django.db import migrations, models


class Migration(migrations.Migration):

    dependencies = [
        ('fixer', '0001_initial'),
    ]

    operations = [
        migrations.AddField(
            model_name='track',
            name='playlist',
            field=models.TextField(blank=True, default=''),
        ),
        migrations.AddField(
            model_name='track',
            name='removed_from_playlist',
            field=models.BooleanField(default=False),
        ),
    ]
EOF

cat > fixer/music.py <<'EOF'
import subprocess

FIELDS = (
    "name",
    "artist",
    "album",
    "year",
    "disc_number",
    "track_number",
)

READ = '''
on cleanText(v)
  set s to v as text
  set oldDelimiters to AppleScript's text item delimiters
  repeat with sep in {tab, return, linefeed}
    set AppleScript's text item delimiters to (sep as text)
    set parts to text items of s
    set AppleScript's text item delimiters to " "
    set s to parts as text
  end repeat
  set AppleScript's text item delimiters to oldDelimiters
  return s
end cleanText

on run argv
  set output to ""
  tell application "Music"
    repeat with t in tracks of playlist (item 1 of argv)
      set p to ""
      try
        set loc to location of t
        if loc is not missing value then
          set p to POSIX path of loc
        end if
      end try

      set d to 0
      try
        set d to round (duration of t)
      end try

      set dn to 0
      try
        set dn to disc number of t
      end try

      set output to output & (persistent ID of t) & tab & ¬
        my cleanText(name of t) & tab & ¬
        my cleanText(artist of t) & tab & ¬
        my cleanText(album of t) & tab & ¬
        (year of t as text) & tab & ¬
        (dn as text) & tab & ¬
        (track number of t as text) & tab & ¬
        (d as text) & tab & p & linefeed
    end repeat
  end tell
  return output
end run
'''

PLAYLISTS = '''
tell application "Music"
  set output to ""
  repeat with p in user playlists
    set output to output & (name of p) & linefeed
  end repeat
  return output
end tell
'''

READ_ONE = '''
on run argv
  tell application "Music"
    set t to first track of library playlist 1 whose persistent ID is (item 1 of argv)
    return (name of t) & character id 31 & ¬
      (artist of t) & character id 31 & ¬
      (album of t) & character id 31 & ¬
      (year of t as text) & character id 31 & ¬
      (disc number of t as text) & character id 31 & ¬
      (track number of t as text)
  end tell
end run
'''

WRITE = '''
on run argv
  tell application "Music"
    set t to first track of library playlist 1 whose persistent ID is (item 1 of argv)
    set name of t to item 2 of argv
    set artist of t to item 3 of argv
    set album of t to item 4 of argv
    set year of t to ((item 5 of argv) as integer)
    set disc number of t to ((item 6 of argv) as integer)
    set track number of t to ((item 7 of argv) as integer)
  end tell
end run
'''

REMOVE = '''
on run argv
  tell application "Music"
    set pl to user playlist (item 1 of argv)

    if special kind of pl is not none then
      error "Removal refused: special playlist."
    end if

    if smart of pl then
      error "Removal refused: smart playlist."
    end if

    set hits to every track of pl whose persistent ID is (item 2 of argv)
    repeat with t in hits
      delete t
    end repeat
  end tell
end run
'''


def osa(script, *args):
    result = subprocess.run(
        ["osascript", "-", *map(str, args)],
        input=script,
        capture_output=True,
        text=True,
        timeout=180,
    )

    if result.returncode:
        raise RuntimeError(
            result.stderr.strip() or "AppleScript error"
        )

    return result.stdout


def number(value):
    try:
        return str(max(0, int(str(value or "0").split("/")[0])))
    except (TypeError, ValueError):
        return "0"


def list_playlists():
    return sorted(
        {
            line.strip()
            for line in osa(PLAYLISTS).splitlines()
            if line.strip()
        },
        key=str.casefold,
    )


def read_playlist(name):
    rows = []

    for line in osa(READ, name).splitlines():
        p = line.split("\t", 8)

        if len(p) != 9:
            continue

        current = dict(zip(FIELDS, p[1:7]))

        for field in ("year", "disc_number", "track_number"):
            if current[field] == "0":
                current[field] = ""

        rows.append({
            "pid": p[0],
            "current": current,
            "music_duration": int(number(p[7])),
            "path": p[8],
        })

    return rows


def read_tags(pid):
    values = osa(READ_ONE, pid).rstrip("\n").split("\x1f")

    if len(values) != len(FIELDS):
        raise RuntimeError("Unable to read current Music tags")

    result = dict(zip(FIELDS, values))

    for field in ("year", "disc_number", "track_number"):
        if result[field] == "0":
            result[field] = ""

    return result


def write_tags(pid, values):
    args = [
        number(values.get(field))
        if field in ("year", "disc_number", "track_number")
        else str(values.get(field) or "")
        for field in FIELDS
    ]

    osa(WRITE, pid, *args)


def remove_from_playlist(playlist, pid):
    osa(REMOVE, playlist, pid)


def file_path(pid):
    return osa('''
on run argv
  tell application "Music"
    set t to first track of library playlist 1 whose persistent ID is (item 1 of argv)
    set loc to location of t
    if loc is missing value then error "No local file available."
    return POSIX path of loc
  end tell
end run
''', pid).strip()
EOF

cat > fixer/embedded.py <<'EOF'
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
EOF

cat > fixer/matching.py <<'EOF'
import re
import unicodedata
from difflib import SequenceMatcher


# ─── Normalisation ───────────────────────────────────────────────────────────

QUOTES = re.compile(r'["\u201c\u201d\u201e\u00ab\u00bb]')

# "01 - ", "7. ", "12) " en début de titre
TRACKNUM = re.compile(r"^\s*\d{1,3}\s*[-\u2013\u2014.)]\s+")

# Séparateur "Artiste - Titre" (tiret avec espaces, ou tiret long)
SEPARATOR = re.compile(
    r"\s+[-\u2010\u2011\u2013\u2014\u2212]\s+"
    r"|\s*[\u2013\u2014\u2212]\s*"
)

LETTER = re.compile(r"[^\W\d_]")

# Une partie droite qui commence par un mot de version n'est pas un titre
START_VERSION = re.compile(
    r"^(?:\d{4}\s+)?(?:remaster(?:ed)?|remix|rmx|mix|edit|live|acoustic|"
    r"instrumental|karaoke|extended|radio|dub|demo|mono|stereo|"
    r"version|rework|remake|unplugged)\b",
    re.I,
)

GENERIC_ARTISTS = {
    "various artists", "various", "va", "v a", "divers",
    "artistes divers", "artistes varies", "varios artistas",
    "compilation", "unknown", "unknown artist", "inconnu",
    "artiste inconnu", "multiple artists", "multi interpretes",
    "original soundtrack", "soundtrack", "ost",
}

ARTIST_SPLIT = re.compile(
    r"\s*(?:,|;|/|&|\+|\band\b|\bet\b|\bx\b|\bvs\.?|"
    r"\bfeaturing\b|\bfeat\.?|\bft\.?|\bpresents?\b)\s*",
    re.I,
)

FEAT_ARTIST = re.compile(
    r"\s*[\(\[]?(?:featuring|feat|ft)\b\.?:?\s*.*$",
    re.I,
)


def norm(value):
    value = unicodedata.normalize(
        "NFKD", str(value or "")
    ).casefold()

    value = "".join(
        char for char in value
        if not unicodedata.combining(char)
    )

    value = value.replace("&", " and ")

    return " ".join(re.findall(r"[^\W_]+", value))


def similarity(left, right):
    left, right = norm(left), norm(right)

    if not left or not right:
        return 0.0

    return SequenceMatcher(None, left, right).ratio()


def is_generic_artist(value):
    n = norm(value)
    return not n or n in GENERIC_ARTISTS


def main_artist(value):
    """Artiste sans la partie 'feat. …'."""
    value = str(value or "")
    return FEAT_ARTIST.sub("", value).strip() or value.strip()


def lead_artist(value):
    """Premier artiste d'un crédit multiple."""
    value = str(value or "")
    return ARTIST_SPLIT.split(value)[0].strip() or value.strip()


def artist_parts(value):
    return [
        part for part in
        (norm(item) for item in ARTIST_SPLIT.split(str(value or "")))
        if part
    ]

def title_similarity(a, b):
    return similarity(clean_title(a), clean_title(b))


def artist_similarity(wanted, found):
    """
    Compare deux crédits d'artistes. 'Calvin Harris' est compatible
    avec 'Calvin Harris feat. Ayah Marar' ou 'Calvin Harris, Ayah Marar'.
    """
    full = similarity(wanted, found)

    w, f = artist_parts(wanted), artist_parts(found)

    if not w or not f:
        return full

    def covered(left, right):
        return min(
            max(SequenceMatcher(None, a, b).ratio() for b in right)
            for a in left
        )

    return max(full, covered(w, f), covered(f, w))


def same_album(left, right):
    a, b = norm(left), norm(right)

    if not a or not b:
        return False

    return a == b or SequenceMatcher(None, a, b).ratio() >= .88


# ─── Titres et versions ──────────────────────────────────────────────────────

REMASTER = re.compile(
    r"\s*[\(\[][^)\]]*\bremaster(?:ed)?\b[^)\]]*[\)\]]"
    r"|\s*[-–—]\s*(?:\d{4}\s+)?remaster(?:ed)?(?:\s+\d{4})?\s*$",
    re.I,
)
FEAT = re.compile(
    r"\s*[\(\[]\s*(?:featuring|feat|ft)\b\.?:?\s*[^)\]]*[\)\]]"
    r"|\s+(?:[-–—]\s*)?(?:featuring|feat|ft)\b\.?:?\s*.*$",
    re.I,
)
VERSION = re.compile(
    r"\b(?:remix|remixes|rmx|edits?|instrumental|mix|version|rework|remake|"
    r"unplugged|extended|radio|dub|live|acoustic|karaoke|demo|mono|stereo|sped|slowed)\b",
    re.I,
)


def clean_title(value):
    value = QUOTES.sub("", str(value or ""))
    value = REMASTER.sub("", value)
    value = FEAT.sub("", value)
    value = re.sub(
        r"[\(\[]([^)\]]+)[\)\]]",
        lambda m: "" if VERSION.search(m.group(1)) else m.group(0),
        value,
    )
    pieces = re.split(r"\s+[-–—]\s+", value)
    while len(pieces) > 1 and VERSION.search(pieces[-1]):
        pieces.pop()
    value = " - ".join(pieces)
    return re.sub(r"\s+", " ", value).strip(" -–—,;:")


def versions(value):
    # Inspect the original labels before clean_title removes them.
    value = QUOTES.sub("", str(value or ""))
    value = REMASTER.sub("", value)
    value = FEAT.sub("", value)
    value = re.sub(r"\brmx\b", "remix", value, flags=re.I)
    labels = [
        norm(m.group(1))
        for m in re.finditer(r"[\(\[]([^)\]]+)[\)\]]", value)
        if VERSION.search(m.group(1))
    ]
    labels += [
        norm(part) for part in re.split(r"\s+[-–—]\s+", value)[1:]
        if VERSION.search(part)
    ]
    words = tuple(sorted({item.casefold() for item in VERSION.findall(value)}))
    return tuple(sorted(set(labels))), words


def compatible(identity, candidate):
    if not identity.get("name"):
        return False, {}

    generic = is_generic_artist(identity.get("artist"))

    title_score = similarity(
        clean_title(identity["name"]),
        clean_title(candidate.get("name")),
    )

    artist_score = (
        1.0 if generic
        else artist_similarity(
            identity["artist"], candidate.get("artist")
        )
    )

    # Empreinte audio très sûre, mais texte différent : à vérifier.
    if candidate.get("identity_mismatch"):
        return True, {
            "title_similarity": title_score,
            "artist_similarity": 0.0 if generic else artist_score,
            "version_review": False,
            "artist_review": True,
        }

    wanted_labels, wanted_words = versions(identity["name"])
    found_labels, found_words = versions(candidate.get("name"))

    if (
        wanted_words
        and found_words
        and wanted_words != found_words
    ):
        return False, {}

    if wanted_labels and found_labels:
        if not all(
            max(similarity(a, b) for b in found_labels) >= .90
            for a in wanted_labels
        ):
            return False, {}

        if not all(
            max(similarity(a, b) for a in wanted_labels) >= .90
            for b in found_labels
        ):
            return False, {}

    if title_score < .90 or artist_score < .92:
        return False, {}

    return True, {
        "title_similarity": title_score,
        "artist_similarity": 0.0 if generic else artist_score,
        "version_review": (
            wanted_labels != found_labels
            or wanted_words != found_words
        ),
        "artist_review": generic,
    }


def manual_compatible(identity, candidate):
    """
    Version indulgente, utilisée quand l'utilisateur désigne lui-même
    la source (identifiant Discogs / MusicBrainz / AcoustID / Shazam).
    Seul le titre doit ressembler ; l'artiste ne bloque pas mais
    déclenche « à vérifier » s'il diffère.
    """
    best = None

    for variant in identity_variants(identity):
        title = similarity(
            clean_title(variant.get("name")),
            clean_title(candidate.get("name")),
        )

        generic = is_generic_artist(variant.get("artist"))

        artist = (
            1.0 if generic
            else artist_similarity(
                variant.get("artist"), candidate.get("artist")
            )
        )

        if best is None or (title, artist) > (best[0], best[1]):
            best = (title, artist, generic)

    if best is None or best[0] < .75:
        return False, {}

    title, artist, generic = best

    return True, {
        "title_similarity": title,
        "artist_similarity": 0.0 if generic else artist,
        "version_review": (
            versions(identity.get("name"))
            != versions(candidate.get("name"))
        ),
        "artist_review": generic or artist < .92,
    }


def pick_entry(identity, entries, check=compatible, positional=False):
    """
    Choisit dans une liste de pistes (tracklist d'une édition) celle qui
    correspond à l'identité. Si `positional` et qu'aucun titre ne
    correspond, retombe sur la position disque / numéro des tags.
    """
    best = None

    for entry in entries:
        probe = dict(entry)

        if entry.get("artist_unknown"):
            probe["artist"] = identity.get("artist") or ""

        ok, details = check(identity, probe)

        if not ok:
            continue

        if entry.get("artist_unknown"):
            details = {**details, "artist_review": True}

        rank = (
            details["title_similarity"]
            + details["artist_similarity"]
        )

        if best is None or rank > best[0]:
            best = (rank, {
                **entry,
                **details,
                "artist": probe["artist"],
            })

    if best:
        return best[1]

    if positional:
        disc = str(identity.get("disc_number") or "1")
        number = str(identity.get("track_number") or "")

        if number:
            for entry in entries:
                if (
                    entry.get("disc_number") == disc
                    and entry.get("track_number") == number
                ):
                    return {
                        **entry,
                        "title_similarity": similarity(
                            clean_title(identity.get("name")),
                            clean_title(entry.get("name")),
                        ),
                        "artist_similarity": 0.0,
                        "version_review": False,
                        "artist_review": True,
                        "position_only": True,
                    }

    return None


def reference_duration(track):
    for duration, source in (
        (track.music_duration, "music"),
        (track.file_duration, "file"),
        (track.fingerprint_duration, "fpcalc"),
    ):
        if duration:
            return duration, source

    return 0, "unknown"


def rank_key(track, candidate):
    reference, _ = reference_duration(track)
    duration = candidate.get("duration", 0)

    diff = (
        abs(reference - duration)
        if reference and duration
        else None
    )

    source_rank = {
        "acoustid": 0,
        "shazam": 1,
        "tags": 2,
        "discogs": 3,
        "bandcamp": 4,
        "itunes": 5,
    }.get(candidate.get("source", ""), 6)

    return (
        not candidate.get("manual", False),
        bool(
            candidate.get("version_review")
            or candidate.get("artist_review")
            or candidate.get("edition_review")
        ),
        0 if diff is not None and diff <= 3 else 1,
        not candidate.get("album_matches", False),
        source_rank,
        -candidate.get("score", 0),
        diff if diff is not None else 999999,
        candidate.get("year") or "9999",
    )


# ─── Réparation des tags mal formatés ────────────────────────────────────────

def split_artist_title(value, max_left=60):
    """
    'Calvin Harris - "Thinking About You" (feat X)'
      → ('Calvin Harris', 'Thinking About You (feat X)')
    Retourne None si la valeur ne ressemble pas à 'Artiste - Titre'.
    """
    value = TRACKNUM.sub("", QUOTES.sub("", str(value or ""))).strip()
    value = " ".join(value.split())

    parts = SEPARATOR.split(value, maxsplit=1)

    if len(parts) != 2:
        return None

    left, right = parts[0].strip(), parts[1].strip()

    if not left or not right or len(left) > max_left:
        return None

    if not LETTER.search(left) or not LETTER.search(right):
        return None

    if re.fullmatch(r"\d{1,4}", right) or re.fullmatch(r"\d{1,4}", left):
        return None

    # "Chanson - Remastered 2011", "Chanson - Live" : pas un artiste
    if START_VERSION.match(right):
        return None

    return left, right


def sanitize_identity(identity):
    """
    Nettoie l'identité de recherche (modifiée sur place).
    - retire guillemets et numéros de piste ;
    - sépare 'Artiste - Titre' quand l'artiste est générique
      (Various Artists…), vide, ou cohérent avec la partie gauche ;
    - sinon, mémorise des alternatives dans identity['_alts'].
    Retourne True si une correction structurelle a été faite.
    """
    artist = " ".join(
        QUOTES.sub("", str(identity.get("artist") or "")).split()
    )
    name = " ".join(
        TRACKNUM.sub(
            "", QUOTES.sub("", str(identity.get("name") or ""))
        ).split()
    )

    identity["artist"], identity["name"] = artist, name

    alts = []
    fixed = False

    split = split_artist_title(name)

    if split:
        left, right = split

        if (
            is_generic_artist(artist)
            or artist_similarity(artist, left) >= .6
        ):
            identity["artist"], identity["name"] = left, right
            alts.append({"artist": right, "name": left})
            fixed = True

        elif artist_similarity(artist, right) >= .6:
            # Format inversé : "Titre - Artiste"
            identity["name"] = left
            fixed = True

        else:
            alts.append({"artist": left, "name": right})
            alts.append({"artist": right, "name": left})

    else:
        split = split_artist_title(artist)

        if split:
            left, right = split

            if (
                not name
                or similarity(clean_title(name), clean_title(right)) >= .6
            ):
                identity["artist"] = left
                identity["name"] = name or right
                fixed = True

    identity["_alts"] = alts[:2]

    return fixed


def identity_variants(identity):
    """Identité principale suivie des alternatives à essayer."""
    base = {k: v for k, v in identity.items() if k != "_alts"}
    variants = [base]
    seen = {(norm(base.get("artist")), norm(base.get("name")))}

    for alt in identity.get("_alts", []):
        key = (norm(alt["artist"]), norm(alt["name"]))

        if key in seen or not key[1]:
            continue

        seen.add(key)
        variants.append({
            **base,
            "artist": alt["artist"],
            "name": alt["name"],
        })

    return variants
EOF

cat > fixer/shazam.py <<'EOF'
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
EOF

cat > fixer/bandcamp_source.py <<'EOF'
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
EOF

cat > fixer/itunes_source.py <<'EOF'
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
EOF

cat > fixer/catalog.py <<'EOF'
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
EOF

cat > fixer/jobs.py <<'EOF'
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
EOF

cat > fixer/artwork.py <<'EOF'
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
EOF

cat > fixer/views.py <<'EOF'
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
EOF

cat > fixer/urls.py <<'EOF'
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
EOF

cat > fixer/templates/fixer/index.html <<'EOF'
{% verbatim %}
<!doctype html>
<html lang="fr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Tag Fixer</title>
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=DM+Sans:wght@400;500;600;650;700;800&display=swap">
<script src="https://unpkg.com/vue@3/dist/vue.global.prod.js"></script>

<style>
:root {
  color-scheme: dark;
  --bg:#101315;
  --surface:#181d20;
  --raised:#20262a;
  --line:#333d42;
  --text:#f0f4f3;
  --muted:#acb9be;
  --accent:#cafa78;
  --warn:#ffd28a;
  --danger:#ffaaaa;
  font:14px/1.5 "DM Sans",system-ui,sans-serif;
}

* {box-sizing:border-box}
body {margin:0;background:var(--bg);color:var(--text)}
[v-cloak] {display:none}
h1,h2,h3,p {margin:0}
h1 {font-size:1.65rem;letter-spacing:-.04em}
h2 {font-size:1.15rem;letter-spacing:-.02em}
h3 {font-size:1rem}
a {color:var(--accent)}
:focus-visible {outline:2px solid var(--accent);outline-offset:3px}

.shell {width:min(1440px,100%);margin:auto;padding-inline:clamp(16px,4vw,56px)}
.masthead {border-bottom:1px solid var(--line);background:var(--surface)}
.masthead .shell {min-height:74px;display:flex;align-items:center;justify-content:space-between;gap:12px}
.brand {display:flex;align-items:center;gap:12px}
.brand-mark {
  display:grid;place-items:center;width:36px;height:36px;border-radius:10px;
  background:var(--accent);color:#182009;font-size:21px;font-weight:800;
}
main.shell {padding-block:26px 36px}
.panel {background:var(--surface);border:1px solid var(--line);border-radius:16px}
.setup {display:grid;gap:16px;padding:18px;margin-bottom:24px}
.bar,.group,.chips,.actions,.dialog-actions {display:flex;flex-wrap:wrap;gap:8px;align-items:center}
.bar {gap:14px}
.setup .bar {align-items:flex-end}
.spacer {flex:1}
.field {display:flex;flex-direction:column;gap:5px;min-width:0}
.field .label,.eyeline {font-size:.8rem;font-weight:650;color:var(--muted)}
.playlist-field {flex:1 1 220px;max-width:400px}
.playlist-field select {width:100%}
.check {display:inline-flex;align-items:center;gap:8px;color:var(--muted)}
input[type=checkbox],input[type=radio] {accent-color:var(--accent);width:16px;height:16px;margin:0;flex:none}
button,select,input[type=search],input[type=text],.menu>summary {
  min-height:38px;padding:8px 12px;border:1px solid var(--line);border-radius:9px;
  background:var(--raised);color:var(--text);font:inherit;
}
button,.menu>summary {cursor:pointer;font-weight:650}
button:hover:not(:disabled),.menu>summary:hover {border-color:var(--muted)}
button:disabled {opacity:.42;cursor:default}
button.primary {background:var(--accent);border-color:var(--accent);color:#182009}
button.primary:hover:not(:disabled) {background:#ddffa8}
button.quiet {background:transparent}
button.danger {color:var(--danger)}
button.icon {min-width:38px;padding-inline:8px}
input[type=search] {width:min(100%,280px)}

.menu {position:relative;min-width:0}
.menu>summary {list-style:none;max-width:min(290px,75vw);display:block;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
.menu>summary::-webkit-details-marker {display:none}
.menu>summary::after {content:"  ▾";color:var(--muted)}
.menu-body {
  position:absolute;right:0;top:calc(100% + 6px);z-index:4;width:min(335px,calc(100vw - 48px));
  padding:12px;background:var(--raised);border:1px solid var(--line);
  border-radius:12px;box-shadow:0 12px 28px #0008;
}
.src {display:flex;align-items:center;gap:8px;padding:4px 0}
.src label {flex:1;cursor:pointer}
.src button {min-height:32px;padding:3px 8px}
.menu-sep {margin:10px 0;border:0;border-top:1px solid var(--line)}
.menu-body p+p {margin-top:6px}
.status {display:grid;gap:8px;color:var(--muted)}
.progress {height:6px;width:100%;accent-color:var(--accent)}
.help,.message {margin:12px 0}
.message {padding:12px 16px;background:#362329;border-radius:10px}
.error {color:var(--danger);white-space:pre-wrap;overflow-wrap:anywhere}
.warn,.bad {color:var(--warn)}
.muted {color:var(--muted);font-size:.88rem}
.table-tools {display:grid;gap:16px;padding:18px}
.results-heading,.results-title,.results-controls,.batch-actions,.selection-actions {
  display:flex;align-items:center;gap:12px;min-width:0;
}
.results-heading {justify-content:space-between}
.results-title {flex-wrap:wrap;column-gap:10px;row-gap:3px}
.results-count {color:var(--muted);font-size:.85rem;font-variant-numeric:tabular-nums}
.clear-list {min-height:32px;border-color:transparent;white-space:nowrap;font-size:.85rem}
.results-controls {flex-wrap:wrap;gap:10px 16px}
.results-search {position:relative;display:flex;flex:1 1 210px;max-width:300px}
.results-search input {width:100%;min-width:0;padding-left:36px}
.search-icon {
  position:absolute;top:12px;left:13px;width:11px;height:11px;
  border:1.5px solid var(--muted);border-radius:50%;pointer-events:none;
}
.search-icon::after {
  content:"";position:absolute;top:8px;left:7px;width:6px;height:1.5px;
  background:var(--muted);transform:rotate(45deg);transform-origin:left center;
}
.results-controls .chips {
  gap:3px;padding:3px;background:#14191c;border:1px solid var(--line);border-radius:10px;
}
.chip {
  min-height:30px;padding:4px 8px;border-radius:6px;background:transparent;
  border-color:transparent;font-size:.84rem;white-space:nowrap;
}
.chip b {margin-left:3px;color:var(--muted);font-variant-numeric:tabular-nums}
.chip.on {background:#343f32;border-color:#4b5c43;color:var(--accent)}
.chip.on b {color:inherit}
.batch-actions {
  flex-wrap:wrap;padding:8px 18px;border-top:1px solid var(--line);background:#1d2326;
}
.batch-actions button {min-height:34px;font-size:.86rem}
.selection-actions {flex-wrap:wrap;justify-content:flex-end;margin-left:auto}
.selection-actions .check {font-size:.85rem}
.selected-count {
  display:inline-block;margin-left:4px;padding-inline:6px;border-radius:5px;
  background:#18200920;font-variant-numeric:tabular-nums;
}

table {width:100%;border-collapse:collapse}
th,td {padding:14px 12px;border-top:1px solid var(--line);text-align:left;vertical-align:top}
th {background:#14191c;color:var(--muted);font-size:.82rem;font-weight:650}
#songs-table {table-layout:fixed}
#songs-table > :is(thead,tbody) > tr > :is(th,td):first-child {padding-left:18px}
#songs-table > :is(thead,tbody) > tr > :is(th,td):last-child {padding-right:18px}
#songs-table .select-col {width:49px}
#songs-table .track-col {width:25%}
#songs-table .status-col {width:17%}
#songs-table .action-col {width:170px}
#songs-table th[scope=row] {background:transparent;color:var(--text);font-size:inherit}
.track-row {cursor:pointer}
.track-row .track-select,.track-row .track-actions {cursor:default}
.track-toggle {
  display:inline-flex;align-items:baseline;gap:8px;min-height:0;padding:0;
  border:0;background:transparent;text-align:left;max-width:100%;color:inherit;
}
.track-chevron {
  flex:none;width:7px;height:7px;border-top:2px solid var(--muted);
  border-right:2px solid var(--muted);transform:rotate(45deg);
}
.track-toggle[aria-expanded=true] .track-chevron {transform:rotate(135deg)}
.track-row:hover,.track-row.active,.track-row.expanded {background:#20282b}
.track-title {display:block;font-size:1rem;font-weight:700;overflow-wrap:anywhere}
.track-meta {display:block;margin-top:3px;overflow-wrap:anywhere;font-weight:400}
.track-tags {display:block;margin-top:8px}
.track-tags .tag+.tag {margin-left:5px}
.track-duration {display:block;margin-top:6px}
.track-duration strong {font-variant-numeric:tabular-nums}
.tag {
  display:inline-block;padding:3px 8px;background:#2c373c;color:#dce7ea;
  border-radius:999px;font-size:.81rem;font-weight:650;
}
.tag.ready,.tag.applied {background:#243b2c;color:#b5edbd}
.tag.review,.tag.processing {background:#3a3020;color:var(--warn)}
.tag.error {background:#472a2e;color:var(--danger)}
.tag.manual,.tag.tags {background:#29334a;color:#cfddff}
.actions {justify-content:flex-end}
.actions button,.actions summary {min-height:32px;padding:5px 9px;font-size:.87rem}
.actions .menu-body {width:220px;display:grid;gap:4px}
.actions .menu-body button {width:100%;text-align:left}

.details>td {background:#14191c;padding-block:18px}
.detail-heading {margin-bottom:12px}
.candidate-scroll {overflow:auto;border:1px solid var(--line);border-radius:10px}
.candidate-table {min-width:650px;table-layout:fixed;background:var(--surface)}
.candidate-table th {border-top:0}
.candidate-table th:nth-child(-n+2) {width:27%}
.candidate-table td {overflow-wrap:anywhere;padding-block:10px}
.candidate-table .chosen {background:#26312a}
.candidate-table .candidate-notes td {border-top:0;padding-top:0}
.candidate-choice {display:flex;align-items:flex-start;gap:8px;font-weight:700;cursor:pointer}
.candidate-choice input {margin-top:3px}
.changed-value {color:#ffe9a9}
.removal-playlist {margin:12px 0}
.notes {margin-top:12px;color:var(--muted);font-size:.88rem;overflow-wrap:anywhere}
.notes summary,.help summary {cursor:pointer;width:fit-content}
.notes ul {padding-left:20px}
.diff {background:#393521;color:#ffe9a9}
.empty {padding:45px 18px;color:var(--muted);text-align:center}
.empty strong {display:block;color:var(--text);font-size:1rem;margin-bottom:4px}
dialog {
  width:min(900px,calc(100% - 32px));max-height:85dvh;padding:22px;background:var(--surface);
  color:var(--text);border:1px solid var(--line);border-radius:16px;
}
dialog.small {width:min(560px,calc(100% - 32px))}
dialog p {margin-top:8px}
dialog.small input[type=text] {width:100%;margin:10px 0}
dialog.small ul {padding-left:20px;overflow-wrap:anywhere}
dialog::backdrop {background:#080a0bbd}
.preview-track {min-width:150px;max-width:240px}
.preview-track img {display:block;width:100px;height:100px;object-fit:cover;border-radius:8px;margin-top:12px}
.preview {margin:12px 0;overflow:auto}
.preview td {overflow-wrap:anywhere}
.dialog-actions {justify-content:flex-end;margin-top:14px}

@media (max-width:840px) {
  #songs-table .track-col {width:29%}
  #songs-table .status-col {width:19%}
  #songs-table .action-col {width:140px}
}
@media (max-width:620px) {
  .table-tools {gap:12px;padding:14px}
  .results-search {max-width:none}
  .results-controls .chips {width:100%}
  .batch-actions {padding-inline:14px}
  .selection-actions {justify-content:flex-start;margin-left:0}

  .setup .field:last-child {flex:1 1 100%}
  .setup .menu-body {left:0;right:auto}
  .setup .bar>.spacer {display:none}
  #songs-table,#songs-table > tbody,#songs-table .details,#songs-table .details>td {display:block}
  #songs-table > thead {position:absolute;clip-path:inset(50%);width:1px;height:1px;overflow:hidden}
  #songs-table .track-row {
    display:grid;grid-template-columns:24px minmax(0,1fr) minmax(0,110px);
    gap:10px;padding:14px;border-top:1px solid var(--line);
  }
  #songs-table .track-row>* {padding:0;border:0}
  .track-select {grid-row:1 / span 2}
  .current-track {grid-column:2}
  .track-status {grid-column:3;grid-row:1;justify-self:end;overflow-wrap:anywhere}
  .track-suggestion {grid-column:2 / -1}
  .track-actions {grid-column:2 / -1}
  .actions {justify-content:flex-start}
  .actions .menu-body {right:-12px;left:auto}
  #songs-table .empty {display:block}
}
</style>
</head>

<body>
<div id="app" v-cloak>

<header class="masthead">
  <div class="shell">
    <div class="brand">
      <span class="brand-mark" aria-hidden="true">♫</span>
      <h1>Tag Fixer</h1>
    </div>
    <button v-if="nativeSettings" class="quiet" @click="openSettings">{{tr('settings')}}</button>
    <label v-else class="field">
      <span class="label">{{tr('language')}}</span>
      <select v-model="lang"
        @change="saveLanguage"
        :aria-label="tr('language')">
        <option value="fr">Français</option>
        <option value="en">English</option>
      </select>
    </label>
  </div>
</header>

<main class="shell">
<section class="panel setup" aria-labelledby="setup-title">
  <h2 id="setup-title">{{tr('scanSetup')}}</h2>
  <div class="bar">
    <label class="field playlist-field">
      <span class="label">{{tr('playlist')}}</span>
      <select v-model="playlist"
        :disabled="blocked"
        :aria-label="tr('playlist')">
        <option v-for="p in playlists" :key="p">{{p}}</option>
      </select>
    </label>

    <button class="icon"
      @click="loadPlaylists"
      :disabled="blocked"
      :aria-label="tr('reload')" :title="tr('reload')">↻</button>

    <button ref="scanButton" class="primary"
      @click="scan"
      :disabled="blocked || !playlist || !order.length">
      {{tr('scan')}}
    </button>
    <div class="spacer"></div>

    <div class="field">
      <span class="label">{{tr('priority')}}</span>
      <details class="menu">
        <summary>{{orderSummary}}</summary>
        <div class="menu-body">
          <div class="src" v-for="(s,i) in sources" :key="s.id">
            <input type="checkbox"
              :id="'src-'+s.id"
              v-model="s.on"
              @change="saveSources">
            <label :for="'src-'+s.id">
              {{sourceName(s.id)}}
              <span class="warn" v-if="unavailable(s.id)">⚠ {{tr('unavailable')}}</span>
            </label>
            <button class="icon"
              @click="moveSource(i,-1)"
              :disabled="i===0" :aria-label="tr('sourceUp',{source:sourceName(s.id)})">↑</button>
            <button class="icon"
              @click="moveSource(i,1)"
              :disabled="i===sources.length-1" :aria-label="tr('sourceDown',{source:sourceName(s.id)})">↓</button>
          </div>

          <hr class="menu-sep">

          <div class="src">
            <input type="checkbox"
              id="combine"
              v-model="combine"
              @change="saveCombine">
            <label for="combine">{{tr('combine')}}</label>
          </div>

          <p class="muted">{{tr('sourcesHelp')}}</p>
          <p class="muted">{{tr('combineHelp')}}</p>
          <p class="warn muted" v-if="caps.shazam && caps.ffmpeg===false">
            {{tr('noFfmpeg')}}
          </p>
        </div>
      </details>
    </div>
  </div>

  <div class="status" v-if="st.running || statusText" role="status">
    <progress v-if="st.running" class="progress" :aria-label="tr('processing')"
      :max="st.total || 1" :value="st.total ? st.done : null"></progress>
    <p><template v-if="st.running">{{st.done}} / {{st.total}} · </template>{{statusText}}</p>
  </div>
</section>

<p class="message error" v-if="error" role="alert">{{errorText(error)}}</p>

<section class="panel" aria-labelledby="results-title">
  <div class="table-tools">
    <div class="results-heading">
      <div class="results-title">
        <h2 id="results-title">{{tr('results')}}</h2>
        <span v-if="tracks.length" class="results-count">{{tr(tracks.length===1 ? 'resultCountOne' : 'resultCount',{count:tracks.length})}}</span>
      </div>

      <button v-if="tracks.length" class="quiet danger clear-list"
        @click="openClear" :disabled="blocked">
        {{tr('clearResults')}}
      </button>
    </div>

    <div class="results-controls" v-if="tracks.length">
      <label class="results-search">
        <span class="search-icon" aria-hidden="true"></span>
        <input type="search" v-model="search"
          :placeholder="tr('searchPlaceholder')"
          :aria-label="tr('searchPlaceholder')">
      </label>

      <div class="chips" role="group" :aria-label="tr('filter')">
        <button class="chip"
          :class="{on:filter==='all'}" :aria-pressed="filter==='all'"
          @click="filter='all'">
          {{tr('all')}}
        </button>

        <button v-for="item in filters" :key="item" class="chip"
          :class="{on:filter===item}" :aria-pressed="filter===item"
          @click="filter=item">
          {{tr(item)}} <b>{{count(item)}}</b>
        </button>
      </div>
    </div>
  </div>

  <div v-if="count('ready') || checkedTracks.length || removableSelection.length || visibleApplied.length" class="batch-actions">
    <label v-if="visibleApplied.length" class="check">
      <input type="checkbox" :checked="visibleApplied.every(track=>track.sel)"
        :indeterminate.prop="visibleApplied.some(track=>track.sel) && !visibleApplied.every(track=>track.sel)"
        @change="selectVisibleApplied($event.target.checked)" :disabled="blocked">
      {{tr('selectVisibleApplied')}}
    </label>
    <button v-else-if="count('ready')" class="quiet"
      @click="selectReady" :disabled="blocked">
      {{tr('selectReady')}}
    </button>

    <div class="selection-actions" v-if="checkedTracks.length || removableSelection.length">
      <button v-if="removableSelection.length" class="quiet danger"
        @click="openRemoval(removableSelection)" :disabled="blocked">
        {{tr('removeTrack')}} <span class="selected-count">{{removableSelection.length}}</span>
      </button>
      <button v-if="checkedTracks.length" class="quiet" @click="openManualBatch" :disabled="blocked">
        {{tr('manualSelection')}} <span class="selected-count">{{checkedTracks.length}}</span>
      </button>
      <template v-if="selected.length">
        <label class="check">
          <input type="checkbox" v-model="removeAfter" :disabled="blocked">
          {{tr('removeAfter')}}
        </label>
        <button class="primary" @click="previewApply" :disabled="blocked">
          {{tr('previewApply')}} <span class="selected-count">{{selected.length}}</span>
        </button>
      </template>
    </div>
  </div>
<table id="songs-table" :aria-label="tr('results')">
<colgroup>
  <col class="select-col">
  <col class="track-col">
  <col class="status-col">
  <col>
  <col class="action-col">
</colgroup>
<thead>
<tr>
  <th scope="col" :aria-label="tr('selectTrack')"></th>
  <th scope="col">{{tr('song')}}</th>
  <th scope="col">{{tr('status')}}</th>
  <th scope="col">{{tr('selectedSuggestion')}}</th>
  <th scope="col">{{tr('actions')}}</th>
</tr>
</thead>
<tbody>
<template v-for="t in shown" :key="t.id">
  <tr class="track-row" @click="toggleTrack(t,$event)" :class="{active:st.running && t.status==='processing', expanded:t.expanded}">
    <td class="track-select">
      <input type="checkbox" v-model="t.sel"
        :aria-label="tr('selectTrack')+' — '+(t.cur.name || tr('untitled'))"
        :disabled="blocked">
    </td>
    <th class="current-track" scope="row">
      <button type="button" class="track-toggle" @click.stop="t.expanded=!t.expanded"
        :aria-expanded="t.expanded" :aria-controls="'track-details-'+t.id">
        <span class="track-chevron" aria-hidden="true"></span>
        <span class="track-title">{{t.cur.name || tr('untitled')}}</span>
      </button>
      <span class="track-meta">{{t.cur.artist || '—'}}</span>
      <span class="track-meta muted" v-if="t.cur.album">{{t.cur.album}}</span>
      <span class="track-tags muted" v-if="trackMetadata(t.cur)">{{trackMetadata(t.cur)}}</span>
      <span class="track-duration">
        <span class="muted">{{tr('trackDuration')}}</span>
        <strong :title="tr('durationSource_'+t.duration_source)">{{fmt(t.duration)}}</strong>
      </span>
    </th>
    <td class="track-status">
      <span v-if="st.running && t.status==='processing'" class="tag processing">{{tr('processing')}}</span>
      <span v-else class="tag" :class="t.status==='new' ? '' : category(t)">
        {{t.ready ? tr('readyStatus') : statusLabel(t)}}
      </span>
    </td>
    <td class="track-suggestion">
      <template v-if="chosen(t)">
        <span class="track-title">{{chosen(t).name}}</span>
        <span class="track-meta">{{chosen(t).artist}}</span>
        <span class="track-meta muted">{{chosen(t).album || tr('albumUnchanged')}}</span>
        <span class="track-duration">
          <span class="muted">{{tr('suggestedDuration')}}</span>
          <strong>{{fmt(chosen(t).duration)}}</strong>
        </span>
        <span class="track-tags">
          <span class="tag">{{sourceLabel(chosen(t).source)}}</span>
          <span class="tag manual" v-if="chosen(t).manual">{{tr('manual')}}</span>
        </span>
      </template>
      <span v-else class="muted">{{tr('noSuggestion')}}</span>
    </td>
    <td class="track-actions">
      <div class="actions">
        <details class="menu">
          <summary :aria-label="tr('actions')+' — '+(t.cur.name || tr('untitled'))">⋯</summary>
          <div class="menu-body" @click="closeActionMenu">
            <template v-if="t.status!=='applied'">
              <button @click="openManual(t)" :disabled="blocked">{{tr('manualTitle')}}</button>
              <hr class="menu-sep">
              <span class="eyeline">{{tr('retryWith')}}</span>
              <button v-for="source in sources" :key="source.id"
                @click="retrySource(t,source.id)" :disabled="blocked">
                {{sourceName(source.id)}}
              </button>
            </template>
            <button v-if="t.status==='applied'" class="danger"
              @click="openRemoval([t])" :disabled="blocked">{{tr('removeTrack')}}</button>
            <button v-if="t.change_id" @click="undo(t)" :disabled="blocked">{{tr('undo')}}</button>
          </div>
        </details>
      </div>
    </td>
  </tr>

  <tr class="details" v-show="t.expanded" :id="'track-details-'+t.id">
    <td colspan="5" v-if="t.expanded">
      <div class="detail-heading">
        <h3>{{tr('suggestions')}}</h3>
        <p class="muted" v-if="t.identity.artist || t.identity.name">
          {{tr('searchedIdentity')}} · {{t.identity.artist || t.cur.artist}} — {{t.identity.name || t.cur.name}}
        </p>
      </div>
      <p class="error" v-if="t.error">{{t.error}}</p>
      <div class="candidate-scroll" v-if="t.candidates.length" tabindex="0"
        role="region" :aria-label="tr('suggestions')">
        <table class="candidate-table">
          <thead>
            <tr>
              <th scope="col">{{tr('title')}} / {{tr('artist')}}</th>
              <th scope="col">{{tr('album')}}</th>
              <th scope="col">{{tr('durationDifference')}}</th>
              <th scope="col">{{tr('chooseSource')}}</th>
              <th scope="col">{{tr('edition')}}</th>
            </tr>
          </thead>
          <tbody>
            <template v-for="c in t.candidates" :key="c.id">
              <tr :class="{chosen:t.choice===c.id}">
                <td>
                  <label class="candidate-choice">
                    <input type="radio" :name="'track-'+t.id" :value="c.id" v-model="t.choice"
                      :disabled="blocked || t.status==='applied'">
                    <span>
                      <span :class="{'changed-value':c.name && c.name!==t.cur.name}">{{c.name || tr('untitled')}}</span>
                      <span class="track-meta" :class="{'changed-value':c.artist && c.artist!==t.cur.artist}">{{c.artist}}</span>
                    </span>
                  </label>
                </td>
                <td>
                  <span :class="{'changed-value':c.album && c.album!==t.cur.album}">{{c.album || tr('albumUnchanged')}}</span>
                  <span class="track-meta muted" v-if="trackMetadata(c)">{{trackMetadata(c)}}</span>
                </td>
                <td :class="{bad:c.diff!==null && c.diff>3}">
                  {{fmt(c.duration)}}
                  <span class="track-meta">{{c.diff===null ? tr('unverified') : tr('difference')+' '+c.diff+' s'}}</span>
                </td>
                <td>
                  <span class="tag">{{sourceLabel(c.source)}} · {{c.score.toFixed(2)}}</span>
                  <span class="track-meta" v-if="c.manual"><span class="tag manual">{{tr('manual')}}</span></span>
                </td>
                <td>
                  <a :href="verifyUrl(c)" target="_blank" rel="noopener">{{tr('verify')}}</a>
                  <span class="track-meta muted" v-if="c.album_type">{{c.album_type}}</span>
                </td>
              </tr>
              <tr class="candidate-notes" :class="{chosen:t.choice===c.id}"
                v-if="t.choice===c.id || c.position_only || c.version_review || c.artist_review || c.edition_review">
                <td colspan="5">
                  <p class="muted" v-if="t.choice===c.id">{{candidateReason(c)}}</p>
                  <template v-else>
                    <p class="warn" v-if="c.position_only">{{tr('positionOnly')}}</p>
                    <p class="warn" v-if="c.version_review">{{tr('versionReview')}}</p>
                    <p class="warn" v-if="c.artist_review">{{tr('artistReview')}}</p>
                  </template>
                  <p class="warn" v-if="c.edition_review">{{tr('editionReview')}}</p>
                </td>
              </tr>
            </template>
          </tbody>
        </table>
      </div>
      <p class="muted" v-else>{{tr(t.status==='nomatch' ? 'noCompatible' : 'noSuggestion')}}</p>
      <details class="notes" v-if="t.notes.length">
        <summary>{{tr('activity')}} ({{t.notes.length}})</summary>
        <ul>
          <li v-for="(note,index) in t.notes" :key="index">{{eventText(note)}}</li>
        </ul>
      </details>
    </td>
  </tr>
</template>
<tr v-if="!shown.length">
  <td colspan="5" class="empty">
    <strong>{{tr(st.running ? 'processing' : (tracks.length ? 'empty' : 'noResults'))}}</strong>
    <span v-if="!st.running && !tracks.length">{{tr('startHint')}}</span>
  </td>
</tr>
</tbody>
</table>
</section>

<details class="help muted">
  <summary>{{tr('helpTitle')}}</summary>
  <p>{{tr('help')}}</p>
  <p>{{tr('footerHelp')}}</p>
</details>

<dialog ref="clearDialog" class="small" aria-labelledby="clear-title">
  <h2 id="clear-title">{{tr('clearResults')}}</h2>
  <p>{{tr('confirmClear')}}</p>
  <div class="dialog-actions">
    <button autofocus @click="$refs.clearDialog.close()">{{tr('cancel')}}</button>
    <button class="danger" @click="clearResults" :disabled="blocked">{{tr('clearResults')}}</button>
  </div>
</dialog>
<dialog ref="removeDialog" class="small" aria-labelledby="remove-title">
  <h2 id="remove-title">{{tr('removeTrack')}}</h2>
  <template v-if="removalTracks.length">
    <p v-if="removalTracks.length===1">{{removalTracks[0].cur.artist}} — {{removalTracks[0].cur.name}}</p>
    <p v-else>{{tr('resultCount',{count:removalTracks.length})}}</p>
    <p class="muted">{{tr('removeTrackHelp')}}</p>
    <p v-if="removalSources.length" class="muted">{{tr('removalPlaylist')}} · {{removalSources.join(' · ')}}</p>
    <label v-if="removalNeedsPlaylist" class="field removal-playlist">
      <span>{{tr('legacyPlaylistHelp')}}</span>
      <select v-model="removalPlaylist">
        <option value="" disabled>{{tr('choosePlaylist')}}</option>
        <option v-for="p in playlists" :key="p" :value="p">{{p}}</option>
      </select>
    </label>
  </template>
  <div class="dialog-actions">
    <button autofocus @click="$refs.removeDialog.close()">{{tr('cancel')}}</button>
    <button class="danger" @click="removeApplied"
      :disabled="blocked || (removalNeedsPlaylist && !removalPlaylist)">{{tr('removeTrack')}}</button>
  </div>
</dialog>
</main>

<dialog ref="preview">
  <h2>{{tr('confirmChanges')}}</h2>

  <p>
    {{draft.length}} {{tr('tracksCount')}}.
    {{draftRemove ? tr('willRemove') : ''}}
  </p>

  <p class="muted" v-if="draftRemove && draftPlaylist">{{tr('removalPlaylist')}} · {{draftPlaylist}}</p>
  <label class="field removal-playlist" v-if="draftRemove && draftNeedsPlaylist">
    <span>{{tr('legacyPlaylistHelp')}}</span>
    <select v-model="legacyPlaylist">
      <option value="" disabled>{{tr('choosePlaylist')}}</option>
      <option v-for="p in playlists" :key="p" :value="p">{{p}}</option>
    </select>
  </label>

  <label class="check">
    <input type="checkbox" v-model="updateArtwork">
    {{tr('updateArtwork')}}
  </label>
  <div class="preview">
  <table>
    <thead>
    <tr>
      <th>{{tr('song')}}</th>
      <th>{{tr('field')}}</th>
      <th>{{tr('before')}}</th>
      <th>{{tr('after')}}</th>
    </tr>
    </thead>

    <tbody>
    <template v-for="item in draft" :key="item.track_id">
      <tr v-for="(field,index) in fields" :key="field[0]">
        <td v-if="index===0" :rowspan="fields.length" class="preview-track">
          <strong>{{item.title}}</strong>
          <img v-if="updateArtwork && item.artwork_url"
            :src="item.artwork_url" :alt="tr('artwork')+' — '+item.title"
            loading="lazy" referrerpolicy="no-referrer"
            @error="$event.target.style.display='none'">
        </td>
        <td>{{tr(field[1])}}</td>
        <td>
          {{item.expected_current[field[0]] || '—'}}
        </td>
        <td :class="{
          diff:item.expected_current[field[0]]
            !==item.approved_new[field[0]]
        }">
          {{item.approved_new[field[0]] || tr('emptyValue')}}
        </td>
      </tr>
    </template>
    </tbody>
  </table>
  </div>

  <div class="dialog-actions">
    <button @click="$refs.preview.close()">
      {{tr('cancel')}}
    </button>

    <button class="primary" @click="apply" :disabled="draftRemove && draftNeedsPlaylist && !legacyPlaylist">
      {{tr('confirmApply')}}
    </button>
  </div>
</dialog>

<dialog ref="manualDialog" class="small">
  <h2>{{tr('manualTitle')}}</h2>

  <p class="muted" v-if="manualTrack">
    {{manualTrack.cur.artist}} — {{manualTrack.cur.name}}
  </p>

  <p v-else class="muted">{{tr('manualBatchHelp',{count:manualTargets.length})}}</p>
  <p>{{tr('manualHelp')}}</p>

  <ul class="muted">
    <li>Discogs : <code>https://www.discogs.com/release/8930076-…</code> · <code>r8930076</code></li>
    <li>MusicBrainz : <code>musicbrainz.org/recording/…</code> · <code>/release/…</code></li>
    <li>AcoustID : <code>acoustid.org/track/…</code></li>
    <li>Shazam : <code>shazam.com/track/…</code> · <code>shazam:552406075</code></li>
    <li>Bandcamp : <code>https://artiste.bandcamp.com/album/…</code> · <code>…/track/…</code></li>
    <li>Spotify · <code>https://open.spotify.com/track/0Lr4kGOYn9l83EjuK6cZFQ</code> · <code>https://open.spotify.com/album/…</code></li>
    <li>YouTube · <code>https://youtu.be/M3r2XDceM6A</code></li>
    <li>Apple Music : <code>https://music.apple.com/us/album/…/123456?i=789</code></li>
  </ul>

  <input type="text"
    v-model="manualRef"
    :placeholder="tr('manualPlaceholder')"
    :aria-label="tr('manualPlaceholder')"
    @keyup.enter="submitManual"
    autofocus>

  <div class="dialog-actions">
    <button @click="$refs.manualDialog.close()">
      {{tr('cancel')}}
    </button>

    <button class="primary"
      @click="submitManual"
      :disabled="!manualRef.trim()">
      {{tr('manualSearch')}}
    </button>
  </div>
</dialog>

</div>

<script>
const {createApp}=Vue;

const SOURCE_IDS=["acoustid","shazam","tags","discogs","bandcamp","itunes"];

const I18N={
  fr:{
    artworkUnavailable:"Tags appliqués. Aucune pochette disponible pour cet album.",
    artworkFailed:"Tags appliqués. Mise à jour de la pochette échouée.",
    artwork:"Pochette",
    updateArtwork:"Mettre à jour la pochette dans les fichiers lorsqu’elle est disponible",
    settings:"Réglages",
    removeTrack:"Retirer de la playlist",
    removeTrackHelp:"Le morceau et ses tags seront conservés dans la bibliothèque Musique.",
    apply_before_removal:"Applique les tags avant de retirer ce morceau.",
    manualSelection:"Référence pour la sélection",
    manualBatchHelp:"La même référence sera recherchée pour {count} morceau(x). Vérifie les propositions avant d’appliquer les tags.",
    invalid_track_selection:"La sélection contient des morceaux indisponibles. Recharge les résultats.",
    removalPlaylist:"Playlist analysée",
    legacyPlaylistHelp:"Ces anciens résultats n’indiquent pas leur playlist d’origine. Choisis la playlist dont retirer les morceaux.",
    choosePlaylist:"Choisir une playlist",
    missing_removal_playlist:"Choisis la playlist pour retirer ce morceau.",
    track_missing_from_playlist:"Le morceau est introuvable dans la playlist choisie.",
    scanSetup:"Analyser une playlist",
    results:"Résultats",
    resultCountOne:"{count} morceau",
    resultCount:"{count} morceaux",
    clearResults:"Vider la liste",
    confirmClear:"Les résultats et leur historique d’annulation seront effacés. Vos morceaux et leurs tags dans Musique seront conservés.",
    suggestions:"Propositions",
    retryWith:"Réessayer avec",
    activity:"Journal de recherche",
    noResults:"Aucun résultat à afficher",
    startHint:"Choisissez une playlist et lancez une analyse.",
    untitled:"Sans titre",
    readyStatus:"Prêt",
    helpTitle:"Aide",
    sourceUp:"Monter {source}",
    sourceDown:"Descendre {source}",
    acoustid_accepted:"{count} résultat(s) AcoustID compatible(s).",
    acoustid_failed:"Échec empreinte / AcoustID : {detail}",
    acoustid_lookup:"AcoustID : {label}",
    acoustid_results:"AcoustID exécuté : {count} enregistrement(s).",
    actions:"Actions",
    after:"Après",
    album:"Album",
    albumUnchanged:"Album inchangé",
    all:"Tous",
    already_applied:"Morceau déjà appliqué.",
    applied:"Appliqués",
    apply_failed:"Échec de l’application.",
    artist:"Artiste",
    artistReview:"Artiste / identité à vérifier",
    artistSimilarity:"Similarité de l’artiste",
    bandcamp_failed:"Recherche Bandcamp échouée : {detail}",
    bandcamp_fetch:"Bandcamp (URL) : {label}",
    bandcamp_results:"Bandcamp terminé : {count} résultat(s).",
    bandcamp_search:"Bandcamp : {label}",
    bandcamp_unavailable:"py_bandcamp n'est pas installé : source ignorée.",
    before:"Avant",
    busy:"Un traitement est déjà en cours.",
    cancel:"Annuler",
    chooseSource:"Choisir / source",
    combine:"Combiner toutes les sources",
    combineHelp:"Décoché : la recherche s’arrête au premier résultat. Coché : toutes les sources cochées sont interrogées et leurs propositions sont fusionnées (plus lent, plus de choix, moins de morceaux « Prêts »).",
    combined:"Mode combiné : {count} proposition(s) réunies depuis les sources cochées.",
    confirmApply:"Confirmer l’application",
    confirmChanges:"Confirmer les modifications",
    confirmScan:"Nouveau scan complet ? Les résultats et l’historique précédent seront effacés.",
    confirmUndo:"Restaurer les tags précédents dans Music ?",
    currentAlbum:"Album actuel",
    details:"Détails",
    dg_attempt:"Discogs : tentative {attempt}/{total} — {detail}",
    dg_wait:"Discogs : attente {seconds} s",
    difference:"Écart",
    disc:"Disque",
    discTrack:"Disque / N°",
    discogs_fetch:"Discogs : lecture de la référence {label}",
    editionReview:"Lien master : édition principale proposée, à vérifier.",
    discogs_failed:"Recherche Discogs échouée : {detail}",
    discogs_results:"Discogs terminé : {count} résultat(s).",
    discogs_search:"Discogs : {label}",
    duration:"Durée",
    trackDuration:"Durée du morceau",
    suggestedDuration:"Durée proposée",
    durationDifference:"Durée / écart",
    durationSource_file:"Fichier",
    durationSource_fpcalc:"fpcalc",
    durationSource_music:"Music",
    durationSource_unknown:"Inconnue",
    durationUnknown:"Durée non vérifiée",
    edition:"Édition",
    empty:"Aucun morceau pour ce filtre.",
    emptyValue:"(vide)",
    enrichment:"Détails d’édition : {label}",
    enrichment_failed:"Détails indisponibles ; résultat conservé : {detail}",
    error:"Erreurs",
    field:"Champ",
    file_read_failed:"Lecture du fichier impossible : {detail}",
    filter:"Filtre",
    fingerprintMatch:"AcoustID compatible",
    fingerprintOnly:"Empreinte audio seule : les tags ne correspondent pas, vérification manuelle",
    fingerprint_only:"{count} proposition(s) conservée(s) grâce à l’empreinte audio seule — à vérifier.",
    fingerprinting:"Empreinte audio : {label}",
    footerHelp:"Les champs inconnus conservent les tags actuels. Lors d’un changement d’album, année et positions non vérifiées sont effacées pour ne pas mélanger deux éditions. L’aperçu montre les valeurs exactes. Annuler restaure les tags, pas l’appartenance à la playlist. Un scan complet efface l’ancien historique ; Réessayer le conserve.",
    generic_artist:"Artiste générique ou vide : recherche texte ({source}) ignorée.",
    help:"Les sources cochées (menu « Ordre des sources ») sont interrogées dans l'ordre ; la recherche s'arrête au premier résultat, sauf si « Combiner toutes les sources » est coché. AcoustID et Shazam reconnaissent l'audio ; MusicBrainz et Discogs cherchent par texte. Les tags mal formatés (« Artiste - Titre » dans le titre, « Various Artists »…) sont corrigés avant la recherche. Si rien n'est trouvé, ouvre « Référence manuelle » pour coller un lien ou un identifiant. Aucun morceau n'est coché automatiquement. Jusqu’à trois morceaux sont analysés en parallèle.",
    hide:"Masquer",
    identity_alternative:"Aucun résultat : essai avec l’identité alternative « {label} ».",
    identity_rejected:"{count} résultat(s) rejeté(s) : artiste, titre ou version incompatible.",
    identity_required:"Un titre est nécessaire pour lancer la recherche.",
    idle:"",
    invalidResponse:"Réponse serveur invalide",
    invalid_reference:"Référence non reconnue. Utilise l’un des formats indiqués dans la fenêtre de recherche manuelle.",
    itunes_failed:"Recherche Apple Music échouée : {detail}",
    itunes_fetch:"Apple Music (URL) : {label}",
    itunes_results:"Apple Music terminé : {count} résultat(s).",
    itunes_search:"Apple Music : {label}",
    job_failed:"Erreur : {detail}",
    keepCurrent:"— conserver",
    language:"Langue",
    manual:"Manuel",
    manualHelp:"Colle un lien ou un identifiant. Le type est reconnu automatiquement. La recherche privilégie le titre. Si le fichier indique le même album, une piste peut aussi être proposée par position, à vérifier.",
    manualMatch:"Référence indiquée manuellement",
    manualPlaceholder:"Lien ou identifiant…",
    manualSearch:"Rechercher",
    manualTip:"Indiquer un lien ou un identifiant (Discogs, MusicBrainz, AcoustID, Shazam)",
    manualTitle:"Référence manuelle",
    manual_failed:"Référence manuelle impossible : {detail}",
    manual_found:"Référence manuelle : {count} proposition(s) trouvée(s).",
    manual_lookup:"Référence manuelle : {ref}",
    manual_no_match:"Référence manuelle : aucune piste correspondante dans cette source.",
    mb_attempt:"MusicBrainz : tentative {attempt}/{total} — {detail}",
    mb_wait:"MusicBrainz : attente {seconds} s",
    music_read_failed:"Relecture Music impossible : {detail}",
    noCompatible:"Recherche terminée sans candidat compatible. Le morceau reste inchangé.",
    noFfmpeg:"ffmpeg est absent : la reconnaissance audio Shazam risque d’échouer sur les fichiers mp3 / m4a et ne peut pas utiliser plusieurs extraits. Installe-le avec : brew install ffmpeg",
    noSource:"Aucune source",
    noSuggestion:"Aucune proposition disponible.",
    no_local_file:"Pas de fichier local accessible : reconnaissance audio impossible.",
    nomatch:"Sans résultat",
    none:"Aucune",
    playlist:"Playlist",
    playlist_read_error:"Impossible de lire les playlists Music.",
    positionOnly:"Piste choisie par sa position (disque / n°), titre différent",
    previewApply:"Vérifier les modifications",
    previous_preserved:"Propositions précédentes conservées pour vérification.",
    previous_unconfirmed:"Aucun nouveau résultat ; anciennes propositions conservées pour vérification.",
    priority:"Ordre des sources",
    processing:"En cours…",
    proposal_changed:"La proposition a changé. Recharge l’aperçu.",
    reading_playlist:"Lecture de la playlist…",
    ready:"Prêts",
    reload:"Recharger les playlists",
    removalFailed:"Retrait de la playlist échoué",
    removeAfter:"Retirer de la playlist après application",
    retry:"Réessayer",
    retryAcoustid:"Rechercher via AcoustID",
    retryAppleMusic:"Rechercher via Apple Music",
    retryBandcamp:"Rechercher via Bandcamp",
    retryDiscogs:"Rechercher via Discogs",
    retryMusicBrainz:"Rechercher via MusicBrainz",
    retryShazam:"Rechercher via Shazam",
    retry_complete:"Nouvelle tentative terminée.",
    review:"À vérifier",
    scan:"Lancer l’analyse",
    scan_complete:"Analyse terminée.",
    searchPlaceholder:"Artiste, titre, album…",
    searchedIdentity:"Identité recherchée",
    selectReady:"Sélectionner les morceaux prêts",
    selectTrack:"Sélectionner ce morceau",
    selectVisibleApplied:"Sélectionner tous les morceaux affichés",
    selectedSuggestion:"Proposition choisie",
    shazamMismatch:"Shazam : les tags du fichier ne correspondent pas, vérification manuelle",
    shazam_details:"Shazam : détails d’édition ({label})",
    shazam_failed:"Échec Shazam : {detail}",
    shazam_listen:"Shazam (audio) : {label}",
    shazam_no_match:"Shazam n’a pas reconnu l’extrait audio.",
    shazam_recognized:"Shazam a reconnu : {label}",
    shazam_results:"Recherche Shazam terminée : {count} proposition(s).",
    shazam_search:"Shazam (recherche) : {label}",
    shazam_segment:"Shazam : extrait {index}/{total}",
    shazam_unavailable:"ShazamIO n’est pas installé : source ignorée.",
    song:"Morceau",
    sourcesHelp:"Les sources cochées sont interrogées de haut en bas.",
    starting:"Démarrage…",
    status:"État",
    status_applied:"Appliqué",
    status_bandcampmatched:"Bandcamp",
    status_discogsmatched:"Discogs",
    status_error:"Erreur",
    status_itunesmatched:"Apple Music",
    status_matched:"AcoustID",
    status_new:"En attente",
    status_nomatch:"Sans résultat",
    status_processing:"En cours",
    status_review:"À vérifier",
    status_shazammatched:"Shazam",
    status_tagmatched:"Tags à vérifier",
    tag_results:"Recherche MusicBrainz terminée : {count} résultat(s) compatible(s).",
    tag_search:"Recherche MusicBrainz : {label}",
    tag_search_failed:"Recherche MusicBrainz non terminée : {detail}",
    tags:"Tags",
    tags_changed:"Les tags ont été actualisés depuis Musique. Rouvre l’aperçu pour vérifier les nouvelles valeurs avant de confirmer.",
    tags_sanitized:"Tags mal formatés détectés et corrigés.",
    textMatch:"Recherche texte : vérification manuelle",
    title:"Titre",
    titleSimilarity:"Similarité du titre",
    trackNumber:"N°",
    tracksCount:"morceau(x)",
    unavailable:"indisponible",
    undo:"Annuler",
    undoAvailable:"Annuler reste disponible.",
    undo_before_retry:"Annule les modifications avant de réessayer.",
    undo_failed:"Échec de l’annulation.",
    undo_latest_first:"Annule d’abord la modification la plus récente.",
    unverified:"Non vérifié",
    verify:"Vérifier",
    versionReview:"Version / mix à vérifier",
    via_artist:"Shazam : titres principaux de l’artiste",
    via_audio:"Reconnaissance audio Shazam",
    via_id:"Shazam : identifiant indiqué",
    via_search:"Shazam : recherche texte",
    wait_processing:"Attends la fin du traitement.",
    willRemove:"Ils seront retirés de la playlist après application.",
    year:"Année",
  },

  en:{
    artworkUnavailable:"Tags applied. No artwork is available for this album.",
    artworkFailed:"Tags applied. Artwork update failed.",
    artwork:"Album artwork",
    updateArtwork:"Update artwork in files when available",
    settings:"Settings",
    removeTrack:"Remove from playlist",
    removeTrackHelp:"The track and its tags will remain in the Music library.",
    apply_before_removal:"Apply the tags before removing this track.",
    manualSelection:"Reference for selection",
    manualBatchHelp:"The same reference will be searched for {count} track(s). Review the suggestions before applying tags.",
    invalid_track_selection:"Some selected tracks are unavailable. Reload the results.",
    removalPlaylist:"Scanned playlist",
    legacyPlaylistHelp:"These older results do not record their original playlist. Choose the playlist to remove the tracks from.",
    choosePlaylist:"Choose a playlist",
    missing_removal_playlist:"Choose a playlist to remove this track.",
    track_missing_from_playlist:"The track was not found in the selected playlist.",
    scanSetup:"Scan a playlist",
    results:"Results",
    resultCountOne:"{count} track",
    resultCount:"{count} tracks",
    clearResults:"Clear list",
    confirmClear:"This clears the results and their undo history. Tracks and tags in Music are preserved.",
    suggestions:"Suggestions",
    retryWith:"Retry with",
    activity:"Search log",
    noResults:"No results to display",
    startHint:"Choose a playlist and start a scan.",
    untitled:"Untitled",
    readyStatus:"Ready",
    helpTitle:"Help",
    sourceUp:"Move {source} up",
    sourceDown:"Move {source} down",
    acoustid_accepted:"{count} compatible AcoustID result(s).",
    acoustid_failed:"Fingerprint / AcoustID failed: {detail}",
    acoustid_lookup:"AcoustID: {label}",
    acoustid_results:"AcoustID completed: {count} recording(s).",
    actions:"Actions",
    after:"After",
    album:"Album",
    albumUnchanged:"Album unchanged",
    all:"All",
    already_applied:"Track already applied.",
    applied:"Applied",
    apply_failed:"Failed to apply changes.",
    artist:"Artist",
    artistReview:"Check artist / identity",
    artistSimilarity:"Artist similarity",
    bandcamp_failed:"Bandcamp search failed: {detail}",
    bandcamp_fetch:"Bandcamp (URL): {label}",
    bandcamp_results:"Bandcamp complete: {count} result(s).",
    bandcamp_search:"Bandcamp: {label}",
    bandcamp_unavailable:"py_bandcamp is not installed: source skipped.",
    before:"Before",
    busy:"A job is already running.",
    cancel:"Cancel",
    chooseSource:"Choose / source",
    combine:"Combine all sources",
    combineHelp:"Unchecked: the search stops at the first result. Checked: every checked source is queried and their suggestions are merged (slower, more choice, fewer “Ready” tracks).",
    combined:"Combined mode: {count} suggestion(s) gathered from the checked sources.",
    confirmApply:"Confirm application",
    confirmChanges:"Confirm changes",
    confirmScan:"Start a new full scan? Previous results and undo history will be cleared.",
    confirmUndo:"Restore previous tags in Music?",
    currentAlbum:"Current album",
    details:"Details",
    dg_attempt:"Discogs: attempt {attempt}/{total} — {detail}",
    dg_wait:"Discogs: waiting {seconds}s",
    difference:"Difference",
    disc:"Disc",
    discTrack:"Disc / No.",
    discogs_fetch:"Discogs: reading reference {label}",
    editionReview:"Master link: main release proposed; verify the edition.",
    discogs_failed:"Discogs search failed: {detail}",
    discogs_results:"Discogs complete: {count} result(s).",
    discogs_search:"Discogs: {label}",
    duration:"Duration",
    trackDuration:"Track duration",
    suggestedDuration:"Suggested duration",
    durationDifference:"Duration / difference",
    durationSource_file:"File",
    durationSource_fpcalc:"fpcalc",
    durationSource_music:"Music",
    durationSource_unknown:"Unknown",
    durationUnknown:"Duration unverified",
    edition:"Release",
    empty:"No tracks for this filter.",
    emptyValue:"(empty)",
    enrichment:"Release details: {label}",
    enrichment_failed:"Release details unavailable; result preserved: {detail}",
    error:"Errors",
    field:"Field",
    file_read_failed:"Unable to read file tags: {detail}",
    filter:"Filter",
    fingerprintMatch:"Compatible AcoustID result",
    fingerprintOnly:"Audio fingerprint only: tags do not match, manual verification required",
    fingerprint_only:"{count} suggestion(s) kept from the audio fingerprint alone — please review.",
    fingerprinting:"Fingerprinting: {label}",
    footerHelp:"Unknown fields preserve current tags. When changing albums, unverified year and positions are cleared to avoid mixing releases. The preview shows exact values. Undo restores tags, not playlist membership. A full scan clears previous history; Retry preserves it.",
    generic_artist:"Generic or empty artist: text search ({source}) skipped.",
    help:"Checked sources (“Source order” menu) are queried in order; the search stops at the first result unless “Combine all sources” is ticked. AcoustID and Shazam recognise the audio; MusicBrainz and Discogs search by text. Malformed tags (“Artist - Title” inside the title, “Various Artists”…) are repaired before searching. If nothing is found, open “Manual reference” to paste a link or an ID. No track is checked automatically. Up to three tracks are scanned in parallel.",
    hide:"Hide",
    identity_alternative:"No result: trying alternative identity “{label}”.",
    identity_rejected:"{count} result(s) rejected: incompatible artist, title or version.",
    identity_required:"A title is required to start the search.",
    idle:"",
    invalidResponse:"Invalid server response",
    invalid_reference:"Unrecognised reference. Use one of the formats listed in the manual search dialog.",
    itunes_failed:"Apple Music search failed: {detail}",
    itunes_fetch:"Apple Music (URL): {label}",
    itunes_results:"Apple Music complete: {count} result(s).",
    itunes_search:"Apple Music: {label}",
    job_failed:"Error: {detail}",
    keepCurrent:"— keep current",
    language:"Language",
    manual:"Manual",
    manualHelp:"Paste a link or an ID. The type is detected automatically. Title matches come first. If the file names the same album, a track may also be suggested by position for review.",
    manualMatch:"Reference provided manually",
    manualPlaceholder:"Link or ID…",
    manualSearch:"Search",
    manualTip:"Enter a link or ID (Discogs, MusicBrainz, AcoustID, Shazam)",
    manualTitle:"Manual reference",
    manual_failed:"Manual reference failed: {detail}",
    manual_found:"Manual reference: {count} suggestion(s) found.",
    manual_lookup:"Manual reference: {ref}",
    manual_no_match:"Manual reference: no matching track in this source.",
    mb_attempt:"MusicBrainz: attempt {attempt}/{total} — {detail}",
    mb_wait:"MusicBrainz: waiting {seconds}s",
    music_read_failed:"Unable to refresh Music tags: {detail}",
    noCompatible:"Search completed without a compatible candidate. The track remains unchanged.",
    noFfmpeg:"ffmpeg is missing: Shazam audio recognition may fail on mp3 / m4a files and cannot use several excerpts. Install it with: brew install ffmpeg",
    noSource:"No source",
    noSuggestion:"No suggestions available.",
    no_local_file:"No accessible local file: audio recognition cannot run.",
    nomatch:"No match",
    none:"None",
    playlist:"Playlist",
    playlist_read_error:"Unable to read Music playlists.",
    positionOnly:"Track picked by position (disc / no.), title differs",
    previewApply:"Review changes",
    previous_preserved:"Previous suggestions preserved for manual review.",
    previous_unconfirmed:"No new result; previous suggestions preserved for manual review.",
    priority:"Source order",
    processing:"Processing…",
    proposal_changed:"The proposal has changed. Reload the preview.",
    reading_playlist:"Reading playlist…",
    ready:"Ready",
    reload:"Reload playlists",
    removalFailed:"Playlist removal failed",
    removeAfter:"Remove from playlist after applying",
    retry:"Retry",
    retryAcoustid:"Search via AcoustID",
    retryAppleMusic:"Search via Apple Music",
    retryBandcamp:"Search via Bandcamp",
    retryDiscogs:"Search via Discogs",
    retryMusicBrainz:"Search via MusicBrainz",
    retryShazam:"Search via Shazam",
    retry_complete:"Retry complete.",
    review:"Review",
    scan:"Scan",
    scan_complete:"Scan complete.",
    searchPlaceholder:"Artist, title, album…",
    searchedIdentity:"Search identity",
    selectReady:"Select ready tracks",
    selectTrack:"Select this track",
    selectVisibleApplied:"Select all displayed tracks",
    selectedSuggestion:"Selected suggestion",
    shazamMismatch:"Shazam: file tags do not match, manual verification required",
    shazam_details:"Shazam: release details ({label})",
    shazam_failed:"Shazam failed: {detail}",
    shazam_listen:"Shazam (audio): {label}",
    shazam_no_match:"Shazam did not recognise the audio.",
    shazam_recognized:"Shazam recognised: {label}",
    shazam_results:"Shazam search complete: {count} suggestion(s).",
    shazam_search:"Shazam (search): {label}",
    shazam_segment:"Shazam: excerpt {index}/{total}",
    shazam_unavailable:"ShazamIO is not installed: source skipped.",
    song:"Track",
    sourcesHelp:"Checked sources are queried from top to bottom.",
    starting:"Starting…",
    status:"Status",
    status_applied:"Applied",
    status_bandcampmatched:"Bandcamp",
    status_discogsmatched:"Discogs",
    status_error:"Error",
    status_itunesmatched:"Apple Music",
    status_matched:"AcoustID",
    status_new:"Pending",
    status_nomatch:"No match",
    status_processing:"Processing",
    status_review:"Review",
    status_shazammatched:"Shazam",
    status_tagmatched:"Review tags",
    tag_results:"MusicBrainz search complete: {count} compatible result(s).",
    tag_search:"MusicBrainz search: {label}",
    tag_search_failed:"MusicBrainz search did not complete: {detail}",
    tags:"Tags",
    tags_changed:"Tags have been refreshed from Music. Reopen the preview to review the current values before confirming.",
    tags_sanitized:"Malformed tags detected and corrected.",
    textMatch:"Text search: manual verification required",
    title:"Title",
    titleSimilarity:"Title similarity",
    trackNumber:"No.",
    tracksCount:"track(s)",
    unavailable:"unavailable",
    undo:"Undo",
    undoAvailable:"Undo remains available.",
    undo_before_retry:"Undo changes before retrying.",
    undo_failed:"Undo failed.",
    undo_latest_first:"Undo the most recent change first.",
    unverified:"Unverified",
    verify:"Verify",
    versionReview:"Check version / mix",
    via_artist:"Shazam: artist's top tracks",
    via_audio:"Shazam audio recognition",
    via_id:"Shazam: ID provided",
    via_search:"Shazam: text search",
    wait_processing:"Wait for the current job to finish.",
    willRemove:"They will be removed from the playlist after applying.",
    year:"Year",
  }
};

function initialLanguage(){
  try{
    const saved=localStorage.getItem("tagfixer-language");
    if(saved==="fr" || saved==="en")return saved;
  }catch{}

  return (navigator.language || "fr").toLowerCase().startsWith("fr")
    ? "fr"
    : "en";
}

function initialSources(){
  try{
    const saved=JSON.parse(
      localStorage.getItem("tagfixer-sources") || "null"
    );

    if(Array.isArray(saved)){
      const ids=saved.map(item=>item.id);

      if(
        ids.length===SOURCE_IDS.length &&
        SOURCE_IDS.every(id=>ids.includes(id))
      ){
        return saved.map(item=>({id:item.id,on:!!item.on}));
      }
    }
  }catch{}

  return SOURCE_IDS.map(id=>({id,on:true}));
}

function initialCombine(){
  try{
    return localStorage.getItem("tagfixer-combine")==="1";
  }catch{}
  return false;
}

createApp({
  data:()=>({
    lang:initialLanguage(),
    nativeSettings:!!window.webkit?.messageHandlers?.settings,
    languageListener:null,
    sources:initialSources(),
    combine:initialCombine(),
    caps:{},
    tracks:[],
    playlists:[],
    playlist:"",
    filter:"all",
    search:"",
    updateArtwork:true,
    removeAfter:false,
    removalTracks:[],
    removalPlaylist:"",
    busy:false,
    error:null,
    timer:null,
    draft:[],
    draftRemove:false,
    draftNeedsPlaylist:false,
    draftPlaylist:"",
    legacyPlaylist:"",
    manualTrack:null,
    manualTargets:[],
    manualRef:"",
    st:{
      running:false,
      done:0,
      total:0,
      message:{code:"idle"},
      track_id:null
    },

    filters:[
      "ready","review","tags","nomatch","error","applied"
    ],

    fields:[
      ["name","title"],
      ["artist","artist"],
      ["album","album"],
      ["year","year"],
      ["disc_number","disc"],
      ["track_number","trackNumber"]
    ]
  }),

  computed:{
    blocked(){
      return this.busy || this.st.running;
    },

    order(){
      return this.sources
        .filter(item=>item.on)
        .map(item=>item.id);
    },

    orderSummary(){
      if(!this.order.length)return this.tr("noSource");

      return this.order.map(id=>this.sourceName(id)).join(
        this.combine ? " + " : " → "
      );
    },

    statusText(){
      return this.eventText(this.st.message);
    },

    shown(){
      const query=this.search.trim().toLocaleLowerCase();

      return this.tracks.filter(track=>{
        const categoryMatches=
          this.filter==="all" ||
          this.category(track)===this.filter;

        const text=[
          track.cur.artist,
          track.cur.name,
          track.cur.album,
          track.identity.artist,
          track.identity.name,
          this.chosen(track)?.artist,
          this.chosen(track)?.name,
          this.chosen(track)?.album
        ].join(" ").toLocaleLowerCase();

        return categoryMatches &&
          (!query || text.includes(query));
      });
    },

    removalNeedsPlaylist(){
      return this.removalTracks.some(track=>!track.playlist);
    },

    removalSources(){
      return [...new Set(this.removalTracks.map(track=>track.playlist).filter(Boolean))];
    },

    visibleApplied(){
      return this.filter==="applied" ? this.shown : [];
    },

    removableSelection(){
      const scope=this.filter==="applied" ? this.visibleApplied : this.tracks;
      return scope.filter(track=>track.sel && track.status==="applied");
    },

    checkedTracks(){
      return this.tracks.filter(track=>track.sel && track.status!=="applied");
    },

    selected(){
      return this.checkedTracks.filter(track=>this.chosen(track));
    }
  },

  methods:{
    openSettings(){
      window.webkit?.messageHandlers?.settings.postMessage("open");
    },

    toggleTrack(track,event){
      if(event.target.closest(".track-select,.track-actions"))return;
      if(window.getSelection()?.type==="Range")return;
      track.expanded=!track.expanded;
    },

    trackMetadata(tags){
      return [
        tags.year,
        tags.disc_number && this.tr("disc")+" "+tags.disc_number,
        tags.track_number && this.tr("trackNumber")+" "+tags.track_number
      ].filter(Boolean).join(" · ");
    },

    closeActionMenu(event){
      if(event.target.closest("button")){
        event.currentTarget.closest("details").open=false;
      }
    },

    openClear(){
      this.$refs.clearDialog.showModal();
    },

    async clearResults(){
      if(this.blocked)return;

      this.$refs.clearDialog.close();
      this.busy=true;
      this.error=null;

      try{
        await this.api("/api/clear",{});
        this.tracks=[];
        this.filter="all";
        this.search="";
        this.removeAfter=false;
        this.draft=[];
        this.draftRemove=false;
        this.manualTrack=null;
        this.manualTargets=[];
        this.manualRef="";
        await this.poll();
      }catch(error){
        this.captureError(error);
      }finally{
        this.busy=false;
      }

      if(!this.tracks.length){
        await this.$nextTick();
        this.$refs.scanButton.focus();
      }
    },

    tr(key,params={}){
      let value=I18N[this.lang][key] ?? key;

      for(const [name,replacement] of Object.entries(params)){
        value=value.replaceAll(
          "{"+name+"}",
          String(replacement)
        );
      }

      return value;
    },

    sourceName(id){
      return {
        acoustid:"AcoustID",
        shazam:"Shazam",
        tags:"MusicBrainz",
        discogs:"Discogs",
        bandcamp:"Bandcamp",
        itunes:"Apple Music"
      }[id] || id;
    },

    unavailable(id){
      if(id==="shazam")return this.caps.shazam===false;
      if(id==="acoustid")return this.caps.fpcalc===false;
      if(id==="bandcamp")return this.caps.bandcamp===false;
      if(id==="itunes")return this.caps.itunes===false;
      return false;
    },

    saveSources(){
      try{
        localStorage.setItem(
          "tagfixer-sources",
          JSON.stringify(this.sources)
        );
      }catch{}
    },

    saveCombine(){
      try{
        localStorage.setItem(
          "tagfixer-combine",
          this.combine ? "1" : "0"
        );
      }catch{}
    },

    moveSource(index,delta){
      const target=index+delta;

      if(target<0 || target>=this.sources.length)return;

      const list=[...this.sources];
      [list[index],list[target]]=[list[target],list[index]];

      this.sources=list;
      this.saveSources();
    },

    sourceLabel(source){
      if(source==="acoustid")return "AcoustID";
      if(source==="shazam")return "Shazam";
      if(source==="discogs")return "Discogs";
      if(source==="bandcamp")return "Bandcamp";
      if(source==="itunes")return "Apple Music";
      if(source==="youtube")return "YouTube";
      if(source==="spotify")return "Spotify";
      return this.tr("tags");
    },

        verifyUrl(c){
      if(c.release_mbid && c.release_mbid.startsWith("discogs_")){
        return "https://www.discogs.com/release/"
          + c.release_mbid.replace("discogs_","");
      }
      if(c.release_mbid && c.release_mbid.startsWith("bandcamp_")){
        return c.url || "";
      }
      if(c.release_mbid && c.release_mbid.startsWith("itunes_")){
        return c.url || "";
      }
      if(c.url){
        return c.url;
      }
      if(c.release_mbid){
        return "https://musicbrainz.org/release/" + c.release_mbid;
      }
      if(c.mbid && c.mbid.startsWith("dg_")){
        return "https://www.discogs.com/release/"
          + c.mbid.replace("dg_","").split("_")[0];
      }
      if(c.mbid && c.mbid.startsWith("sz_")){
        return "https://www.shazam.com/track/" + c.mbid.slice(3);
      }
      if(c.mbid && c.mbid.startsWith("bc_")){
        return c.url || "";
      }
      if(c.mbid && c.mbid.startsWith("it_")){
        return c.url || "";
      }
      return "https://musicbrainz.org/recording/" + c.mbid;
    },

    async retrySource(track, source){
      this.busy=true;
      this.error=null;
      clearTimeout(this.timer);

      try{
        const data=await this.api(
          "/api/retry/"+track.id,
          {source:source}
        );

        if(!data.started){
          throw {code:"busy"};
        }

        track.sel=false;
        track.expanded=true;

        await this.poll();

      }catch(error){
        this.captureError(error);

      }finally{
        this.busy=false;
      }
    },

    openManual(track){
      this.manualTrack=track;
      this.manualTargets=[track];
      this.manualRef="";
      this.$refs.manualDialog.showModal();
    },

    openManualBatch(){
      this.manualTrack=null;
      this.manualTargets=[...this.checkedTracks];
      this.manualRef="";
      this.$refs.manualDialog.showModal();
    },

    async submitManual(){
      const track=this.manualTrack;
      const ref=this.manualRef.trim();

      if(this.blocked || !this.manualTargets.length || !ref)return;

      this.$refs.manualDialog.close();
      this.busy=true;
      this.error=null;
      clearTimeout(this.timer);

      try{
        const data=await this.api(
          track ? "/api/manual/"+track.id : "/api/manual/batch",
          track ? {ref} : {ref,track_ids:this.manualTargets.map(item=>item.id)}
        );

        if(!data.started){
          throw {code:"busy"};
        }

        if(track){
          track.sel=false;
        }

        for(const target of this.manualTargets){
          target.expanded=true;
        }

        await this.poll();

      }catch(error){
        this.captureError(error);

      }finally{
        this.busy=false;
      }
    },

    saveLanguage(){
      document.documentElement.lang=this.lang;

      try{
        localStorage.setItem(
          "tagfixer-language",
          this.lang
        );
      }catch{}
    },

    eventText(event){
      if(!event)return "";
      if(typeof event==="string")return event;

      return this.tr(
        event.code || "",
        event
      );
    },

    errorText(error){
      if(!error)return "";
      if(typeof error==="string")return error;

      if(error.messages){
        return error.messages
          .map(item=>this.errorText(item))
          .join("\n");
      }

      let text=error.code
        ? this.tr(error.code,error.params || {})
        : "";

      if(error.detail){
        text+=(text ? " " : "")+error.detail;
      }

      if(error.undoAvailable){
        text+=" "+this.tr("undoAvailable");
      }

      return text;
    },

    async api(url,body){
      const options={};

      if(body!==undefined){
        options.method="POST";

        options.headers={
          "Content-Type":"application/json",
          "X-CSRFToken":decodeURIComponent(
            document.cookie.split("; ")
              .find(value=>value.startsWith("csrftoken="))
              ?.split("=").slice(1).join("=") || ""
          )
        };

        options.body=JSON.stringify(body);
      }

      const response=await fetch(url,options);
      const text=await response.text();

      let data;

      try{
        data=JSON.parse(text);
      }catch{
        throw {
          code:"invalidResponse",
          detail:"HTTP "+response.status
        };
      }

      if(!response.ok || data.error){
        throw {
          code:data.error || "invalidResponse",
          detail:data.detail || ""
        };
      }

      return data;
    },

    fmt(seconds){
      const value=Math.round(Number(seconds)||0);

      return value
        ? Math.floor(value/60)+":"+
          String(value%60).padStart(2,"0")
        : "–";
    },

    chosen(track){
      return track.candidates.find(
        candidate=>candidate.id===track.choice
      );
    },

    category(track){
      if(track.status==="applied")return "applied";
      if(track.status==="error")return "error";
      if(track.status==="review")return "review";
      if(!track.candidates.length)return "nomatch";
      if(track.status==="tagmatched")return "tags";

      return track.ready ? "ready" : "review";
    },

    statusLabel(track){
      return this.tr("status_"+track.status);
    },

    count(category){
      return this.tracks.filter(
        track=>this.category(track)===category
      ).length;
    },

    candidateReason(candidate){
      let first;

      if(candidate.manual){
        first="manualMatch";
      }else if(candidate.source==="shazam"){
        first=candidate.identity_mismatch
          ? "shazamMismatch"
          : "via_"+(candidate.via || "audio");
      }else if(candidate.identity_mismatch){
        first="fingerprintOnly";
      }else if(candidate.source==="bandcamp"){
        first="textMatch";
      }else if(candidate.source==="itunes"){
        first="textMatch";
      }else{
        first=candidate.source==="acoustid"
          ? "fingerprintMatch"
          : "textMatch";
      }

      const parts=[
        this.tr(first),
        this.tr("titleSimilarity")+" "+
          Math.round(
            (candidate.title_similarity || 0)*100
          )+"%",
        this.tr("artistSimilarity")+" "+
          Math.round(
            (candidate.artist_similarity || 0)*100
          )+"%",
        candidate.diff===null
          ? this.tr("durationUnknown")
          : this.tr("difference")+" "+
            candidate.diff+" s"
      ];

      if(candidate.position_only){
        parts.push(this.tr("positionOnly"));
      }

      if(candidate.version_review){
        parts.push(this.tr("versionReview"));
      }

      if(candidate.artist_review){
        parts.push(this.tr("artistReview"));
      }

      return parts.join(" · ");
    },

    captureError(error){
      this.error=error && (error.code || error.messages)
        ? error
        : {detail:error?.message || String(error)};
    },

    async loadCaps(){
      try{
        this.caps=await this.api("/api/capabilities");
      }catch{}
    },

    async loadPlaylists(){
      try{
        const data=await this.api("/api/playlists");
        this.playlists=data.playlists;

        if(!this.playlists.includes(this.playlist)){
          this.playlist=this.playlists[0] || "";
        }
      }catch(error){
        this.captureError(error);
      }
    },

    async load(){
      const previous=new Map(
        this.tracks.map(track=>[track.id,track])
      );

      const data=await this.api("/api/tracks");

      this.tracks=data.tracks.map(track=>{
        const old=previous.get(track.id);

        const exists=track.candidates.some(
          candidate=>candidate.id===old?.choice
        );

        return {
          ...track,
          choice:exists
            ? old.choice
            : track.candidates[0]?.id,
          sel:!!old?.sel,
          expanded:!!old?.expanded
        };
      });
    },

    async poll(){
      clearTimeout(this.timer);

      try{
        this.st=await this.api("/api/status");
        await this.load();
      }catch(error){
        this.captureError(error);
      }

      if(this.st.running){
        this.timer=setTimeout(
          ()=>this.poll(),
          2000
        );
      }
    },

    async scan(){
      if(
        this.tracks.length &&
        !confirm(this.tr("confirmScan"))
      ){
        return;
      }

      this.busy=true;
      this.error=null;
      clearTimeout(this.timer);

      try{
        const data=await this.api("/api/scan",{
          playlist:this.playlist,
          order:this.order,
          combine:this.combine
        });

        if(!data.started){
          throw {code:"busy"};
        }

        this.tracks=[];
        await this.poll();

      }catch(error){
        this.captureError(error);

      }finally{
        this.busy=false;
      }
    },

    selectReady(){
      this.tracks.forEach(track=>{
        if(track.status==="applied")return;
        track.sel=
          track.ready &&
          track.status!=="applied";

        if(track.sel){
          track.choice=track.candidates[0]?.id;
        }
      });
    },

    previewApply(){
      this.draft=this.selected.map(track=>({
        track_id:track.id,
        candidate_id:this.chosen(track).id,
        artwork_url:this.chosen(track).artwork_url || "",
        expected_current:{...track.cur},
        approved_new:{
          ...this.chosen(track).preview
        },
        title:track.cur.artist+" — "+track.cur.name
      }));

      this.draftRemove=this.removeAfter;
      this.draftNeedsPlaylist=this.selected.some(track=>!track.playlist);
      this.draftPlaylist=this.selected.find(track=>track.playlist)?.playlist || "";
      this.legacyPlaylist="";
      this.$refs.preview.showModal();
    },

    async apply(){
      this.$refs.preview.close();
      this.busy=true;
      this.error=null;

      try{
        const data=await this.api("/api/apply",{
          items:this.draft.map(item=>({...item,update_artwork:this.updateArtwork && !!item.artwork_url})),
          remove_from_playlist:this.draftRemove,
          legacy_playlist:this.legacyPlaylist
        });

        const appliedIds=new Set(data.results.filter(result=>result.ok).map(result=>result.id));
        this.tracks.forEach(track=>{
          if(appliedIds.has(track.id))track.sel=false;
        });

        await this.load();

        const messages=data.results.flatMap(result=>{
          if(!result.ok){
            return [{
              code:result.error || "apply_failed",
              detail:result.detail || "",
              undoAvailable:!!result.change_id
            }];
          }

          return [
            ...(result.artwork_unavailable ? [{code:"artworkUnavailable"}] : []),
            ...(result.artwork_error ? [{
              code:"artworkFailed",
              detail:result.artwork_error
            }] : []),
            ...(result.remove_error ? [{
              code:"removalFailed",
              detail:result.remove_error
            }] : [])
          ];
        });

        if(messages.length){
          this.error={messages};
        }

      }catch(error){
        this.captureError(error);

      }finally{
        this.busy=false;
        this.draft=[];
      }
    },

    selectVisibleApplied(checked){
      this.visibleApplied.forEach(track=>{
        track.sel=checked;
      });
    },

    openRemoval(tracks){
      this.removalTracks=[...tracks];
      this.removalPlaylist="";
      this.$refs.removeDialog.showModal();
    },

    async removeApplied(){
      if(this.blocked || !this.removalTracks.length ||
        (this.removalNeedsPlaylist && !this.removalPlaylist))return;

      this.$refs.removeDialog.close();
      this.busy=true;
      this.error=null;

      try{
        const data=await this.api("/api/remove/batch",{
          track_ids:this.removalTracks.map(track=>track.id),
          legacy_playlist:this.removalPlaylist
        });
        await this.load();

        const messages=data.results.filter(result=>result.error).map(result=>{
          const track=this.removalTracks.find(track=>track.id===result.id);
          return {
            code:result.error,
            detail:[track?.cur.name,result.detail].filter(Boolean).join(" — ")
          };
        });
        if(messages.length)this.error={messages};
      }catch(error){
        this.captureError(error);
      }finally{
        this.busy=false;
      }
    },

    async undo(track){
      if(!confirm(this.tr("confirmUndo"))){
        return;
      }

      this.busy=true;
      this.error=null;

      try{
        await this.api(
          "/api/undo/"+track.change_id,
          {}
        );

        await this.load();

      }catch(error){
        this.captureError(error);

      }finally{
        this.busy=false;
      }
    }
  },

  async mounted(){
    this.languageListener=event=>{
      if(["fr","en"].includes(event.detail)){
        this.lang=event.detail;
        this.saveLanguage();
      }
    };
    window.addEventListener("tagfixer-language",this.languageListener);
    document.documentElement.lang=this.lang;
    await this.loadCaps();
    await this.loadPlaylists();
    await this.poll();
  },

  beforeUnmount(){
    window.removeEventListener("tagfixer-language",this.languageListener);
    clearTimeout(this.timer);
  }
}).mount("#app");
</script>

</body>
</html>
{% endverbatim %}
EOF

cat > start.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd -P)"
cd "$ROOT"

unset PYTHONHOME PYTHONPATH VIRTUAL_ENV || true
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

if [ ! -x "$ROOT/venv/bin/python" ]; then
  echo "Python du projet introuvable."
  exit 1
fi

if [ -z "${ACOUSTID_KEY:-}" ]; then
  echo 'Lance avec : ACOUSTID_KEY="ta_clé" DISCOGS_TOKEN="ton_token" bash start.sh'
  exit 1
fi

if [ -z "${DISCOGS_TOKEN:-}" ]; then
  echo 'DISCOGS_TOKEN est requis.'
  echo 'Génère un token sur https://www.discogs.com/settings/developers'
  exit 1
fi

"$ROOT/venv/bin/python" - <<'PY'
import socket

with socket.socket() as sock:
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.bind(("127.0.0.1", 8000))
    except OSError:
        raise SystemExit(
            "Le port 8000 est déjà occupé.\n"
            "Arrête l’ancien serveur avec Ctrl+C, "
            "puis relance start.sh."
        )
PY

echo "Projet : $ROOT"
echo "Adresse : http://127.0.0.1:8000"

"$ROOT/venv/bin/python" "$ROOT/manage.py" migrate --noinput

exec "$ROOT/venv/bin/python" "$ROOT/manage.py" \
  runserver --noreload 127.0.0.1:8000
EOF

chmod u+x start.sh

"$VPY" -m compileall -q fixer tagfixer
"$VPY" manage.py migrate --noinput
"$VPY" manage.py check
"$VPY" -m pip freeze > requirements.txt

# Tests rapides de la logique de correction et de recherche.
"$VPY" - <<'PY'
import os

os.environ.setdefault(
    "DJANGO_SETTINGS_MODULE",
    "tagfixer.settings",
)

import django
django.setup()

from fixer import jobs, shazam
from fixer.matching import (
    compatible, identity_variants, manual_compatible, sanitize_identity,
)
from fixer.catalog import (
    _dg_credit, _dg_positions, _discogs_match, parse_reference,
    shazam_candidates,
)

# ── Cas réel : artiste générique + "Artiste - "Titre" (feat …)" ──
identity = {
    "name": 'Calvin Harris - "Thinking About You" (feat Ayah Marar)',
    "artist": "Various Artists",
    "album": "Creamfields 2014",
}
assert sanitize_identity(identity) is True
assert identity["artist"] == "Calvin Harris", identity
assert identity["name"] == "Thinking About You (feat Ayah Marar)", identity
assert len(identity_variants(identity)) == 2

ok, details = compatible(identity, {
    "name": "Thinking About You (feat. Ayah Marar)",
    "artist": "Calvin Harris feat. Ayah Marar",
})
assert ok, details

ok, _ = compatible(identity, {
    "name": "Thinking About You",
    "artist": "Calvin Harris, Ayah Marar",
})
assert ok, {
    "identity": identity,
    "candidate": {
        "name": "Thinking About You",
        "artist": "Calvin Harris, Ayah Marar",
    },
    "details": _,
}

ok, _ = compatible(identity, {
    "name": "Summer", "artist": "Calvin Harris",
})
assert not ok

# Un titre avec version n'est pas découpé
other = {"name": "Kiss - Remastered 2011", "artist": "Prince"}
assert sanitize_identity(other) is False and other["artist"] == "Prince"

# ── Positions Discogs ──
assert _dg_positions([{"position": "A"}, {"position": "AA"}]) == {
    0: ("1", "1"), 1: ("1", "2"),
}
assert _dg_positions(
    [{"position": "1-1"}, {"position": "2-3"}]
) == {0: ("1", "1"), 1: ("2", "3")}

# ── Crédits Discogs ──
assert _dg_credit([
    {"name": "Calvin Harris", "join": "Ft."},
    {"name": "Ayah Marar"},
]) == "Calvin Harris feat. Ayah Marar"

# ── Édition « Various » Creamfields 2014 (piste 2-20) ──
release = {
    "id": 8930076,
    "title": "Creamfields 2014",
    "year": 2014,
    "artists": [{"name": "Various"}],
    "formats": [{"name": "CD"}],
    "tracklist": [
        {"position": "2-19", "type_": "track",
         "title": "Something Else", "duration": "3:00",
         "artists": [{"name": "Other Artist"}]},
        {"position": "2-20", "type_": "track",
         "title": "Thinking About You", "duration": "3:30",
         "artists": [
             {"name": "Calvin Harris", "join": "Ft."},
             {"name": "Ayah Marar"},
         ]},
    ],
}

row = _discogs_match(identity, release)
assert row, "Piste Discogs non trouvée"
assert row["disc_number"] == "2" and row["track_number"] == "20", row
assert row["album"] == "Creamfields 2014" and row["year"] == "2014", row
assert row["artist"] == "Calvin Harris feat. Ayah Marar", row

# ── Titre inexploitable : repli sur la position (disque 2 / piste 20) ──
guess = {
    "name": "Track 05",
    "artist": "Various Artists",
    "album": "Creamfields 2014",
    "disc_number": "2",
    "track_number": "20",
}
sanitize_identity(guess)
row = _discogs_match(
    guess, release, check=manual_compatible, positional=True
)
assert row and row.get("position_only"), row
assert row["name"] == "Thinking About You", row

# ── Shazam : lecture d'une réponse (données fictives de test) ──
sample = {
    "key": "123456",
    "title": "Thinking About You",
    "subtitle": "Calvin Harris & Ayah Marar",
    "isrc": "GBXXX1400001",
    "url": "https://www.shazam.com/track/123456/thinking-about-you",
    "genres": {"primary": "Dance"},
    "sections": [
        {"type": "SONG", "metadata": [
            {"title": "Album", "text": "Sample Album"},
            {"title": "Label", "text": "Sample Label"},
            {"title": "Released", "text": "13 June 2014"},
        ]},
        {"type": "VIDEO"},
    ],
}

parsed = shazam.parse_track(sample)
assert parsed["name"] == "Thinking About You", parsed
assert parsed["album"] == "Sample Album" and parsed["year"] == "2014", parsed
assert parsed["isrc"] == "GBXXX1400001" and parsed["key"] == "123456", parsed

# Format catalogue (artist_top_tracks)
top = shazam._parse_catalog_item({
    "id": "99",
    "attributes": {
        "name": "Thinking About You",
        "artistName": "Calvin Harris",
        "albumName": "Sample Album",
        "releaseDate": "2014-06-13",
        "durationInMillis": 210000,
        "discNumber": 1,
        "trackNumber": 5,
    },
})
assert top["year"] == "2014" and top["duration"] == 210, top
assert top["disc_number"] == "1" and top["track_number"] == "5", top

# Titre cohérent avec les tags : pas de signalement
rows = shazam_candidates(parsed, identity, expand=False)
assert len(rows) == 1 and rows[0]["source"] == "shazam", rows
assert rows[0]["identity_mismatch"] is False, rows[0]
assert rows[0]["year"] == "2014" and rows[0]["album"] == "Sample Album"

# Tags sans rapport avec l'audio : conservé mais « à vérifier »
unrelated = {"name": "Another Song", "artist": "Someone"}
rows = shazam_candidates(parsed, unrelated, expand=False)
assert rows[0]["identity_mismatch"] is True, rows[0]
assert rows[0]["artist_review"] is True, rows[0]

# ── Shazam : extraits audio (milieu, 1er quart, 3e quart) ──
assert shazam.segment_starts(438) == [213.0, 103.5, 322.5], \
    shazam.segment_starts(438)
assert shazam.segment_starts(438, 2) == [213.0, 103.5]
assert shazam.segment_starts(438, 1) == []
assert shazam.segment_starts(30) == []
assert shazam.segment_starts(0) == []

# ── Bandcamp : parse d'URL ──
from fixer.catalog import parse_reference as pr

assert pr("https://naxatras.bandcamp.com/album/iii") == (
    "bandcamp_album", "https://naxatras.bandcamp.com/album/iii"
)
assert pr("https://deadunicorn.bandcamp.com/track/astronaut-problems") == (
    "bandcamp_track", "https://deadunicorn.bandcamp.com/track/astronaut-problems"
)

# ── Apple Music : parse d'URL ──
assert pr("https://music.apple.com/us/album/lover/1468058165?i=1468058169") == (
    "itunes_track", "1468058169"
)
assert pr("https://music.apple.com/us/album/lover/1468058165") == (
    "itunes_album", "1468058165"
)
assert pr("https://music.apple.com/us/song/song-name/1468058169") == (
    "itunes_track", "1468058169"
)

# ── Mode « premier résultat » contre mode « combiné » ──
jobs._run_acoustid = lambda *a, **k: [
    {"mbid": "a", "source": "acoustid"}
]
jobs._run_shazam = lambda *a, **k: [
    {"mbid": "s", "source": "shazam"}
]
jobs._run_tags = lambda *a, **k: []
jobs._run_discogs = lambda *a, **k: [
    {"mbid": "d", "source": "discogs"}
]

quiet = lambda *a, **k: None
args = (
    None, identity,
    ["acoustid", "shazam", "tags", "discogs"],
    "x", quiet, quiet, {},
)

first = jobs.search_sources(*args)
assert [r["source"] for r in first] == ["acoustid"], first

merged = jobs.search_sources(*args, combine=True)
assert [r["source"] for r in merged] == [
    "acoustid", "shazam", "discogs"
], merged

# ── Références manuelles ──
assert parse_reference(
    "https://www.discogs.com/release/8930076-Various-Creamfields-2014"
) == ("discogs_release", "8930076")
assert parse_reference(
    "https://www.discogs.com/fr/release/8930076-Various-Creamfields-2014"
) == ("discogs_release", "8930076")
assert parse_reference("r8930076") == ("discogs_release", "8930076")
assert parse_reference("8930076") == ("discogs_release", "8930076")
uuid = "8f3471b1-b4a7-4b68-8c5e-1f1c2d3e4f50"
assert parse_reference(
    "https://musicbrainz.org/recording/" + uuid
) == ("mb_recording", uuid)
assert parse_reference(
    "https://musicbrainz.org/release/" + uuid
) == ("mb_release", uuid)
assert parse_reference(
    "https://acoustid.org/track/" + uuid
) == ("acoustid_track", uuid)
assert parse_reference(uuid) == ("uuid", uuid)
assert parse_reference(
    "https://www.shazam.com/track/123456/thinking-about-you"
) == ("shazam_track", "123456")
assert parse_reference(
    "https://www.shazam.com/fr-fr/track/123456/thinking-about-you"
) == ("shazam_track", "123456")
assert parse_reference("shazam:123456") == ("shazam_track", "123456")
assert parse_reference("n'importe quoi") is None


# Régressions Discogs : parsing et chaîne de résolution complète, sans réseau.
from unittest.mock import patch
from fixer import catalog as _catalog
from fixer.matching import title_similarity as _title_similarity, versions as _versions

_reference_cases = {'https://www.discogs.com/release/8930076-Various-Creamfields-2014': ('discogs_release', '8930076'), 'https://www.discogs.com/fr/release/8930076-Various-Creamfields-2014': ('discogs_release', '8930076'), 'https://www.discogs.com/fr-fr/release/8930076-X?utm_source=test#tracklist': ('discogs_release', '8930076'), 'https://api.discogs.com/releases/8930076': ('discogs_release', '8930076'), 'discogs.com/release/8930076-X': ('discogs_release', '8930076'), 'r8930076': ('discogs_release', '8930076'), '[r8930076]': ('discogs_release', '8930076'), 'discogs:r8930076': ('discogs_release', '8930076'), '8930076': ('discogs_release', '8930076'), 'https://www.discogs.com/master/123-Test': ('discogs_master', '123'), 'https://www.discogs.com/masters/123': ('discogs_master', '123'), 'https://api.discogs.com/masters/123': ('discogs_master', '123'), 'm123': ('discogs_master', '123'), '[m123]': ('discogs_master', '123'), 'dg:m123': ('discogs_master', '123'), "n'importe quoi": None, 'r': None, 'm': None, '[r]': None, 'https://www.discogs.com.evil.test/release/8930076': None, 'https://example.com/release/8930076': None, 'https://www.discogs.com/release/123abc': None, 'https://naxatras.bandcamp.com/album/iii': ('bandcamp_album', 'https://naxatras.bandcamp.com/album/iii'), 'https://deadunicorn.bandcamp.com/track/astronaut-problems': ('bandcamp_track', 'https://deadunicorn.bandcamp.com/track/astronaut-problems'), 'https://music.apple.com/us/album/lover/1468058165?i=1468058169': ('itunes_track', '1468058169'), 'https://music.apple.com/us/album/lover/1468058165': ('itunes_album', '1468058165'), 'https://www.shazam.com/fr-fr/track/123456/test': ('shazam_track', '123456'), 'shazam:123456': ('shazam_track', '123456'), '8f3471b1-b4a7-4b68-8c5e-1f1c2d3e4f50': ('uuid', '8f3471b1-b4a7-4b68-8c5e-1f1c2d3e4f50'), 'https://musicbrainz.org/recording/8f3471b1-b4a7-4b68-8c5e-1f1c2d3e4f50': ('mb_recording', '8f3471b1-b4a7-4b68-8c5e-1f1c2d3e4f50'), 'https://musicbrainz.org/release/8f3471b1-b4a7-4b68-8c5e-1f1c2d3e4f50': ('mb_release', '8f3471b1-b4a7-4b68-8c5e-1f1c2d3e4f50'), 'https://acoustid.org/track/8f3471b1-b4a7-4b68-8c5e-1f1c2d3e4f50': ('acoustid_track', '8f3471b1-b4a7-4b68-8c5e-1f1c2d3e4f50')}
for _reference, _expected in _reference_cases.items():
    assert parse_reference(_reference) == _expected, (
        _reference, parse_reference(_reference), _expected
    )

_identity = {
    "name": "Thinking About You (feat Ayah Marar)",
    "artist": "Calvin Harris",
    "album": "Creamfields 2014",
    "disc_number": "1", "track_number": "1",
}
_fixture_release = {
    "id": 8930076, "title": "Creamfields 2014", "year": 2014,
    "artists": [{"name": "Various"}], "formats": [{"name": "CD"}],
    "tracklist": [
        {"position": "2-19", "type_": "track", "title": "Something Else",
         "duration": "3:00", "artists": [{"name": "Other Artist"}]},
        {"position": "2-20", "type_": "track", "title": "Thinking About You",
         "duration": "3:30", "artists": [
             {"name": "Calvin Harris", "join": "Ft."}, {"name": "Ayah Marar"}
         ]},
    ],
}
_calls = []
def _fake_dg_get(path, progress=None, **params):
    _calls.append(path)
    if path == "/releases/8930076":
        return _fixture_release
    if path == "/masters/123":
        return {"id": 123, "main_release": 8930076}
    if path == "/masters/456":
        return {"id": 456}
    raise AssertionError("Unexpected endpoint: " + path)

with patch.object(_catalog, "dg_get", side_effect=_fake_dg_get):
    _rows = _catalog.manual_candidates("[r8930076]", _identity)
    assert len(_rows) == 1, _rows
    _row = _rows[0]
    assert _row["disc_number"] == "2" and _row["track_number"] == "20", _row
    assert _row["year"] == "2014" and _row["duration"] == 210, _row
    assert _row["album"] == "Creamfields 2014", _row
    assert _row["release_mbid"] == "discogs_8930076", _row
    assert _row["manual"] and _row["source"] == "discogs", _row
    assert "disc" not in _row and "track" not in _row, _row
    assert _calls == ["/releases/8930076"], _calls

    _calls.clear()
    _rows = _catalog.manual_candidates("m123", _identity)
    assert _calls == ["/masters/123", "/releases/8930076"], _calls
    assert _rows[0]["edition_review"] is True, _rows
    assert _rows[0]["url"] == "https://www.discogs.com/release/8930076"
    assert _rows[0]["reference_url"] == "https://www.discogs.com/master/123"

    assert _catalog.manual_candidates("r8930076", {
        "name": "Totally Unrelated", "artist": "Other",
        "disc_number": "2", "track_number": "20",
    }) == []

    try:
        _catalog.manual_candidates("m456", _identity)
    except RuntimeError as _exc:
        assert "main_release" in str(_exc)
    else:
        raise AssertionError("A master without main_release was accepted")

assert _title_similarity(
    "Thinking About You (feat. Ayah Marar)", "Thinking About You"
) == 1.0
assert _versions("Song (Radio Edit)") != _versions("Song (Extended Mix)")
assert not compatible(
    {"name": "Song (Radio Edit)", "artist": "Artist"},
    {"name": "Song (Extended Mix)", "artist": "Artist"},
)[0]
print("Tests Discogs réussis : liens, identifiants, release/master, piste, schéma et versions.")

print("Logique de correction, de recherche, de Shazam et de référence vérifiée.")
print("ShazamIO disponible :", "oui" if shazam.available() else "non")
print("ffmpeg disponible   :", "oui" if shazam.ffmpeg_path() else "non")
PY

# Vérifie le template réellement rendu par Django.
"$VPY" - <<'PY'
import os

os.environ.setdefault(
    "DJANGO_SETTINGS_MODULE",
    "tagfixer.settings",
)

import django
django.setup()

from django.test import Client

client = Client(HTTP_HOST="127.0.0.1")
response = client.get("/")

assert response.status_code == 200

html = response.content.decode()

assert "<title>Tag Fixer</title>" in html
assert 'id="songs-table"' in html
assert 'v-model="lang"' in html
assert 'option value="fr"' in html
assert 'option value="en"' in html
assert 'ref="manualDialog"' in html
assert "tagfixer-sources" in html
assert 'id="combine"' in html

caps = client.get("/api/capabilities")
assert caps.status_code == 200
assert set(caps.json()) == {
    "shazam", "ffmpeg", "fpcalc", "bandcamp"
}, caps.json()

print("Interface vérifiée : tableau, langues, sources, mode combiné, référence manuelle.")
PY

trap - ERR

echo ""
echo "✅ Installation terminée."
echo "Dossier : $APP"
echo ""
echo "Pour lancer depuis le dossier contenant setup.sh :"
echo "  cd tagfixer_app"
echo '  ACOUSTID_KEY="ta_clé" DISCOGS_TOKEN="ton_token" bash start.sh'

echo ""
echo "Ouvre http://127.0.0.1:8000"
echo ""
echo "Le sélecteur Français / English se trouve dans la barre d'outils."
echo "Le choix de langue est mémorisé dans le navigateur."
echo "Le menu « Ordre des sources » permet d'activer, désactiver et"
echo "réordonner AcoustID, Shazam, MusicBrainz et Discogs, et de"
echo "combiner toutes les sources au lieu de s'arrêter à la première."
echo "Le bouton 🔗 d'un morceau permet de coller un lien ou un identifiant"
echo "Discogs, MusicBrainz, AcoustID ou Shazam."
echo ""

if [ "$SHAZAM_OK" = "1" ]; then
  echo "✅ ShazamIO installé."
  echo "   SHAZAM_LANGUAGE=fr-FR peut être ajouté à la commande (défaut : en-US)."
  echo "   SHAZAM_SEGMENTS=1 désactive les extraits multiples (défaut : 3)."
else
  echo "⚠️ ShazamIO absent : la source Shazam sera ignorée."
  echo "   Réessaie plus tard avec : venv/bin/python -m pip install shazamio"
fi

if ! PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" command -v ffmpeg >/dev/null 2>&1; then
  echo "⚠️ ffmpeg absent : Shazam risque d'échouer sur mp3 / m4a et ne pourra"
  echo "   pas utiliser plusieurs extraits."
  echo "   Avec Homebrew : brew install ffmpeg"
fi
echo ""

if ! PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" command -v fpcalc >/dev/null 2>&1; then
  echo "⚠️ fpcalc absent : AcoustID nécessite Chromaprint."
  echo "Avec Homebrew : brew install chromaprint"
  echo ""
fi
echo "DISCOGS_TOKEN : génère-le sur https://www.discogs.com/settings/developers"
echo "MUSICBRAINZ_CONTACT peut être ajouté à la commande si souhaité."
echo "Utilisation locale uniquement, un seul processus serveur."
echo "Sauvegarde tes fichiers avant d'appliquer des modifications."
if [ "$BANDCAMP_OK" = "1" ]; then
  echo "✅ py_bandcamp installé (avec stealth si disponible)."
  echo "   La recherche Bandcamp par mot-clé nécessite curl_cffi."
  echo "   Le tag/genre et la lecture d'URL fonctionnent sans."
else
  echo "⚠️ py_bandcamp absent : la source Bandcamp sera ignorée."
  echo "   Réessaie avec : venv/bin/python -m pip install py_bandcamp"
fi
echo "Apple Music / iTunes : aucune clé requise (API publique gratuite)."

# Application macOS placée à côté du projet.
mkdir -p "../Tag Fixer.app/Contents/MacOS" "../Tag Fixer.app/Contents/Resources"
cat > "../Tag Fixer.app/Contents/Info.plist" <<'TAGFIXER_PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>TagFixer</string>
<key>CFBundleIdentifier</key><string>local.tagfixer.desktop</string>
<key>CFBundleIconFile</key><string>TagFixer</string>
<key>CFBundleName</key><string>Tag Fixer</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>NSAppleEventsUsageDescription</key><string>Tag Fixer utilise Musique pour lire et corriger les tags de vos morceaux.</string>
</dict></plist>
TAGFIXER_PLIST
cat > ".tagfixer-launcher.swift" <<'TAGFIXER_SWIFT'
import Cocoa
import WebKit
import Security

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    var window: NSWindow!
    var webView: WKWebView!
    var server: Process?
    var logHandle: FileHandle?
    var language = UserDefaults.standard.string(forKey: "language")
        ?? (Locale.preferredLanguages.first?.hasPrefix("fr") == true ? "fr" : "en")
    var settingsTextUpdate: (() -> Void)?
    func tr(_ fr: String, _ en: String) -> String { language == "fr" ? fr : en }
    let port = 8000
    var root: URL {
        Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("tagfixer_app")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        buildMenu()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 850),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Tag Fixer"
        window.delegate = self
        window.center()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(self, name: "settings")
        webView = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.autoresizingMask = [.width, .height]
        window.contentView = webView
        webView.loadHTMLString("<html><body style='background:#101315;color:#cafa78;font:20px system-ui;padding:50px'>Démarrage de Tag Fixer…</body></html>", baseURL: nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        probe { running in
            if running { self.openInterface() } else { self.startServer() }
        }
    }

    func buildMenu() {
        let menu = NSMenu()
        let item = NSMenuItem()
        menu.addItem(item)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: tr("Réglages…", "Settings…"), action: #selector(showSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: tr("Quitter Tag Fixer", "Quit Tag Fixer"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = appMenu
        let edit = NSMenuItem()
        menu.addItem(edit)
        let editMenu = NSMenu(title: tr("Édition", "Edit"))
        for (title, action, key) in [
            (tr("Copier", "Copy"), Selector(("copy:")), "c"),
            (tr("Coller", "Paste"), Selector(("paste:")), "v"),
            (tr("Tout sélectionner", "Select All"), Selector(("selectAll:")), "a")
        ] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        edit.submenu = editMenu
        NSApp.mainMenu = menu
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "settings" { showSettings() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url?.host == "127.0.0.1" else { return }
        if UserDefaults.standard.string(forKey: "language") == nil {
            webView.evaluateJavaScript("localStorage.getItem('tagfixer-language')") { value, _ in
                if let saved = value as? String, ["fr", "en"].contains(saved) {
                    self.language = saved
                }
                self.applyLanguage()
            }
        } else {
            applyLanguage()
        }
    }

    func applyLanguage() {
        UserDefaults.standard.set(language, forKey: "language")
        buildMenu()
        webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('tagfixer-language', {detail: '\(language)'}))", completionHandler: nil)
    }

    @objc func changeSettingsLanguage(_ sender: NSPopUpButton) {
        language = sender.indexOfSelectedItem == 0 ? "fr" : "en"
        applyLanguage()
        settingsTextUpdate?()
    }

    func probe(_ completion: @escaping (Bool) -> Void) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/status")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 2
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let valid = (response as? HTTPURLResponse)?.statusCode == 200 && object?["running"] is Bool
            DispatchQueue.main.async { completion(valid) }
        }.resume()
    }

    let credentialFields = [
        ("ACOUSTID_KEY", "Clé AcoustID", "AcoustID key"),
        ("DISCOGS_TOKEN", "Jeton Discogs", "Discogs token"),
        ("SPOTIFY_CLIENT_ID", "Spotify Client ID (facultatif)", "Spotify Client ID (optional)"),
        ("SPOTIFY_CLIENT_SECRET", "Spotify Client Secret (facultatif)", "Spotify Client Secret (optional)")
    ]

    func credential(_ name: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Tag Fixer",
            kSecAttrAccount as String: name,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @objc func showSettings() {
        _ = editSettings()
    }

    func editSettings() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Réglages de Tag Fixer"
        alert.informativeText = "Les clés sont conservées dans le Trousseau macOS. Les modifications prendront effet au prochain démarrage du serveur."
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 322))
        let languageLabel = NSTextField(labelWithString: tr("Langue", "Language"))
        languageLabel.frame = NSRect(x: 0, y: 290, width: 180, height: 20)
        view.addSubview(languageLabel)
        let languagePicker = NSPopUpButton(frame: NSRect(x: 210, y: 283, width: 210, height: 28))
        languagePicker.addItems(withTitles: ["Français", "English"])
        languagePicker.selectItem(at: language == "fr" ? 0 : 1)
        languagePicker.target = self
        languagePicker.action = #selector(changeSettingsLanguage(_:))
        view.addSubview(languagePicker)
        var labels: [NSTextField] = []
        var fields: [(String, NSSecureTextField)] = []
        for (index, item) in credentialFields.enumerated() {
            let y = 224 - CGFloat(index) * 62
            let label = NSTextField(labelWithString: tr(item.1, item.2))
            label.frame = NSRect(x: 0, y: y, width: 420, height: 20)
            view.addSubview(label)
            labels.append(label)
            let field = NSSecureTextField(frame: NSRect(x: 0, y: y - 28, width: 420, height: 26))
            field.stringValue = credential(item.0) ?? ""
            field.placeholderString = "Saisir la clé"
            view.addSubview(field)
            fields.append((item.0, field))
        }
        alert.accessoryView = view
        alert.addButton(withTitle: "Enregistrer")
        alert.addButton(withTitle: tr("Annuler", "Cancel"))
        settingsTextUpdate = { [weak self, weak alert] in
            guard let self = self, let alert = alert else { return }
            alert.messageText = self.tr("Réglages de Tag Fixer", "Tag Fixer Settings")
            alert.informativeText = self.tr(
                "Les clés sont conservées dans le Trousseau macOS. Les modifications prendront effet au prochain démarrage du serveur.",
                "Keys are stored in macOS Keychain. Key changes take effect the next time the server starts.")
            languageLabel.stringValue = self.tr("Langue", "Language")
            for (index, item) in self.credentialFields.enumerated() {
                labels[index].stringValue = self.tr(item.1, item.2)
                fields[index].1.placeholderString = self.tr("Saisir la clé", "Enter key")
            }
            alert.buttons[0].title = self.tr("Enregistrer", "Save")
            alert.buttons[1].title = self.tr("Annuler", "Cancel")
        }
        settingsTextUpdate?()
        defer { settingsTextUpdate = nil }
        alert.window.initialFirstResponder = languagePicker
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        for (name, field) in fields {
            let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "Tag Fixer",
                kSecAttrAccount as String: name
            ]
            var status: OSStatus
            if value.isEmpty {
                status = SecItemDelete(query as CFDictionary)
                if status == errSecItemNotFound { status = errSecSuccess }
            } else {
                let data = [kSecValueData as String: Data(value.utf8)]
                status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
                if status == errSecItemNotFound {
                    status = SecItemAdd(query.merging(data) { _, new in new } as CFDictionary, nil)
                }
            }
            if status != errSecSuccess {
                let error = NSAlert()
                error.messageText = tr("Enregistrement impossible", "Unable to save")
                error.informativeText = tr("Le Trousseau a refusé l’enregistrement (\(status)).", "Keychain refused to save the key (\(status)).")
                error.runModal()
                return false
            }
        }
        if server == nil,
           !(credential("ACOUSTID_KEY") ?? "").isEmpty,
           !(credential("DISCOGS_TOKEN") ?? "").isEmpty {
            probe { running in
                if running { self.openInterface() } else { self.startServer() }
            }
        }
        return true
    }

    func startServer() {
        let python = root.appendingPathComponent("venv/bin/python").path
        guard FileManager.default.isExecutableFile(atPath: python) else {
            fail("Place Tag Fixer.app à côté du dossier tagfixer_app contenant son environnement Python.")
            return
        }
        guard let acoustid = credential("ACOUSTID_KEY"), !acoustid.isEmpty,
              let discogs = credential("DISCOGS_TOKEN"), !discogs.isEmpty else {
            webView.loadHTMLString("<html><body style='background:#101315;color:#f0f4f3;font:18px system-ui;padding:50px'>Renseigne les clés AcoustID et Discogs dans Tag Fixer → Réglages… pour démarrer.</body></html>", baseURL: nil)
            showSettings()
            return
        }
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "PYTHONHOME")
        environment.removeValue(forKey: "PYTHONPATH")
        environment.removeValue(forKey: "VIRTUAL_ENV")
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["ACOUSTID_KEY"] = acoustid
        environment["DISCOGS_TOKEN"] = discogs
        for name in ["SPOTIFY_CLIENT_ID", "SPOTIFY_CLIENT_SECRET"] {
            environment[name] = credential(name)
        }
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Tag Fixer")
        do {
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let file = logs.appendingPathComponent("server.log")
            if !FileManager.default.fileExists(atPath: file.path) {
                FileManager.default.createFile(atPath: file.path, contents: nil)
            }
            logHandle = try FileHandle(forWritingTo: file)
            logHandle?.seekToEndOfFile()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [root.appendingPathComponent("start.sh").path]
            process.currentDirectoryURL = root
            process.environment = environment
            process.standardOutput = logHandle
            process.standardError = logHandle
            try process.run()
            server = process
            waitForServer(attempt: 0)
        } catch { fail(error.localizedDescription) }
    }

    func waitForServer(attempt: Int) {
        probe { running in
            if running {
                self.openInterface()
            } else if self.server?.isRunning != true || attempt >= 60 {
                self.fail("Le serveur n’a pas démarré. Consulte le journal ~/Library/Logs/Tag Fixer/server.log.")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.waitForServer(attempt: attempt + 1)
                }
            }
        }
    }

    func openInterface() {
        webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Tag Fixer"
        alert.informativeText = message
        alert.addButton(withTitle: tr("Confirmer", "Confirm"))
        alert.addButton(withTitle: tr("Annuler", "Cancel"))
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, ["https", "http"].contains(url.scheme ?? "") {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    func fail(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Tag Fixer"
        alert.informativeText = message
        alert.runModal()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if let process = server, process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? logHandle?.close()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
TAGFIXER_SWIFT
"$VPY" - <<'TAGFIXER_ICON'
import base64
from pathlib import Path
Path("../Tag Fixer.app/Contents/Resources/TagFixer.icns").write_bytes(base64.b64decode(
'aWNucwACGA5UT0MgAAAASGljMDcAABJvaWMwOAAALOxpYzA5AABhw2ljMTAAANtqaWMxMQAABAhpYzEyAAAIf2ljMTMAACzsaWMxNAAAYcNpYzA3AAASb4lQTkcNChoKAAAADUlIRFIAAACAAAAAgAgGAAAAwz5hywAAEi5JREFUeJztXXtwXOV1/333sU+tJD/1sGxJ+CECljsldoM7Tc0jzTAONVNe0yQOpZ1mMk06TdNSkmmBoaQN+SOk4Q9m+iYzhTJlStu0mNZjIBiIjYMNRjUutowtyQ89LNnWYx/33r3365xzV0a2d6WVtLva1X4/z3q1e3fv3XvP7zvnfOdxP0BBQUFBQUGhGiEW4JjGso6OcGBsLChldCGOX3YQQpN2rbBGjjUmgb3pkh67yPvXmtva1su02CwhN0uBDgHZLCXqAUSKfOxKQ0IIjEngnACOAeI9CO/dgb7248UkRVEI0Nja+im44h4I+esSolMAYT6YEJmHBsFHVgrAh4SUgJQepKS/pf+ulBYgjmhC7HI9vDR09lQXCoyCSqCxpW0bNPF1SPkFAFEStm4YMMwADMNg4fOpTTlJBR+Tg4NA18ZNp+E4Nj/7pEBKQOwWAs/0nz61B+VEgMY1a24A9Mcg5b0AdF03EAiFYJgmPM9F2naQTjvwXPcKhitkJ4Gm6Xzt6KHrOl87K5ViMrC6AH6iafKJc72972OBCaA3rm7/A0j5KASWkOBD0Sg0TcBOpWBbFjzPu3xyCvljcpBomgYzEEQwFOL3kon4JBEmBMSTS2LhHxw9etTGHDFnqSxfs6bJkNozAH6DhBuORKGbJlKJBBwrxTRVQi8sGQKBIELRCNy0i2R8gv0GwNsNXXxtoKent2QEaGi5bqMQ3gsANhqGiUhNDSzLgpVM8I9Vgi8uEULhCILhMBIT40g7Dr11AlJ8aeDMqXeLToDGlvYtEPLfALQEQ2FWTfHxMaTTaSX4EhKBfINobR0cy0IqmaC3hyBx38CZnjeLRoCG1atvFNB3A1jFKt8wMDE2yl59Zl6nUGJEY7XsZ5FJEMB5T4o7B8+c+nm+389baitaWxs1V7wmBG4g4Wu6zsJX6n7htQGRgB3E+ATNEU7BwK35+gRafofZZugu/pqETyp/cuQr4S88SAZkgmm2QL4BBNrh4h9aW1tDBSNA0+qe3xeadhcFcwKhsBJ+mZLADAZhmgF643bLFd/O67szfaC5ra3DS8sDQtPqYnVLMDE+Cs+leaiy+eUG0gI1dfUYv3QRnpRJTXif7e/rOzTtd2baqZcWT0CIunA0CtuajEYp4ZcjXNflqXikJkYSCksp/nImGU+7sWn16l8B5N0U4dMNk6cbyu6XL0g2qWSSNQHFZwDx+cZVrXfMmQAe9G9CwKDoUyoRVzH8CgDpZgoXk8zopRT45nQqOycBmpvbOgBsp4CDJjSO66vRXwEQAo5NqQGR0QK4tWnNmptmTQBPw30CiJDXT7ZfobJgJ5OckRVCmJ7UvjhbAuhSyB004iklqUZ/ZYHkZtsWx2uo+AYS23PFBbISoLm5fS2k6KQdUD5/MqWrUDmgyKCXTsMwDXq1wZbyxrwJIDV3ixAIUSUPFXMoVCaooogCQ0II3fNwc/4EgLaZnnXDr0ZRzl/lgWRGGVrK2fDrjEzzI4DA9VyaJDQu41KoTJDsJsvMJLA+23TwWgJs22ZQ6fbUAkWFygTXX0JCaBoEZGNTUxNXZ09LgGUDA2EpUUfeoyrgrHxIT7Iml0CtlNHo1dvJRbwCgTEZlDrCrDYKPPo9j4rfsbggKAkjCnd9OKlTuFwLawBfm4dExAvPSAApPUH1PQX7BQDSjj+NrF0ShBlgNi4KiMy5jV60mNiGmWd5Ra7rszTIhVWjF+a3v1yQnidmJECh4dge2j9Vj51/2Inrb1oOI8iBicUBAbiOh+6uC/jnHx3BscPDMIO+1z2n6/Pp5Txau7tG5ry/2aKoBCBm08l97/nb0NhcA0dSYwgWFQRlTVfFcOOWlXj0K6/jo8MjeY/cbNeHBkfTqtY57W8uKN6eM9j5rU4+uZSThpuW8NzF9XBdyee2bHkYDzz8C2y/Z0Pyq6/PfPdXNgQgh4ZsGql9ZvYih+25WNe5DMsawpeduRmvz5Lc18ff31IszXN/ZakByKERBfRoyx2Czjff8nhy8oLU9kXT7ezb/T5BUVSfqWgEoB8+OmKh+4MRmKK4jkw5wNR0nPq/ixgZpIqc/EmQU72Tg5n2kE57RW25KPosgLxZcmjIppFa85sGsahgahrGxyw891QXC4xGdaWgqAQg75WmMo8+8FM88NAmrNu0NJOk8CqeA5LOzyD1LHjkP/fDLhzeN4hAkadtFacBaB770fvDeOQrP2UHiXwCIsBigGH49vvCUAJpR1ac8EtCAD6I6V+o4cEkv6700T+JSfNNNt8MVOZZlYQABHJkdL0yL9JiRuV4KwpFgSJAlUMRoMqhCFDlUASocigCVDkUAaocigBVDkWAKociQJVDEaDKoQhQ5VAEqHIoAlQ5FAGqHCWrByib3sAC9vItBpSEAOXSG1ioXr7FhOrqDSxAL99iQ9X1Bs6nl28xoup6A0vReyel7+9cPq7nrwtYVRqg3HsDp/byDQ8m512wSsSa9HWoPDwcNREM6axy7JSLVDwNK+VfB9I4ohpMQLn3BorZ9PLlAAmdRvnKlig23dyAzptXoq2jHvUrQghF6EaNQCqRxqXhFPqOj+J/Dwyha98gzvbQgk/e4iXA1N7ApuZWuCjpmsjF6eW7SsORg7tu41Ls+K0N2HpHC5Y3RCAg4NE/7vvz9T6RbFV7DJ1bVmL7l9fj4nAS+3afwVsv9xW18zcfVGVv4Hx7+RzbQzRm4sGHN2LHb29AbSzI52Y7uUydxNQtsaVB3Pnl9bjt7na+FqRBFgpV0xtYqF4+O+WitaMeD/1wK49o23XZqZwNSOCW68Iwi3vzh3xQVb2B8+3ls1Mu38fnsb/7VTS1+DOb+WChhV91vYHz6eVzbI+dOxJ+Q0sNrJzqvrKgegPzADlqZPP/+K+28sjPR/hTZ0DSK987rpY0GVSpcGwPD357Izo3r5xR7ZumBprlJ1NpxMdt1vORmIlw2OSbNjplMPWbCkWAGUBz9XUbl+CuBzeww5cLZFZ0XcPRg+fx2ksncfTgMM/9Seh1S0O4/heX4/Z72tG5deXlKGE5QBFgBpCgdjzYgVgsmHP0UxQxlXDx7JOHsOu540jGaaEG7XJ8YWQgyTd/3P0vJ/D5+9fiq4/chGh9gO8BtNBQBJghvEsRvl++o8WPYWQBCZmE/73fewtvv3IaobDOEcArPqPT0jv+zbf/88fHca5nHI/9/TbU1Jl8jIVE9abB8oDreNi0tQHLVkZyqmxS+89+/zALPxw1pg19UwyEPnPwjX78zeOHOGq40EExRYAZQLF9FlQWmIZv83f903Ee+fmCNMSr/3oS773dD9NY2HoERYAcoFkbBbHaNtRxbD8bNCHw2kun2ObPJulFU0THdrHnxZNYaCgC5ADZaxqp9SvCnNjJps5pqkcaYC4FJRwmf38EE2P2gmZMFQFyQYLz+USCbEEcWo4vPu7g4nBqTtlEEvrYBQvjl+zs3+eaRR2BgF7UIJIiwHTgeoFptrNc5i4cihFMlxDw6xVQVCgC5MJkJU8inbVohMK7kZjBQZ655PRpLZ9YfRCx+gD/nfX4lotUyl/5q1hQBJhuKfZMJU9WDS0lh3cpwjeXgA5lIzdsWoqa2mBWApFZGLuQQnLcYXNTLCgC5IDIaAAq46LofjaQ2Ci8GwiRnc61pyzfk7Qop8Dn7rsup4qnfMLpj8eQjBd34U5FgGlAMqUaPrbVWeCkXY4TUHiXtEW+SCXT2LajFVtuaeZ9ZAPFHo4cOF/0kjFFgBmmah/sH+QaPgrnXoNM+TfF9jff0sTxgOk0AW2jz3T+0kp8/btb+Opn+zzNEMbHLby3tx96kXsWSkqAK2rlF+oxixGl6wIDfRN459WzXESa65xq6gMc2//CzvX82kpSD4Tnn68n+W8qCafnz93bjj//8S1YsiKUMw8Q0DUWft+JUa5iKiZUb+AMoGjffz17HLfsaOO2tmweO5W4UWLnoR9txW13t3GE79jhEX/9PyoCrQ+ww0c2f8utzbTTnGVx7HvYLv7jH49lnx0UGKo3MDh9LN4IaFzT+Mrz3bjvqzcg5WW39TyahcSntzVj87ZmjI/ZmLhksYonDRGrC3JGgWy+TOcWbNAwsOuFbnywb7AkfYuqN/DwzL2BtJ2qiDfdvBLrO5flLv+WgJPZFooaHCfgt71P3p8Opqmj58Qlzi6WqoVd9QZqM5dmkwM4dtHCD761HxeGklz2NRNIffM6gNQPmYcqJ1s/fsnCU3+0H8MDCZ4mlgJVu27gbNf5MwM6jnddwF987S1cHEohYBZOPdPInxi18f1vvI2ud4ZKuvRMVa8bKGbZG0jJofd/NoA/2/k6Pv7wAkLm9AUg+Ryf9nH6xCg3z+zfc9ZvKC0hqnbdwLn2BgZDOo5/MII/uf9V/PuzH8FzJIKmMat9EGmCpEE84JUXuvHQPXs44FRq4RNUb2B69r2B5J1TGvfp7xzggpC7fqcDW25rRl19kLe7yNh9eeV9iSi8S/+oL3H/m/081SNvn7Yt1IpjqjcwOLcLT0EiXdfx4cHz/Gi5LoabPtvEoeHV6+tQtyyYGdGCs3pjIymO7R85MIT33hxAX/coh5jJt1hIXKO3GhvXrZCG86FpBlYEw2FMjI0WpIeeWF5uvYFmAVf45GVeHcmZu3CEpoAmQmF/fFEUMDHucGKHNAOFd4sd4ZvMWEZra+GkLNi2NS4M0TnQ09M79TOqN7BA0A0NeuZqEsHJ/7kkrSnOsG86yg3XEMCugWWmkCT2FDINWU3rBgohUC5+L/kcmZIySyY1vzt3Cq7RQxdWrUoIgVEpadVqUfSSJIXigkwuyxJiDA018au3X2uI9u5NS4n+T25vojLGlQoewHTLGj/QNTjY1ZW4+jNZpSsEjhEB6KFpigCVCk3TeaZBGkBCdmerYM0hXXGI/nfT1ORolm1vu0JukMwM04CX6WjWNF+m+RFAeO9KKW3HsWGYgWkOo1DOINk5tkNs8DxPvJM3AQZWrOgGxIekATRdV2agQu2/bhhIpx26L9bHmps6kr8GOHTIgZAvkxpx0w7MQFCZgQoCyc0MBFj9S4/vyPbf/f391ziAhNwennRflBIpK5VCMBQq5u9VKAKCoTCsVJLY4HoaXsj1uZwEGDxz5oiA3ENmgBgVUFqgQiBhmqZ/P0bHIVvw1lBv789zfXraOZ6n6U/TUzIRRygSKcrPVSgsaMIWitSAZEYQUrIM50SAob6Tr0PKXaQFXNdFKBxRvkAZgzQ1mWua9/PoB97oX9v28nTfmSnKIz2pPQJgIhmfAGUH9cmMh0LZgYJ2oUgUJCsJWJ4r/5Qiu9N+Z6adDp091SUgn6S/ExPjnF5UKD9QxK+mtg7JeJwLUgXk00PnevfP9L284rzRoPmU9Lw9pFYcy0I0VqtMQRmB8/41taz2HdsiMuyXduqJfL6bd66vqem6NVL3XofA2nC0hr3M+PhYUTtXFfITfqQmxnIgDQ2Jc5onbj137tTxghaF9vef7IPQflMA58nGkLtJKkdhIUH3MK79RPjAGIAv5St8wqxSfQOnTx6UEvdK4HwiPsHJolh9PTsfKmFUOnCxjqYhVreEI30Z4Y/Ck18cONOzdzb7mpP+bljV9hmh43lIrKWEQ6SmBqlkAlYy6e9QmYXigFL0HOULZbz9ONt8AGelJ3cOnu19Y7a7nLMBb2htbRNS/C0kfo1UEJGA8s8UgHBs29+5IkJBMKldTTPAATmiQXJiAp7H8Z2fCU3+bn9v70dz2fe8PLh169YFJ+z0d6TEwwKIGIaJUDTK20gbsEc6ZeEkhfwx9bpRYodi+3xvwkTcD/JIaUHgaTcV/e7580cnMEcURCqNLe1bhJCPS2A7vaY0JP1gevbcNOekKS3J2SlVXDItSMikSamYg8yrfw1dTuxkonuE1wS0x/tPn3wb80RBh2XDmvY7IeU3IOXtQgiT6gnpREh1UV0BnZxfouTfH0/VGfmY9Jv4X+YakdAnBw45erzwmMBeaNozA70nf8INSAVAUfSyrxFwvyfldkB2COEXSXORoqbxXTeoUF4Zhan3m6S1BiVH8XwtyYOEkvndEPgfDfLFc319+1BgFFUGra2tIVsaN0ov/RkIsRkSG4gfEpLiydRIpzgAvggkcptLtwUGpZDdGsQhKuOiSp5cxRyFQMkF0NTUFJEyGhURLyw9TxEgA79poyY+ONh1Te2+goKCgoKCggIKjP8H2XqtxfVwsVMAAAAASUVORK5CYIJpYzA4AAAs7IlQTkcNChoKAAAADUlIRFIAAAEAAAABAAgGAAAAXHKoZgAALKtJREFUeJztnQeYXNWV5//3vVe5c1B3K3VLCMkIYZJlsGUGI8IYBwFeMzbg8diMWXvAY3vBMA7rgAHHwQPffgsGh89e7ziARwbWxkMUIBOER2RJCITU3ZI65+6KL9z9zq2qVnUjQF35VZ0ftLqrOtR79d7533PPOfdcgGEYhmEYhmEYhmEYhmEYhmEYhmEYhmEYhmEY1yNQJaxdu9Y7Pj5uAAhKGaqa82YWhhDhcCgUsvfs2ROvhveu0gxBX7z4qMXSkMsdx14tII4WAsuklB0QollIeCVkswS0Uh8oU34IQEKIMQAJAKMABiTQpwm8Ih3slrrsWdrScnD79u0mKgS3C4BYvHjF0VLDesA5TQpxopQgo28QQrzu3KT6R/3LMIdHiMMahVT3jZwExD4Az0opt0I4Tw/u3/8yABsuxY0CoC3p6jrOscUHpJTnQuAEIUTN3AvFMIVBZIwrjiNjmsCLUuIBR5f/ryUUembnzp3kPbgG1wjAsmXLFieE/t8E8HeQeKcQwvtGBj//OXWSmqY+i9RnhpmPGuMdJ/m1dFLOIv2TvGMO41TOPieltIXAc5Da7y1odw7v3/MaXEDZ28KSrq7jbVv8I4ALhUD74Qw887Gu69ANAx6vD4bHo76m5zRNz3Dx2EtgDk/a6B1HwrEtWJYFyzRhmQn12XHs2VnkfEGYFQNHjkuIe3TNvr2vt/eJcn6vy1YAFnV2nqpJ7Uoh5fshROiNjF7TNHh9fvj8fvVZMwx1FW07deEsC7ZlwrFJ0R04tmuna0wR0DQdQhPQaCDRDTWIGIah7isycLqPzHgM8VgMiXgMdup+OpwYSClNAfEgIG/q3999fzlewLITgI6OzrdJQ1wN4GIhhD/T8DON3hcIIBCqgdfrU4adiMeRUBclrozfSbly8zmcG8cwbxVDovsm7VnODjaaBtNMIBoOIx6NHFYMUkLgSOAPmnC+09/b+wzKiLKxhqZVq+q8MevzEPgfQoimwxm+x+tFqKYW/mBIGXgsEkYsGoGZSMz+jDohNnKmEEg5O3kkwybvwB8IIhAMKY8hHosiMjOtvIP0z6RRX0sZdiRulx7x/aF9+wbL4SKVhQC0Lek8Q2jiRqHSeK83fBrta+salACQwdObTCP9rNGzwTMlQGbcf4bHi1BtcnCyTRMzU5PqXqWfOYxH8Co0+eWBnp7NVS0AbW1tIeHzfx1S+4IQOOTup5TW5w+gtqFRKW1kegrhmWnYlpU8cDZ6poyQyToBFTegqWlNXb0KGE5PTCAaCc+5Z9PTAgA/F5b3K/39r4xUnQC0d3YeIx3tVk3g9PmjPhl8XWMTvD4fItPTmJmeUhFZIbiAjyl/pHRUMDFYU6uEwLJMTI6NqqnqYbyBFxxNfnaop+fJqhGAjqWd50uh3UppvbTxp10lesNCdfWIR8KYmhhXAT02fMaNSMdRsYHa+gYEamoRDc9gemJcxa/meQPTQogr+3v3/bTiBaBtadc1QuA6UCFPhvHT/L6xuVW5/qSWlGJhN5+pFI/A4/GhvrlZTREmRodVwDBzYEsKAX4wUBv4OopYTVg8AVi71ts2Hb1BE/jSfJc/VFunXP7w9KSaM80PnDCM25Gpez5UV4e6hibMTE5genLicFOC35gR32dGR3dPF+O4imJlnZ2d/rgjfiaEuDgz0EfpuobmFhXsGx9JqyIbPlPh3oDXj8bWVhXQHh8eVsHCuVMC3OcV9kW9vb3jhT4eUSTj/7kQ4qLM+T6V5zYtaqOySYyPDKkiCjZ+phqQUqoiIhr8qLBodGhAVa3OEQFHPuDVnI8WWgQKG1Y/+WRPauSfY/wU5W/pWKyionTyVJ7Lxs9UCyLp6mNseAiR8Axa2xerysI5AXFNnJ1w9N82rlxZ71YBEB1Do9/NdPvpM6X2Wto6VER0YjSV/mS3n6lSIZgeH1PZruZF7fAHg/NEAOf4LHkbVq3yuU4A2pZ2fQlCXDXf+OlEKfgxNT7Ooz5T9QhNQ3hqUmUGGlsWvV4EgI+2xazvuioG0LGs6zwJ3Enl+3Pc/rYOZfzh6Sk2fobJgGwkEAyiobkVo8ODamHb3JiAc8XAgZ5bUO4C0NHZ+TbpiEfICUg+QwEPXc35ozMzyt3h+T7DvJ50SpzK30cH++dUDgogDIhz+/fv24pynQK0tb09JG1xuxAiZfyEUNH+eDTKxs8wbwIZO9XC0JSgqbVNVRFmfDMkIW9ftGJFhm2VmQAIz/TXhSZOy5zDUKqDPlN1H4/8DPPmUHUgTZOpErappXX2+VRx3Ns0S/4on5573gSgfWnX6YD8Qqbx09p9VeQzPJSvl2GYikcIoTJkah1BQ8PcoKAQFy1auvJjZSUA1MwDwE1CE/7M2v66pmZV4ZfulMIwzJFBNkRVghQT8AcCh0SA+toK5wdNS1YtRbkIAHXyEZo4IbNBAkUzaT7D5b0Ms3DIhqjd2NTYmLKl2aa2SS9gqUezv4FyEIAlS1YeTW28Mt0UWtJL0MIenvczTA5BwZlpJQS0WG5ufYD8h9blKzeg1AJga86XqYdf6shUvp8EgIJ+vEkHw+QGRfvIlqhAyOs/VC5M+2Lojv3NXG04p19uW9J1CoBDdf6AUqpoJMLr+RkmHwih9iSg1GB9Y1PmRiT0vTMXLe08r3QegIYvCSEC6QOiiD8tapieHGPXn2HymBqkeBrFAajfYIYXQPtcXX3yySerituiCsCipSuPA/D+WTdfQKUsqHlnunEnwzD5gXYqoiYi1F6MNi455AXglL6hsfcWXQA04fx3TYhg+kD8/oBqjZys8+fmnQyTT8j1j0Rm1NfB4FwvQErnc9kWB2Vlqc3Lli2GlBdmbqJCjTzV6G/z6M8whUCmvACytXmxgLMXLV25rmgCYEjjw0LT2ijsly76oc4mlLIQBe4xwjDVihBC7TGgaUJtlpPhBQSEkJ/I5m8u3FpVwEHOKUWkkl9a7KPm/tzSj2EKBrUUj8zMIFRDxbeHEFJekKrILawAtA6MrhUC78jcqJNylOT+MwxTWGh8pTZi5HUbhidjjQCO8kbNDQUXAF0THxRC+GZTf4GAilAmEnFO/TFMUeoCTPXhD4UOFdsJQf+fX2gB0CGd92U+QXlJ2qWXq/4YpniQF0AdhGaDgfQhxMbWtWtrCiYALUtWrgQOLfoh99/r9aldUBmGKQ5k9LTITjcM9aFI2uQKYzp6YsEEQBP2eqGJmkNNPqk22VGlirzoh2GKBwXcLdNS1bcZ2QDdcZwNBRMAAXFa5mOf349EIqFiAAzDFJdEPKoEIBMhxHsKIgCn43QDAifPvhD1AfD7VfqPYZjiE4/FVDZAy4wDQK5buYDNRI5YAPYsOdguJFbNzv91XW3vZcY5+s8wxYam3JbqGgzoHk9ms5DFUUsclXcBSOhOJwTqZ/f2MwwVd+DSX4YpDdRqjz6oB0dGHMDjSPvovAuA5tiraeFB+jG5HmT8VJnEMExpoHoAysTNwZHH5F0ABMTqzMdUhUQvzjBM6SAbnE0FphCayL8HIAXmdCHVSQAsFgCGKSVkgyQAmfvrSkcuOdLlwUfuAUh0zH5NgQdd58YfDFNibMtWBXmZPTiEJpo7Ozt9eROAtWvXeqkNwOwLCKGyAA73+2eYkkF26Di2+kzNwQgVDJRoNs1AKG8CMDU1pUvAm/HSh16MYZjSkY7+Zz4F6bWs+NzAQC4CYNvBkIBsnk01KJcDygPgEmCGKR2UhSOzpGlAZoMQza/Peuw5C4CUjqDXSD/mnh8MU2ZkRgEpZOc4R2TbR+QmuBE1FeI1Cq6AutzOvX/L6/4RZXh8+aLiBMAyHdi2hD9goKbRq/qncaSijJFAeCqBaNgCBbI93tQeeCVi/v2jtucqo+PLNxUjALQi0TYdrDmxBRvP78K6UxahqT0ATRfJVRJM+UGXxgEmhmN4+dkRbPlDN17YNqgWt6jrVuL7p7k9qIx+fKj0x1coKkIAHFvC8Gr49FdOwqZPrUYw6IEFh5cpu4Tm9gDWHNeMcy9ehQfv3Ivbrt2O6akEDEMri/unqa20x1dIXC8AdJEMj4Zrbt6AjZu6ELdtxEzem8BNkAGSwdE8+wMXHY2O5TW49rLHMD2ZgF7gkdY5gvunlMdXaFwvYeS2ffLq43Hmpi514Tjw514o8BY1LZy0oQNXXL9eZZsKXWpiL+D+KcXxFRpXC4CVmrNtunQNYlyVWDHELAsbL+jCKWcugZmwy+7+iRXp+IqBqwWAorV0IYIBD4/8FYQqbBECZ124sqCFZnaW90+xjq8YuFYA6CL4AzrWvXMRbHBPgkrDkg7WnNCM+mZfQYK5ud4/VoGPr1i4VwAciZp6r4og2y6+AMzhoT4zdQ0+NDT7VRCu3O4fp8DHVyxcKwBEchWUu10w5o0h7zrd8LIQCC33+6eQx1cMXCsAVKAxM2WqIg2q9mMqC7IryrVPjpfn9RUCiEZNdYzleHyVLwC0VXLYVBVahntPg3kDDE3D3h3jmBiJl23VnaT1Ai7PA7rackh5t9zVjYRFy5JLfTRMPqHL+fDmbtgWB3gLiasFwOPV8MKTg6o80z+vMSLjXvweA09v6cPWe3vh8bn6Fi17XP/uUhCHarOfeXwAAc/c5oiMO41/765x3HTNNlVk4/Y8e7nj+mGTarEpEHPtZY/iiuvWY+OHu1RklvK06S0L+B4qTzK2tldzfjL1bQ8fxE3/8hQG9oeVh8cUFtcLAEGrsmhhxvc//zgeubtbVWitOb4ZdY0+NZmMRkzX12xXHAIIBMhjE5iZSmDfjnE8tHmfcvvNhMPGXyQqQgDSngAZ+eP37ccT9x9AfZMPjS1+dYNNT8XVunPuZVYmkBgLoKbWqyL8k2MxTIzEYFtSzflpdR5THCpGANKupNeX7NhCo8rURLwiijUqlbGhqBIDyubohga9ou5Gd1CxbzndVG4u0KgGkrN+ppSwr8UwVQwLAMNUMSwADFPFsAAwTBXDAsAwVQwLAMNUMSwADFPFsAAwTBXDAsAwVQwLAMNUMSwADFPFsAAwTBXDAsAwVQwLAMNUMSwADFPFsAAwTBXDAsAwVQwLAMNUMSwADFPFsAAwTBXDAsAwVQwLAMNUMSwADFPFsAAwTBXDAsAwVQwLAMNUMSwADFPFsAAwTBXDAsAwVQwLAMNUMSwADFPFsAAwTBXDAsAwVQwLAMNUMSwADFPFGKhQpASkI0t9GGWB0ASEKPVRMOVIxQmAZTqwbQl/wEBNoxeaJlDVMiCB8FQC0bAFoQEer17qI2LKiIoRAMeRsE0Ha05swcbzu7DulEVoag9A04UygqqETt0BJoZjePnZEWz5Qzde2DYITYjk+8JUPRUhAI4tYXg1fPorJ2HTp1YjGPTAgqNEgQGa2wNYc1wzzr14FR68cy9uu3Y7pqcSMAwOAVU7rhcAMnLDo+Gamzdg46YuxG0bMdMq9WGVnUCSIFIc4AMXHY2O5TW49rLHMD2ZgM6eQFXj+iGA3P5PXn08ztzUpQyfA39vHhiNmhZO2tCBK65fTzME9RxTvWhuD/jRnH/TpWsQs+1SH45riFkWNl7QhVPOXAIzwe9bNeNqAaBoP93IwYCHR/4FQKM+BQLPunAlBOcHqxrNzTexP6Bj3TsXwYZT6sNxHZZ0sOaEZtQ3+1wVLFX1HVKquEbmBz3H05kqCgLSXL+m0aci3LaLbuBywXGAugYfGpr9mBqLq3qJcoMM2rEd2FbSwKmgieoY6CMQNFQqU6Z+Lha21HTGTDjqdyjiSQFO3aAiqPI7t3LBtQJA0IWlm4LJ9v1LTgXKCTJmiu2QEQeCHizurEfnmnocdWwjlq6oQ8uSIEIhT7LIy0geO9U6hMcTCIdNjPZHcLB7Gnt3jKN79wT6e2YQnk4ogaNsEd8vFSIAVNU2M2VifCiGpraAcgOZBbx/AqoWYHI8VhajP10/GsEDIQ+OOWkRTj1rKU54TzuWHlWLUJ0XGmi0T/+X9AAzrzh5gnQWIvUffTcSNtHfPYPnnxjEtgcPYOf2YcxMJpJCUGbCVyrcKwBCIBo2VYUbFblQnps5cgxNU6PkxEhcucmlNPxEwsaixSGc9oHlOPvClWq093kNdU0p0Guab52pONwA4PHrWHFsA1Yd24TzLl2N3lem8NDmfdhy1z4c2DsF2+J7xrUCQNDIteWublXhRoLOQaAjh0z+4c3dygh0o/jrA+haJWIWWjpC+ODHj8a5l6xC25IQHEhYlpOXYi7yEiz6oMFBAJ3H1OOyr52Ej3zmGNx/x2t49J4eVwVAC4GrBcDj1fDCk4OqvJUq3KjIhXlr/B4D27YcxNZ7e+HxFT8RRHN83dDwoU+sxsf+eR2WdtXBlDbiRzDSZ00qtkBiUNPkxUcvX6e8DW/QqOoUsqsFgKCgDtW2dyyvxUkb2lWRC3sCb278e3eN46Zrtqk5N82Hi0k8aqHrbQ347DffgVPPWgJLyqKXbtN0IW5bqG3yVX360PUCQKkeCmZde9mjuOK69dj44S4V2aY8N6W6iGqN96SFkM6f5vz0Nmx7+CBu+penMLA/rDyooh2LQ3N5BxsvWIHLv70eLe1BxEvssTlVPPJXjAAQtKqNFrZ8//OP45G7u1WF25rjm1HX6FNzv2jErD6vQACBgKGCpTNTCezbMa4CYOT2U668mMafDtBdes0JuOiL6yj3WHLjZypIANKeABn54/ftxxP3H0B9kw+NLX5lANNTcZUrVkNgNUD2JoCaWq8qlpkci2FiJKYKamjOX0y3n6L4Ho+GL3zvFLzvY0chYTuQHH0vGypGANKurteXjGjTqDc1EVdfl1uxS7EYG4oqMaBsCQXd9CJfbSdl/Ff+66k45yNHqfhM1TZnKVMqSgAyoZu+HApcSkly1l8a0pF1GvmV8bPLX5a4djEQU95QwO8TV75duf1xGvmZsoQFgMk78aiNM87rwkVfWJec87PbX7awADB5hTIMlOe//Lr1gM6t2cudio0BMMWHRnrKMHz2WyejpS1QsMo+iumqxTzpEEeqRwB7GguHBYDJG1Tb/6FPrMGpZy7Ju/FTOtOjJR3WhOkgMmMiHk++htejI1BjwOvVlSZQERilPJm3hgWAyVvKr6UjiI/987Gw8zgUk0dBZj3UF1HrPl7cNojulycxNhxFLJIMLnr9Ohpb/Vi+ql7tB3H8u9qwuKtWLQmmYCTzxrAAMHmB1hV88BOr1cKefKT8KIXr0XW8tmMM9/xiN5584ACG+yMqvajpGsgZSK/pJ72hxh8vPT2Me3/9KhpbAlj/3sX40KfWYN36VlgONRhhj+BwsAAwOUPG1bo4hHMvWgXTsfMy6sdmLPzqf7+Au372MibH4qrAK13kdTiSzj9mi8Duv/M1Vfb8votW4e+vfLvyEBKFXG3oUjgLwORl9KdmHm1LalTpby7QfL5vzzT+58e34Jc/fB7RiAV/qv/fQrwHX8BQvQ42/2QXrvnoA3j5mRH4PLwv4nxYAJicoOg7tfE658KVtBlbzsb/6ouj+PLFD+HZJwaShp9DNSctFae/8dqOcXz1kofx1y39LALzYAFgcoKabKw+vhkrj21UnXyyhdYM7N8zhWv/8TH090zD58/faE1TB1oXcsPlW/HSX4eV0DBJWACYnOf/p569RPXwyzb4T6N8dNrCv139FA52T8HzJnP9XOIKtCryxquexOhAhPdETMECwOS2OUvIgxM2tOe0OQtF+393yw48s7UfPn/h4tLkCezdOY6fffc5aNRWWhTspVwDCwCTNbbtoH1pCEtX1cHKMvhHzVwo1XfXz3arfH6hoeDgQ/+xF8881gdPCZqhlhssAEzWULVd15oGhGq9WTfW1IXAPb98RbnnxVi+TaUDtF5h8093J4+5yr0AFgAme6RUPfyz7TtAqb2hvjCevH//m+b48w21Q3v+iQHVHNXQq9sEqvvsmZwQmoYlK+tSe/UsHGpU+sKTQxjuiywoz58rlB6kYqG/PtwHg2IBVUx1nz2T80hK9f/Zlv6Qyb+4bUjVEhQbmm68tG1IlQlXMywATFaQ0ZIA1NR4svMABK3qs7Fv93hRR/80uq6p7cHC02b2G4ZWQPyABYDJCuqy7A8ZCDV6s+qvT41ao2FLbe6qpZb5FhPy/Kcn4uojm+AjOS0Bv6E6L7t5fwEWACa3xqvZjt7kAcRtVetfiqbN9JrxqIPoVPavn9P5lwksAAxTxbAAMFlDbnAuATyq//f79dK08pJQm6T4Qtm/fq7nXw6wADBZz6FpDh8eN7OaQ1PwPVDjQUOLH04JIvH0krX1XtQ1+bKaw9O0IRqzEJ7K7vzLBRYAJiuoG4+VsBEOm9mFw6VUPfyWH10/u4lrscuYF3fVIlTryWoUJwGgpiXxmO3qbAALAJNTI5DR/kjWNxHZzbp3LirJFaBRf+07WmHo1Lt84b9Pi4lov8VomD0Apkqh7l8Hu6chshwCqXvv8e9uU5u4FjOVplJ4QQ/Wb1wMW+0au3DojAf2z6hMhpthD4DJGnKD9+4Yz7oUmBYTLe6sxfozFsMsoiGR57L25BasfnuzmgpkA4meOncX1wAQLABM9jePLtC9ewKRcPbVdCQemz65WrUVK0ZAnV6DgnbnXbpGNQnJ6jUFYNk29rw0ln0VYZnAAsBkjW4I9PXMoL97JusOO6bl4Nj1i1T33ni08JuIUtDu3X+7DBvetwymlZ3XQQIyPhzDvt0Tqp+Bm3H30TMlzwTQDj3PPzkAPYdbyXYc/P1Vx+Ho45qRiDsF7V/YviyEy75+EoQusvY4aBUjdRkeHYhyJSBT3VAcYNsDB2HRaJqlN0ytxCkQeNWNp6KhyacMNd/Qa3i8Or74/VOw/Ki6nBqYErRRSSnqF/INewBMTtCKwB3bh9G7ZzKn5hq0398xJ7Xgq7ecpgp08hkUJEHxGJoSmHedvTSnfQs1XWB0KIrtj/TDUwHdhVkAmJynAeHJBB7a3A09x+YaZJjrz+jA9b/aiM7VDWrvv5wCg5IW/FhoaQ/iGz/5G5z9kZU5b1rq0XQ8fm8vhg6GXe/+EywATM5QNP2Ru7oxNpL7nJgM9Nj1rfjhnWfh/ZccnTTimL2gdBuJBuXnyc0/7f2d+OHvz8a7zslt5E+LXSxm4r7f7XV1+W9V7A2oFmq4PEebLyhVVcglt7qhqYIg6rb7d585FjE7t2g+NQppaPPj6pvfjTMvWIHNP92F558cxMxkQgkMZRwyzyl5rakwyVFzfUopnrihXaX6Npy7HEJPCkuueA0Nj/x5P3Y/NwLDWxljZ8UJAM336CbwBwzUNHqVUle1DEggPJVQC3fIQ6dAWCEwDKFae59x/go0tPpy3iOQioRs2Dj5vR048W/asW/XBJ5++KBq40WdfKbGE7NVeBSHoLgB1fZTeS9V+NFuRZSio1SfpOUKOSI0gUjExB237HD9CsCKFAAqJbVNB2tObMHG87vUPvFN7YGkS1o512th0Kk7wMRwDC8/O4Itf+jGC9sGVTeefM9fyQs4sG8Km2/fhc98/WTYOXoBadSOvgJYcWwDVh3bBPtzjhK06YmE2k2ILq4vaKC2yYeaWo+q7adNSmhj0HzuBuzTdfzpN69g5/aRvG5bVmqMStmeilyyT3/lJGz61GoEgx5YtFUlTwEUze0BrDmuGedevAoP3rkXt127HdNTibwXsfh8Ou7+xW68+9ylOPYdi/JngDLp2dE1Jfw1HgTrPGpOnjndsyUNAvkvJjIMDb2vTeLXN7+k4h2VhOsFgIycLso1N2/Axk1diNs2YgW4CdwukGQ8ZC8fuOhodCyvwbWXPYbpyURe98hTbvKMiVu/sR3f++2ZqmdgIURYGbvSgsK7dkIAtilx27XPYHggUlGjP+F6OSO3/5NXH48zN3Upw+fA3xtDI2XUtHDShg5ccf16VbeT7+ksbfDx0l+H8PPvPqfqAkrR7y+f+AwDd966E4//Z2/FGb/rBcBKzfk3XboGMdvdyzKLScyysPGCLpxy5hK1Mi7f0Aaf9/xiN/74f15RBuRWfB4Df7mvF7/60QsVE/Wfj6vPiiLNdCMHAx4e+Re6Ik4InHXhytl5dD6hP0nZl1u/9V+qZNbvcZ8I+Dw6Xn5uBDde9RQs066YvH/FCIDamjqgq44yuWxNXa1QM441JzSjvjm7nnhvBWUZEjEb3/v8X/D0lj5XiYDPo+OVF8fw7cseVV1/KMNRqbj2zGiuX1PvVRFum6P9C4bWsdQ1+NDQ7FdBwkJAhkPpuhv+aSueeuigEoFyjwn4PQZefm4U37r0EQz0hlWNQSXj6rMj99XtDRlKiXLVC2yRlKGhjThpNP3Tr1+F19DLsoZeaEIZ/1/+sxdf/fjDGNgfVm3DKx3XniFVtc1Mmamtpcrvhip3yO6pFmByvPDvHzUOoaq9H33pKdzyjf+CGbHLaiWd4dEgHOD/3vwCrvvMVkyNxSp+5E+juXn0p46sVOFmuPc0SgY1taCedhMj8aKMyPQa9HHHrTvw1UsexqvPj6oRt5TegEiN+n2vTePaTz+Kn9zwrOoRWMlz/vm4+kxp5NpyVzcSll32c8tyg96uhzd3q5LZor2mAHwBA88/NYirL3wAv7zxeUQmzWRsoIheHA0eFOizYjY2/2wXrrzgfvzlz8k8f7V5k64WAHLTXnhyUJW3+l2cby42ZHAUmd96b29J5rlULESbgv78e8/ii+fdhz/9+6tIhC11XDRdKBTkbVBu37EkHrmnB1d/5AHc/JWnMT4aU7UL1Yjrz5pGDqpt71hei5M2tKsilwparJV3yMj27hrHTddsU0VApaptp5GWvIHeVyfxwyufwH/cvgtnX7gSp5/XibZlNWpkolQlZSiyvp6pegSa7hCjgxE8fu8B3HfHa2pJr5RUtFQ+sYhScERy296+qlUa5g4hRCs91nUdLe0dGBnoh10GFXjU+IFSWldctx4bP9ylItvq5kl5t9U6PUgbDp0/GQG9DU8/3Ieb/uWpZJS7jAJdahm35aBpUQAnvqdDNfCgxiAti4PwGGSkEg59pDbknC8KdI7prEbyTAUsx8b4YEw18KSCpO2P9qtOPjRolNO55zqdae1YgvGRISTi8XRhV1RK7Z2DB/a+9Ja/XwkCkK4KpJOh8laqcFtzfDPqGn3qDKMRs/q8AgEEApR3FyoNt2/HOB7avE+5/WbCKdtVbWrhEjUFFVCNQqk12Kp1TTjq2EYsXlGDxpYAArUG/H5jdr6u1jjELMTCllr6PNA7g707x1Xf/n0vT2B0MDq7aCyfi58qQQBcPwVIQxeWboTH79uPJ+4/gPomn7qB6A2ZnoqrdfFu3sRxQZDYCaCm1qvmvZNjMVXRRk02aM5frsZP0PF6ab8+QK1WpJbjz/6lX11HamYSCBnwBXSEar2zxkxeAfUIiMcs1fiEUo5UKEYCQRH9ShntC0HFCABB4kcBJoJGvamJuPq60MUu5crYUFSJQdoQdJddbTpuLaODEQk87UJES46pM+/sauB0QZOaBojZe4B5a1x2Syzw5qmylM58knPhyiE5zxcVeW6lgn0jhqlEhJB5EwAppyOAGE2rL+2IopaU6npFNUhkGLehUXZHUPCUiuHSQVEZsYU5dkS/fyQ/VFtbawmBxPznC7GWnGGYI2fW6DOfAyyvFXydvWYtAHv27ElAYjT9WKocuwNN42ALw5QK8r6FltziXKaKXkgQJMSops1E8hkDoCT7wKEXTrocOpffMkxJ0XUjNSWfs6Zj7MCBA8kUWL6CgBLiYOZj2zJhsAAwTEmhQdix55a/C4g+CtXlVQA0IV/NfGyaJgyPZ0EHyzBMfjG8Xljm/K2P5J4j/f0j9wAc7JYZIX/LTCj14UAgw5QGCv95DA/MxLx4nxS78i8ApuyBlFPqhWmxjWmqzxwHYJjSIHQNmqHDNBOzZVFSSlsKvJJ3ARhsDvVBiH2HagFs1T3F6/VxLQDDFBlyxg3Dq762LSu15FXZ5oDuxF/LfyXgzp3kZzx76AAAMxGD1+9f6LEzDJMHfH4/rISpsgCE0gCJXX19fUdUBLTgUmAp5dbMx/FoDF5fcsUdwzDFxecPIB6LznlOSvn4QjZNXNhaAGE8LaVUr0hGn4hTR1laXurJ/yZzDMO8IdSTg+yOBCCjBFhKXZ8zSOdVAAYXNbwiJagxiHpMzUAoAOEPBIuwTyvDMOn5v9cfUHG42RQg2aSU+wPC3o4FsDAPYPt2UwD3Zz4VDYfhD4Z4GsAwRSQYqkEsEpkNwKsQoBCP9fT0TBR0ObCUuEc60lIvKgTi0YhyRzweL2cDGKYIUAWux+tFNDwzZ+CVjvaHhf6tBQtAbcB4DsCLmdMAmocEa2oX+qcYhlkgNOKTx02uP1XjJqF2eM4BTXofLbgA7NmzJy6FvCPzucj0NPyhoPIEGIYpHDTwhmprEZ6ZzniOhEH8sa/v5dkVu4XtCCTk76QjJ2azAYkYLNNCIFTD0wCGKeToHwiqET8WDWdG/02py19m8zezEoDB3t59EvLuQwdAXVknUVNXr9KCDMPkH7K32voGhKenVNfj9HOQ2DrU0/N0Nn8za2uVEj+WjhNPH0QsGlE9AigWwG3CGKYwoz+14YvMTB8K/tE3NHHLkS7/zZsADB3s2SaF2JLhhmB6cgIh9gIYpmCj/8zUZEbpL3X/kS8Zjnlvtn83F39dSiFulPJQSpDmJbZpqgNlL4Bh8gPZksqyaQLhmam5qT/gRwcOHJhbD7wAcpqwD/Xue0gC92TGAibHx9TBcl0Aw+QHyq7RoDo1PjZn7i+ls63W5/lNLn8714idtDV5vSNlJH1QZiKOSHgG9U3NOf5phmGklKhrbEIiEVeVfxlTbgcOvk1p+VzepZxD9iM9Pc9C4rb0gam9+CbGVaOQmro6ngowTA7GHwiG4AsEMTU2OrvLdXL0x+aBgz1/Ro7kJ2fn1b4nHfla5sYhE6PDqG1oUiWLHA9gmIUi1SBa39yijN+iph+pvj9SyjHdEV9byLLfggrA4N69Qw7kl6gd0ewagVgUM5MTaGxdxLUBDLNgBBpbWhGLhNWUOtPDllJ8s69v3xG3/Xoz8la1M3Sg5y4Avzh0oJpKC9qmhYbmFvYCGGYh8/6GRmhCw+T46Bzjd6Rz3+BRy3+MPJHXsj1heb8spZxdKESfx0eG4fH61AmlI5gMw7x5yo8+xoaHgFmboZFfHnSk8Tk8+qhKvZedAPT3vzIiHVwmU92DCWpaMDY0gFBtHUJ1VCWYVcESw1TJSr+gyqCR8VuWmWr0p75rCeCK4QOvHXHP/yMh74X7gwe7twkhrhKp7YlVatA0MTo0iLqGJgSCvGCIYQ7b5cfnR2NzKyZGhue0+kpV/N3Qv7/7buSZgqzc6e/d91Mp8a+ZJ0D9A8dHh9HQ0qpSG+wJMMxc429e1I6piTFEI/ODfvI3g/t7rkcBKNjSvYFFTV+jA888ESpkmBgZQkNLi5oScEyAqXak4yi3P2384Wla6KNljvwPxj3aP9FmXIV4/YL2825uXlPrCcR+LzTtnHQtwCG1a1MLGyhTwG3FmWoO+NU3NSu3X7X4Si2nTxX7PG8J+9yR3t7+Qh1DwRv6L1++vDHhaL8Tmjg7UwRorUBTWxsSsRgmRkeSe53z/gJMNSClCu7VNjQipKL9g4jHYvPcfjwvNef8wZ6e7kIeSlF29EiKgP5boWGOJ0CLHBpaFqnP48ODyT3OUu4Pw1Qiku57w1BFPpTnT0f75xn/c1JzLii08avXQ5FoXLmy3mc6PxZCfGy2NDithPUNKiYwNTGuup2oA2NvgKnI2v6gKoyLRiKYHBud4/kq43fkA6bwfXJ0/+6+YhxTUff0WrVqlS8cs74DTVyZuT4g3e2kvrkZViKh3hiqfWYRYCoBmfJ2aVWfPxDA5NjYnPLejGj/r+Me7fLxvXsni3VsJdnUr33pisuFkD+AEKHMKYGm0ZvUqNKEFCCkD44NMG5FpkZ3CvTVNjQgEY+rwY128501/mRLX0tC3DC4cvn1+azyOxJKtqtn+9Ku06XArZoQx8z3BmjH4frGJiUIlCWg6CgLAeMWZMrwyaslw6evqVFOcj0//cScHP8BIeXn+w/0LHhTj3xQ0m19Wzs72zVHUMHQJeqJDG+A3pxAKISa+kb1HK0spJVRtNQ4+R7yjsRMeRu+pumYmZpQuf35A1iym6/8s+loXxg5uPfVUh1zWVhRx/IVl0gpvyOEWD7fG0gKQY1qOU450ujMNCIzM8k6aQ4WMiVGpu5XiuwHgyEEa2mHLKGC2dS9l9bCZGa2UqP+qBTiW4Mrlv+42C5/WQoAsXjxUcsc3fk6IP9BCOE9nBDQfui0K4rH51NbI0VnZlTNdLJZQhIOHDKFRGbclxTYo116aaNOanxDgxKN9uSpHm7EV78qcAeE862Bnp5d5XClykYA0nQsW3GaBL4Ggb+lg5svBIRheNT0gPZIo4tAApCIRRGPx1QWgfYrnA9PG5gjRsp5rXaSlks9+Q2PBz6fXw1G9DWN8DS3p12yqY5F3WvzXf3kvfuEFNp3Bnv3/qmcrkTZCUAK0d7ZeQEccSUENojkWuiMb8tkCQGpMF0QfwA+v1/1HaA3nATAMhPKSyBVpse0aQn9Daq9Zpg3vPE0Td1DtMOVrhvQPYaqWqVBRzOSe19aCVN5nsr7NM3kaK9+ed6In7xVn9Wk+F8Ndf5/37lzZ1IhyohyFYAUpxsdy3o2SiEuh5TnCCECyTf19WJACE3A0D0wvF7lktFF0w1dBWOSSnzoZxnmcKSj9GTUNLrT4EFdrajbNY3wlMKb3Zjj0C+kfzuV1ZMWBB4BxG0+4fyxp6cnhjKlzAXgEEuWdB1vaeLjAvJ8IcQqeu71YvB6902doKYpRaevhRKDoh464yIc8hRTq/Royfr82+v1Maak0RNSyv1C4o9Cl7/q6+l5Ei7AdaagSopte4OQOE9KcQYVGIrUVUlerDcf4rlDMfNmiCMYHTK3wwNEtwC2SoG7hel5lLpiuekddp0AZNLaurbG8MdOcISzQTh4DwTWkbMghPDM/1k2fGZBCIo8ve4eIt+/HxI7paCgnr7VD+uZ3t7ecbe+u64WgPnUd3Y2BKVcKRyx2hZ4m4BYJSGXCYgmSDRLIb0CIgiK2aRiNAyjSN0TEogKKU0BMSqBMUD2AWIPNLFLOnhFd+Kv9fX1jaJCqCgBeCM6Ozv9tm0HEx6PR7P1Zuk4vOaYeT1CSFuYYx5qYglE+vv71ZZ3DMMwDMMwDMMwDMMwDMMwDMMwDMMwDMMwDMMwKGf+P9VzErefCtrQAAAAAElFTkSuQmCCaWMwOQAAYcOJUE5HDQoaCgAAAA1JSERSAAACAAAAAgAIBgAAAPR41PoAAGGCSURBVHic7d0JnBxXdS/+362qXqdnl2aRRhpJli1blo2Nd+xgjMFm8YPggIEHLy8EAkmALCTwWPIgJhCSZwIBG8g/BANZCEnADsGE4A1MEi+yjYVtbMvWrhlpZqRZu2d6q6r7/5zbM7Jsq1sz0sxUddfvmxgtM5K6q7vrnnvuuecCREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREREkaCCfgC0BM47L2Z+zOdV7/h4i++nLF5nIloIpSydSJSze9etc5HLKTyc0cA9Lq9i42AAUIf6+/uT5XK5ScXjfZ62Vmvfb1Yam7TStqXUadCqDYCvlI55Ps4EdEwBOujHTUT1RGko7FBQk2asUNr1ff9RKOVZytqvfWtAWTrr2XqHNzU1Mzo6OgPAC/pR0/wxAAi1y52ensF2K65P9ZS7VnlqEyy1CVr3Q+MUKKQVkASUA6WeHeP1s2O9Nr/NsZ+IFkrNDhCz9w+5lxy5sZj/KWsNTys9rWANWAp7XN97AsAux3J2O3CfiMfjYzt27Cjy2ocTA4AQ2bhxY6JUUqtLcM/T2j/bUtZ5vq/PUUC7slQSc4N55f+f/WASEQU9kMz9j7kt+SUfmFRKbYevf+Zb6vGYpx5w3Zmdw8PD03yxwoEBQMDXv2vtqeuVLp9vaetibfkXwFdblIXWudemEmhzoCei+mMSk3O0ntbATgBbfe0/ADgPjLTs2o4nUAryMUYZA4DlF1/V37/Z93GFgn2pD/8KC6p9LtumOdgTUYOqJAlmhx2ts4D6mQ//J0qrH3vF6YcPHTqUC/ghRgoDgOURX7163RmejVcqqGug9XlQKiNf4IBPRFHPEGitS4B6UsO/Q2n1fa84/TMGA0uPAcAS6l67dr3S1lVKqbcGO+hzCYGIwj08HAkGfF2CUk9CqVttz//XwcE9j3N3wdJgALDYNm+O987MXKFdvEUrvM5S6JDLvCSDvtYvHNqV2bxz5OeWZc+m3BgEENFC7i8Kvu8+u7lo9p5z9G6A56T0F1HlrzRFz7Ik8F8+9D+Vp2O3jI3tmFr0fyzCGAAskrVr17YXYV9rAb+qNV6iFJzFHPSf/3dZlgVLKdixmDTsQCweN79nOw5sR/oAVb7fmf06EdHCbjpAuVyavZco+J4Ht1SENAcolQrmnuSVy5Uffe85c4zFDAyOWiZ4FMr6juerfzw0sHMHX82TxwDgJPX2blgLR/86lH4boDbK753swP+cPy+DvAzssRhisTji8YQZ1G3bgeXYsGzbfECOrrY9+s/Lh1Zrny81ES2Y3GfmRokjrUbMxLyyF9nzXHN/ccsuPLeMUqmEcqloAgPP3Hvmegg821XgRM0FFT4wrqBvVfC/dHDfvkeY3jxxDABOUO/atS8G7Pdo6NcoWH0mGX8SA//cB0U+ZI7jwIknkEgmEZsb8B3HzPjlAyDf6/s+tO/Ddcvmx3KpZH6U3zdR++xDmfs6X2kiWggZsE2G0dw8NBynch+SX8bi0pZEISZfl2ykTEQqN7DKfUiyBW7Z3JeKhQLKxaL5tdyf5qKI52wRXCD5s1rrKWVZd2h4Xxvau/d21gksHAOABeru27BFWf7vA3iTUqrZjNsnMPAfPUu3bRvxRBKJVMr8KOl8+b3Kh0nD91wTYZfLRbjlshng5UffkwHfO3YtwNEvMl9lIlrwTepYlUOV3zSD92yNkQQAEhw48biZvDw7abFhzS4/ysAv96xSsYBiIY9iPg/Xk/qCkwsGKoEAPAXcDq2/cHBgz4/4Qi/g+vFizc+qVaes0bb/Tq3wGwpYdaJpfvPnFODYDhKpNJLpNOIJ+cDEK29mX5u0mqTRSoUCisUC3FLpuem0RUqpERGdrBfcC49atjQTm2TyyNLl3EDvuh7KpQIK+TyKMzNmUlPJVJ5YMDCbEShD4e9c+F86vG/fz/jKHh9HkOPo7NzUHEuXfgNK/a4C1lbW00/sAyJpsmQqjXQmg3gyZSJkqdiX6FjSZCWJjIuVdJkpqvErFbdLVWlLRLQcgYHc+2S5IDab6UzK/U+ynFJc6HsmM5CfnkZ+ZtpkCsQJBwLQWQ3rq1YZXzh4cNe+RX1SDYajSg09/Rteo7X+pAWct+CWvLNpeXlDygw/nWkxs335EMhll/SXpMIK09MoyfqYRMCzxXoc8Imo0TxbEKhMBlTui3JPlEzoXHbAc12zPDCTmzLZAbPEaSZB6gQCAbVPlgWUW/irgwcPykmF9DwMAKqt8yv/Y2adH7AXkuw3w76vTforlZbZfotJgck6mRTGyGBv3twzM3C9yvq9eSE4wyeiiHh+DZTcI1Nyr0ylTHAg91HJhM5M55CfzpliwgXfJ2ezp9rX/wXoTw8N7P2PpXgu9YwBwHPFetb0v08p6w+xwHX+ue+VAr50UwZNzS1mXV9CAhn083Nv5Nl9s+bic9AnIjpyT5QiwuTcxCmVOpIVyOdymM5NmbqouczqAusDXKWsG0u6/NnR/fsP8JJXMAA4atZvKf/PoZSk/TFfc98rRS6Z1lakmjJmq4wUtBTyM5jJZs261ommsoiIouLoyVEimUK6uRmpdNORe2o+P4PpiQlzbz2RQADQj2tP/5+hwb3/voRPo25wNDKz/vXvUwoLmvUfc+C3HVPBfzLRKhERVcmqxuNHJle5EwgE5nYLKGXdxGxAxAOA2cN6vign9NXeSX80acIDxBNxNLe2PXfgn84hNzmJUqlovpMDPxHRyTlSV+XE0NTSgkxLqykanMsIzAUCC7nnHskG+Hjv0MCen0b1NYpsANC9dsNrLa1vhML6+c/6fTPYN7W0Vt6ETowDPxHRcpCdVbpSYC3ZgKMDgensFLKTEygVS7CsBQQBWme1xieHBvZ8TvoVIWIiFwBs3LgxMV30PqK1/jAslZjP1j5508mFkv37zW0dpmJVGlnkp7Oc8RMRhSAQkP4BuckJ5KYmTW+VBS4LfKvo2R8eP7BzPyJERe3gHu34X1JKXbOQWb90s2pp7zTb+qSQrzAzjanxMdO8RzDVT0QUTCAgg39Le4cJBuTkU+mvMjUxivz0/JcFVOV7fuEp/10je/fej4iITADQ1d9/sa2trwLYMp/BX75HjtfNtLahua0dtmWbblWSZprJZStZARb3EREFau5+Ll1Wm9vakEw3meBgOpfF1NgoXNedfxCgMQRff+Lg4J6/RgREIgDoXb3u3bDU9VDomd/g75stKK0dK5BMpUw6SdJK2Ylx05OfAz8RUbhUOqnKpK0FLW0dpkZLzhiQIECCgfl2WFWmFkD9xcH9u6UZXKUvcYNq9ADA7u5b9wFL4dMakB68Nc3N6mXG39LaDsu2TDvKydHDpkd/5b3T6JeMiKi+AwEZ/Fs6OtGUaTG/J9uyJ0dHTdH2vLIBMKet/bVXwMdHRnYPo0E18mgW61mz7vNKqffON+Uva0ltnSvMnlPf15iaGDNFJQspKCEiomDN3fObMs1o7ew0XVmlL8v46CFz1sB8lwS0r//b1uW3DA4ODqABNeSo1tW1vttO4pPQePd89vfLm0XaT7Z3rkQskTBvlImxw6ZfPwd+IqL6ZCZ28TjaOjpnJ3Y+JsdGkZuakPX+4y4JVHYI+A9o+O8c3r//F2gwDRcArF69us9TsW8rS1163Jm/fF3BbO2TNSPZPyr7SScWkCoiIqLwes7S7tH3+bHD8Nzj13TNbhPc5yn/rYf27bsXDUQ13OBvxf5JKfWS4w3+Zh+pY6OtY4XZPrLQyJCIiOrH8zO9xXwe44dHzGFtxw0CTEdCDHjKf3MjBQEqmoN/ZW9/+4ouc+LUQteGiIio/szVerV3rjBt3GWL4MToYbO1O4pBgIrizF8G/c6uHnP0pKzzj44MM+VPRBShJYG2zhWmi6AYP3wI01OTx68JaLAgQEVt8M+0tKCtc6Vp8pOdnMTk2GHTS5opfyKiCNHanOsigYAEBNLrRbIBx9NIQUBdBwC9vaet0E7pX5U6fsGfpP0l2mvr7DK/loFfXnAiIoomrbVp8d6+sttkhGVSODE6ctw6sEoQoAagce3QwO4HUacs1K+Ytkqfmc/gL6SX/9zgLy9wdnJ8GR4iERGFlVIK+ZkZHB4eMvUAza2t6FjZDcu2K7vEqjDxAdCnLP0lyUKjTtVnBmDjxkRP0f0LBbx3Pkf6SMq/ubUNnhR8jB02W0BY7EdEREImkfFkEh0rukyBeCE/g9Hhg/A9r3YmoLJF8N4YvDft37//AOpMXWYAegru+xXUAgb/VrhuGYeHD2I6O8nBn4iInjOQy26wQwcPmMFfDhbq7O6F5RwnE1ApKHxJGfZfYPPmOOpM3QUAvWvXvxOmt79ewODvmhSPHBMpx0USERE9PwjwPRejIwefDQK6JAhwZpP+NYOAt/RkZz5Xb2NqXT3YVav6L4HWn1FA/HgFf9L16ejBv2QG//pc8SAiomWgFHzXe04QIP1ijrdaboIA4Ld6+tb/Zj29TnUzIvb0rOtXMXwfUGfVmv0f2eq3ogva846a+dfNUyUioiBpbQoBV/SsQiKZnN0dcGg+f3IGGq8eGtjzU9SBusgA9Pf3JxHDl6DmMfg3z27108DE2CiKBR7oQ0REC6AUPM8zrYLndgfIknKtpQDzx6DSSqlvdK9du74ernddBAAFHx9WSr221nY/SfsnkinT1GFuq1+l2r8uniIREYWtMLBYnN0iWDZBQKal7chRw8diJqgK65W2vmgmriEX+tGxe+2G1yqt/k/twV+brRud3d1QtjXb5Idb/YiI6GR3B8yYdvG+56N19vA4mXDWGo+UUtfIxDXs1z7UAYCkUSzt36iUqhlJyal+UqjhOHHkJifMiX5c8yciopOllGUOijNtghXMCbKSbT7epFQmrjKBDfMrENoAQNInkkaBUuuPt+WvrWOleUEKM9Pz6uVMREQ0X+asgOykmWDajmMmnLZde3ugTFxlAtuzbl0/Qiq0AUBBq3crHH/dX7b7SUqmVCxg9NDwbNMGVvwTEdHiBgGTs51kpWtg+8ra2wMr9QBqPTz8qSSqw/hahDIA6Nqw4SzLVx8BtKp9iEMTWtrb4ftSrXnItPrlqX5ERLRUJsYOm66B6aaMmYAetx4AeHNv34Y3h/EVscKY+rfK/megdE/Vub/WcGKO2e4n6zOTZrsf9/oTEdFSUmaiKRNOmXjKBFQmosc5kM6G0n8axqUAK6Sp/9fUvJxKmcE/Fo9jJptl0R8RES3bUkCxkDcTT5mAylgkE9JqZwaY31XoD+NSQKgCgO41p5xp6eOl/n20tLWb9Ius+0s6hoiIaFmLAqcmzARUJqKm+VyNbrNzSwFdfRuuC9OrFKYAwFbwPgaFqql/uYhS7d/c2g5f+2bwN+v+LPojIqJlNjl2GOVSCammJtOC/nhLAbblf2xlf38PQiI0AUD32vWvVsCbql9ADcuyTCMG6dE8NT6Gwgzb/BIRURCUaRMsXWdl3Gpp70A8Hq8aBFR+V51peer9CIlQBACdmzY1K60/CUA2Vh6TXNNMa5s5nUlOaZL9mDzfh4iIglwKyM/IeDQJ246hpaOzZhO6SpdAvK9r9fqzEQKhCADi+eI7lFLn1Er9xxMJs/bvex4mRw/D92XrBff7ExFRcJRSyI6PoVSqbA1MZ5prbg1USrVYlv4/tSa8kQkAOlav7tMaH4KuXvgnAZWkV2QJIJedQrFYYKtfIiIKBc93zbL03FKA7cSqdgmcLQi8bmVf/ysQ9QAgBuddSqnV1Wf/PlJNGaTSGZRKRWQnxjj4ExFRaChlYWY6h5lcDrFY3BSq16wHVMpxlPrdoLMAgQYA3X0btliW9Z5aV8qyHRNRSRYgOzEBz5OqfyIiohDRwNTEuGkQlGluQSKZrF4QWPn9V3T19V8X1QBAKeX/Xu1tfz4yLa2Ix5PIz0xjJpc1kRYREVHYagHKkqWenDA71VraKhPXGhxLWR/q2LixBQEJbDRd2d//olrb/uT3Y7EEmlvaTOHf3PoKERFRaBsETU6YgsBkusksX1crCDTH1imcHSt4b0LUAgDHU++BUjUiH43mtjZz9OLMdJa9/omIKPQ8zzXL1aZ4va1SvF6VKX7X70VvbxpRCQBM5b/CNVV7J8u2v3gC6aZmM/uXiIpb/oiIKOyUspCfzqJULJrt66mm6tsCZw+v37LSjr80MgFAzDKV/33VE/raNP2RdRSZ/Uv1f63mCkRERGHh+76pBRDNMpbVyAIoS8UcZf3u5s2b42j0AKClr68DGr/G2T8RESHqWQAtU2H98pFs/qKGDwBSsN5gKbWmVjkfZ/9ERBSVLACUilvQ/3u5x+TlDgBilrJ/VZIeVSv/43ETLXHtn4iIGicLkKmZBVDAG9rWrVvTsAHAyr51L9daX6yrtEgU0kvZtqWrEtf+iYioMbIAqUxzzVo2C6oj6UKyAA0ZAFgW9P9Ulqpa6OA4DtLNLfC1xnQ2y8p/IiKq6yxAYWYa5XLZnGSbSKZr9LMxv39d+4YNrQ0XALT1rFsDpV5bvfGPbxonSB9lOe63xAN/iIioznmeh5nsFCylzEmB1cw2BjojWfJe3nABQDKmX20BHbUipXQmY36ez2VrHqdIRERUL2amcyYQSKbTcGJyUmAVSlk+rNcv19i8PAHAxo0JBeutlYN9qzT+SSQRT6bMzD8/Pc2e/0RE1CBnBJTMuCaDfyrdVPuQIKWvae3vX9swAUBX3tsE6PNqFv9lMiZFIpGSFE4QERE1iplc1oxtUgxYa0ugpVRHwtOvaJgAwFb6VYBqqvp12zbr/3Jx8tO55XhIREREy5YFkOy2W6psCZRW9zUOt1OWsl8jQ2P9BwAbNyag1GtmKxxfyBT/VdZFzAUql9n2l4iIGorve6bA3VIWUrP1bsdiAgPt/1LbunV9dR8ArHTd0wF9fvXkvzINEhQUZnI5Fv8REVHDUbNjnAQCkvGWzHfV77VUZ9xVr6z7AMD21JVQNdL/TswUALpuGYWZGRb/ERFR41GVYkDJdMdilXGv+jKA7IvDK5d6jF7qAMBW0JdW+6LZ+59KwXEq6X/PLS/xwyEiIgqGjHn5mRkTDKSaqs6LK2flKVyY6T2t6tb50AcA3f39a7TWL60R5SCRTpufyRaJWrsEiIiI6r0YsDgzY866SaRSNXYDmLMB1mQs96X1mwEoq4uUZVWNYGQNRKohZU1EMgBV2gQQERE1AGWWu91yySx/y+F3VSe+CrZS/mVL+WiWdn3BwoXV/o255j9yAYpz1f8S8xARETUo3/dNvZvZDZDOzOb7j00rXIj+/mT9BQD9/UmtcFH1b9AmBSKz/mI+z+p/IiKKhMLsmBdPJqsWvsskWWts7srrVXUXAMiDlgdfbf1fnrSpgvT9Svqfs38iImpwSgHlchGe65oMuO04cycBvoBlqRblWBfUXQCgErEL5MEf+6vaPGl58nIRZGsEl/+JiKjxKfiuZ8Y9a7YOrsYqgG1ZtTLpYV0C0OWzqrUylCcrT1qevFwE33WZASAiokjQ0Kb2TXYFyDJA9U65Wkbps7B5c7x+AoDNm+OWss+tFdZU1j6UuQjc/kdERNGhzNK3LIHLUnjVOoBKt/wtK6enO+omAGiemGj2tT63+u5/IDZ7GALX/4mIKHJ1AKXZOoBYbLYtcLV6OXTEtLWlbgKApONsUgptx/6qNql/edKS+ne5/k9ERFGsAyiXYTkO7FisesJcqbjr+fUTAChf9SsgcayvyZOUJytPuuyWTUck7gAgIqIo0dBmN4DJiMdkib/GkXlK9ddREaA+rfqpPtrM/i2lzOzf1/7SPAQiIqIQKxeL5sd44pjz5QqtZbzchMsvl/2CoQ8ALEtZm2p9Q8w8WWW6/xEREUWPglt2TS2cE4ubzoDVaK1Pa92zJxP6AKCvry+hgP5qCxrS7lfSHZL+KJVKTP8TEVEkCwE9rwzP8+DEYlC2DMcvHDfN72h0xn2/M/QBgO9n0r7Wp1atZ7AUbNsx/ZDl+F82ACIiouhRpgbO91xzKqBt2dW/00KTo+MbQx8AKFXoU0pVObxAQ1mW2QUg+x/lFEAiIqIo0r42GYDKuOjU2glge5a/JvQBgAdrtQKSVXcAODET7cj6v+9JASBPACQioojuBCiVKkvj8VitnQCW8vy+0AcA2vKba/29Uugg0Y6chFSrUyAREVGj05IJV1I9X30JwFBaxtaQ7wLw9WZJV1T7skQ5Eu1I1MPhn4iIokuZYnizEyAeN2Nj9a2A9macd56kCcJcA6BqLOzrI1GO1ADUanxAREQUhToAIUvjx7HoTXMWNwB405tsKJxR7csS3VTOPpbdAuwASERE0eZr30yI5TwAWR6vRvv+ptZDhzLhDQB27bIA1V7zcGPHmS18YBMgIiKKeC8At2wmxLILQLbJV+sFoBVak0VnUZcAFr21oDyfxf47iYiIGpeaz3f4UJYObwYgn1dK6UWNUIiIiBqfrv1VBcuNl5zQBgC9426L52NL1V4Gtg3HiZnORy67ABIREaLeDdA3fXGkQF765FRbQbegWmLa3hLaAMD3XQvQVSIUbdY7Kj0AZFcDTwEkIqKI09qMh6YbYI0DgUwnAF+FfBsg9/YREREthRDXABAREVFdYABAREQUQQwAiIiIImjR+wDQ8vClfSQ7KRMtCsvmqaQnc//h9atPDADq6APnlv3Kkcq2QnNbHPGEzQMViRahF/vkeLHy+fIBJ2bBdhgQzPf+w+tXvxgAhJzryh5Rjc6VSZx5YRdedEk3+je0omdDBukWB7PnSBDRCZBh3nM1Dj6TxcHBHB57YATb7h3G0L6caVkug1yUHe/+IwEAr1/9YgAQUnI8ZDHv4ZQzO3D1WzbgsqvXondtBrZjwYeGJwdIcPAnWpQgYOWqNM5BL1711o2YGC9i6x2DuOM7u/DQPQcqGYGILREs5P7D61e/FvVd3d29oUvFvMegVNcLv6ph2Ta6V681vxoe3Aff44mAxyIRtaQg3/SezfiVd56Ozp4mlLQLz+O6P9FSsyyFuG2jUHRx17/sxtdv2IbDQzORyQac7P0n6tdvwbTGit5VSKabcOjAIAr5GSjpmvc8Cihr33r90OCuH2KRMAMQMqWih86eNP7whotxyVV9KPk+8mWenEi0nOvdBd+FshWuefup2HzeCnz2D+7Ho1uHkUo39i1zMe4/Ub5+9YbbAEP24duwuR2f+voVuOSqNSiUPfgSdRNRIGnwfNlF/xltuP5rl+OK161DMe827Cux2PefqF2/esQAICQ81zeR9wc/dwnOePEKFMr8oBCFQansoa03iQ/ccDHOurjbDJSNZinvP1G4fvWKAUAISKRsO7ZJu51x7koO/kQhI1vgmjvj+NhNl6FnbcaskzeK5bj/NPL1q2cMAEKgkPdw3W+egYuv6uPgTxRS5bKPnv5mvP9PLjC1cI2yC2e57j+Nev3qGQOAgElkvPHMdlz7zjPg+jwimSjMSq6Li17Rh5e/fh3KpfpPZS/3/afRrl+9YwAQgrW3q9+8EZ3dqco2GyIKLZm1Wo7C6371NMQaoBPnct9/Gu361TsGAAGSCtv2rjQue80alHxGw0T1oOx52HRup1kvlxl0vQrq/tMo168RMAAIkLz5t1ywEr19Gc7+ieqEnBeQSDq4+JWr4Xn1O4AFdf9plOvXCBgABEg+cue8pBuWw5eBqJ5IK9yzL+gyjW3qNY0d5P2nEa5fI+DIE+TFdxTWrm81h44QUf3wfI2uDU1obk2Y0/DqUZD3n0a4fo2AAUBA5E3f0powp2rJh4GI6mvvfEs6XtnTXofFu0Hff+r9+jUKBgABkbRXPGEh1RJjBoCozsiQFYvbSDXFzGBWb4K+/9T79WsUDAACJO97pv+J6lO9f37N4w9w8K3369cIGAAESE7N8sv8ABDVI19r+Gxpy+tXxxgABHXhbYWp8SIOPJOFY/FlIKoncuZ9NlfE4J4sHO7iOaHrNzVVxMDuKV6/AHHkCXgf7tBgDgoqyIdBRAtkKYXxoQJykyUoi5/fE82g8FCgYDEACJCsvz22dQRgLwyiumIrC089chi5qRIUx/8TxmsXLAYAAXJiNrbdO4yJsbxZEiCiOqCkja6P++4cMD8nqlcMAAJk2woH92bxwN2DiFt2kA+FiObJsS3sfXoSP793GPEYb6FUv/juDYE7vrMbxbwLxXwYUejZSuHuW3cjO8H1f6pvDAACFk/YePgnB3Dnd3cj4ThBPxwiqiEWs7Hj0THcevN2xOO8fVJ94zs4BOyYha/fsA27fzGGeIxLAURhXbIrzri46eMPYSZbZvU/1T0GACG5sRwemsFnP3Q/xobyiHFdkSh0+9ZRBr7y8Yew7d4hxBK8dVL947s4REsBjz4wjC9+9AFkR0oMAohCFKArDXzrC4/j3/72aSQSzNJRY2AAECJyNvY9t+3DH/36jzG8dxqJmMN9skQBr/mXZzx84cNbcfNntyGRtLn1jxoGA4CQkRvM4w+O4ANvvB33/nCfaTgidQHcIEC0TBRMe1oJwHc9Oo6PvP1u3CYzfxn8iRoIy85DuhwwMjiNj7/zHlzx+nV43dtOxabzVyCZdOBBw/N9c563fv4aJRHNyws+P0qZz5AE3L7rY+8Tk7j7e7tx681PYSZXRpyDPzUgBgAhJTMQuUHdecsu3HPbXpxx7gpccnUfzjqvC90bMsg0xxC3bfM90lN7cqJobmpEdHzNzQnEbevI5yebK2F8KI/tD4/ivrv2Y9t9I8iOF02xn5xbT9SIGACEmJrNBsi52Y9tHca2+4ZNnUCmNY7eNU1IZWLma76nMbBnyhyswTwAUW3ymeldk0Eq4xz5/AzumTIH++Smyma5TXbiJFIc+KmxMQCoA+aGFLcRk9mKrzExWsDYSN4cJlT5ujJnCXDwJ5qfsZEZM/g/+/mpLANwnZ+ihAFAHQYDsi1J/iOiE2PZnN0TcRcAERFRBDEAICIiiiAGAERERBHEAICIiCiCGAAQERFFEAMAIiKiCGIAQEREFEEMAIiIiCKIAQAREVEEMQAgIiKKIAYAREREEcQAgIiIKIIYABAREUUQAwAiIqIIYgBAREQUQQwAiIiIIogBABERUQQxACAiIoogBgBEREQRxACAiIgoghgAEBERRRADACIioghiAEBERBRBDACIiIgiiAEAERFRBDEAICIiiiAGAERERBHEAICIiCiCGAAQERFFEAMAIiKiCGIAQEREFEEMAIiIiCKIAQAREVEEMQAgIiKKIAYAREREEcQAgIiIKIIYABAREUUQAwAiIqIIYgBAREQUQQwAiIiIIogBABERUQQxACAiIoogBgBEREQRxACAiIgoghgAEBERRRADACIioghiAEBERBRBDACIiIgiiAEAERFRBDEAICIiiiAGAERERBHEAICIiCiCGAAQERFFEAMAIiKiCGIAQEREFEEMAIiIiCKIAQAREVEEMQAgIiKKIAYAREREEcQAgIiIKIIYABAREUUQAwAiIqIIYgBAREQUQQwAiIiIIogBABERUQQxACAiIoogBgBEREQRxACAiIgoghgAEBERRRADACIioghiAEBERBRBDACIiIgiiAEAERFRBDEAICIiiiAGAERERBHkBP0A6MT4vgY0rx5VWLbipSCiBWEAUEcDvlv2oTVg2wrNbXHEE7b5NUWb9jUmx4uV94cPODELtsOAgIhqYwAQcq7rwy1rdK5M4swLu/CiS7rRv6EVPRsySLc4kEQARZcM856rcfCZLA4O5vDYAyPYdu8whvbloKFNkEhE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BgDMMd5/AAAm5McAAAAAAEDnIwEAAAAAAIAHSAAAAAAAAOABEgAAAAAAAHiABAAAAAAAAB4gAQAAAAAAgAdIAAAAAAAA4AESAAAAAAAAeIAEAAAAAAAAHiABAAAAAACAB0gAAAAAAADgARIAAAAAAAB4gAQAAAAAAAAeIAEAAAAAAIAHSAAAAAAAAOABEgAAAAAAAHiABAAAAAAAAB4gAQAAAAAAgAdIAAAAAAAA4AESAAAAAAAAeIAEAAAAAAAAHiABAAAAAACAB0gAAAAAAADgARIAAAAAAAB4gAQAAAAAAAAeIAEAAAAAAIAHSAAAAAAAAOABEgAAAAAAAHiABAAAAAAAAB4gAQAAAAAAgAdIAAAAAAAA4AESAAAAAAAAeIAEAAAAAAAAHiABAAAAAACAB0gAAAAAAADgARIAAAAAAAB4gAQAAAAAAAAeIAEAAAAAAIAHSAAAAAAAAOABEgAAAAAAAHiABAAAAAAAAB4gAQAAAAAAgAdIAAAAAAAA4AESAAAAAAAAeIAEAAAAAAAAHiABAAAAAACAB0gAAAAAAADgARIAAAAAAAB4gAQAAAAAAAAeIAEAAAAAAIAHSAAAAAAAAOABEgAAAAAAAHiABAAAAAAAAB4gAQAAAAAAgAdIAAAAAAAA4AESAAAAAAAAeIAEAAAAAAAAHiABAAAAAACAB0gAAAAAAADgARIAAAAAAAB4gAQAAAAAAAAeIAEAAAAAAIAHSAAAAAAAAOABEgAAAAAAAHiABAAAAAAAAB4gAQAAAAAAgAdIAAAAAAAA4AESAAAAAAAAeIAEAAAAAAAAHiABAAAAAACAB0gAAAAAAADgARIAAAAAAAB4gAQAAAAAAAAeIAEAAAAAAIAHSAAAAAAAAOABEgAAAAAAAHiABAAAAAAAAB4gAQAAAAAAgAdIAAAAAAAA4AESAAAAAAAAeIAEAAAAAAAAHiABAAAAAACAB0gAAAAAAADgARIAAAAAAAB4gAQAAAAAAAAeIAEAAAAAAIAHSAAAAAAAAOABEgAAAAAAAHiABAAAAAAAAB4gAQAAAAAAgAdIAAAAAAAA4AESAAAAAAAAeIAEAAAAAAAAHiABAAAAAACAB0gAAAAAAADgARIAAAAAAAB4gAQAAAAAAAAeIAEAAAAAAIAHSAAAAAAAAOABEgAAAAAAAHiABAAAAAAAAB4gAQAAAAAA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'
))
TAGFIXER_ICON
cat > "../Tag Fixer.app/Contents/Resources/LUCIDE-LICENSE.txt" <<'TAGFIXER_LICENSE'
ISC License

Copyright (c) 2026 Lucide Icons and Contributors

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

---

The following Lucide icons are derived from the Feather project:

airplay, alert-circle, alert-octagon, alert-triangle, aperture, arrow-down-circle, arrow-down-left, arrow-down-right, arrow-down, arrow-left-circle, arrow-left, arrow-right-circle, arrow-right, arrow-up-circle, arrow-up-left, arrow-up-right, arrow-up, at-sign, calendar, cast, check, chevron-down, chevron-left, chevron-right, chevron-up, chevrons-down, chevrons-left, chevrons-right, chevrons-up, circle, clipboard, clock, code, columns, command, compass, corner-down-left, corner-down-right, corner-left-down, corner-left-up, corner-right-down, corner-right-up, corner-up-left, corner-up-right, crosshair, database, divide-circle, divide-square, dollar-sign, download, external-link, feather, frown, hash, headphones, help-circle, info, italic, key, layout, life-buoy, link-2, link, loader, lock, log-in, log-out, maximize, meh, minimize, minimize-2, minus-circle, minus-square, minus, monitor, moon, more-horizontal, more-vertical, move, music, navigation-2, navigation, octagon, pause-circle, percent, plus-circle, plus-square, plus, power, radio, rss, search, server, share, shopping-bag, sidebar, smartphone, smile, square, table-2, tablet, target, terminal, trash-2, trash, triangle, tv, type, upload, x-circle, x-octagon, x-square, x, zoom-in, zoom-out

The MIT License (MIT) (for the icons listed above)

Copyright (c) 2013-present Cole Bemis

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
TAGFIXER_LICENSE
if xcrun --find swiftc >/dev/null 2>&1; then
  xcrun swiftc .tagfixer-launcher.swift -o "../Tag Fixer.app/Contents/MacOS/TagFixer" -framework Cocoa -framework WebKit -framework Security
  codesign --force --sign - "../Tag Fixer.app"
  echo "Double-clique sur Tag Fixer.app pour ouvrir l’application."
else
  echo "Installe les outils de développement Apple avec xcode-select --install pour compiler le lanceur."
fi
