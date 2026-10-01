#!/bin/bash
# M8.5 acceptance: the vault agent and the terminal guard, against a SCRATCH state dir and a
# HARNESS-labelled LaunchAgent (`dev.ai-barrier.vault.harness`, plist under the scratch root, never
# ~/Library/LaunchAgents). No sudo, no focus, nothing published. The real store, the real agent
# and the login keychain are never touched (AI_BARRIER_HOME, AI_BARRIER_VAULT_KEYCHAIN_FILE).
# The file keychain and the harness label (AI_BARRIER_SYSTEM_ROOT) exist only in DEBUG builds, so
# this runs the debug CLI and refuses a binary without them (scripts/check-proof-hooks.sh): a
# release one would write the login keychain and install the real `dev.ai-barrier.vault` agent.
# Cleans up on exit: boots the harness agent out, detaches any scratch image, removes the tree.
#
#   scripts/acceptance-m8.sh          run from a terminal no AI tool started (the guard refuses the
#                                     verbs otherwise — which is the point of part 3)
#
# Part 1  launchd: install/start/status are idempotent; a one-minute time-lock fires unattended
#         (nobody runs `open`, the app is not running); the stacked item is owner-only again.
# Part 2  idle reseal by the agent alone, tampering reported within a second, doctor reports the
#         agent's last run, remove is idempotent.
# Part 3  the guard: a scratch catalog names a fake agent; from under it every guarded verb is
#         refused and recorded, `list` and `status` still answer.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="dev.ai-barrier.vault.harness"
# One run at a time: the harness label is per user, so a second run would boot the first one's
# agent out from under it (and its cleanup would do it again). Checked before the trap is set.
if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  echo "$LABEL is already loaded: another acceptance-m8 run is in progress (or a crashed one left it; \`launchctl bootout gui/$(id -u)/$LABEL\`)."; exit 2
fi
SCRATCH="$(mktemp -d /tmp/aib-m8.XXXXXX)"
export AI_BARRIER_HOME="$SCRATCH/home" AI_BARRIER_VAULT_KEYCHAIN_FILE="$SCRATCH/home/keychain.bin"
export AI_BARRIER_CONFIG="$SCRATCH/config.json" AI_BARRIER_SYSTEM_ROOT="$SCRATCH/sys"
unset CLAUDECODE CLAUDE_CODE_ENTRYPOINT AI_AGENT
G=/usr/bin/grep
PLIST="$SCRATCH/sys/LaunchAgents/$LABEL.plist"
LOG="$SCRATCH/sys/Logs/vault-agent.log"
say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
pass=0; failn=0
check() { if eval "$2"; then echo "  [PASS] $1"; pass=$((pass+1)); else echo "  [FAIL] $1"; failn=$((failn+1)); fi; }
until_true() { local n=$1; shift; while [ "$n" -gt 0 ]; do if eval "$*"; then return 0; fi; sleep 1; n=$((n-1)); done; return 1; }
cleanup() {
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1
  for m in "$AI_BARRIER_HOME"/vault/open/*; do [ -d "$m" ] && hdiutil detach -force "$m" >/dev/null 2>&1; done
  chmod -R u+rwx "$SCRATCH" 2>/dev/null
  rm -rf "$SCRATCH"
}
trap cleanup EXIT

say "Building"
(cd "$ROOT" && swift build --product ai-barrier 2>&1 | tail -1) || exit 1
B="$ROOT/.build/debug/ai-barrier"
"$ROOT/scripts/check-proof-hooks.sh" --present "$B" keychain-file system-root >/dev/null 2>&1 || {
  echo "$B has no file keychain or harness layout and would touch the login keychain and the real agent label; it must be a debug build"; exit 2; }
mkdir -p "$AI_BARRIER_HOME" "$SCRATCH/src/Clock" "$SCRATCH/src/Both" "$SCRATCH/src/Idle"
echo clock > "$SCRATCH/src/Clock/c.txt"; echo both > "$SCRATCH/src/Both/b.txt"; echo idle > "$SCRATCH/src/Idle/i.txt"

# The scratch catalog names ONE fake agent — a compiled parent that runs its arguments as a child
# and waits (a shell script would be named after its interpreter). The real catalog is not used,
# so nothing this machine runs (other agent lanes included) is ever seen as an offender.
FAKE="aibfake$$"
printf '#include <spawn.h>\n#include <sys/wait.h>\n#include <stdlib.h>\nextern char **environ;\nint main(int c,char**v){pid_t p;int st=1;if(posix_spawn(&p,v[1],0,0,v+1,environ))return 127;waitpid(p,&st,0);return WIFEXITED(st)?WEXITSTATUS(st):1;}\n' > "$SCRATCH/fake.c"
cc -o "$SCRATCH/$FAKE" "$SCRATCH/fake.c" || exit 1
"$B" init --folder "$SCRATCH/Private" >/dev/null 2>&1 || exit 1
python3 - "$AI_BARRIER_CONFIG" "$FAKE" <<'PY'
import json, sys
p, fake = sys.argv[1], sys.argv[2]
c = json.load(open(p)); c["tools"] = [{"id": "fake", "name": "Fake Agent", "mode": "block", "executables": [fake]}]
json.dump(c, open(p, "w"), indent=1)
PY
if ! "$B" vault agent status >/dev/null 2>"$SCRATCH/guard.err"; then
  if $G -q "refused — AI tool in caller lineage" "$SCRATCH/guard.err"; then
    echo "This shell was started by an AI tool; the guard refuses the verbs this script needs. Run it from a plain terminal."; exit 2
  fi
fi

say "0. Owner key (scratch store; printed once, kept only in this shell)"
"$B" vault key create > "$SCRATCH/key.out" 2>&1 || { cat "$SCRATCH/key.out"; exit 1; }
KEY=$($G -E '^ *[A-Z2-9]{5}(-[A-Z2-9]{5}){4} *$' "$SCRATCH/key.out" | tr -d ' ')
check "owner key printed once" '[ ${#KEY} -eq 29 ]'

say "1. launchd: the harness agent installs, loads and answers"
"$B" vault agent install > "$SCRATCH/install.out" 2>&1 || { cat "$SCRATCH/install.out"; exit 1; }
check "plist written under the scratch root with the harness label" '[ -f "$PLIST" ] && $G -q "<string>$LABEL</string>" "$PLIST"'
check "plist carries the scratch state dir, config and keychain file" '$G -q "AI_BARRIER_HOME" "$PLIST" && $G -q "AI_BARRIER_CONFIG" "$PLIST" && $G -q "AI_BARRIER_VAULT_KEYCHAIN_FILE" "$PLIST"'
check "plist never carries the owner key" '! $G -q "$KEY" "$PLIST"'
check "agent is running under launchd" 'until_true 10 "\"$B\" vault agent status | $G -q running"'
check "install again is idempotent (rewrites and reloads)" '"$B" vault agent install >/dev/null 2>&1 && until_true 10 "\"$B\" vault agent status | $G -q running"'
check "status file records the start pass" 'until_true 5 "[ -f \"$AI_BARRIER_HOME/vault-agent.json\" ]" && $G -q "\"lastReason\"" "$AI_BARRIER_HOME/vault-agent.json"'
"$B" doctor > "$SCRATCH/doctor1.out" 2>&1
check "doctor: vault agent PASS with its last run" '$G -q "\[PASS\] vault agent: running" "$SCRATCH/doctor1.out" && $G -q "last run" "$SCRATCH/doctor1.out"'

say "2. Two one-minute time-locks fire unattended (nobody runs open; no app; no watcher)"
"$B" vault move-in "$SCRATCH/src/Clock" --time-lock 1m -y >/dev/null 2>&1 || exit 1
"$B" vault move-in "$SCRATCH/src/Both" --owner-only edit --time-lock 1m -y >/dev/null 2>&1 || exit 1
check "originals are gone" '[ ! -e "$SCRATCH/src/Clock" ] && [ ! -e "$SCRATCH/src/Both" ]'
check "both time-locked" '"$B" vault list | $G -c "time-locked until" | $G -q 2'
check "the agent picked up the deadline within a few seconds (directory watch)" 'until_true 10 "$G -q nextDeadline \"$AI_BARRIER_HOME/vault-agent.json\""'
check "a move-in the agent watched is not tampering (images are staged, then registered)" '! "$B" vault activity --n 100 | $G -q "unregistered entry" && ! $G -q "vault-tamper" "$LOG"'
echo "  waiting up to 90 s for the clock …"
check "Clock opened automatically — nobody was asked" 'until_true 90 "\"$B\" vault activity Clock | $G -q \"opened automatically — nobody was asked\""'
check "Both opened automatically too" 'until_true 30 "\"$B\" vault activity Both | $G -q \"opened automatically — nobody was asked\""'
check "the agent's log names both" '$G -q "time-lock opened: Clock" "$LOG" && $G -q "time-lock opened: Both" "$LOG"'
check "nothing is mounted: firing never opens the plaintext" '! hdiutil info | $G -q "$AI_BARRIER_HOME/vault/open"'
check "stacked item is owner-only again (opens only with the key)" '! "$B" vault open Both </dev/null >/dev/null 2>&1 && echo "$KEY" | "$B" vault open Both >/dev/null 2>&1'
"$B" vault seal Both >/dev/null 2>&1
check "clock-only item opens with nobody" '"$B" vault open Clock --idle 1 </dev/null >/dev/null 2>&1'

say "3. Idle reseal by the agent alone, then tampering"
check "Clock is open" '"$B" vault list | $G -q "OPEN read-only"'
echo "  waiting up to 90 s for the idle window …"
check "resealed by the agent after one idle minute" 'until_true 90 "\"$B\" vault activity Clock | $G -q \"idle for 1 min; resealed\""'
check "no mount left" '! hdiutil info | $G -q "$AI_BARRIER_HOME/vault/open"'
IMG=$(ls -d "$AI_BARRIER_HOME"/vault/items/*.sparsebundle | head -1)
rm -rf "$IMG"; mkdir "$AI_BARRIER_HOME/vault/items/planted.sparsebundle"
check "missing image and planted entry reported within seconds" 'until_true 10 "\"$B\" vault activity | $G -q \"image missing\"" && "$B" vault activity | $G -q "unregistered entry"'
check "reported once, not every pass" 'sleep 3; [ "$("$B" vault activity --n 100 | $G -c "image missing")" = 1 ]'
"$B" doctor > "$SCRATCH/doctor2.out" 2>&1
check "doctor: image missing is a FAIL, the agent still PASS" '$G -q "\[FAIL\] vault item" "$SCRATCH/doctor2.out" && $G -q "\[PASS\] vault agent" "$SCRATCH/doctor2.out"'

say "4. stop / remove are idempotent"
"$B" vault agent stop >/dev/null 2>&1
check "stopped: exit 0 recorded in the log" 'until_true 10 "$G -q vault-agent-stop \"$LOG\""'
check "remove deletes the plist" '"$B" vault agent remove | $G -q removed && [ ! -f "$PLIST" ]'
check "second remove is a no-op" '"$B" vault agent remove | $G -q "no vault agent installed"'
check "launchd no longer knows the label" '! launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1'
"$B" doctor > "$SCRATCH/doctor3.out" 2>&1
check "doctor: a store without an agent is a WARN naming the install" '$G -q "\[WARN\] vault agent: not installed" "$SCRATCH/doctor3.out"'

say "5. The terminal guard: a fake catalogued agent above the shell"
check "from a plain shell, activity answers" '"$B" vault activity --n 1 >/dev/null 2>&1'
check "under the fake agent, activity is refused with one line, exit 1" '"$SCRATCH/$FAKE" "$B" vault activity 2>"$SCRATCH/refused.err"; [ $? -eq 1 ] && [ "$(wc -l < "$SCRATCH/refused.err")" -eq 1 ] && $G -q "refused — AI tool in caller lineage: Fake Agent" "$SCRATCH/refused.err"'
check "the refusal is in the trail" '"$B" vault activity --n 3 | $G -q "vault-refused refused — AI tool in caller lineage: Fake Agent"'
check "under the fake agent, seal / move-in / timelock / agent status / key show are refused" '(for v in "seal --all" "move-in $SCRATCH/src/Idle -y" "timelock Clock --until 30d" "agent status" "key status"; do "$SCRATCH/$FAKE" "$B" vault $v </dev/null >/dev/null 2>&1 && exit 1; done; exit 0)'
check "under the fake agent, list still answers" '"$SCRATCH/$FAKE" "$B" vault list | $G -q "Owner key"'
check "under the fake agent, status (M2 folder verb) still answers" '"$SCRATCH/$FAKE" "$B" vault status >/dev/null 2>&1'
check "a bogus --config does not empty the catalog (the built-in one still names claude)" 'CLAUDECODE=1 "$B" vault activity --config /nonexistent 2>&1 | $G -q "refused — AI tool in caller lineage: Claude Code"'
check "refusals recorded: one per guarded attempt" '[ "$("$B" vault activity --n 100 | $G -c "vault-refused")" -ge 6 ]'

say "Result: $pass passed, $failn failed"
[ "$failn" -eq 0 ]
