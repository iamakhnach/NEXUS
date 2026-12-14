#!/bin/bash
# Собирает NEXUS.app из Swift-пакета (достаточно Command Line Tools, Xcode не нужен).
#
# Использование: scripts/make-app.sh [release|debug]
# Переменные:
#   UNIVERSAL=1|0     сборка для Apple Silicon и Intel (по умолчанию 1 для release, 0 для debug)
#   SIGN_IDENTITY=…   идентификатор подписи («Developer ID Application: Имя (TEAMID)»);
#                     по умолчанию «-» — ad-hoc подпись, годится для запуска на этом Mac
#   VERSION=…         версия (по умолчанию из файла VERSION)
# Нотаризация и распространение — scripts/release.sh.
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VERSION="${VERSION:-$(tr -d '[:space:]' < VERSION)}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
if [ -z "${UNIVERSAL:-}" ]; then [ "$CONFIG" = "release" ] && UNIVERSAL=1 || UNIVERSAL=0; fi

# Универсальный бинарник без Xcode: две отдельные сборки и lipo (флаг --arch требует xcbuild из Xcode).
if [ "$UNIVERSAL" = "1" ]; then
  swift build -c "$CONFIG" --product NEXUS --triple arm64-apple-macosx
  swift build -c "$CONFIG" --product NEXUS --triple x86_64-apple-macosx
  BIN_ARM="$(swift build -c "$CONFIG" --triple arm64-apple-macosx --show-bin-path)"
  BIN_X86="$(swift build -c "$CONFIG" --triple x86_64-apple-macosx --show-bin-path)"
  BIN_DIR="$BIN_ARM"
  UNI_BIN="$ROOT/build/NEXUS.universal"
  mkdir -p "$ROOT/build"
  lipo -create "$BIN_ARM/NEXUS" "$BIN_X86/NEXUS" -output "$UNI_BIN"
else
  swift build -c "$CONFIG" --product NEXUS
  BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
  UNI_BIN="$BIN_DIR/NEXUS"
fi

APP="$ROOT/build/NEXUS.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$UNI_BIN" "$APP/Contents/MacOS/NEXUS"
[ "$UNIVERSAL" = "1" ] && rm -f "$UNI_BIN" || true
# Ресурсы пакета (локализация, бинарники агента) лежат рядом с ресурсами приложения.
for bundle in "$BIN_DIR"/*.bundle; do
  [ -e "$bundle" ] && cp -R "$bundle" "$APP/Contents/Resources/"
done
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp docs/THIRD_PARTY.md "$APP/Contents/Resources/THIRD_PARTY.md"
cp Vendor/SwiftTerm/LICENSE "$APP/Contents/Resources/SwiftTerm-LICENSE.txt"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>NEXUS</string>
  <key>CFBundleDisplayName</key><string>NEXUS</string>
  <key>CFBundleIdentifier</key><string>app.nexus.NEXUS</string>
  <key>CFBundleExecutable</key><string>NEXUS</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
  <key>CFBundleDevelopmentRegion</key><string>ru</string>
  <key>CFBundleLocalizations</key><array><string>ru</string></array>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>NSLocalNetworkUsageDescription</key><string>NEXUS подключается к API моделей в локальной сети.</string>
  <key>NSHumanReadableCopyright</key><string>NEXUS — управление Linux-серверами по SSH и локальными моделями ИИ</string>
  <key>CFBundleGetInfoString</key><string>NEXUS ${VERSION} — управление Linux-серверами по SSH и локальными моделями ИИ</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Hardened runtime нужен для нотаризации. Песочница не используется намеренно:
# приложение запускает системный /usr/bin/ssh и работает с файлами пользователя.
SIGN_ARGS=(--force --options runtime --timestamp=none --entitlements "$ROOT/assets/NEXUS.entitlements" --sign "$SIGN_IDENTITY")
if [ "$SIGN_IDENTITY" != "-" ]; then SIGN_ARGS=(--force --options runtime --timestamp --entitlements "$ROOT/assets/NEXUS.entitlements" --sign "$SIGN_IDENTITY"); fi
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --strict "$APP"
echo "Архитектуры: $(lipo -archs "$APP/Contents/MacOS/NEXUS")"
echo "Готово: $APP (версия $VERSION, сборка $BUILD_NUMBER, подпись: $([ "$SIGN_IDENTITY" = "-" ] && echo ad-hoc || echo "$SIGN_IDENTITY"))"
