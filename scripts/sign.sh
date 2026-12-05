#!/bin/bash
# Sign GNirl.app with the best identity available on this machine.
#
#   GNirl_SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" ./scripts/sign.sh
#
# Preference order:
#   1. Developer ID Application  -> distributable and notarizable
#   2. Apple Development         -> runs on this Mac only (what a free/personal
#                                   team provides); Gatekeeper rejects it elsewhere
#   3. ad-hoc                    -> local only, still runs, cannot be notarized
set -euo pipefail
cd "$(dirname "$0")/.."

APP="GNirl.app"
ENTITLEMENTS="GNirl.entitlements"

log() { printf '%s\n' "$*"; }

identity_kind() {
  case "$1" in
    "Developer ID Application"*) echo "developer-id" ;;
    "Apple Development"*|"Mac Developer"*) echo "development" ;;
    *) echo "other" ;;
  esac
}

# ---- pick an identity -------------------------------------------------------
IDENTITY="${GNirl_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  while IFS= read -r line; do
    name="$(sed -E 's/^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-F]+[[:space:]]+"(.*)"$/\1/' <<<"$line")"
    [[ "$name" == "$line" ]] && continue
    case "$(identity_kind "$name")" in
      developer-id) IDENTITY="$name"; break ;;
      development)  [[ -z "${DEV_IDENTITY:-}" ]] && DEV_IDENTITY="$name" ;;
    esac
  done < <(security find-identity -v -p codesigning 2>/dev/null || true)
  [[ -z "$IDENTITY" && -n "${DEV_IDENTITY:-}" ]] && IDENTITY="$DEV_IDENTITY"
fi

if [[ -z "$IDENTITY" ]]; then
  log "No signing identity found — signing ad-hoc."
  log "  (Install a 'Developer ID Application' certificate to distribute:"
  log "   https://developer.apple.com/account/resources/certificates/add)"
  codesign --force --sign - "$APP"
  log "Signed: ad-hoc"
  exit 0
fi

KIND="$(identity_kind "$IDENTITY")"
log "Signing with: $IDENTITY  [$KIND]"

# Developer ID must be timestamped (notarization rejects untimestamped signatures).
if [[ "$KIND" == "developer-id" ]]; then
  codesign --force --verbose=2 \
    --sign "$IDENTITY" \
    --options runtime \
    --timestamp \
    --entitlements "$ENTITLEMENTS" \
    "$APP"
else
  codesign --force --verbose=2 \
    --sign "$IDENTITY" \
    --options runtime \
    --timestamp=none \
    --entitlements "$ENTITLEMENTS" \
    "$APP"
fi

log "Verifying signature..."
codesign --verify --strict --verbose=2 "$APP"
log "OK: $(codesign -dv --verbose=2 "$APP" 2>&1 | awk -F= '/^Authority=/{print $2; exit}')"
log "Hardened runtime: $(codesign -d --verbose=2 "$APP" 2>&1 | grep -c 'flags=.*runtime' >/dev/null && echo yes || echo no)"

if [[ "$KIND" != "developer-id" ]]; then
  log ""
  log "NOTE: '$KIND' signatures only satisfy Gatekeeper on machines where that"
  log "      certificate is installed. For distribution you need a paid Apple"
  log "      Developer Program membership and a 'Developer ID Application' cert."
fi
