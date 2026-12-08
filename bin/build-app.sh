#!/bin/bash
# Собирает Pult.app из Swift-пакета (release) — можно запускать из Finder/Dock.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP=Pult.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Pult "$APP/Contents/MacOS/Pult"
# скрипты для агентов (pult, pult-server) — внутри приложения, Пульт найдёт их сам
cp -R bin "$APP/Contents/Resources/bin"
rm -f "$APP/Contents/Resources/bin/build-app.sh"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Пульт</string>
<key>CFBundleDisplayName</key><string>Пульт</string>
<key>CFBundleIdentifier</key><string>io.github.hasot.pult</string>
<key>CFBundleExecutable</key><string>Pult</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Готово: $(pwd)/$APP"
