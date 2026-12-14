#!/bin/bash
# Checks the whole Sparkle update path on this Mac, without a server online:
#   1. builds an older (1.0, build 1) and a newer (1.1, build 2) ToneDown,
#      signed with Developer ID but not notarized, with a test bundle ID and a
#      feed on 127.0.0.1;
#   2. signs the newer zip and writes the appcast with make-appcast.sh;
#   3. serves both with python3 -m http.server on 127.0.0.1;
#   4. runs the older copy from a temporary folder with --update-test, so it
#      finds the update, checks its EdDSA signature, installs it and relaunches;
#   5. does it again with an appcast whose signature doesn't match the zip,
#      which Sparkle must refuse.
#
#   scripts/test-update.sh
#
# The test copies use the bundle ID dev.tonedown.ToneDown.updatetest, so they
# share no settings or permissions with a real ToneDown, and they never go to
# dist/. The feed is set through build-app.sh's UPDATE_FEED_URL; release.sh
# sets that itself and accepts only https, so this feed can't reach a release.
set -euo pipefail
cd "$(dirname "$0")/.."

TEST_ID=dev.tonedown.ToneDown.updatetest
PORT="${PORT:-8765}"
FEED="http://127.0.0.1:$PORT/appcast.xml"
BIN=.build/artifacts/sparkle/Sparkle/bin
ACCOUNT="${TONEDOWN_SPARKLE_ACCOUNT:-tonedown}"
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/"Developer ID Application:/ {print $2; exit}')}"
[ -n "$IDENTITY" ] || { echo "error: no Developer ID Application identity in the keychain." >&2; exit 1; }

