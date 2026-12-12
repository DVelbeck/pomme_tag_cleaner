# Tag Fixer

Tag Fixer is a macOS app for reviewing and correcting track metadata in Apple Music, comparing matches across music catalogs, and updating album artwork.

Development is done with OpenAI Codex.

## Run from source

You need macOS, Python 3.12, and the Apple developer tools. For audio recognition, also install FFmpeg and Chromaprint (`fpcalc`).

```sh
python3.12 -m venv tagfixer_app/venv
tagfixer_app/venv/bin/python -m pip install -r tagfixer_app/requirements.txt
bash macos/build.sh
open "Tag Fixer.app"
```

Keep the app next to the `tagfixer_app` directory. Enter your AcoustID and Discogs credentials in Settings. The app stores them in the macOS Keychain. Spotify credentials are optional.

Tag Fixer stores results and history in a local SQLite database excluded from Git. It applies database migrations at startup. Review and confirm tag changes in the preview before applying them.

## Standalone installation

`setup_tagfixer_v3.sh` creates a fresh installation alongside the script. It stops if `tagfixer_app` already exists. If you cloned this repository, follow the instructions above to run from source.

## Icon

The app icon adapts Lucide's List Music icon to the Tag Fixer color palette. The Lucide license is included in `macos/assets/LUCIDE-LICENSE.txt`.
