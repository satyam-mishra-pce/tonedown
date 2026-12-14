#!/bin/bash
# Registers ToneDown's native messaging host (dev.tonedown.bridge) with the
# Chromium-based browsers on this Mac, so the ToneDown extension can reach the app.
#
#   scripts/install-browser-host.sh                      # every installed browser
#   scripts/install-browser-host.sh --profile-dir DIR    # one --user-data-dir (testing)
#   scripts/install-browser-host.sh --remove             # unregister everywhere
#   BRIDGE=/path/to/tonedown-bridge scripts/install-browser-host.sh
set -euo pipefail
cd "$(dirname "$0")/.."

NAME=dev.tonedown.bridge
EXTENSION_ID=abcdacdkaplfnmmmibmoedljgpklcipd
PROFILE_DIR=""
REMOVE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --profile-dir) PROFILE_DIR="$2"; shift 2 ;;
    --remove) REMOVE=1; shift ;;
    *) echo "unknown option $1"; exit 1 ;;
  esac
done

if [ -z "${BRIDGE:-}" ]; then
  if [ -x build/ToneDown.app/Contents/MacOS/tonedown-bridge ]; then
    BRIDGE="$(pwd)/build/ToneDown.app/Contents/MacOS/tonedown-bridge"
  else
    swift build --product tonedown-bridge >/dev/null
    BRIDGE="$(pwd)/.build/debug/tonedown-bridge"
  fi
fi

SUPPORT="$HOME/Library/Application Support"
if [ -n "$PROFILE_DIR" ]; then
  TARGETS=("$PROFILE_DIR")
else
  TARGETS=()
  for dir in "Google/Chrome" "Google/Chrome Beta" "Google/Chrome Canary" "Google/Chrome for Testing" "Chromium" \
             "BraveSoftware/Brave-Browser" "Microsoft Edge" "Arc/User Data" "Vivaldi"; do
    [ -d "$SUPPORT/$dir" ] && TARGETS+=("$SUPPORT/$dir")
  done
fi

for target in "${TARGETS[@]}"; do
  file="$target/NativeMessagingHosts/$NAME.json"
  if [ "$REMOVE" = 1 ]; then
    rm -f "$file" && echo "Removed $file"
    continue
  fi
  mkdir -p "$target/NativeMessagingHosts"
  cat > "$file" <<EOF
{
  "name": "$NAME",
  "description": "ToneDown bleeps swearing in web video before it plays",
  "path": "$BRIDGE",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://$EXTENSION_ID/"]
}
EOF
  echo "Registered for $(basename "$target"): $file"
done
