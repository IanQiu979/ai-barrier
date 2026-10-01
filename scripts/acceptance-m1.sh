#!/bin/bash
# M1 acceptance: proves the root install mode on this Mac, inside a throwaway harness.
#
#   scripts/acceptance-m1.sh [--real-cursor] [--keep]
#
# Run it as yourself; it calls sudo (it prompts once, then relies on sudo's credential cache).
# It installs a *scratch* daemon (launchd label dev.ai-barrier.watch.harness) whose binary,
# config, plist and state live under a root-owned scratch root (--system-root), protecting a
# scratch folder with a scratch config that knows exactly one tool: a copy of /usr/bin/tail named
# `cursor`. Nothing under /Library, /etc or /var/db is touched and the daemon is removed on exit
# (trap), even on failure. --real-cursor also opens the real Cursor on the scratch file (alert
# mode only; refused if Cursor is already running so we never quit yours).
#
# `--system-root` exists only in DEBUG builds — a release binary does not know the flag and would
# install the REAL daemon — so this builds and installs the debug CLI and refuses, before the first
# sudo, a binary without it (scripts/check-proof-hooks.sh). Its proof (and step 5's CPU numbers) is
# therefore about a debug binary, not the shipped one.
#
# What it proves, in order (the M1 acceptance bar):
#   1. doctor passes: every piece root-owned, daemon running as root
#   2. as your user, `launchctl bootout` and `kill` on the daemon both fail
#   3. a real read by a tool process shows up as `access tool=cursor path=…/notes.txt`
#   4. in block mode the lock hands the folder to root: `chmod 755` fails, and it is restored on exit
#   5. fs_usage / daemon CPU at idle and after activity (spike (b) evidence)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REAL=0; KEEP=0
for a in "$@"; do case "$a" in --real-cursor) REAL=1;; --keep) KEEP=1;; *) echo "usage: $0 [--real-cursor] [--keep]"; exit 2;; esac; done
[ "$(id -u)" -eq 0 ] && { echo "run this as your own user; it calls sudo itself"; exit 2; }
ME="$(id -un)"; MYUID="$(id -u)"

