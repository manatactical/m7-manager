#!/bin/bash
# Build M7Manager .app + DMG, Developer ID signed but NOT notarized → $RELEASE_DIR/dev
# Gatekeeper will block it on other Macs; for local testing only.
source "$(dirname "$0")/build-common.sh"

TEAM_ID="${TEAM_ID:-AW6DLN4A2Z}"
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: ARTHUR  WALTER ($TEAM_ID)}"
# Separate folder so a dev build never overwrites a notarized release.
DEV_DIR="$RELEASE_DIR/dev"

WORK=$(mktemp -d /tmp/m7manager-dev-XXXX)
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/$DISPLAY_NAME.app"
DMG_STAGE="$WORK/dmg"

mkdir -p "$DEV_DIR"

echo "==> Building $APP_NAME (Release)..."
assemble_app release "$WORK"

# Hardened runtime kept so dev behaves like a shipped build; no --timestamp, so it works offline.
echo "==> Signing with Developer ID..."
sign_sparkle "$APP" "$SIGN_IDENTITY" --options runtime
codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP"

echo "==> Verifying signature..."
codesign --verify --deep --strict "$APP"

echo "==> Creating DMG..."
mkdir -p "$DMG_STAGE"
cp -R "$APP" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"
DMG_PATH="$WORK/$DISPLAY_NAME $VERSION dev.dmg"
hdiutil create -quiet -volname "$DISPLAY_NAME $VERSION dev" -srcfolder "$DMG_STAGE" -format UDZO -ov "$DMG_PATH"
codesign --sign "$SIGN_IDENTITY" "$DMG_PATH"

rm -rf "${DEV_DIR:?}/$DISPLAY_NAME.app"
cp -R "$APP" "$DEV_DIR/$DISPLAY_NAME.app"
cp -f "$DMG_PATH" "$DEV_DIR/$DISPLAY_NAME $VERSION dev.dmg"
rm -rf "${DEV_DIR:?}/$APP_NAME.dSYM"
cp -R "$WORK/$APP_NAME.dSYM" "$DEV_DIR/"

echo "==> Done: $DEV_DIR/$DISPLAY_NAME.app + $DEV_DIR/$DISPLAY_NAME $VERSION dev.dmg"