WORK=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/tonedown-update-test.XXXXXX")" && pwd -P)
SERVER=""
cleanup() {
  if [ -n "$SERVER" ]; then kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; fi
  pkill -f "$WORK/run/ToneDown.app/Contents/MacOS/ToneDown" 2>/dev/null || true
  defaults delete "$TEST_ID" >/dev/null 2>&1 || true
  rm -rf "$HOME/Library/Caches/$TEST_ID" "$HOME/Library/HTTPStorages/$TEST_ID"
}
trap cleanup EXIT
step() { printf '\n== %s\n' "$1"; }
version_of() { /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" -c "Print :CFBundleVersion" "$1/Contents/Info.plist" | paste -sd ' ' -; }

step "Building the older and the newer copy (signed with $IDENTITY)"
for spec in "old 1.0 1" "new 1.1 2"; do
  read -r name version build <<<"$spec"
  SIGN_IDENTITY="$IDENTITY" APP_PATH="$WORK/$name/ToneDown.app" APP_VERSION="$version" APP_BUILD="$build" \
    BUNDLE_ID="$TEST_ID" UPDATE_FEED_URL="$FEED" ./scripts/build-app.sh | tail -1
done
mkdir -p "$WORK/updates"
ditto -c -k --sequesterRsrc --keepParent "$WORK/new/ToneDown.app" "$WORK/updates/ToneDown-1.1.zip"
echo "Version 1.1 adds nothing; it only has to be newer." >"$WORK/updates/ToneDown-1.1.md"

step "Writing the appcast (EdDSA signature from the keychain, account $ACCOUNT)"
./scripts/make-appcast.sh "$WORK/updates" "http://127.0.0.1:$PORT"
signature=$(grep -o 'sparkle:edSignature="[^"]*"' "$WORK/updates/appcast.xml" | head -1 | cut -d'"' -f2)
"$BIN/sign_update" --account "$ACCOUNT" --verify "$WORK/updates/ToneDown-1.1.zip" "$signature" &&
  echo "sign_update --verify: the appcast's signature matches ToneDown-1.1.zip"
cp "$WORK/updates/appcast.xml" "$WORK/appcast-good.xml"

step "Serving $WORK/updates on 127.0.0.1:$PORT"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/updates" >"$WORK/server.log" 2>&1 &
SERVER=$!
for _ in $(seq 50); do curl -fs "$FEED" >/dev/null && break; sleep 0.1; done
curl -fsS "$FEED" >/dev/null

# Runs the older copy and waits until it relaunches as the newer one, or gives up.
run_old() {
  local report="$1" expect="$2"
  pkill -f "$WORK/run/ToneDown.app/Contents/MacOS/ToneDown" 2>/dev/null || true
  defaults delete "$TEST_ID" >/dev/null 2>&1 || true
  # Skip the welcome window. Filtering stays off, so the test copy never touches audio.
  defaults write "$TEST_ID" hasCompletedOnboarding -bool true
  rm -rf "$WORK/run" "$HOME/Library/Caches/$TEST_ID"
  mkdir -p "$WORK/run"
  ditto "$WORK/old/ToneDown.app" "$WORK/run/ToneDown.app"
  echo "Installed copy: $(version_of "$WORK/run/ToneDown.app") at $WORK/run/ToneDown.app"
  open -n -g "$WORK/run/ToneDown.app" --args --update-test "$report"
  for _ in $(seq 120); do
    sleep 1
    grep -q "$expect" "$report" 2>/dev/null && break
  done
  sleep 4
  echo "--- what the older copy reported ($report)"
  cat "$report" 2>/dev/null || echo "(no report)"
  echo "---"
}

step "Update with a good signature"
run_old "$WORK/report-good.txt" "relaunching"
for _ in $(seq 30); do
  pid=$(pgrep -f "$WORK/run/ToneDown.app/Contents/MacOS/ToneDown" || true)
  [ -n "$pid" ] && [ "$(version_of "$WORK/run/ToneDown.app")" = "1.1 2" ] && break
  sleep 1
done
echo "Copy on disk now: $(version_of "$WORK/run/ToneDown.app")"
ps -o pid=,lstart=,command= -p "${pid:-0}" || echo "No ToneDown running from $WORK/run"
if [ -n "${pid:-}" ]; then
  echo "What the relaunched copy logged:"
  log show --last 2m --style compact --predicate "processID == $pid AND subsystem == \"dev.tonedown\"" 2>/dev/null |
    grep -F "for updates" | tail -1 || true
fi
codesign --verify --deep --strict "$WORK/run/ToneDown.app" && echo "Signature of the updated copy: valid"
codesign -dvv "$WORK/run/ToneDown.app" 2>&1 | grep -E "^(Identifier|Authority=Developer ID Application)"
good_ok=0
grep -q "relaunching" "$WORK/report-good.txt" && [ "$(version_of "$WORK/run/ToneDown.app")" = "1.1 2" ] && [ -n "${pid:-}" ] && good_ok=1

step "Update with a bad signature (the zip is swapped after the appcast was signed)"
# Same app with one extra file, so the zip no longer matches its signature.
cp "$WORK/updates/ToneDown-1.1.zip" "$WORK/ToneDown-1.1-good.zip"
ditto "$WORK/new/ToneDown.app" "$WORK/tampered/ToneDown.app"
echo "not from ToneDown" >"$WORK/tampered/ToneDown.app/Contents/Resources/extra.txt"
rm -f "$WORK/updates/ToneDown-1.1.zip"
ditto -c -k --sequesterRsrc --keepParent "$WORK/tampered/ToneDown.app" "$WORK/updates/ToneDown-1.1.zip"
if "$BIN/sign_update" --account "$ACCOUNT" --verify "$WORK/updates/ToneDown-1.1.zip" "$signature" 2>/dev/null; then
  echo "error: the swapped zip still matches the signature" >&2; exit 1
fi
echo "sign_update --verify: the appcast's signature does not match the swapped zip"
run_old "$WORK/report-bad.txt" "cycle finished"
echo "Copy on disk now: $(version_of "$WORK/run/ToneDown.app")"
bad_ok=0
[ "$(version_of "$WORK/run/ToneDown.app")" = "1.0 1" ] && ! grep -q "relaunching" "$WORK/report-bad.txt" && bad_ok=1

step "Result"
echo "Good signature: $([ $good_ok = 1 ] && echo "updated to 1.1 (2) and relaunched" || echo FAILED)"
echo "Bad signature:  $([ $bad_ok = 1 ] && echo "refused, still 1.0 (1)" || echo FAILED)"
echo "Files kept in $WORK"
[ $good_ok = 1 ] && [ $bad_ok = 1 ]