PASS=0; FAIL=0
say()  { printf '\n\033[1m%s\033[0m\n' "$*"; }
ok()   { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$*"; }
check(){ if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
events(){ [ -f "$EVENTS" ] && python3 -c '
import json,sys
for l in open(sys.argv[1]):
    try: e=json.loads(l)
    except Exception: continue
    s="[%s] %s"%(e["time"],e["kind"])
    for k in ("tool","path","pid"):
        if e.get(k) is not None: s+=" %s=%s"%(k,e[k])
    print(s+" "+e["detail"])' "$EVENTS"; }
wait_for(){ # wait_for <seconds> <description> <command...>
  local n=$(( $1 * 10 )); local what="$2"; shift 2
  while [ $n -gt 0 ]; do "$@" && { ok "$what"; return 0; }; sleep 0.1; n=$((n-1)); done
  bad "$what (timed out)"; return 1
}

say "Building"
(cd "$ROOT" && swift build --product ai-barrier 2>&1 | tail -1) || exit 1
"$ROOT/scripts/check-proof-hooks.sh" --present "$ROOT/.build/debug/ai-barrier" system-root system-root-flag >/dev/null 2>&1 || {
  echo "$ROOT/.build/debug/ai-barrier has no --system-root harness and would install the real daemon; it must be a debug build"; exit 2; }
SCRATCH="$(mktemp -d /private/tmp/ai-barrier-m1.XXXXXX)"
chmod 755 "$SCRATCH"
FOLDER="$SCRATCH/protected"; CFG="$SCRATCH/config.json"; HOME_DIR="$SCRATCH/home"
mkdir -p "$FOLDER" "$HOME_DIR" "$SCRATCH/bin"
cp "$ROOT/.build/debug/ai-barrier" "$SCRATCH/bin/ai-barrier"
cp /usr/bin/tail "$SCRATCH/bin/cursor"          # a process whose name is "cursor" and that really reads
echo "TOP SECRET 42" > "$FOLDER/notes.txt"
export AI_BARRIER_CONFIG="$CFG" AI_BARRIER_HOME="$HOME_DIR"
B="$SCRATCH/bin/ai-barrier"

say "Scratch root (root-owned, so launchd sees a clean ownership chain)"
SYSROOT="$(sudo mktemp -d /private/var/tmp/ai-barrier-m1-sys.XXXXXX)" || exit 1
sudo chmod 755 "$SYSROOT"
export AI_BARRIER_SYSTEM_ROOT="$SYSROOT"
LABEL="dev.ai-barrier.watch.harness"
EVENTS="$SYSROOT/var/db/ai-barrier/events.log"
echo "  scratch=$SCRATCH"; echo "  sysroot=$SYSROOT"

FAKE_PID=""
cleanup() {
  set +e
  [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null
  say "Cleanup: uninstalling the harness daemon"
  sudo "$B" uninstall --system --system-root "$SYSROOT" --user "$ME"
  if launchctl print "system/$LABEL" >/dev/null 2>&1; then bad "harness daemon still loaded after uninstall"; else ok "harness daemon gone from the system domain"; fi
  if launchctl print "gui/$MYUID/dev.ai-barrier.notify.harness" >/dev/null 2>&1; then bad "harness notify agent still loaded"; else ok "harness notify agent gone"; fi
  if launchctl print "gui/$MYUID/dev.ai-barrier.vault.harness" >/dev/null 2>&1; then bad "harness vault agent still loaded"; else ok "harness vault agent gone"; fi
  [ -d "$FOLDER" ] && echo "  folder after: owner $(stat -f %Su "$FOLDER") mode $(stat -f %Lp "$FOLDER")"
  if [ $KEEP -eq 1 ]; then echo "  kept $SCRATCH and $SYSROOT"; else sudo rm -rf "$SYSROOT"; rm -rf "$SCRATCH"; fi
  say "Result: $PASS passed, $FAIL failed"
  [ $FAIL -eq 0 ] && exit 0 || exit 1
}
trap cleanup EXIT

write_config() { # write_config <mode> [appPath]
  local app=""; [ -n "${2:-}" ] && app=", \"appPath\": \"$2\""
  cat > "$CFG" <<JSON
{"protectedFolder": "$FOLDER",
 "watcher": {"notify": true, "accessCooldownSec": 0, "blockAction": "lock"},
 "tools": [{"id": "cursor", "name": "Cursor", "mode": "$1", "executables": ["cursor"]$app}]}
JSON
}

say "1. Install (alert mode config: attribution only, no lock)"
APP=""; [ $REAL -eq 1 ] && APP="/Applications/Cursor.app"
write_config alert "$APP"
sudo "$B" install --system --system-root "$SYSROOT" --config "$CFG" --user "$ME" || { bad "install --system"; exit 1; }
ok "install --system"
"$B" doctor --system-root "$SYSROOT" --config "$CFG"; check $? "doctor exits 0"
DPID="$(launchctl print "system/$LABEL" 2>/dev/null | awk '/^\tpid = /{print $3}')"
[ -n "$DPID" ] && ok "daemon running as $(ps -o user= -p "$DPID") pid $DPID" || bad "daemon has no pid"
wait_for 5 "events.log exists and is readable by $ME" test -r "$EVENTS"
[ "$(stat -f %u "$EVENTS" 2>/dev/null)" = 0 ] && ok "events.log is root-owned" || bad "events.log owner is $(stat -f %Su "$EVENTS" 2>/dev/null)"

say "2. Same-user tamper attempts on the daemon"
OUT="$(launchctl bootout "system/$LABEL" 2>&1)"; RC=$?
[ $RC -ne 0 ] && echo "$OUT" | grep -q "not permitted" && ok "launchctl bootout as $ME fails: $OUT" || bad "bootout as $ME: rc=$RC $OUT"
OUT="$(kill -TERM "$DPID" 2>&1)"; RC=$?
[ $RC -ne 0 ] && ok "kill -TERM $DPID as $ME fails: ${OUT#*: }" || bad "kill as $ME succeeded?!"
OUT="$(launchctl kill SIGTERM "system/$LABEL" 2>&1)"; RC=$?
[ $RC -ne 0 ] && ok "launchctl kill as $ME fails: $OUT" || bad "launchctl kill as $ME: rc=$RC"
sleep 0.5; kill -0 "$DPID" 2>/dev/null && ok "daemon pid $DPID still alive" || bad "daemon died"
OUT="$(echo tamper 2>&1 >> "$SYSROOT/etc/ai-barrier/config.json")"; RC=$?
[ $RC -ne 0 ] && ok "editing the daemon's config as $ME fails" || bad "config was writable"
OUT="$(echo tamper 2>&1 > "$SYSROOT/Library/PrivilegedHelperTools/ai-barrier")"; RC=$?
[ $RC -ne 0 ] && ok "replacing the daemon's binary as $ME fails" || bad "binary was writable"

say "3. Attribution: a real read by a tool process"
sleep 2                                  # let fs_usage settle
"$SCRATCH/bin/cursor" -f "$FOLDER/notes.txt" >/dev/null 2>&1 & FAKE_PID=$!
wait_for 10 "tool-started for cursor (pid $FAKE_PID)" grep -q '"kind":"tool-started".*"tool":"cursor"' "$EVENTS"
wait_for 10 "access tool=cursor path=…/notes.txt logged" sh -c "grep '\"kind\":\"access\"' '$EVENTS' | grep -q '\"tool\":\"cursor\".*notes.txt\\|notes.txt.*\"tool\":\"cursor\"'"
grep '"kind":"access"' "$EVENTS" | head -3 | sed 's/^/     /'
kill "$FAKE_PID" 2>/dev/null; wait "$FAKE_PID" 2>/dev/null; FAKE_PID=""
wait_for 5 "tool-stopped for cursor" grep -q '"kind":"tool-stopped".*"tool":"cursor"' "$EVENTS"
if [ $REAL -eq 1 ]; then
  if pgrep -qx Cursor; then echo "  Cursor is already running; skipping the real-Cursor read so we never quit yours"; else
    open -a Cursor "$FOLDER/notes.txt"
    wait_for 30 "real Cursor read of notes.txt attributed" sh -c "grep '\"kind\":\"access\"' '$EVENTS' | grep -v '\"pid\":$FAKE_PID,' | grep -q 'Cursor.app\\|Cursor read notes.txt'"
    echo "  fs_usage during Cursor: $(ps -o %cpu=,rss= -p "$(pgrep -f 'fs_usage -w -e' | head -1)" 2>/dev/null)"
    osascript -e 'tell application "Cursor" to quit' >/dev/null 2>&1; sleep 2
  fi
fi

say "4. Lock hardening (block mode config; the lock hands the folder to root)"
write_config block "$APP"
sudo "$B" install --system --system-root "$SYSROOT" --config "$CFG" --user "$ME" >/dev/null || bad "re-install with block config"
DPID="$(launchctl print "system/$LABEL" 2>/dev/null | awk '/^\tpid = /{print $3}')"
[ -n "$DPID" ] && ok "daemon restarted (pid $DPID)" || bad "daemon not running after re-install"
"$SCRATCH/bin/cursor" -f /dev/null >/dev/null 2>&1 & FAKE_PID=$!
wait_for 10 "folder locked: mode 000" sh -c "[ \"\$(stat -f %Lp '$FOLDER')\" = 0 ]"
[ "$(stat -f %u "$FOLDER")" = 0 ] && ok "folder owned by root while locked" || bad "folder owner is $(stat -f %Su "$FOLDER"), not root"
OUT="$(chmod 755 "$FOLDER" 2>&1)"; RC=$?
[ $RC -ne 0 ] && [ "$(stat -f %Lp "$FOLDER")" = 0 ] && ok "chmod 755 as $ME fails (${OUT#*: }) and mode stays 000" || bad "chmod 755 as $ME: rc=$RC mode=$(stat -f %Lp "$FOLDER")"
cat "$FOLDER/notes.txt" >/dev/null 2>&1 && bad "$ME could still read notes.txt" || ok "notes.txt unreadable while locked"
kill "$FAKE_PID" 2>/dev/null; wait "$FAKE_PID" 2>/dev/null; FAKE_PID=""
wait_for 10 "folder restored: mode 755" sh -c "[ \"\$(stat -f %Lp '$FOLDER')\" = 755 ]"
[ "$(stat -f %u "$FOLDER")" = "$MYUID" ] && ok "folder owner restored to $ME" || bad "folder owner is $(stat -f %Su "$FOLDER") after unlock"
grep -q '"kind":"locked"' "$EVENTS" && grep -q '"kind":"unlocked"' "$EVENTS" && ok "locked/unlocked events logged" || bad "lock events missing"

say "5. Cost (spike b): fs_usage and the daemon"
sleep 10
FPID="$(pgrep -f 'fs_usage -w -e' | head -1)"
echo "  fs_usage  pid=$FPID  $(ps -o %cpu=,rss=,etime= -p "$FPID" 2>/dev/null | sed 's/^ */cpu%=/')  (lifetime average %cpu, rss KB, elapsed)"
echo "  daemon    pid=$DPID  $(ps -o %cpu=,rss=,etime= -p "$DPID" 2>/dev/null | sed 's/^ */cpu%=/')"
echo "  10 s sample: $(top -l 2 -s 5 -stats pid,cpu,command -pid "$FPID" -pid "$DPID" 2>/dev/null | tail -2 | tr '\n' ';')"

say "Events"
events | sed 's/^/  /'
