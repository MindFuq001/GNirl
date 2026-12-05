#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

echo "Building GNirl (universal: arm64 + x86_64)..."
swift build -c release --arch arm64 --arch x86_64

BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"

echo "Copying binary to app bundle..."
cp "$BIN_PATH/GNirl" GNirl.app/Contents/MacOS/GNirl

echo "Signing (ad-hoc)..."
codesign --force --deep --sign - GNirl.app

echo "Architectures: $(lipo -archs GNirl.app/Contents/MacOS/GNirl)"
echo "Done! App bundle at: $(pwd)/GNirl.app"
echo ""
echo "To run:            open GNirl.app"
echo "To install:        ./scripts/install.sh"
echo "To build a DMG:    ./scripts/make-dmg.sh"
