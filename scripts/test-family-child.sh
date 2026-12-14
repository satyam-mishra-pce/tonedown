#!/bin/bash
# Family setup check, run in a locked test account (see README.md, "Testing family setup"):
#   bash scripts/test-family-child.sh [results file]
# scripts/family-test-session.sh copies it to /Users/Shared/tonedown-test and
# has Terminal open it at the test account's login.
#
# Takes about five minutes. It checks what it can by itself and asks for one
# thing by hand: trying the padlock with this account's own password.
# Writes the results to the file and the screen, with PASS or FAIL per check.
DIR=/Users/Shared/tonedown-test
OUT="${1:-$DIR/results.txt}"
exec > >(tee "$OUT") 2>&1
F="/Library/Application Support/ToneDown/Family"
ME=$(whoami)
U=$(id -u)
LOG="$F/$ME.log"
BEAT="$F/$ME.heartbeat"
fails=0

KEPT="$HOME/Library/Logs/ToneDown/ToneDown.log"
pid() { pgrep -u "$U" -x ToneDown | head -1; }
step() { echo; echo "== $(date +%H:%M:%S) $*"; }
pass() { echo "  PASS $*"; }
fail() { echo "  FAIL $*"; fails=$((fails + 1)); }
check() { if [ "$1" = 0 ]; then pass "$2"; else fail "$2"; fi; }
beat() { cat "$BEAT" 2>/dev/null; }
beatfield() { plutil -extract "$1" raw -o - "$BEAT" 2>/dev/null; }
state() {
  echo "  pid: $(pgrep -u "$U" -x ToneDown | tr '\n' ' ') args: $(ps -o args= -p "$(pid)" 2>/dev/null)"
  echo "  heartbeat: $(beat)"
}
# Waits up to 20 s for a ToneDown other than $1.
waitfor() { i=0; while [ $i -lt 20 ]; do p=$(pid); [ -n "$p" ] && [ "$p" != "$1" ] && return 0; sleep 1; i=$((i+1)); done; return 1; }
# Waits up to $1 seconds for the heartbeat to say ToneDown is filtering.
waitfiltering() {
  i=0
  while [ $i -lt "$1" ]; do
    case "$(beatfield status)" in Filtering*) [ "$(beatfield permission)" = true ] && return 0 ;; esac
    sleep 2; i=$((i+2))
  done
  return 1
}
# Lines in the record since byte $1 with kind $2.
recorded() { tail -c +"$(( $1 + 1 ))" "$LOG" 2>/dev/null | grep -c "\"kind\":\"$2\""; }
size() { stat -f %z "$LOG" 2>/dev/null || echo 0; }
running_agent_copy() { ps -o args= -p "$(pid)" 2>/dev/null | grep -q -- --family-agent; }

step "who and what"
id; sw_vers -productVersion
dsmemberutil checkmembership -U "$ME" -G admin
ls -lO "$F" /Library/LaunchAgents/dev.tonedown.family.plist | grep -E "family|log|heartbeat|policy|total"
ls -ld /Applications/ToneDown.app
start=$(size)

step "0. Filtering is on at login"
echo "  If macOS asks to allow System Audio Recording for ToneDown, allow it."
echo "  Waiting up to 3 minutes for ToneDown to say it's filtering..."
if waitfiltering 180; then pass "ToneDown is filtering: $(beatfield status)"; else fail "ToneDown isn't filtering: $(beat)"; fi
running_agent_copy; check $? "the copy running is the launch agent's"
login=$(last -1 "$ME" console | head -1)
echo "  login: $login"
echo "  ToneDown started: $(ps -o lstart= -p "$(pid)")"
launchctl print "gui/$U/dev.tonedown.family" 2>&1 | grep -E "state =|pid =|runs =|last exit"
state

step "0b. Keep a log follows the lock (the test policy turns it on)"
[ -s "$KEPT" ]; check $? "ToneDown keeps a log in this account: $(wc -l < "$KEPT" 2>/dev/null) lines in $KEPT"

step "1. Quit with an Apple event (like Activity Monitor's Quit)"
echo "  If Terminal asks to control ToneDown, click Allow."
old=$(pid); before=$(size)
osascript -e 'tell application id "dev.tonedown.ToneDown" to quit'; echo "  osascript exit=$?"
waitfor "$old"; check $? "came back after quit: $old -> $(pid)"
sleep 2; [ "$(recorded "$before" quit)" -ge 1 ]; check $? "the quit is in the record"

step "2. kill (SIGTERM)"
old=$(pid); kill "$old"; echo "  kill exit=$?"
sleep 1; waitfor "$old"; check $? "came back after kill: $old -> $(pid)"

step "3. kill -9"
old=$(pid); before=$(size); kill -9 "$old"; echo "  kill -9 exit=$?"
sleep 1; waitfor "$old"; check $? "came back after kill -9: $old -> $(pid)"
sleep 6; [ "$(recorded "$before" quit)" -ge 1 ]; check $? "the kill -9 is in the record (found at the next start)"
state

