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
