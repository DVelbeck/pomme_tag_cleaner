# Tag Fixer

Application macOS pour vérifier et corriger les métadonnées des morceaux dans Musique, comparer plusieurs catalogues et mettre à jour les pochettes.

## Exécuter depuis les sources

Python 3.12, les outils de développement Apple et macOS sont nécessaires. Pour la reconnaissance audio, installer également ffmpeg et Chromaprint (fpcalc).

```sh
python3.12 -m venv tagfixer_app/venv
tagfixer_app/venv/bin/python -m pip install -r tagfixer_app/requirements.txt
bash macos/build.sh
open "Tag Fixer.app"
```

Conserver l’application à côté du dossier `tagfixer_app`. Renseigner les clés AcoustID et Discogs dans Réglages. Elles sont enregistrées dans le Trousseau macOS. Les clés Spotify sont facultatives.

Les résultats et l’historique sont enregistrés dans une base SQLite locale exclue de Git. Les changements de schéma sont appliqués au démarrage. Les modifications des tags sont confirmées dans un aperçu.

## Installation séparée

`setup_tagfixer_v3.sh` crée une nouvelle installation à côté du script. Il s’arrête si `tagfixer_app` existe déjà. Pour travailler sur ce dépôt cloné, utiliser les instructions ci-dessus.

## Icône

L’icône utilise List Music de Lucide, adaptée aux couleurs de Tag Fixer. Sa licence est conservée dans `macos/assets/LUCIDE-LICENSE.txt`.