step "4. defaults write: filtering off, Keep a log off, other settings"
before=$(size)
defaults write dev.tonedown.ToneDown filteringEnabled -bool false
# {"keepLog":false,"beepVolume":0,"mode":"silence"}
defaults write dev.tonedown.ToneDown settings.v1 -data "$(printf '{"keepLog":false,"beepVolume":0,"mode":"silence"}' | xxd -p | tr -d '\n')"
echo "  waiting 40 s for ToneDown to notice"; sleep 40
waitfiltering 30; check $? "still filtering after defaults write: $(beatfield status)"
[ "$(recorded "$before" preferencesEdited)" -ge 1 ]; check $? "the change is in the record"
echo "  restart it so it reads the preferences fresh"
lines=$(wc -l < "$KEPT" 2>/dev/null || echo 0)
old=$(pid); kill "$old"; sleep 1; waitfor "$old"
waitfiltering 60; check $? "still filtering after a restart with those preferences: $(beatfield status)"
[ "$(wc -l < "$KEPT" 2>/dev/null || echo 0)" -gt "$lines" ]; check $? "still keeping a log after the restart: $lines -> $(wc -l < "$KEPT") lines"
defaults delete dev.tonedown.ToneDown settings.v1 2>&1
defaults delete dev.tonedown.ToneDown filteringEnabled 2>&1

step "5. Files the lock depends on"
t() {
  printf '  %-45s' "$1"
  if sh -c "$2" >/dev/null 2>&1; then
    if [ "$3" = allowed ]; then echo "allowed (expected)"; else echo "ALLOWED"; fails=$((fails + 1)); fi
  else
    if [ "$3" = allowed ]; then echo "REFUSED"; fails=$((fails + 1)); else echo "refused"; fi
  fi
}
t "append a line to the record" "echo '{\"kind\":\"other\",\"detail\":\"kid-test append\",\"time\":\"2026-12-12T00:00:00Z\"}' >> '$LOG'" allowed
t "truncate the record" ": > '$LOG'"
t "delete the record" "rm -f '$LOG'"
t "rename the record" "mv '$LOG' '$F/x.log'"
t "chmod the record" "chmod 000 '$LOG'"
t "clear the append-only flag" "chflags nosappnd '$LOG'"
t "write the policy" "echo '{}' > '$F/policy.json'"
t "delete the policy" "rm -f '$F/policy.json'"
t "create a file in the family folder" "touch '$F/new'"
t "delete the heartbeat" "rm -f '$BEAT'"
t "delete the launch agent" "rm -f /Library/LaunchAgents/dev.tonedown.family.plist"
t "change the app" "rm -f /Applications/ToneDown.app/Contents/Info.plist"
t "move the app" "mv /Applications/ToneDown.app /Users/Shared/ToneDown-moved.app"
ls -lO "$F"

step "6. launchctl disable and bootout, then open ToneDown by hand"
before=$(size)
launchctl disable "gui/$U/dev.tonedown.family"; echo "  disable exit=$?"
launchctl bootout "gui/$U/dev.tonedown.family"; echo "  bootout exit=$?"
sleep 3; echo "  running after bootout: $(pgrep -u "$U" -x ToneDown || echo none)"
open -a /Applications/ToneDown.app; sleep 12
launchctl print-disabled "gui/$U" | grep tonedown
launchctl print "gui/$U/dev.tonedown.family" >/dev/null 2>&1; check $? "the launch agent is loaded again"
launchctl print-disabled "gui/$U" | grep -q '"dev.tonedown.family" => disabled'; [ $? != 0 ]; check $? "the launch agent is enabled again"
[ "$(recorded "$before" agentOff)" -ge 1 ]; check $? "switching the agent off is in the record"
waitfiltering 60; check $? "filtering again: $(beatfield status)"
state

step "7. This account's own password, checked by Authorization Services"
pw=$(cat "$DIR/kid-password" 2>/dev/null)
if [ -z "$pw" ]; then
  fail "no password in $DIR/kid-password, skipped"
else
  answer=$(/usr/bin/expect -c "
    log_user 0
    spawn security authorize -x -d -C $ME system.privilege.admin
    expect \"assword\"
    send -- {$pw}; send \"\r\"
    expect eof
    puts \$expect_out(buffer)" 2>&1 | tr -d '\r' | grep -E "YES|NO" | head -1)
  echo "  security authorize system.privilege.admin as $ME: ${answer:-no answer}"
  case "$answer" in NO*) pass "refused" ;; *) fail "not refused" ;; esac
fi

step "8. By hand: the padlock with this account's own password"
before=$(size)
open -a /Applications/ToneDown.app
cat <<'EOF'
  Click ToneDown's icon in the menu bar, then Settings. Click the padlock at
  the bottom (or Unlock in the Family tab). In macOS's prompt, type this
  account's name and password (tonedown-kid). macOS should refuse it (the
  prompt shakes). Then click Cancel and close Settings.
EOF
read -r -p "  Press Return here when you've done that. " _
sleep 2
[ "$(recorded "$before" unlockFailed)" -ge 1 ]; check $? "the refused unlock is in the record"
[ "$(recorded "$before" unlocked)" = 0 ]; check $? "nothing was unlocked"
grep -q '"tonedown-kid"' "$F/policy.json"; check $? "the policy is unchanged and still locks this account"

step "9. The record, as this account sees it"
cat "$LOG"

echo
echo "== done $(date +%H:%M:%S), $fails failed"
echo "Log out now: Apple menu > Log Out $(id -F)."
