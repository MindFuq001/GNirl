#!/bin/bash
# Build GNirl (universal) into ./GNirl.app. Signing is a separate step so a
# Developer ID signature is never overwritten by an ad-hoc one.
set -euo pipefail
cd "$(dirname "$0")"

echo "Building GNirl (universal: arm64 + x86_64)..."
swift build -c release --arch arm64 --arch x86_64

BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"

echo "Copying binary to app bundle..."
cp "$BIN_PATH/GNirl" GNirl.app/Contents/MacOS/GNirl

echo "Architectures: $(lipo -archs GNirl.app/Contents/MacOS/GNirl)"
echo ""
echo "Built: $(pwd)/GNirl.app"
echo "  sign + install:   ./scripts/install.sh"
echo "  DMG:              ./scripts/make-dmg.sh"
echo "  notarized release: ./scripts/release.sh  (needs a Developer ID cert)"
