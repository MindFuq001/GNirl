#!/bin/bash
# Full release: universal build -> Developer ID sign -> DMG -> notarize -> staple.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! security find-identity -v -p codesigning 2>/dev/null | grep -q "Developer ID Application"; then
  echo "error: no 'Developer ID Application' certificate on this machine." >&2
  echo "" >&2
  echo "  Distribution requires a paid Apple Developer Program membership:" >&2
  echo "   1. https://developer.apple.com/programs/  (enroll, \$99/yr)" >&2
  echo "   2. Certificates -> + -> Developer ID Application (create + download)" >&2
  echo "   3. Double-click the .cer so it lands in the login keychain" >&2
  echo "   4. xcrun notarytool store-credentials \"gnirl\" \\" >&2
  echo "        --apple-id you@example.com --team-id TEAMID --password app-specific-password" >&2
  echo "" >&2
  echo "For a local build in the meantime: ./scripts/install.sh" >&2
  exit 1
fi

./scripts/preflight-signing.sh
echo
./build.sh
./scripts/sign.sh
./scripts/make-dmg.sh
./scripts/notarize.sh
echo
echo "Release complete. Ship the stapled DMG from ./dist/"
