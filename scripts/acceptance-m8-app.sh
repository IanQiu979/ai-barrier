#!/bin/bash
# M8 app acceptance: the vault screens' own path (`LiveVaultStore`, the adapter the app's views
# use) proven end to end, headlessly, against a SCRATCH store with real encrypted images —
# never the account's `~/.ai-barrier`, never the login keychain, never a window. It drives the
# app's `--prove-vault` harness, which only a DEBUG build contains, and keeps the scratch store's
# secret out of the login keychain through `AI_BARRIER_VAULT_KEYCHAIN_FILE`, which also only a
# DEBUG build knows — so `--app` and `--cli` must both be debug binaries: this proves the vault
# behaviour, not the shipped (release) binaries — those are inspected by
# scripts/check-proof-hooks.sh --absent in scripts/test-packaging.sh.
#
#   scripts/acceptance-m8-app.sh [--app <AIBarrierApp binary>] [--cli <ai-barrier binary>]
#                                [--render <dir>] [--agent-label <launchd label>] [--wait-agent]
#
# The sequence is the one the captain asked for: create the key -> move a folder in -> open
# read-only (a write fails) -> seal -> open for editing -> the idle reseal fires (the app's clock
# is offset, no waiting) -> time-lock two minutes ahead -> quit (sealing an item opened "until this
# app quits" in that launch) -> the agent fires -> relaunch ->
# the item is open and Activity shows "opened automatically — nobody was asked".
#
# The launchd agent that fires time-locks while no app runs belongs to the daemon lane. That one
# step runs only when its agent is present (`--agent-label`, default dev.ai-barrier.vault, loaded
# in this user's launchd and `--wait-agent` given so the script waits the two real minutes);
# otherwise it prints PENDING and the relaunch itself notices the passed date, which is the Kit's
# documented fallback ("firedAt is bookkeeping written by whoever notices first").
#
# The catalog is ONE fake tool (a compiled sleeper), as in acceptance-m2.sh: the real catalog
# would count every AI agent running on this Mac as an offender and refuse the open.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
APP=""; CLI=""; RENDER=""; AGENT_LABEL="dev.ai-barrier.vault"; WAIT_AGENT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --app) APP="$2"; shift 2;;
    --cli) CLI="$2"; shift 2;;
    --render) RENDER="$2"; shift 2;;
    --agent-label) AGENT_LABEL="$2"; shift 2;;
    --wait-agent) WAIT_AGENT=1; shift;;
    *) echo "unknown flag $1" >&2; exit 2;;
  esac
done

SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/aib-m8-app.XXXXXX")"
export AI_BARRIER_CONFIG="$SCRATCH/config.json" AI_BARRIER_HOME="$SCRATCH/home" AI_BARRIER_VAULT_KEYCHAIN_FILE="$SCRATCH/home/keychain.bin"
G=/usr/bin/grep
say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
pass=0; failn=0; pending=0
check() { if eval "$2"; then echo "  [PASS] $1"; pass=$((pass+1)); else echo "  [FAIL] $1"; failn=$((failn+1)); fi; }
mark_pending() { echo "  [PENDING] $1"; pending=$((pending+1)); }
prove() { "$APP" --prove-vault "$@"; }
cleanup() {
  # Never leave a scratch image attached (AGENTS.md); mount points are mode 000 after a detach.
  for m in "$AI_BARRIER_HOME"/vault/open/*; do [ -e "$m" ] && hdiutil detach -force "$m" >/dev/null 2>&1; done
  chmod -R u+rwx "$SCRATCH" 2>/dev/null
  rm -rf "$SCRATCH"
}
trap cleanup EXIT

if [ -z "$APP" ] || [ -z "$CLI" ]; then
  say "Building"
  (cd "$ROOT" && swift build --product AIBarrierApp --product ai-barrier 2>&1 | tail -1) || exit 1
  [ -z "$APP" ] && APP="$ROOT/.build/debug/AIBarrierApp"
  [ -z "$CLI" ] && CLI="$ROOT/.build/debug/ai-barrier"
fi
[ -x "$APP" ] || { echo "no app binary at $APP" >&2; exit 1; }
[ -x "$CLI" ] || { echo "no CLI binary at $CLI" >&2; exit 1; }
# `--prove-vault` exists only in debug builds. A release app binary does not know the flag and would
# start the real app with its window instead, so refuse one up front rather than hang. Neither
# does a release binary know `AI_BARRIER_VAULT_KEYCHAIN_FILE`: it would put the scratch store's
# secret in the login keychain, so refuse a release app or CLI before either touches the store.
"$ROOT/scripts/check-proof-hooks.sh" --present "$APP" prove-vault keychain-file >/dev/null 2>&1 || {
  echo "$APP has no --prove-vault harness or file keychain (a release build compiles them out); point --app at a debug build" >&2; exit 2; }
"$ROOT/scripts/check-proof-hooks.sh" --present "$CLI" keychain-file >/dev/null 2>&1 || {
  echo "$CLI has no file keychain (a release build compiles it out) and would write the scratch store's secret to the login keychain; point --cli at a debug build" >&2; exit 2; }

say "Scratch store at $SCRATCH (one fake tool; the real catalog is not used)"
FAKE="aibfake$$"
printf '#include <unistd.h>\n#include <stdlib.h>\nint main(int c,char**v){sleep(atoi(v[1]));return 0;}\n' > "$SCRATCH/fake.c"
cc -o "$SCRATCH/$FAKE" "$SCRATCH/fake.c" || exit 1
mkdir -p "$AI_BARRIER_HOME" "$SCRATCH/watched" "$SCRATCH/src/Tax 2025/sub" "$SCRATCH/out"
printf 'alpha\n' > "$SCRATCH/src/Tax 2025/a.txt"; printf 'beta\n' > "$SCRATCH/src/Tax 2025/sub/b.txt"
"$CLI" init --folder "$SCRATCH/watched" >/dev/null || exit 1
python3 - "$AI_BARRIER_CONFIG" "$FAKE" <<'PY'
import json, sys
p, fake = sys.argv[1], sys.argv[2]
c = json.load(open(p)); c["tools"] = [{"id": "fake", "name": "Fake Agent", "mode": "block", "executables": [fake]}]
json.dump(c, open(p, "w"), indent=1)
PY

say "1. First launch: Generate my key, then quit before Continue"
prove key-generate > "$SCRATCH/gen.out" 2>&1
check "a candidate is shown" '$G -qE "^candidate=[A-Z2-9]{25}$" "$SCRATCH/gen.out"'
check "nothing is persisted before Continue (no registry, no keychain item)" '[ ! -e "$AI_BARRIER_HOME/vault/registry.json" ] && [ ! -e "$AI_BARRIER_VAULT_KEYCHAIN_FILE" ]'

say "2. First launch again: Generate my key -> Continue"
prove key-create > "$SCRATCH/create.out" 2>&1 || { cat "$SCRATCH/create.out"; exit 1; }
KEY=$($G -E '^key=' "$SCRATCH/create.out" | cut -d= -f2)
check "the key is 25 characters of the owner-key alphabet" '[ ${#KEY} -eq 25 ] && printf "%s" "$KEY" | $G -qE "^[A-Z2-9]{25}$"'
check "owner-key=set after Continue" '$G -q "^owner-key=set" "$SCRATCH/create.out"'
# `vault key verify` is a guarded verb (M8.5 terminal guard, FINDINGS §21.2): under an AI tool the
# CLI refuses it by design, so that is PENDING rather than a failure, never worked around.
echo "$KEY" | "$CLI" vault key verify >"$SCRATCH/verify.out" 2>&1; VERIFY=$?
if [ "$VERIFY" -ne 0 ] && $G -q "refused — AI tool in caller lineage" "$SCRATCH/verify.out"; then
  mark_pending "the CLI sees the same key: \`vault key verify\` is refused under an AI tool (terminal guard); run from a plain terminal to prove it"
else
  check "the CLI sees the same key" '[ "$VERIFY" -eq 0 ]'
fi
check "the key is not on disk" '! $G -rq "$KEY" "$AI_BARRIER_HOME"'
check "a wrong key is refused and counted" 'prove reveal --key AAAAAAAAAAAAAAAAAAAAAAAAA 2>&1 | $G -q "^error=Wrong owner key. 2 attempts left"'
check "Settings -> Show owner key needs the key typed" 'prove reveal --key "$KEY" | $G -q "^revealed=$(printf "%s" "$KEY" | sed -E "s/(.{5})/\1-/g; s/-$//")"'

say "3. Move a folder in"
prove move-in "$SCRATCH/src/Tax 2025" --mode edit > "$SCRATCH/movein.out" 2>&1 || { cat "$SCRATCH/movein.out"; exit 1; }
check "the item is listed sealed, owner-only" '$G -q "^item name=Tax 2025 kind=folder policy=Owner-only state=sealed" "$SCRATCH/movein.out"'
check "the original is gone" '[ ! -e "$SCRATCH/src/Tax 2025" ]'
check "an encrypted image exists" 'ls -d "$AI_BARRIER_HOME"/vault/items/*.sparsebundle >/dev/null 2>&1'
check "Activity shows the move" '$G -q "^activity .* Tax 2025 · Moved in" "$SCRATCH/movein.out"'

say "4. Open read-only with the owner key: a write fails"
prove open "Tax 2025" --mode view --key "$KEY" > "$SCRATCH/openview.out" 2>&1 || { cat "$SCRATCH/openview.out"; exit 1; }
MOUNT=$($G "^item name=Tax 2025" "$SCRATCH/openview.out" | sed -E 's/.* mount=//')
check "state is open read-only with a reseal time" '$G -q "^item name=Tax 2025 .* state=open-view reseals=20" "$SCRATCH/openview.out"'
check "plain files are readable at the mount" '[ "$(cat "$MOUNT/a.txt")" = alpha ]'
check "a write fails (read-only attach)" '! touch "$MOUNT/x.txt" 2>/dev/null'
check "the menu bar / popover would show it open" '$G -q "state=open-view" "$SCRATCH/openview.out"'

say "5. Seal"
prove seal "Tax 2025" > "$SCRATCH/seal.out" 2>&1
check "sealed again, nothing mounted" '$G -q "^item name=Tax 2025 .* state=sealed" "$SCRATCH/seal.out" && ! hdiutil info | $G -q "$AI_BARRIER_HOME/vault/open"'

say "6. Open for editing; the idle reseal fires on the next launch after 15 idle minutes (clock offset)"
prove open "Tax 2025" --mode edit --key "$KEY" > "$SCRATCH/openedit.out" 2>&1 || { cat "$SCRATCH/openedit.out"; exit 1; }
MOUNT=$($G "^item name=Tax 2025" "$SCRATCH/openedit.out" | sed -E 's/.* mount=//')
check "state is open for editing" '$G -q "^item name=Tax 2025 .* state=open-edit" "$SCRATCH/openedit.out"'
check "a write succeeds" 'printf gamma > "$MOUNT/new.txt"'
prove tick --clock-offset 600 > "$SCRATCH/tick10.out" 2>&1
check "10 minutes later it is still open" '$G -q "state=open-edit" "$SCRATCH/tick10.out"'
prove tick --clock-offset 1000 > "$SCRATCH/tick16.out" 2>&1
check "after 15 idle minutes it resealed itself" '$G -q "^item name=Tax 2025 .* state=sealed" "$SCRATCH/tick16.out"'
check "Activity says why" '$G -q "Tax 2025 · Resealed — after 15 min idle" "$SCRATCH/tick16.out"'
check "the edit survived the reseal (visible on the next open)" 'prove open "Tax 2025" --mode view --key "$KEY" >/dev/null 2>&1 && [ "$(cat "$MOUNT/new.txt")" = gamma ] && prove seal "Tax 2025" >/dev/null'

say "7. Time-lock two minutes ahead (plain after: the key is typed now to drop owner-only)"
prove timelock "Tax 2025" --seconds 120 --no-key-after --key "$KEY" > "$SCRATCH/timelock.out" 2>&1 || { cat "$SCRATCH/timelock.out"; exit 1; }
check "state is time-locked" '$G -q "^item name=Tax 2025 kind=folder policy=Time-lock state=timelocked" "$SCRATCH/timelock.out"'
check "not even the key opens it early" 'prove open "Tax 2025" --key "$KEY" 2>&1 | $G -q "^error=.*time-locked until"'

say "8. Quit the app: an item opened \"until this app quits\" in the same launch is sealed; the agent fires while nothing runs"
mkdir -p "$SCRATCH/src/Scratchpad"; printf 'draft\n' > "$SCRATCH/src/Scratchpad/draft.md"
prove move-in "$SCRATCH/src/Scratchpad" --mode edit > "$SCRATCH/scratchpad.out" 2>&1 || { cat "$SCRATCH/scratchpad.out"; exit 1; }
prove quit --open Scratchpad --mode edit --key "$KEY" > "$SCRATCH/quit.out" 2>&1 || { cat "$SCRATCH/quit.out"; exit 1; }
check "before quitting, it was open until this app quits" '$G -q "^before-quit name=Scratchpad open=true seals-on-quit=true" "$SCRATCH/quit.out"'
check "quitting sealed it, nothing mounted" '$G -q "^item name=Scratchpad .* state=sealed" "$SCRATCH/quit.out" && ! hdiutil info | $G -q "$AI_BARRIER_HOME/vault/open"'
check "Activity: resealed when the app quit" '$G -q "Scratchpad · Resealed — when the app quit" "$SCRATCH/quit.out"'
check "quit leaves the lock armed" '$G -q "^item name=Tax 2025 .* state=timelocked" "$SCRATCH/quit.out"'
if launchctl print "gui/$(id -u)/$AGENT_LABEL" >/dev/null 2>&1; then
  if [ "$WAIT_AGENT" = 1 ]; then
    echo "  agent $AGENT_LABEL is loaded; waiting for the date to pass"
    sleep 135
    check "the agent recorded the firing while no app ran" '"$CLI" vault list --json | $G -q "\"firedAt\""'
  else
    mark_pending "agent $AGENT_LABEL is loaded; rerun with --wait-agent to prove the fire-on-quit step (two real minutes)"
  fi
else
  mark_pending "fire-on-quit: no launchd agent $AGENT_LABEL is loaded in this session (daemon lane ai-barrier-m8-daemon-r1)"
fi

say "9. Relaunch after the date: the item is open and Activity shows the unattended opening"
prove tick --clock-offset 180 > "$SCRATCH/relaunch.out" 2>&1
check "the time-lock has fired" '$G -q "^item name=Tax 2025 .* state=sealed-again .* fired=20" "$SCRATCH/relaunch.out"'
check "Activity: opened automatically — nobody was asked" '$G -q "Tax 2025 · Opened automatically — nobody was asked" "$SCRATCH/relaunch.out"'
prove open "Tax 2025" --mode view --clock-offset 180 > "$SCRATCH/openafter.out" 2>&1 || { cat "$SCRATCH/openafter.out"; exit 1; }
check "it opens without a key now" '$G -q "^item name=Tax 2025 .* state=open-view" "$SCRATCH/openafter.out"'
prove seal-all --clock-offset 180 > "$SCRATCH/sealall.out" 2>&1
check "Seal everything works" '$G -q "^item name=Tax 2025 .* state=sealed-again" "$SCRATCH/sealall.out" && ! hdiutil info | $G -q "$AI_BARRIER_HOME/vault/open"'

if [ -n "$RENDER" ]; then
  say "10. Real-data renders for the visual-match pass -> $RENDER"
  prove open "Tax 2025" --mode edit --clock-offset 180 >/dev/null 2>&1
  mkdir -p "$SCRATCH/src/Letter"; printf 'later\n' > "$SCRATCH/src/Letter/note.md"
  prove move-in "$SCRATCH/src/Letter/note.md" --timelock-seconds 3000000 --clock-offset 180 >/dev/null 2>&1
  prove render "$RENDER" --select "Tax 2025" --clock-offset 180 > "$SCRATCH/render.out" 2>&1 || cat "$SCRATCH/render.out"
  check "screens rendered from the live store" '[ "$($G -c "^rendered=" "$SCRATCH/render.out")" -ge 10 ]'
  prove seal-all --clock-offset 180 >/dev/null 2>&1
fi

say "11. Move out with the owner key"
prove move-out "Tax 2025" --to "$SCRATCH/out" --key "$KEY" --clock-offset 180 > "$SCRATCH/moveout.out" 2>&1 || { cat "$SCRATCH/moveout.out"; exit 1; }
check "the files are back as plain files, edit included" '[ "$(cat "$SCRATCH/out/Tax 2025/new.txt")" = gamma ] && [ "$(cat "$SCRATCH/out/Tax 2025/sub/b.txt")" = beta ]'
check "the item is gone from the vault" '! $G -q "^item name=Tax 2025" "$SCRATCH/moveout.out"'
# The config may record the path literally or symlink-resolved (/var vs /private/var); the
# folder name under the scratch `out` dir is what proves the watch came back.
check "the restored folder is watched again" '$G -q "\"path\" : \".*/out/Tax 2025\"" "$AI_BARRIER_CONFIG"'
check "no image is left attached" '! hdiutil info | $G -q "$AI_BARRIER_HOME/vault/open"'

echo
echo "M8 app acceptance: $pass passed, $failn failed, $pending pending"
[ "$failn" -eq 0 ]
