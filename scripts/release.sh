#!/bin/bash
# Builds ToneDown for distribution outside the App Store. Signs it with a
# Developer ID Application certificate and the hardened runtime, notarizes and
# staples it, and writes:
#   dist/ToneDown-<version>.dmg           the download for new users (signed,
#                                         notarized and stapled)
#   dist/updates/ToneDown-<version>.zip   the Sparkle update archive
#   dist/updates/appcast.xml              the Sparkle feed, with signed entries
#
#   NOTARY_PROFILE=tonedown scripts/release.sh           # full release
#   NOTARY_PROFILE=tonedown scripts/release.sh --check   # only check what's needed
#   SKIP_NOTARIZE=1 scripts/release.sh                   # Developer ID build, not notarized
#   NO_UPDATES=1 ...                                     # allow a copy with no update feed
#   ALLOW_TEST_LICENCES=1 ...                            # allow Dodo test-mode licence keys
#   DEVELOPER_BUILD=1 ...                                # the free developer build, see below
#
# DEVELOPER_BUILD=1 makes the developer build: no licence settings, so it
# filters without a key and has no Family setup. It gets its own names and its
# own update feed (dist/developer/, served from <download URL>/developer/), so
# Sparkle never updates a developer build into the paid one, or back.
#
# The update feed and download URLs come from release.conf, or from
# environment variables with the same names. The version comes from
# Resources/Info.plist; raise it first with scripts/bump-version.sh.
#
# SIGN_IDENTITY picks the certificate when there is more than one; by default
# the first "Developer ID Application" identity in the keychain is used.
# NOTARY_PROFILE names credentials saved with `xcrun notarytool store-credentials`.
# Nothing secret is read or written by this script. generate_appcast reads the
# EdDSA key from the keychain itself.
set -euo pipefail
cd "$(dirname "$0")/.."

CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1
# Its own folder, so a release never replaces the development build/ToneDown.app.
APP=build/release/ToneDown.app
DIST=dist
UPDATES=$DIST/updates
SPARKLE_BIN=.build/artifacts/sparkle/Sparkle/bin
problems=0

fail() { echo "MISSING: $1" >&2; problems=$((problems + 1)); }

# Release settings: environment variables first, then release.conf.
env_feed="${TONEDOWN_FEED_URL-}"
env_download="${TONEDOWN_DOWNLOAD_URL-}"
env_account="${TONEDOWN_SPARKLE_ACCOUNT-}"
env_licence_api="${TONEDOWN_LICENCE_API-}"
env_licence_product="${TONEDOWN_LICENCE_PRODUCT-}"
env_buy="${TONEDOWN_BUY_URL-}"
source release.conf
LICENCE_API="${env_licence_api:-${TONEDOWN_LICENCE_API:-}}"
LICENCE_API="${LICENCE_API%/}"
LICENCE_PRODUCT="${env_licence_product:-${TONEDOWN_LICENCE_PRODUCT:-}}"
BUY_URL="${env_buy:-${TONEDOWN_BUY_URL:-}}"
FEED_URL="${env_feed:-$TONEDOWN_FEED_URL}"
DOWNLOAD_URL="${env_download:-$TONEDOWN_DOWNLOAD_URL}"
DOWNLOAD_URL="${DOWNLOAD_URL%/}"
NAME=ToneDown
if [ "${DEVELOPER_BUILD:-0}" = 1 ]; then
  LICENCE_API="" LICENCE_PRODUCT="" BUY_URL=""
  NAME=ToneDown-Developer
  UPDATES=$DIST/developer
  APP=build/release-developer/ToneDown.app
  if [ -n "$FEED_URL" ]; then
    DOWNLOAD_URL="$DOWNLOAD_URL/developer"
    FEED_URL="$DOWNLOAD_URL/appcast.xml"
  fi
fi
export TONEDOWN_SPARKLE_ACCOUNT="${env_account:-$TONEDOWN_SPARKLE_ACCOUNT}"

