#!/usr/bin/env bash
set -euo pipefail
PROJECT="$(cd "$(dirname "$0")/.." && pwd -P)"
APP="$PROJECT/Tag Fixer.app"
PYTHON="$PROJECT/tagfixer_app/venv/bin/python"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
"$PYTHON" "$PROJECT/macos/build_icon.py"
cp "$PROJECT/macos/Info.plist" "$APP/Contents/Info.plist"
cp "$PROJECT/macos/assets/TagFixer.icns" "$APP/Contents/Resources/TagFixer.icns"
cp "$PROJECT/macos/assets/LUCIDE-LICENSE.txt" "$APP/Contents/Resources/"
xcrun swiftc "$PROJECT/macos/TagFixer.swift" -o "$APP/Contents/MacOS/TagFixer" -framework Cocoa -framework WebKit -framework Security
codesign --force --sign - "$APP"
echo "$APP"
