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
