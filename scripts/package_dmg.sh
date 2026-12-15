#!/usr/bin/env bash
# Package an already built app. This script never installs, launches or publishes it.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:-$ROOT/build/PhotoWeft.app}"
OUT="${2:-$ROOT/build}"
APP="$(python3 -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).resolve())' "$APP")"
OUT="$(python3 -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).resolve())' "$OUT")"
[[ -d "$APP" && "$APP" == *.app ]] || { echo "Expected a built .app" >&2; exit 2; }
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid app version" >&2; exit 2; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")" == org.photoweft.app ]] || { echo "Public DMGs require the new-install PhotoWeft identity" >&2; exit 2; }
codesign --verify --deep --strict "$APP"
xcrun lipo -verify_arch arm64 "$APP/Contents/MacOS/PhotoWeft"
xcrun lipo -verify_arch x86_64 "$APP/Contents/MacOS/PhotoWeft"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/photoweft-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$OUT"
DMG="$OUT/PhotoWeft-$VERSION-universal.dmg"
[[ ! -e "$DMG" ]] || { echo "Refusing to overwrite $DMG" >&2; exit 2; }
ditto "$APP" "$STAGE/PhotoWeft.app"
ln -s /Applications "$STAGE/Applications"
cp "$ROOT/LICENSE" "$STAGE/LICENSE.txt"
cp "$ROOT/docs/INSTALL.txt" "$STAGE/INSTALL.txt"
hdiutil create -volname "PhotoWeft $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
hdiutil verify "$DMG"
(cd "$OUT" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Packaged $DMG. Packaging does not imply Developer ID signing or Apple notarization."
