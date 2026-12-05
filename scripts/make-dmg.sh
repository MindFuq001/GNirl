#!/bin/bash
# Build GNirl and package it as a distributable DMG in ./dist
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="GNirl"
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_NAME.app/Contents/Info.plist" 2>/dev/null || echo "1.0")"
STAGE="$(mktemp -d)"
DIST="dist"
DMG="$DIST/$APP_NAME-$VERSION.dmg"

mkdir -p "$DIST"

./build.sh
./scripts/sign.sh

echo "Staging..."
cp -R "$APP_NAME.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

# A short note inside the DMG so the Gatekeeper bypass is discoverable.
cat > "$STAGE/READ ME.txt" <<'TXT'
GNirl — reverse tether any Android device (including Meta Quest) over USB.

Install
  1. Drag GNirl.app onto the Applications folder in this window.
  2. The first launch is blocked by Gatekeeper because the app is ad-hoc
     signed: right-click GNirl.app -> Open -> Open.
  3. GNirl has no Dock icon; it lives in the menu bar.

Requirements
  brew install --cask android-platform-tools
  brew install gnirehtet

Enable USB debugging (Quest: Developer Mode) and authorize the computer
when the headset prompts. GNirl installs the gnirehtet client on first use.

Before unplugging the cable, choose Disconnect in the GNirl menu so the
VPN on the device is torn down cleanly.
TXT

echo "Creating $DMG..."
rm -f "$DMG"
hdiutil create -volname "$APP_NAME $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"

echo "Done: $(pwd)/$DMG"
