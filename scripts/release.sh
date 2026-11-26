#!/bin/bash
# Полный выпуск: сборка, подпись Developer ID, образ, нотаризация и «степлинг».
#
# Нужны (у разработчика, не в репозитории):
#   SIGN_IDENTITY   «Developer ID Application: Имя (TEAMID)» из связки ключей
#   NOTARY_PROFILE  имя профиля, созданного командой
#                   xcrun notarytool store-credentials NOTARY_PROFILE --apple-id … --team-id … --password …
# Без них скрипт останавливается: нотаризацию без учётных данных Apple выполнить нельзя.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
: "${SIGN_IDENTITY:?Укажите SIGN_IDENTITY (Developer ID Application)}"
: "${NOTARY_PROFILE:?Укажите NOTARY_PROFILE (профиль notarytool)}"
UNIVERSAL=1 SIGN_IDENTITY="$SIGN_IDENTITY" scripts/make-app.sh release
SIGN_IDENTITY="$SIGN_IDENTITY" scripts/make-dmg.sh
VERSION="$(tr -d '[:space:]' < VERSION)"
DMG="build/NEXUS-$VERSION.dmg"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"
spctl --assess --type open --context context:primary-signature -v "$DMG"
echo "Выпуск готов: $DMG"
