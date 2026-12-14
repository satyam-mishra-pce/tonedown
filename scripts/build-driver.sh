#!/bin/bash
# Builds and signs build/ToneDown.driver, the Core Audio plug-in that lets video
# players keep the picture in sync with ToneDown's delayed sound.
#
#   scripts/build-driver.sh            build + sign
#   scripts/build-driver.sh --test     also run the in-process harness under ASan/UBSan
#   scripts/build-driver.sh --install  also install into /Library/Audio/Plug-Ins/HAL (asks for sudo)
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=build/ToneDown.driver
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"
cp Driver/Info.plist "$OUT/Contents/Info.plist"

CFLAGS=(-std=c11 -O2 -Wall -Wextra -Werror -fvisibility=hidden -mmacosx-version-min=14.2)
clang "${CFLAGS[@]}" -arch arm64 -arch x86_64 -bundle \
  -o "$OUT/Contents/MacOS/ToneDownDriver" Driver/ToneDownDriver.c \
  -framework CoreFoundation

source scripts/signing.sh
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_NAME" "$OUT"
echo "Built $OUT (signed with: $SIGN_NAME)"

for arg in "$@"; do
  case "$arg" in
  --test)
    # The harness loads a sanitized build of the same source.
    mkdir -p build/driver-test
    clang -std=c11 -g -O1 -Wall -Wextra -fsanitize=address,undefined -fno-omit-frame-pointer -bundle \
      -o build/driver-test/ToneDownDriver Driver/ToneDownDriver.c -framework CoreFoundation
    clang -std=c11 -g -O1 -Wall -Wextra -fsanitize=address,undefined -fno-omit-frame-pointer \
      -o build/driver-test/harness Driver/harness.c -framework CoreFoundation
    build/driver-test/harness build/driver-test/ToneDownDriver
    ;;
  --install)
    # Stage outside protected folders (Desktop, Documents): root may not read them.
    STAGE=$(mktemp -d)
    cp -R "$OUT" "$STAGE/"
    sudo rm -rf /Library/Audio/Plug-Ins/HAL/ToneDown.driver
    sudo cp -R "$STAGE/ToneDown.driver" /Library/Audio/Plug-Ins/HAL/
    sudo chown -R root:wheel /Library/Audio/Plug-Ins/HAL/ToneDown.driver
    rm -rf "$STAGE"
    sudo killall coreaudiod
    echo "Installed. Core Audio restarted."
    ;;
  esac
done
