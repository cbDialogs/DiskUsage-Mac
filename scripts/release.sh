#!/bin/bash
#
# Builds a Developer ID signed, stapled-if-possible DMG.
#
# Debug builds are ad-hoc signed so the project works for anyone who clones it.
# This script is the only place a real certificate is used, and the identity is
# passed on the command line rather than baked into project.yml.
#
# Usage:  scripts/release.sh [version]
#
# Notarization is attempted only if a keychain profile named DiskUsageNotary
# exists. Create one once with:
#
#   xcrun notarytool store-credentials DiskUsageNotary \
#       --apple-id "you@example.com" \
#       --team-id 54MH33556M \
#       --password "app-specific-password"
#
# Without it the DMG is still correctly signed, but Gatekeeper will warn on
# first launch because Apple has not been asked to verify it.

set -euo pipefail

VERSION="${1:-1.0.0}"
IDENTITY="${IDENTITY:-Developer ID Application: Dialogs Apps, Inc. (54MH33556M)}"
TEAM_ID="${TEAM_ID:-54MH33556M}"
NOTARY_PROFILE="${NOTARY_PROFILE:-DiskUsageNotary}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
STAGE="$DIST/stage"
APP="$DIST/Build/Products/Release/DiskUsage.app"
DMG="$DIST/DiskUsage-$VERSION.dmg"

cd "$ROOT"
rm -rf "$DIST"
command -v xcodegen >/dev/null && xcodegen generate >/dev/null

echo "==> Building Release"
xcodebuild -scheme DiskUsage -configuration Release -derivedDataPath "$DIST" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$IDENTITY" \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    OTHER_CODE_SIGN_FLAGS="--timestamp --options=runtime" \
    build | tail -3

echo "==> Verifying app signature"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign --display --verbose=2 "$APP" 2>&1 | grep -E "Authority|TeamIdentifier|flags"

echo "==> Building DMG"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "DiskUsage" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

echo "==> Signing DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"
codesign --verify --verbose=2 "$DMG"

if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "==> Notarizing"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    echo "==> Stapled. Gatekeeper will accept this without warnings."
else
    echo "==> No '$NOTARY_PROFILE' keychain profile; skipping notarization."
    echo "    The DMG is signed but not notarized — see the header of this script."
fi

echo
echo "==> Gatekeeper assessment"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG" || true
echo
ls -lh "$DMG"
