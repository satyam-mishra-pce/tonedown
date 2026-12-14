#!/bin/bash
# One live test of family setup with a throwaway standard account
# (README.md, "Testing family setup"). Run from the repository, in order:
#
#   scripts/family-test-session.sh prepare   # no password: installs build/ToneDown.app to /Applications
#   scripts/family-test-session.sh setup     # one administrator prompt: adds tonedown-kid and locks it
#   (log in as tonedown-kid; Terminal runs scripts/test-family-child.sh there; log out)
#   scripts/family-test-session.sh parent    # opens ToneDown here with a 90 second unlock, waits for you
#   scripts/family-test-session.sh cleanup   # one administrator prompt: removes the account and everything else
#
# Keeps what it needs between steps, and the evidence, in ~/.tonedown-family-test.
set -euo pipefail
cd "$(dirname "$0")/.."

KID=tonedown-kid
KID_PASSWORD=tonedown-kid-1
SHARED=/Users/Shared/tonedown-test
STATE="$HOME/.tonedown-family-test"
APP=/Applications/ToneDown.app
F="/Library/Application Support/ToneDown/Family"
DOMAIN=dev.tonedown.ToneDown
UNLOCK_SECONDS=90

say() { echo "== $*"; }
die() { echo "!! $*" >&2; exit 1; }
CLI="$PWD/.build/release/tonedown-cli"
build_cli() { [ -x "$CLI" ] || swift build -c release --product tonedown-cli >/dev/null; }

# Runs a shell script file as root behind macOS's administrator prompt.
as_root() {
  local file=$1 prompt=$2
  osascript -e "do shell script \"/bin/sh '$file' > '$file.out' 2>&1\" with administrator privileges with prompt \"$prompt\"" \
    || { cat "$file.out" 2>/dev/null; die "the root step didn't finish"; }
  cat "$file.out"
}

prepare() {
  [ -d build/ToneDown.app ] || die "build/ToneDown.app is missing; run make app"
  [ -e "$APP" ] && die "$APP already exists; this test doesn't replace an installed copy"
  id "$KID" >/dev/null 2>&1 && die "the account $KID already exists"
  build_cli
  pgrep -u "$(id -u)" -x ToneDown >/dev/null && die "ToneDown is running here; quit it first"
  mkdir -p "$STATE"; chmod 700 "$STATE"

  say "Saving your ToneDown preferences to restore them afterwards"
  if defaults export "$DOMAIN" "$STATE/preferences.plist" 2>/dev/null; then echo yes > "$STATE/had-preferences"; else echo no > "$STATE/had-preferences"; fi

  say "Installing build/ToneDown.app to $APP"
  ditto build/ToneDown.app "$APP"
  defaults read "$APP/Contents/Info.plist" CFBundleVersion

  say "Putting the child's test in $SHARED"
  mkdir -p "$SHARED"; chmod 1777 "$SHARED"
  cp scripts/test-family-child.sh "$SHARED/test-family-child.sh"
  printf '#!/bin/bash\nbash %s/test-family-child.sh\n' "$SHARED" > "$SHARED/test-family-child.command"
  chmod 755 "$SHARED/test-family-child.sh" "$SHARED/test-family-child.command"
  printf '%s' "$KID_PASSWORD" > "$SHARED/kid-password"; chmod 644 "$SHARED/kid-password"

  write_root_scripts
  date +%s > "$STATE/started"
  say "Ready. Next: scripts/family-test-session.sh setup"
}

