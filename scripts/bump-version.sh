#!/bin/bash
# Raises the build number (CFBundleVersion) in Resources/Info.plist by one, and
# sets the version people see (CFBundleShortVersionString) when given one.
#
#   scripts/bump-version.sh 1.1   # version 1.1, next build number
#   scripts/bump-version.sh       # same version, next build number
#
# Sparkle decides what is newer by the build number, so every release needs a
# higher one than the last.
set -euo pipefail
cd "$(dirname "$0")/.."

PLIST=Resources/Info.plist
old_version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")
old_build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")
case "$old_build" in
'' | *[!0-9]*) echo "error: CFBundleVersion is \"$old_build\", not a whole number." >&2; exit 1 ;;
esac

version="${1:-$old_version}"
if ! [[ "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  echo "error: \"$version\" isn't a version like 1.1 or 1.1.2." >&2
  exit 1
fi
build=$((old_build + 1))

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$PLIST"
echo "Version $old_version ($old_build) -> $version ($build)"
