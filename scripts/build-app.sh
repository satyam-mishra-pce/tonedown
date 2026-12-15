#!/bin/bash
# Builds build/ToneDown.app (release) and signs it with the hardened runtime.
#   scripts/build-app.sh                                                # first "Apple Development" identity
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh   # for release (scripts/release.sh does this)
#   SIGN_IDENTITY=- scripts/build-app.sh                                # ad-hoc
#
# Optional settings, used by release.sh and test-update.sh:
#   APP_PATH          where to put the app (default build/ToneDown.app)
#   UPDATE_FEED_URL   Sparkle feed written to SUFeedURL. Without it the app
#                     has no feed and hides its update controls.
#   APP_VERSION, APP_BUILD, BUNDLE_ID
#                     override CFBundleShortVersionString, CFBundleVersion and
#                     CFBundleIdentifier in the built copy only
#   LICENCE_API, LICENCE_PRODUCT, BUY_URL
#                     the licence settings (release.conf). With them the copy
#                     is the paid download, locked until a key is entered.
#                     Without them it's a developer build: no licence, and no
#                     Family setup.
# The default keeps one identity across rebuilds, so macOS keeps the System
# Audio Recording permission (ad-hoc signatures change every build, which makes
# macOS ask again). Identity and codesign flags come from scripts/signing.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product ToneDown
swift build -c release --product tonedown-bridge
# The icon is a 3D render, checked in as it is. Its sources are outside this repo (README, "Icon and glyph sources").
[ -f Resources/AppIcon.icns ] || { echo "Resources/AppIcon.icns is missing. Restore it with: git checkout Resources/AppIcon.icns" >&2; exit 1; }
./scripts/build-driver.sh

APP="${APP_PATH:-build/ToneDown.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp .build/release/ToneDown "$APP/Contents/MacOS/ToneDown"
# Native messaging host for the browser extension (Settings > General > Web video registers it).
cp .build/release/tonedown-bridge "$APP/Contents/MacOS/tonedown-bridge"
# Sparkle, for updates. ditto keeps the framework's symlinks.
ditto .build/release/Sparkle.framework "$APP/Contents/Frameworks/Sparkle.framework"
cp Resources/Info.plist "$APP/Contents/Info.plist"
plist() { /usr/libexec/PlistBuddy -c "$1" "$APP/Contents/Info.plist"; }
[ -n "${APP_VERSION:-}" ] && plist "Set :CFBundleShortVersionString $APP_VERSION"
[ -n "${APP_BUILD:-}" ] && plist "Set :CFBundleVersion $APP_BUILD"
[ -n "${BUNDLE_ID:-}" ] && plist "Set :CFBundleIdentifier $BUNDLE_ID"
if [ -n "${UPDATE_FEED_URL:-}" ]; then
  plist "Add :SUFeedURL string $UPDATE_FEED_URL"
fi
if [ -n "${LICENCE_API:-}" ] && [ -n "${LICENCE_PRODUCT:-}" ]; then
  plist "Add :TDLicenceAPI string $LICENCE_API"
  plist "Add :TDLicenceProduct string $LICENCE_PRODUCT"
  [ -n "${BUY_URL:-}" ] && plist "Add :TDBuyURL string $BUY_URL"
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# The sync driver ships inside the app; Settings installs it into /Library/Audio/Plug-Ins/HAL.
# Contents/PlugIns is where codesign expects nested bundles (code in Resources isn't sealed as code).
mkdir -p "$APP/Contents/PlugIns"
cp -R build/ToneDown.driver "$APP/Contents/PlugIns/ToneDown.driver"

# Sign from the inside out: the driver, the bridge, Sparkle, then the app.
# No --deep: each piece gets its own flags, and only the app gets entitlements.
source scripts/signing.sh
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_NAME" "$APP/Contents/PlugIns/ToneDown.driver"
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_NAME" --identifier dev.tonedown.bridge "$APP/Contents/MacOS/tonedown-bridge"
# Sparkle's helpers before the framework, the way Sparkle documents it. The
# Downloader service keeps the entitlements Sparkle gave it.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_NAME" "$SPARKLE/XPCServices/Installer.xpc"
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_NAME" --preserve-metadata=entitlements "$SPARKLE/XPCServices/Downloader.xpc"
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_NAME" "$SPARKLE/Autoupdate"
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_NAME" "$SPARKLE/Updater.app"
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_NAME" "$APP/Contents/Frameworks/Sparkle.framework"
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_NAME" --entitlements Resources/ToneDown.entitlements "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP (signed with: $SIGN_NAME, $SIGN_KIND, hardened runtime)"
