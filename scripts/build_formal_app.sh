#!/usr/bin/env bash
# Build a formal-capable artifact without starting or installing it.
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$TASK_ROOT"
BUNDLE_ID="${BUNDLE_ID:-org.photoweft.app}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-$TASK_ROOT/.xcodebuild-formal}"
OUTPUT_APP_DIR="${OUTPUT_APP_DIR:-$TASK_ROOT/build/PhotoWeft.app}"
bundle_pattern='^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$'
if [[ ! "$BUNDLE_ID" =~ $bundle_pattern || ${#BUNDLE_ID} -gt 255 ]]; then
    echo 'Invalid BUNDLE_ID: use a reverse-domain identifier.' >&2
    exit 2
fi
if [[ "$OUTPUT_APP_DIR" != /* ]]; then OUTPUT_APP_DIR="$TASK_ROOT/$OUTPUT_APP_DIR"; fi
OUTPUT_APP_DIR="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "$OUTPUT_APP_DIR")"
if [[ "$OUTPUT_APP_DIR" != *.app || "$OUTPUT_APP_DIR" == /Applications/* ]]; then
    echo 'Choose an .app build output outside /Applications; installation is a separate step.' >&2
    exit 2
fi

BUILD_STAGING="$(mktemp -d "${TMPDIR:-/tmp}/immibridge-formal.XXXXXX")"
trap 'rm -rf "$BUILD_STAGING"' EXIT
xcodebuild -project ImmiBridge/ImmiBridge.xcodeproj -scheme ImmiBridge \
    -configuration Release -derivedDataPath "$DERIVED_DATA_PATH" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    "PRODUCT_BUNDLE_IDENTIFIER=$BUNDLE_ID" PRODUCT_NAME=PhotoWeft PRODUCT_MODULE_NAME=ImmiBridge \
    MACOSX_DEPLOYMENT_TARGET=13.0 SWIFT_EMIT_LOC_STRINGS=YES \
    'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
    'OTHER_SWIFT_FLAGS=$(inherited) -D IMMIBRIDGE_FORMAL' \
    'OTHER_LDFLAGS=$(inherited) -Wl,-dead_strip_dylibs' build

app="$BUILD_STAGING/PhotoWeft.app"
ditto "$DERIVED_DATA_PATH/Build/Products/Release/PhotoWeft.app" "$app"
if [[ "$(otool -L "$app/Contents/MacOS/PhotoWeft")" == *Sparkle.framework* ]]; then
    echo 'Unexpected Sparkle dependency in formal build.' >&2
    exit 1
fi
if [[ -d "$app/Contents/Frameworks/Sparkle.framework" ]]; then
    mv "$app/Contents/Frameworks/Sparkle.framework" "$BUILD_STAGING/unused-Sparkle.framework"
fi
# A fork artifact must not advertise the upstream updater or signing key.
for key in SUFeedURL SUPublicEDKey; do
    if /usr/libexec/PlistBuddy -c "Print :$key" "$app/Contents/Info.plist" >/dev/null 2>&1; then
        /usr/libexec/PlistBuddy -c "Delete :$key" "$app/Contents/Info.plist"
    fi
done
signing_flags=(--force --options runtime --sign "$CODESIGN_IDENTITY")
if [[ "$CODESIGN_IDENTITY" != - ]]; then signing_flags+=(--timestamp); fi
codesign "${signing_flags[@]}" --entitlements ImmiBridge/ImmiBridge/ImmiBridge.entitlements "$app"
codesign --verify --deep --strict "$app"
mkdir -p "$(dirname "$OUTPUT_APP_DIR")"
if [[ -e "$OUTPUT_APP_DIR" ]]; then
    previous="$OUTPUT_APP_DIR.previous-$(date +%Y%m%d-%H%M%S)"
    [[ ! -e "$previous" ]] || { echo 'Previous build backup already exists.' >&2; exit 1; }
    mv "$OUTPUT_APP_DIR" "$previous"
fi
mv "$app" "$OUTPUT_APP_DIR"
echo "Built formal-capable artifact: $OUTPUT_APP_DIR"
echo "Bundle identity: $BUNDLE_ID"
echo 'Existing installations require their original bundle identity or an explicit migration.'