# The root scripts for setup and cleanup. `setup` can run again over an earlier try.
write_root_scripts() {
  build_cli
  mkdir -p "$STATE"; chmod 700 "$STATE"
  say "Writing the root setup and cleanup scripts"
  local version build
  version=$(sw_vers -productVersion); build=$(sw_vers -buildVersion)
  {
    echo "set -e"
    # macOS picks the user ID (it may not honour one asked for), so everything
    # after this looks it up.
    echo "if ! id $KID >/dev/null 2>&1; then"
    echo "  sysadminctl -addUser $KID -fullName 'ToneDown Kid' -password '$KID_PASSWORD' -home /Users/$KID"
    echo "  createhomedir -c -u $KID >/dev/null"
    echo "  fresh=yes"
    echo "fi"
    echo "KUID=\$(id -u $KID)"
    echo "echo \"$KID has user ID \$KUID\""
    # Run again over an earlier try: log that session out and start family setup from nothing.
    echo "if [ -z \"\${fresh:-}\" ]; then"
    echo "  if who | grep -q '^$KID '; then pkill -KILL -u \$KUID -x loginwindow || true; fi"
    echo "  i=0; while who | grep -q '^$KID ' && [ \$i -lt 30 ]; do sleep 1; i=\$((i+1)); done"
    echo "  '$CLI' family-script remove --uid \$KUID | /bin/sh"
    echo "fi"
    echo "H=/Users/$KID; P=\$H/Library/Preferences"
    echo "mkdir -p \$H/Library/LaunchAgents \$P"
    # Skip the first-login setup screens, and ToneDown's welcome window.
    for key in DidSeeCloudSetup DidSeeSiriSetup DidSeePrivacy DidSeeScreenTime DidSeeAppearanceSetup DidSeeTouchIDSetup \
               DidSeeAccessibility DidSeeActivationLock DidSeeApplePaySetup DidSeeiCloudLoginForStorageServices \
               DidSeeTermsOfAddress DidSeeIntelligence DidSeeSyncSetup DidSeeSyncSetup2 DidSeeTrueTonePrivacy DidSeeWallpaperSetup; do
      echo "defaults write \$P/com.apple.SetupAssistant $key -bool true"
    done
    echo "defaults write \$P/com.apple.SetupAssistant LastSeenCloudProductVersion $version"
    echo "defaults write \$P/com.apple.SetupAssistant LastSeenBuddyBuildVersion $build"
    echo "defaults write \$P/com.apple.SetupAssistant LastPreLoginTasksPerformedVersion $version"
    echo "defaults write \$P/com.apple.SetupAssistant LastPreLoginTasksPerformedBuild $build"
    echo "defaults write \$P/$DOMAIN hasCompletedOnboarding -bool true"
    # Terminal opens the child's test at login.
    echo "cat > \$H/Library/LaunchAgents/dev.tonedown.kidtest.plist <<'PLIST'"
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>dev.tonedown.kidtest</string>
<key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-a</string><string>Terminal</string><string>$SHARED/test-family-child.command</string></array>
<key>RunAtLoad</key><true/>
<key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
PLIST
    echo "PLIST"
    # Only what this script wrote: a used home has folders even root can't chown.
    echo "chown \$KUID:staff \$H/Library/LaunchAgents \$H/Library/LaunchAgents/dev.tonedown.kidtest.plist \$P/com.apple.SetupAssistant.plist \$P/$DOMAIN.plist"
    echo "# Family setup's own lock script, from FamilyScripts.lock"
    echo "'$CLI' family-script lock --account $KID --uid \$KUID --by $(whoami) --keep-log > /tmp/tonedown-family-lock.sh"
    echo "/bin/sh /tmp/tonedown-family-lock.sh; rm -f /tmp/tonedown-family-lock.sh"
    echo "ls -ln '$F'"
    echo "echo locked"
  } > "$STATE/setup.sh"
  {
    echo "KUID=\$(id -u $KID)"
    # Log the test account out if it's still logged in.
    echo "pkill -KILL -u \$KUID -x loginwindow || true"
    echo "i=0; while pgrep -u \$KUID -x loginwindow >/dev/null && [ \$i -lt 30 ]; do sleep 1; i=\$((i+1)); done"
    echo "pkill -KILL -u \$KUID || true"
    echo "'$CLI' family-script remove --uid \$KUID | /bin/sh"
    echo "sysadminctl -deleteUser $KID"
    echo "rm -rf /Users/$KID"
    echo "rm -f /private/var/db/com.apple.xpc.launchd/disabled.\$KUID.plist"
    echo "echo removed"
  } > "$STATE/cleanup.sh"
}

setup() {
  [ -f "$STATE/setup.sh" ] || die "run prepare first"
  say "macOS asks for your password once"
  as_root "$STATE/setup.sh" "The ToneDown family test wants to add the test account tonedown-kid and lock ToneDown there."
  ls -lO "$F" /Library/LaunchAgents/dev.tonedown.family.plist
  dscl . -read "/Users/$KID" UniqueID RealName
  say "Next: switch to ToneDown Kid (password $KID_PASSWORD). Terminal opens there and runs the test."
}

