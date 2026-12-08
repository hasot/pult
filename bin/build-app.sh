#!/bin/bash
# Builds Pult.app from the Swift package (release) so it can be opened from Finder/Dock.
#
#   bin/build-app.sh                 # -> ./Pult.app
#   PULT_APP_DIR=dist bin/build-app.sh
#
# Environment:
#   PULT_VERSION   marketing version (default: contents of ./VERSION)
#   PULT_BUILD     build number, CFBundleVersion (default: git commit count)
#   PULT_ARCH      universal (default; falls back to the host arch) | native
#   PULT_SIGN_ID   codesigning identity, e.g. "Developer ID Application: Name (TEAMID)".
#                  Set: hardened runtime + secure timestamp. Unset: ad-hoc signature.
#   PULT_APP_DIR   directory to put Pult.app in (default: repo root)
#   PULT_SCRATCH   SwiftPM scratch path (default: .build-app, kept apart from .build so a
#                  concurrent `swift build` in .build does not fight over the lock)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)

VERSION=${PULT_VERSION:-$(tr -d '[:space:]' < VERSION)}
BUILD=${PULT_BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}
SCRATCH=${PULT_SCRATCH:-.build-app}
APP_DIR=${PULT_APP_DIR:-$ROOT}
ARCH_MODE=${PULT_ARCH:-universal}
[[ -n "$VERSION" ]] || { echo "error: empty version (VERSION file or PULT_VERSION)" >&2; exit 1; }

# --- compile ------------------------------------------------------------------------------
BIN=""
if [[ "$ARCH_MODE" == universal ]]; then
  echo "==> swift build (universal: arm64 + x86_64, scratch $SCRATCH)"
  ARCH_FLAGS=(--arch arm64 --arch x86_64)
  if swift build -c release --scratch-path "$SCRATCH" "${ARCH_FLAGS[@]}"; then
    BIN="$(swift build -c release --scratch-path "$SCRATCH" "${ARCH_FLAGS[@]}" --show-bin-path)/Pult"
  else
    echo "warning: universal build failed (needs full Xcode); falling back to the host architecture" >&2
  fi
fi
if [[ -z "$BIN" ]]; then
  echo "==> swift build (host arch, scratch $SCRATCH)"
  swift build -c release --scratch-path "$SCRATCH"
  BIN="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)/Pult"
fi
[[ -x "$BIN" ]] || { echo "error: binary not found at $BIN" >&2; exit 1; }

# --- icon ---------------------------------------------------------------------------------
ICON=Resources/AppIcon.icns
[[ -f "$ICON" ]] || swift scripts/make-icon.swift "$ICON"

# --- bundle -------------------------------------------------------------------------------
mkdir -p "$APP_DIR"
APP="$APP_DIR/Pult.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Pult"
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
# CLI for agents (pult, pult-server, …) ships inside the app; Pult finds it in Resources/bin.
# Build/launch scripts that only make sense in a source checkout stay out.
mkdir -p "$APP/Contents/Resources/bin"
for f in bin/*; do
  case "$(basename "$f")" in build-app.sh|make-release.sh|pult-app) continue ;; esac
  cp -R "$f" "$APP/Contents/Resources/bin/"
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Пульт</string>
<key>CFBundleDisplayName</key><string>Пульт</string>
<key>CFBundleIdentifier</key><string>io.github.hasot.pult</string>
<key>CFBundleExecutable</key><string>Pult</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Agents started by Pult may control other apps through AppleScript.</string>
<key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict></plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# --- sign ---------------------------------------------------------------------------------
if [[ -n "${PULT_SIGN_ID:-}" ]]; then
  echo "==> codesign: $PULT_SIGN_ID (hardened runtime)"
  codesign --force --options runtime --timestamp \
    --entitlements scripts/Pult.entitlements \
    --sign "$PULT_SIGN_ID" "$APP"
  codesign --verify --strict --verbose=2 "$APP"
else
  codesign --force --sign - "$APP"
  echo "warning: PULT_SIGN_ID not set, Pult.app is ad-hoc signed. Copies downloaded from the internet" >&2
  echo "         will be blocked by Gatekeeper until the user allows them (see README, Install)." >&2
fi

echo "Built: $APP  (version $VERSION, build $BUILD, $(lipo -archs "$APP/Contents/MacOS/Pult"))"
