#!/bin/bash
# Упаковывает build/NEXUS.app в build/NEXUS-<версия>.dmg (с ярлыком «Программы»).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VERSION="${VERSION:-$(tr -d '[:space:]' < VERSION)}"
APP="build/NEXUS.app"
[ -d "$APP" ] || { echo "Сначала: scripts/make-app.sh"; exit 1; }
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="build/NEXUS-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -volname "NEXUS $VERSION" -srcfolder "$STAGE" -format UDZO -fs HFS+ "$DMG" >/dev/null
if [ "${SIGN_IDENTITY:--}" != "-" ]; then codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"; fi
echo "Готово: $DMG ($(du -h "$DMG" | cut -f1))"
shasum -a 256 "$DMG"
