#!/bin/bash
# Build & run M7Manager (Debug) as a menu bar .app with live console logs
source "$(dirname "$0")/build-common.sh"

APP="$PROJECT_DIR/build/$DISPLAY_NAME.app"

echo "==> Building $APP_NAME (Debug)..."
assemble_app debug "$PROJECT_DIR/build"
# Ad-hoc signature: Apple silicon refuses to run unsigned code.
sign_sparkle "$APP" -
codesign --force --sign - "$APP"

echo "==> Killing any existing $APP_NAME process..."
pkill -x "$APP_NAME" 2>/dev/null || true
sleep 0.5

echo "==> Launching $APP_NAME (stdout/stderr live)..."
exec "$APP/Contents/MacOS/$APP_NAME" 2>&1
