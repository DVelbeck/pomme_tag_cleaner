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