# 1. Developer ID certificate.
identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
if [ -n "${SIGN_IDENTITY:-}" ]; then
  IDENTITY=$(printf '%s\n' "$identities" | grep -F -- "$SIGN_IDENTITY" | awk -F'"' '{print $2; exit}' || true)
  case "$IDENTITY" in
  "Developer ID Application:"*) ;;
  "") fail "SIGN_IDENTITY=\"$SIGN_IDENTITY\" matches no valid signing identity in the keychain." ;;
  *) fail "SIGN_IDENTITY matches \"$IDENTITY\", which is not a Developer ID Application certificate." ;;
  esac
else
  IDENTITY=$(printf '%s\n' "$identities" | awk -F'"' '/"Developer ID Application:/ {print $2; exit}' || true)
  if [ -z "$IDENTITY" ]; then
    fail "no \"Developer ID Application\" certificate with its private key in the keychain."
    cat >&2 <<'EOF'
  The keychain has only these signing identities:
EOF
    printf '%s\n' "$identities" | sed 's/^/    /' >&2
    cat >&2 <<'EOF'
  To get one (the Account Holder of the Apple Developer team has to do this):
    1. Xcode > Settings > Accounts, select the team, Manage Certificates,
       then + > Developer ID Application. Xcode creates the key and installs
       the certificate in the login keychain.
       Or: Keychain Access > Certificate Assistant > Request a Certificate From
       a Certificate Authority (saved to disk), upload the request at
       developer.apple.com/account/resources/certificates (Developer ID >
       Developer ID Application, G2 Sub-CA), download it and double-click it.
    2. Check: security find-identity -v -p codesigning
       should list "Developer ID Application: <name> (<team id>)".
EOF
  fi
fi

# 2. Notary credentials.
if [ "${SKIP_NOTARIZE:-0}" != 1 ]; then
  if ! xcrun --find notarytool >/dev/null 2>&1 || ! xcrun --find stapler >/dev/null 2>&1; then
    fail "notarytool or stapler. Install Xcode or the Command Line Tools."
  elif [ -z "${NOTARY_PROFILE:-}" ]; then
    fail "NOTARY_PROFILE is not set. It names notarytool credentials saved in the keychain."
    cat >&2 <<'EOF'
  To save them once (needs an app-specific password from account.apple.com,
  Sign-In and Security > App-Specific Passwords):
    xcrun notarytool store-credentials tonedown \
      --apple-id <your Apple ID email> --team-id <team id>
  notarytool asks for the password and keeps it in the login keychain.
  Then run: NOTARY_PROFILE=tonedown scripts/release.sh
EOF
  elif ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    fail "notarytool can't use the keychain profile \"$NOTARY_PROFILE\" (not saved, wrong password, or no network)."
    echo "  Try: xcrun notarytool history --keychain-profile \"$NOTARY_PROFILE\" to see the error." >&2
  fi
fi


# 3. Updates: where they're hosted, and the key that signs them.
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Resources/Info.plist)
PUBLIC_KEY=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" Resources/Info.plist 2>/dev/null || true)
if [ -z "$FEED_URL" ] && [ -z "$DOWNLOAD_URL" ]; then
  if [ "${NO_UPDATES:-0}" != 1 ]; then
    fail "an update feed. TONEDOWN_FEED_URL and TONEDOWN_DOWNLOAD_URL in release.conf are empty."
    cat >&2 <<'EOF'
  Without them this copy could never update itself. Set both to https
  addresses once hosting is decided, or run with NO_UPDATES=1 to build a copy
  that doesn't check for updates.
EOF
  fi
else
  # Only https gets into a release, so a test feed on this Mac can't ship.
  case "$FEED_URL" in https://?*) ;; *) fail "TONEDOWN_FEED_URL must be an https address (it is \"$FEED_URL\")." ;; esac
  case "$DOWNLOAD_URL" in https://?*) ;; *) fail "TONEDOWN_DOWNLOAD_URL must be an https address (it is \"$DOWNLOAD_URL\")." ;; esac
  [ -x "$SPARKLE_BIN/generate_keys" ] || swift package resolve >/dev/null 2>&1 || true
  keychain_key=$("$SPARKLE_BIN/generate_keys" --account "$TONEDOWN_SPARKLE_ACCOUNT" -p 2>/dev/null || true)
  if [ -z "$keychain_key" ]; then
    fail "the Sparkle EdDSA private key in the login keychain (account \"$TONEDOWN_SPARKLE_ACCOUNT\")."
    cat >&2 <<EOF
  Restore it from its backup in Passwords (README, Releasing):
    $SPARKLE_BIN/generate_keys --account $TONEDOWN_SPARKLE_ACCOUNT -f <private key file>
