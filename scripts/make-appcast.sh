#!/bin/bash
# Writes or updates appcast.xml for a folder of update zips, with Sparkle's
# generate_appcast. It signs each new zip with the EdDSA private key in the
# login keychain (account TONEDOWN_SPARKLE_ACCOUNT, default "tonedown") and
# links it as <download URL>/<zip name>.
#
#   scripts/make-appcast.sh <updates folder> <download URL>
#
# Keep the folder between releases: generate_appcast reuses the appcast in it
# and keeps the last three versions. Release notes go in a file named like the
# zip, for example ToneDown-1.1.md. Every update is the full zip; no deltas.
set -euo pipefail
cd "$(dirname "$0")/.."

DIR="$1"
URL="${2%/}/"
ACCOUNT="${TONEDOWN_SPARKLE_ACCOUNT:-tonedown}"
BIN=.build/artifacts/sparkle/Sparkle/bin
[ -x "$BIN/generate_appcast" ] || swift package resolve >/dev/null
"$BIN/generate_appcast" --account "$ACCOUNT" --download-url-prefix "$URL" --maximum-deltas 0 \
  --embed-release-notes "$DIR"
echo "Wrote $DIR/appcast.xml"
