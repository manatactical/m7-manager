#!/bin/bash
# Build, Developer ID sign, notarize and staple M7Manager .app + DMG → $RELEASE_DIR. Publishes nothing: release.sh does.
# Needs a notarytool keychain profile: xcrun notarytool store-credentials <name> --apple-id ... --team-id ...
# Usage: [NOTARY_PROFILE=<name>] [SIGN_IDENTITY="Developer ID Application: ..."] [TEAM_ID=<id>] ./build.sh [version]
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="M7Manager"
# Name users see (Finder, Dock, DMG); APP_NAME has no spaces, for the executable, bundle id and pkill.
DISPLAY_NAME="M7 Manager"
VERSION="${VERSION:-1.0}"
RELEASE_DIR="${RELEASE_DIR:-$HOME/Documents/Coding/Releases/M7Manager}"

# sign_sparkle <app> <identity> [codesign flags...]: signs Sparkle's nested code inside-out, never --deep.
# Needed so every part carries our team ID (hardened runtime library validation) and notarization accepts it.
sign_sparkle() {
  local sf="$1/Contents/Frameworks/Sparkle.framework" id="$2"; shift 2
  local fw="$sf/Versions/B"
  local x
  for x in XPCServices/Installer.xpc XPCServices/Downloader.xpc; do
    [ -e "$fw/$x" ] && codesign --force "$@" --sign "$id" --preserve-metadata=entitlements "$fw/$x"
  done
  codesign --force "$@" --sign "$id" "$fw/Autoupdate"
  codesign --force "$@" --sign "$id" "$fw/Updater.app"
  codesign --force "$@" --sign "$id" "$sf"
}

# assemble_app <debug|release> <output dir> → <output dir>/$DISPLAY_NAME.app (unsigned)
assemble_app() {
  local config="$1" out="$2"
  local app="$out/$DISPLAY_NAME.app"
  # Build cache (~750 MB) goes next to the output, never into the repo's .build, and is deleted after assembly.
  local scratch="$out/.spm"
  swift build --package-path "$PROJECT_DIR" --scratch-path "$scratch" -c "$config" --arch arm64 --arch x86_64
  local bin
  local bindir
  bindir="$(swift build --package-path "$PROJECT_DIR" --scratch-path "$scratch" -c "$config" --arch arm64 --arch x86_64 --show-bin-path)"
  bin="$bindir/$APP_NAME"

  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
  cp "$bin" "$app/Contents/MacOS/$APP_NAME"
  # Symbols are half the executable. The dSYM keeps them for crash reports; stripping must come before signing.
  if [ "$config" = release ]; then
    dsymutil "$bin" -o "$out/$APP_NAME.dSYM"
    strip -x "$app/Contents/MacOS/$APP_NAME"
  fi
  # ditto keeps the framework's symlinks; Sparkle must be present before the selftest launches the binary.
  ditto "$bindir/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
  cp "$PROJECT_DIR/Resources/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
  # Installed on the router by the app's first-run setup.
  cp "$PROJECT_DIR/router/glbattlimit" "$PROJECT_DIR/router/glbattlimit-ssh" "$app/Contents/Resources/"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>com.artywal.M7Manager</string>
    <key>CFBundleName</key><string>$DISPLAY_NAME</string>
    <key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$(git -C "$PROJECT_DIR" rev-list --count HEAD)</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>SUFeedURL</key><string>https://github.com/manatactical/m7-manager/releases/latest/download/appcast.xml</string>
    <key>SUPublicEDKey</key><string>fKHeTE25I+h+8nAZVHzK2ePm2Yw4+pqbreib9pUZWgo=</string>
    <key>SUEnableAutomaticChecks</key><true/>
</dict>
</plist>
PLIST
  rm -rf "$scratch"

  # Self test of the parsers and the setup script; a failing build must not become a release.
  local st
  st="$("$app/Contents/MacOS/$APP_NAME" --selftest)" || { echo "$st" >&2; echo "error: selftest failed" >&2; return 1; }
  if grep -qv '^ok' <<<"$st"; then echo "$st" >&2; echo "error: selftest failed" >&2; return 1; fi
  echo "==> Selftest: $(grep -c '^ok' <<<"$st") checks ok"
}

# run.sh sources this file for the functions above; only a direct run builds a release.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

VERSION="${1:-$VERSION}"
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