EOF
  elif [ "$keychain_key" != "$PUBLIC_KEY" ]; then
    fail "the keychain's Sparkle key doesn't match SUPublicEDKey in Resources/Info.plist. Updates signed with it would be rejected."
  fi
  if [ -f "$UPDATES/appcast.xml" ]; then
    latest=$(grep -o '<sparkle:version>[0-9]*</sparkle:version>' "$UPDATES/appcast.xml" | grep -o '[0-9][0-9]*' | sort -n | tail -1 || true)
    if [ -n "$latest" ] && [ "$BUILD" -le "$latest" ]; then
      fail "a higher build number. $UPDATES/appcast.xml already has build $latest and Info.plist says $BUILD. Run scripts/bump-version.sh."
    fi
  fi
fi

# Licences (release.conf). Empty makes this release a developer build, without Family setup.
if [ -n "$LICENCE_API$LICENCE_PRODUCT$BUY_URL" ]; then
  case "$LICENCE_API" in https://?*) ;; *) fail "TONEDOWN_LICENCE_API must be an https address (it is \"$LICENCE_API\")." ;; esac
  [ -n "$LICENCE_PRODUCT" ] || fail "TONEDOWN_LICENCE_PRODUCT, the Dodo product ID licence keys belong to."
  case "$BUY_URL" in https://?*) ;; *) fail "TONEDOWN_BUY_URL must be an https address (it is \"$BUY_URL\")." ;; esac
  case "$LICENCE_API$BUY_URL" in
  *://test.*)
    if [ "${ALLOW_TEST_LICENCES:-0}" != 1 ]; then
      fail "live Dodo Payments settings. release.conf points at test mode, where only test purchases make keys."
      cat >&2 <<'EOF'
  Once the Dodo account is verified, create the ToneDown product in live mode and
  set TONEDOWN_LICENCE_API=https://live.dodopayments.com, its product ID and its
  checkout link in release.conf. For a test build, run with ALLOW_TEST_LICENCES=1.
EOF
    fi ;;
  esac
fi

if [ "$problems" -gt 0 ]; then
  echo "Release not started: $problems thing(s) missing, listed above." >&2
  exit 1
fi
echo "Version: $VERSION ($BUILD)"
echo "Signing identity: $IDENTITY"
if [ "${SKIP_NOTARIZE:-0}" = 1 ]; then echo "Notarization: skipped (SKIP_NOTARIZE=1)"; else echo "Notary profile: $NOTARY_PROFILE"; fi
if [ -n "$FEED_URL" ]; then
  echo "Update feed: $FEED_URL (zips from $DOWNLOAD_URL/, key account $TONEDOWN_SPARKLE_ACCOUNT)"
else
  echo "Update feed: none (NO_UPDATES=1). This copy will never check for updates."
fi
if [ -n "$LICENCE_API" ]; then
  echo "Licences: $LICENCE_API, product $LICENCE_PRODUCT"
else
  echo "Licences: none. This is the developer build, without Family setup."
fi
[ "$CHECK_ONLY" = 1 ] && { echo "Everything needed for a release is in place."; exit 0; }

# 4. Build and sign (driver, bridge, Sparkle, app; hardened runtime and secure
# timestamp). UPDATE_FEED_URL comes from release.conf here, never from outside.
SIGN_IDENTITY="$IDENTITY" APP_PATH="$APP" UPDATE_FEED_URL="$FEED_URL" \
  LICENCE_API="$LICENCE_API" LICENCE_PRODUCT="$LICENCE_PRODUCT" BUY_URL="$BUY_URL" ./scripts/build-app.sh

