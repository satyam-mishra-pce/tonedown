#!/bin/bash
# Renders the website's swear jar (scripts/site-jar.py) at its fullest and writes ../portfolio-nextjs/public/apps/tonedown/img/jar.webp.
# Needs Blender 4.5 or later, ImageMagick and cwebp. Blender is looked up in $BLENDER, then in the
# tonedown-icons folder beside this repository, then in /Applications. About 10 minutes on an M4.
set -euo pipefail
cd "$(dirname "$0")/.."
BLENDER="${BLENDER:-}"
for b in "$BLENDER" ../tonedown-icons/tools/blender/Blender.app/Contents/MacOS/Blender /Applications/Blender.app/Contents/MacOS/Blender; do
  if [ -n "$b" ] && [ -x "$b" ]; then BLENDER="$b"; break; fi
done
[ -x "$BLENDER" ] || { echo "Blender not found. Set BLENDER to its executable." >&2; exit 1; }
command -v magick >/dev/null && command -v cwebp >/dev/null || { echo "Needs ImageMagick (magick) and cwebp." >&2; exit 1; }

OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
SIZE=1100
"$BLENDER" -b --factory-startup -P scripts/site-jar.py -- --out "$OUT" --size "$SIZE" --samples "${SAMPLES:-300}" --states 4 >/dev/null

# The floor's reflection fades to pure black over the bottom 200 px, so the image has no edge on the page.
magick -size "${SIZE}x${SIZE}" xc:white \( -size "${SIZE}x200" gradient:white-black \) -geometry +0+$((SIZE - 200)) -composite "$OUT/fade.png"
magick "$OUT/jar-4.png" -alpha off -depth 8 "$OUT/fade.png" -compose multiply -composite "$OUT/jar-faded.png"
cwebp -quiet -q 84 -m 6 -sharp_yuv "$OUT/jar-faded.png" -o ../portfolio-nextjs/public/apps/tonedown/img/jar.webp
echo "Wrote ../portfolio-nextjs/public/apps/tonedown/img/jar.webp"
