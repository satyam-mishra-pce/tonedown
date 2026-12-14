#!/bin/bash
# Makes the disk image people download: ToneDown.app next to a link to
# /Applications, so installing is a drag. The window has a background with an
# arrow between the two, fixed icon positions and no toolbar or sidebar; the
# volume has ToneDown's icon. dmgbuild writes the window layout, so nothing
# scripts Finder. Signs the image when SIGN_IDENTITY is set (release.sh passes
# its Developer ID identity).
#
#   scripts/make-dmg.sh <app> <dmg>
set -euo pipefail

APP="$1"
DMG="$2"
[ -d "$APP" ] || { echo "error: no app at $APP" >&2; exit 1; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# dmgbuild, pinned by hash, in its own virtual environment. Made again when
# the requirements change.
VENV="$ROOT/.build/dmgbuild"
REQUIREMENTS="$ROOT/scripts/dmg-requirements.txt"
if ! cmp -s "$REQUIREMENTS" "$VENV/requirements.txt" 2>/dev/null; then
  rm -rf "$VENV"
  python3 -m venv "$VENV"
  "$VENV/bin/pip" install --quiet --disable-pip-version-check --require-hashes -r "$REQUIREMENTS"
  cp "$REQUIREMENTS" "$VENV/requirements.txt"
fi

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/tonedown-dmg.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
swift "$ROOT/scripts/dmg-background.swift" "$STAGE"
# The volume icon without its 1024-pixel size, which Finder never shows for a
# disk and which is most of the file.
iconutil -c iconset "$ROOT/Resources/AppIcon.icns" -o "$STAGE/volume.iconset"
rm -f "$STAGE/volume.iconset/icon_512x512@2x.png"
iconutil -c icns "$STAGE/volume.iconset" -o "$STAGE/volume.icns"

# dmgbuild makes an uncompressed image; hdiutil compresses it at zlib level 9,
# which dmgbuild no longer offers.
"$VENV/bin/dmgbuild" -s "$ROOT/scripts/dmg-settings.py" \
  -D app="$APP" -D background="$STAGE/background.png" -D icon="$STAGE/volume.icns" \
  ToneDown "$STAGE/ToneDown.dmg" >/dev/null
rm -f "$DMG"
mkdir -p "$(dirname "$DMG")"
hdiutil convert -quiet "$STAGE/ToneDown.dmg" -format UDZO -imagekey zlib-level=9 -o "$DMG"

if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
  codesign --verify --strict "$DMG"
fi
echo "Wrote $DMG"
