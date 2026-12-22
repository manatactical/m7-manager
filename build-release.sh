#!/bin/bash
# Build, Developer ID sign, notarize and staple M7Manager .app + DMG → $RELEASE_DIR
# Needs a notarytool keychain profile: xcrun notarytool store-credentials <name> --apple-id ... --team-id ...
# Usage: [VERSION=<x.y>] [NOTARY_PROFILE=<name>] [SIGN_IDENTITY="Developer ID Application: ..."] [TEAM_ID=<id>] ./build-release.sh
VERSION="${1:-${VERSION:-}}"   # optional arg, else env, else build-common default
source "$(dirname "$0")/build-common.sh"

NOTARY_PROFILE="${NOTARY_PROFILE:-developer-id-notary}"

TEAM_ID="${TEAM_ID:-AW6DLN4A2Z}"
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: ARTHUR  WALTER ($TEAM_ID)}"

WORK=$(mktemp -d /tmp/m7manager-release-XXXX)
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/$DISPLAY_NAME.app"
DMG_STAGE="$WORK/dmg"
# Constant name so the README can link releases/latest/download/M7Manager.dmg.
DMG_PATH="$WORK/$APP_NAME.dmg"

mkdir -p "$RELEASE_DIR"

echo "==> Building $APP_NAME (Release)..."
assemble_app release "$WORK"

echo "==> Signing app with Developer ID..."
sign_sparkle "$APP" "$SIGN_IDENTITY" --options runtime --timestamp
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"

echo "==> Verifying signature..."
codesign --verify --deep --strict "$APP"

echo "==> Notarizing app (this can take a few minutes)..."
ditto -c -k --keepParent "$APP" "$WORK/app.zip"
xcrun notarytool submit "$WORK/app.zip" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"

echo "==> Creating DMG..."
mkdir -p "$DMG_STAGE"
cp -R "$APP" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create -quiet -volname "$DISPLAY_NAME $VERSION" -srcfolder "$DMG_STAGE" -format UDZO -ov "$DMG_PATH"
codesign --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"

echo "==> Notarizing DMG..."
xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG_PATH"

echo "==> Gatekeeper check..."
spctl -a -t open --context context:primary-signature -v "$DMG_PATH"
spctl -a -vv "$APP"

rm -rf "${RELEASE_DIR:?}/$DISPLAY_NAME.app"
cp -R "$APP" "$RELEASE_DIR/$DISPLAY_NAME.app"
cp -f "$DMG_PATH" "$RELEASE_DIR/$APP_NAME.dmg"
# One per version: a crash report can only be read with the dSYM of its own build.
rm -rf "${RELEASE_DIR:?}/$APP_NAME-$VERSION.dSYM"
cp -R "$WORK/$APP_NAME.dSYM" "$RELEASE_DIR/$APP_NAME-$VERSION.dSYM"

echo "==> Done: $RELEASE_DIR/$APP_NAME.dmg + $RELEASE_DIR/$DISPLAY_NAME.app"
