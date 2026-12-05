#!/bin/bash
# Submit a built DMG for notarization, staple the ticket, and verify Gatekeeper.
#
# Requires: a "Developer ID Application" certificate and a notarytool keychain
# profile. One-time setup:
#   xcrun notarytool store-credentials "gnirl" \
#     --apple-id "you@example.com" --team-id "TEAMID" --password "app-specific-password"
set -euo pipefail
cd "$(dirname "$0")/.."

APP="GNirl.app"
PROFILE="${NOTARY_PROFILE:-gnirl}"
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist" 2>/dev/null || echo "1.0")"
DMG="${1:-dist/GNirl-$VERSION.dmg}"

fail() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[[ -f "$DMG" ]] || fail "no DMG at $DMG (run ./scripts/make-dmg.sh first)"

if ! codesign -dv "$APP" 2>&1 | grep -q "Authority=Developer ID Application"; then
  fail "'$APP' is not signed with a Developer ID Application certificate.
       Notarization will be rejected. Install the certificate from
       https://developer.apple.com/account/resources/certificates and re-run
       ./scripts/sign.sh, then ./scripts/make-dmg.sh."
fi

echo "Submitting $DMG for notarization (this usually takes 1-5 minutes)..."
if ! xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait; then
  echo
  echo "Submission failed. Most common causes:"
  echo "  - 'No Keychain password item found for profile' -> run the store-credentials command above"
  echo "  - 'Invalid' status -> xcrun notarytool log <id> --keychain-profile $PROFILE"
  exit 1
fi

echo "Stapling the ticket to the DMG..."
xcrun stapler staple "$DMG"

echo "Stapling the ticket to the app (tickets are per-signature)..."
xcrun stapler staple "$APP" || echo "warning: could not staple $APP (the DMG is stapled, which is what users open)"

echo "Gatekeeper assessment:"
spctl -a -vvv -t exec "$APP" 2>&1 || echo "  (app assessment reported issues)"
spctl -a -t open --context context:primary-signature "$DMG" 2>&1 || echo "  (DMG assessment reported issues)"

echo
echo "Notarized: $DMG"
