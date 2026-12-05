#!/bin/bash
# Report what this machine can and cannot do for signing / notarization.
set -uo pipefail
cd "$(dirname "$0")/.."

ok()   { printf '  \033[32mOK\033[0m   %s\n' "$*"; }
warn() { printf '  \033[33mWARN\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31mNO\033[0m   %s\n' "$*"; }

echo "GNirl signing preflight"
echo

echo "Identities"
FOUND_DEV_ID=0
while IFS= read -r line; do
  case "$line" in
    *"Developer ID Application"*) ok "$line"; FOUND_DEV_ID=1 ;;
    *"Apple Development"*|*"Mac Developer"*) warn "$line  (local use only, not notarizable)" ;;
    *) [[ "$line" == *'"'* ]] && warn "$line" ;;
  esac
done < <(security find-identity -v -p codesigning 2>/dev/null)

if [[ $FOUND_DEV_ID -eq 0 ]]; then
  bad "no 'Developer ID Application' certificate"
  echo "       A paid Apple Developer Program membership (\$99/yr) is required:"
  echo "       https://developer.apple.com/programs/  -> Certificates -> Developer ID Application"
fi

echo
echo "Notarization credentials"
PROFILE="${NOTARY_PROFILE:-gnirl}"
if xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
  ok "keychain profile '$PROFILE' works"
else
  bad "keychain profile '$PROFILE' missing or invalid"
  echo "       One-time setup (app-specific password from appleid.apple.com):"
  echo "       xcrun notarytool store-credentials \"$PROFILE\" \\"
  echo "         --apple-id \"you@example.com\" --team-id \"TEAMID\" --password \"app-specific-password\""
fi

echo
echo "Toolchain"
command -v codesign   >/dev/null && ok "codesign"   || bad "codesign"
command -v xcrun      >/dev/null && ok "xcrun"      || bad "xcrun"
xcrun --find notarytool >/dev/null 2>&1 && ok "notarytool" || bad "notarytool (needs Xcode 13+)"
xcrun --find stapler    >/dev/null 2>&1 && ok "stapler"    || bad "stapler"

echo
echo "Entitlements"
[[ -f GNirl.entitlements ]] && ok "GNirl.entitlements present" || bad "GNirl.entitlements missing"

echo
if [[ $FOUND_DEV_ID -eq 1 ]] && xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
  echo "Ready: ./scripts/release.sh will sign, notarize, staple and verify."
else
  echo "Not ready for distribution. Until both items above are fixed,"
  echo "./scripts/install.sh still produces a working locally-signed build."
fi
