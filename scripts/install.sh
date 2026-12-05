#!/bin/bash
# Build GNirl and install it to /Applications, replacing any running copy.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="GNirl"
DEST="/Applications/$APP_NAME.app"

if [[ ! -x "$(command -v swift)" ]]; then
  echo "error: Swift toolchain not found. Install Xcode or the Command Line Tools." >&2
  exit 1
fi

./build.sh
./scripts/sign.sh

echo "Quitting any running copy..."
osascript -e "tell application \"$APP_NAME\" to quit" 2>/dev/null || true
pkill -f "$DEST/Contents/MacOS/$APP_NAME" 2>/dev/null || true
sleep 1

echo "Installing to $DEST..."
rm -rf "$DEST"
cp -R "$APP_NAME.app" "$DEST"
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

echo "Launching..."
open "$DEST"

echo "Installed. GNirl lives in the menu bar (no Dock icon)."
