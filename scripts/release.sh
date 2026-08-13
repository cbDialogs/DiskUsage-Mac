#!/bin/bash
#
# Builds a Developer ID signed, notarized, stapled DMG.
#
# Debug builds are ad-hoc signed so the project works for anyone who clones it.
# This script is the only place a real certificate is used, and the identity is
# passed on the xcodebuild command line rather than baked into project.yml.
#
# Usage:
#   scripts/release.sh [version]
#   scripts/release.sh 1.0.0 --skip-notarize
#
# Notarization needs a one-time keychain profile:
#   xcrun notarytool store-credentials AC_NOTARY \
#       --apple-id <your-apple-id> --team-id 54MH33556M --password <app-specific-password>

set -euo pipefail

VERSION="${1:-1.0.0}"
SKIP_NOTARIZE=0
for arg in "$@"; do [[ "$arg" == "--skip-notarize" ]] && SKIP_NOTARIZE=1; done

: "${SIGN_IDENTITY:=Developer ID Application: Dialogs Apps, Inc. (54MH33556M)}"
: "${TEAM_ID:=54MH33556M}"
: "${NOTARY_PROFILE:=AC_NOTARY}"

# Pinned deliberately: the Developer ID identity exists in more than one keychain
# on this machine, and a locked one earlier in the search list makes codesign
# block on a password prompt.
: "${SIGN_KEYCHAIN:=$HOME/Library/Keychains/login.keychain-db}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Signing and especially stapling are unreliable on external volumes. If the
# checkout lives on one, build on the internal disk instead.
if [[ "$ROOT" == /Volumes/* ]]; then
    : "${BUILD_DIR:=$HOME/Library/Caches/DiskUsage-release}"
else
    : "${BUILD_DIR:=$ROOT/dist}"
fi

DERIVED="$BUILD_DIR/derived"
APP="$DERIVED/Build/Products/Release/DiskUsage.app"
STAGE="$BUILD_DIR/stage"
DMG="$BUILD_DIR/DiskUsage-$VERSION.dmg"

# Stapling can fail transiently while Apple's ticket propagates.
staple() {
    local target="$1" attempt
    for attempt in 1 2 3 4; do
        if xcrun stapler staple "$target"; then return 0; fi
        echo "    stapling failed (attempt $attempt); retrying in 20s..." >&2
        sleep 20
    done
    echo "!! Could not staple $target" >&2
    echo "   If BUILD_DIR is on an external volume, retry with it on the internal disk:" >&2
    echo "     BUILD_DIR=\$HOME/du-build scripts/release.sh $VERSION" >&2
    return 1
}

cd "$ROOT"
rm -rf "$BUILD_DIR"
command -v xcodegen >/dev/null && xcodegen generate >/dev/null

echo "==> Building Release into $BUILD_DIR"
xcodebuild -scheme DiskUsage -configuration Release -derivedDataPath "$DERIVED" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    OTHER_CODE_SIGN_FLAGS="--timestamp --options=runtime --keychain $SIGN_KEYCHAIN" \
    build | tail -3

echo "==> Verifying app signature"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign --display --verbose=2 "$APP" 2>&1 | grep -E "Authority=Developer|TeamIdentifier|flags="

# get-task-allow is the debugging entitlement. Xcode injects it by default, it is
# harmless for a local run, and notarization rejects any binary carrying it —
# CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO above is what keeps it out. Checking here
# turns a ten-minute round trip through Apple's service into an instant failure.
if codesign --display --entitlements - "$APP" 2>/dev/null | grep -q "get-task-allow"; then
    echo "!! The binary carries com.apple.security.get-task-allow; notarization would reject it." >&2
    exit 1
fi

if [[ "$SKIP_NOTARIZE" == "0" ]]; then
    # The app is notarized and stapled *before* it goes into the image. Notarizing
    # only the DMG leaves anyone who copies the app back out facing Gatekeeper.
    echo "==> Notarizing the app"
    ZIP="$BUILD_DIR/notarize.zip"
    # ditto preserves the signature and symlinks; `zip` does not.
    ditto -c -k --keepParent "$APP" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    staple "$APP"
    rm -f "$ZIP"
fi

echo "==> Building DMG"
rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "DiskUsage" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

echo "==> Signing DMG"
codesign --sign "$SIGN_IDENTITY" --timestamp --keychain "$SIGN_KEYCHAIN" "$DMG"
codesign --verify --verbose=2 "$DMG"

if [[ "$SKIP_NOTARIZE" == "0" ]]; then
    echo "==> Notarizing the disk image"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    staple "$DMG"

    echo "==> Verification"
    spctl -a -vvv -t install "$APP" || true
    xcrun stapler validate "$DMG"
fi

echo
echo "==> Done: $DMG"
ls -lh "$DMG"