parent() {
  pgrep -u "$(id -u)" -x ToneDown >/dev/null && die "ToneDown is already running here"
  who | grep -q "^$KID " && die "$KID is still logged in; log it out first"
  [ -f "$SHARED/results.txt" ] && cp "$SHARED/results.txt" "$STATE/child-results.txt"
  # Filtering off for this run, so your sound isn't touched; Settings opens on Family.
  defaults write "$DOMAIN" filteringEnabled -bool false
  defaults write "$DOMAIN" com_apple_SwiftUI_Settings_selectedTabIndex -int 4
  local policy_before
  policy_before=$(cat "$F/policy.json")
  echo "$policy_before" > "$STATE/policy-before.json"
  date +%s > "$STATE/parent-started"
  say "Opening ToneDown with a $UNLOCK_SECONDS second unlock"
  open --env "TONEDOWN_UNLOCK_SECONDS=$UNLOCK_SECONDS" -a "$APP"
  cat <<EOF
   In ToneDown's menu > Settings > Family:
   a. Unlock… and type your password. Check the notes from ToneDown Kid.
   b. Mark as Read, then Save and Lock…. Click Cancel in macOS's prompt (it stays unlocked).
   c. Save and Lock… again and type your password. It locks.
   d. Unlock… again and type your password. Click Use My Settings, then don't touch it
      for $UNLOCK_SECONDS seconds. It locks and says the changes were thrown away.
   e. Quit ToneDown from its menu.
EOF
  say "Waiting for ToneDown to quit"
  while pgrep -u "$(id -u)" -x ToneDown >/dev/null; do sleep 2; done
  cp "$F/policy.json" "$STATE/policy-after.json"
  log show --style compact --start "$(date -r "$(cat "$STATE/parent-started")" '+%Y-%m-%d %H:%M:%S')" \
    --predicate 'subsystem == "dev.tonedown" AND (category == "family" OR category == "privileged")' > "$STATE/parent-log.txt" 2>&1 || true
  restore_preferences
  grep -E "Unlocked|Unlock not|Locked again|Saved the family|Saving the family" "$STATE/parent-log.txt" || true
  say "Next: scripts/family-test-session.sh cleanup"
}

restore_preferences() {
  [ -f "$STATE/had-preferences" ] || return 0
  defaults delete "$DOMAIN" >/dev/null 2>&1 || true
  if [ "$(cat "$STATE/had-preferences")" = yes ]; then
    defaults import "$DOMAIN" "$STATE/preferences.plist"
  fi
}

cleanup() {
  [ -f "$STATE/cleanup.sh" ] || die "nothing to clean up"
  pgrep -u "$(id -u)" -x ToneDown >/dev/null && die "quit ToneDown first"
  # Keep the evidence before it goes.
  cp "$F/$KID.log" "$STATE/child-record.log" 2>/dev/null || true
  cp "$F/policy.json" "$STATE/policy-final.json" 2>/dev/null || true
  [ -f "$SHARED/results.txt" ] && cp "$SHARED/results.txt" "$STATE/child-results.txt"
  say "macOS asks for your password once"
  as_root "$STATE/cleanup.sh" "The ToneDown family test wants to delete the test account tonedown-kid and turn family setup off."
  rm -rf "$APP" "$SHARED"
  restore_preferences
  say "Checking"
  if id "$KID" >/dev/null 2>&1; then
    # sysadminctl can remove the home but fail on the record (error -14120) when run this way.
    echo "!! The account record is still there. Delete ToneDown Kid in System Settings > Users & Groups."
    open "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension" || true
  fi
  ls -d "/Users/$KID" "$APP" "$F" /Library/LaunchAgents/dev.tonedown.family.plist "$SHARED" 2>&1 | sed 's/^/  /'
  say "Done. The evidence is in $STATE"
}

case "${1:-}" in
  prepare) prepare ;;
  scripts) write_root_scripts ;;
  setup) setup ;;
  parent) parent ;;
  cleanup) cleanup ;;
  *) sed -n 2,11p "$0"; exit 1 ;;
esac
