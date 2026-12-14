#!/bin/bash
# Opens a throwaway Chrome for Testing profile with the ToneDown extension
# loaded and its native host registered, for working on the browser path
# without touching your everyday browser.
#
#   scripts/browser-dev.sh [url]
#
# Run ToneDown (or `tonedown-cli serve --verbose`) first. The profile lives in
# /tmp/tonedown-browser-profile; DevTools Protocol listens on port 9333.
# Install Chrome for Testing with `npx @puppeteer/browsers install chrome@stable`
# or point CHROME at any Chromium build that still accepts --load-extension.
set -euo pipefail
cd "$(dirname "$0")/.."

URL="${1:-https://www.youtube.com/}"
PROFILE=/tmp/tonedown-browser-profile
if [ -z "${CHROME:-}" ]; then
  CHROME=$(find "$HOME/.agent-browser/browsers" "$HOME/Library/Caches/ms-playwright" "$HOME/.cache/puppeteer" \
             -name "Google Chrome for Testing" -type f -perm -u+x 2>/dev/null | sort | tail -1 || true)
fi
[ -x "${CHROME:-}" ] || { echo "Chrome for Testing not found; set CHROME=/path/to/binary"; exit 1; }

swift build --product tonedown-bridge >/dev/null
BRIDGE="$(pwd)/.build/debug/tonedown-bridge" ./scripts/install-browser-host.sh --profile-dir "$PROFILE"

exec "$CHROME" --user-data-dir="$PROFILE" --load-extension="$(pwd)/Extension" --remote-debugging-port=9333 \
  --no-first-run --no-default-browser-check "$URL"
