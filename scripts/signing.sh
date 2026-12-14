# Signing settings shared by build-app.sh, build-driver.sh and release.sh.
# Source it; don't run it.
#
# Picks the identity from SIGN_IDENTITY, or else the first "Apple Development"
# identity in the keychain, or else ad hoc ("-"). Then sets:
#   SIGN_NAME   the identity to pass to codesign
#   SIGN_KIND   developer-id, development or adhoc
#   SIGN_FLAGS  codesign options: always the hardened runtime, plus a secure
#               timestamp for Developer ID (notarization requires both)

SIGN_NAME="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}' || true)}"
SIGN_NAME="${SIGN_NAME:--}"

if [ "$SIGN_NAME" = "-" ]; then
  SIGN_KIND=adhoc
else
  # SIGN_IDENTITY may be a full name, part of one, or a SHA-1 hash.
  sign_full=$(security find-identity -v -p codesigning 2>/dev/null | grep -F -- "$SIGN_NAME" | awk -F'"' '{print $2; exit}' || true)
  if [ -z "$sign_full" ]; then
    echo "error: no valid signing identity matches \"$SIGN_NAME\"." >&2
    echo "Identities in the keychain:" >&2
    security find-identity -v -p codesigning >&2
    exit 1
  fi
  case "$sign_full" in
  "Developer ID Application:"*) SIGN_KIND=developer-id ;;
  *) SIGN_KIND=development ;;
  esac
  unset sign_full
fi

if [ "$SIGN_KIND" = developer-id ]; then
  SIGN_FLAGS=(--force --options runtime --timestamp)
else
  # Development builds skip the timestamp server so they build offline and fast.
  SIGN_FLAGS=(--force --options runtime --timestamp=none)
fi