# 5. Check the signatures before uploading anything.
codesign --verify --deep --strict --verbose=2 "$APP"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
for code in "$APP" "$APP/Contents/MacOS/tonedown-bridge" "$APP/Contents/PlugIns/ToneDown.driver" \
  "$SPARKLE" "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app" \
  "$SPARKLE/Versions/B/XPCServices/Installer.xpc" "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"; do
  info=$(codesign -dvv "$code" 2>&1)
  grep -q "flags=.*runtime" <<<"$info" || { echo "error: $code is not signed with the hardened runtime." >&2; exit 1; }
  grep -q "^Timestamp=" <<<"$info" || { echo "error: $code has no secure timestamp." >&2; exit 1; }
  grep -q "^Authority=Developer ID Application" <<<"$info" || { echo "error: $code is not signed with Developer ID." >&2; exit 1; }
done
entitlements=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null || true)
if grep -q "get-task-allow" <<<"$entitlements"; then
  echo "error: the app has the get-task-allow entitlement; notarization would reject it." >&2
  exit 1
fi
built_feed=$(/usr/libexec/PlistBuddy -c "Print :SUFeedURL" "$APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$built_feed" != "$FEED_URL" ]; then
  echo "error: the app's SUFeedURL is \"$built_feed\", expected \"$FEED_URL\"." >&2
  exit 1
fi
built_licence=$(/usr/libexec/PlistBuddy -c "Print :TDLicenceAPI" "$APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$built_licence" != "$LICENCE_API" ]; then
  echo "error: the app's TDLicenceAPI is \"$built_licence\", expected \"$LICENCE_API\"." >&2
  exit 1
fi

mkdir -p "$DIST" "$UPDATES"
ZIP="$UPDATES/$NAME-$VERSION.zip"
DMG="$DIST/$NAME-$VERSION.dmg"

# Uploads a file to Apple's notary service and waits for the verdict.
notarize() {
  local file="$1" name result status id
  name=$(basename "$1")
  result="$DIST/notary-$VERSION-$BUILD-$name.json"
  echo "Submitting $name to the notary service (it can take half an hour)..."
  xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json >"$result" || true
  status=$(plutil -extract status raw -o - "$result" 2>/dev/null || echo unknown)
  id=$(plutil -extract id raw -o - "$result" 2>/dev/null || echo "")
  if [ "$status" != Accepted ]; then
    echo "Notarization of $name failed with status: $status" >&2
    cat "$result" >&2
    if [ -n "$id" ]; then
      xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" "$DIST/notary-log-$id.json" || true
      echo "Apple's log: $DIST/notary-log-$id.json" >&2
    fi
    exit 1
  fi
  echo "Notarized $name (submission $id)."
}

if [ "${SKIP_NOTARIZE:-0}" != 1 ]; then
  # 6. Notarize the app. Apple can't staple a zip, so upload one and staple the app.
  UPLOAD="$DIST/$NAME-$VERSION-$BUILD-upload.zip"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$UPLOAD"
  notarize "$UPLOAD"
  rm -f "$UPLOAD"
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl -a -vvv -t execute "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
fi

# 7. The update archive, made from the stapled app.
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
echo "Wrote $ZIP"

# 8. The disk image, with the stapled app inside, then notarized and stapled itself.
SIGN_IDENTITY="$IDENTITY" ./scripts/make-dmg.sh "$APP" "$DMG"
if [ "${SKIP_NOTARIZE:-0}" != 1 ]; then
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl -a -t open --context context:primary-signature -vv "$DMG"
fi

# 9. The appcast, with each zip signed by the EdDSA key in the keychain.
if [ -n "$FEED_URL" ]; then
  ./scripts/make-appcast.sh "$UPDATES" "$DOWNLOAD_URL"
fi

echo
if [ "${SKIP_NOTARIZE:-0}" = 1 ]; then
  echo "Built ToneDown $VERSION ($BUILD), Developer ID signed but NOT notarized: Gatekeeper blocks it on other Macs."
else
  echo "Built ToneDown $VERSION ($BUILD), notarized and stapled."
fi
echo "  Download for new users: $DMG"
if [ -n "$FEED_URL" ]; then
  echo "  Upload $ZIP to $DOWNLOAD_URL/"
  echo "  Upload $UPDATES/appcast.xml to $FEED_URL"
  echo "  Keep $UPDATES for the next release; generate_appcast builds on it."
else
  echo "  No update feed: this copy never checks for updates."
fi
