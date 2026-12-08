#!/bin/bash
# Builds a distributable Pult: dist/Pult-<version>.dmg and dist/Pult-<version>.zip.
#
#   bin/make-release.sh              # build, package, print checksums and the gh command
#   bin/make-release.sh --publish    # ...and upload to a DRAFT GitHub release via gh
#
# Signing / notarization (see docs/RELEASING.md):
#   PULT_SIGN_ID          "Developer ID Application: Name (TEAMID)". Unset: ad-hoc build.
#   PULT_NOTARY_PROFILE   notarytool keychain profile (xcrun notarytool store-credentials …).
#                         With PULT_SIGN_ID set, the app and DMG are notarized and stapled.
#   PULT_NOTARY_KEYCHAIN  keychain holding that profile, if not the default one (CI).
# Other knobs are passed through to bin/build-app.sh (PULT_VERSION, PULT_BUILD, PULT_ARCH, PULT_SCRATCH).
set -euo pipefail
cd "$(dirname "$0")/.."

PUBLISH=0
for a in "$@"; do
  case "$a" in
    --publish) PUBLISH=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $a" >&2; exit 2 ;;
  esac
done

VERSION=${PULT_VERSION:-$(tr -d '[:space:]' < VERSION)}
export PULT_VERSION=$VERSION
REPO=${PULT_REPO:-hasot/pult}
DIST=dist
SCRATCH=${PULT_SCRATCH:-.build-app}
NAME="Pult-$VERSION"
DMG="$DIST/$NAME.dmg"
ZIP="$DIST/$NAME.zip"
SIGN_ID=${PULT_SIGN_ID:-}
NOTARY=${PULT_NOTARY_PROFILE:-}
NOTARY_ARGS=(--keychain-profile "$NOTARY")
[[ -n "${PULT_NOTARY_KEYCHAIN:-}" ]] && NOTARY_ARGS+=(--keychain "$PULT_NOTARY_KEYCHAIN")

if [[ -n "$SIGN_ID" && -z "$NOTARY" ]]; then
  echo "warning: PULT_SIGN_ID is set but PULT_NOTARY_PROFILE is not, the build will be signed but NOT notarized." >&2
fi

# notarize <file>: submit, wait, fail loudly unless Accepted
notarize() {
  local file=$1 out
  echo "==> notarytool submit $file (this takes a few minutes)"
  out=$(mktemp)
  xcrun notarytool submit "$file" "${NOTARY_ARGS[@]}" --wait --output-format json > "$out" || true
  local status id
  status=$(plutil -extract status raw -o - "$out" 2>/dev/null || echo unknown)
  id=$(plutil -extract id raw -o - "$out" 2>/dev/null || echo "")
  if [[ "$status" != Accepted ]]; then
    echo "error: notarization of $file: $status" >&2
    cat "$out" >&2
    [[ -n "$id" ]] && xcrun notarytool log "$id" "${NOTARY_ARGS[@]}" >&2 || true
    rm -f "$out"; exit 1
  fi
  rm -f "$out"
  echo "    accepted ($id)"
}

mkdir -p "$DIST"
rm -rf "$DIST/Pult.app" "$DMG" "$ZIP"

# 1. app bundle (signed with PULT_SIGN_ID or ad-hoc)
PULT_APP_DIR="$DIST" bin/build-app.sh
APP="$DIST/Pult.app"

# 2. notarize + staple the app itself, so the zip works offline too
if [[ -n "$SIGN_ID" && -n "$NOTARY" ]]; then
  tmpzip="$SCRATCH/notarize-app.zip"
  mkdir -p "$SCRATCH"; rm -f "$tmpzip"
  ditto -c -k --keepParent "$APP" "$tmpzip"
  notarize "$tmpzip"
  rm -f "$tmpzip"
  xcrun stapler staple "$APP"
fi

# 3. zip
echo "==> $ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

# 4. dmg: Pult.app + /Applications symlink for drag-install
echo "==> $DMG"
STAGE="$SCRATCH/dmg-root"
rm -rf "$STAGE"; mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Pult.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Pult $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$STAGE"

if [[ -n "$SIGN_ID" ]]; then
  codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
  if [[ -n "$NOTARY" ]]; then
    notarize "$DMG"
    xcrun stapler staple "$DMG"
  fi
fi

# 5. checksums
( cd "$DIST" && shasum -a 256 "$NAME.dmg" "$NAME.zip" > "$NAME.sha256" )

echo
echo "Artifacts:"
for f in "$DMG" "$ZIP"; do printf '  %-28s %s\n' "$f" "$(du -h "$f" | cut -f1)"; done
echo
echo "SHA-256:"
sed 's/^/  /' "$DIST/$NAME.sha256"
echo
if [[ -n "$SIGN_ID" && -n "$NOTARY" ]]; then
  echo "Signed with Developer ID and notarized."
elif [[ -n "$SIGN_ID" ]]; then
  echo "WARNING: signed but not notarized; Gatekeeper will still block downloaded copies."
else
  echo "WARNING: ad-hoc signed, not notarized. Users who download it must allow it once"
  echo "         (System Settings > Privacy & Security > Open Anyway; see README, Install)."
fi

GH_CMD=(gh release create "v$VERSION" "$DMG" "$ZIP" "$DIST/$NAME.sha256"
        --repo "$REPO" --title "Pult $VERSION" --generate-notes --draft)
echo
echo "Release command (creates a draft; publish it on GitHub after checking):"
printf '  '; printf '%q ' "${GH_CMD[@]}"; echo

if [[ $PUBLISH == 1 ]]; then
  echo
  echo "==> uploading to a draft release v$VERSION on $REPO"
  "${GH_CMD[@]}"
fi
