#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

echo "Building GNirl..."
swift build -c release

echo "Copying binary to app bundle..."
cp .build/release/GNirl GNirl.app/Contents/MacOS/GNirl

echo "Done! App bundle at: $(pwd)/GNirl.app"
echo ""
echo "To run: open GNirl.app"
echo "To move to Applications: cp -r GNirl.app /Applications/"
