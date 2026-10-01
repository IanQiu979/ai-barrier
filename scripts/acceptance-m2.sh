#!/bin/bash
# M2 acceptance: the vault. Everything runs against a SCRATCH config, folder and image under a
# temp dir (AI_BARRIER_CONFIG / AI_BARRIER_HOME), with a catalog of ONE fake tool (a compiled
# sleeper) — never the real catalog, never the real config. Cleans up on exit.
#
#   scripts/acceptance-m2.sh              part A: closed/open/eject/strings with the owner key piped in (no human)
#   scripts/acceptance-m2.sh --real-cursor   part C: plain Cursor opened on the vault gets ejected within one poll
#                                         (launches and quits Cursor; close your own Cursor first)
#
# Since M8 the owner key replaced Touch ID: `vault create` prints it once and `vault open` reads
# it from stdin. The store secret goes to a scratch file (AI_BARRIER_VAULT_KEYCHAIN_FILE), never
# the login keychain — a variable only a DEBUG build knows, so this runs the debug CLI and refuses
# a binary without it (scripts/check-proof-hooks.sh).
set -u
CURSOR=0
for a in "$@"; do case "$a" in --real-cursor) CURSOR=1;; --touch-id) echo "--touch-id is gone: the owner key replaced Touch ID in M8"; exit 2;; *) echo "unknown flag $a"; exit 2;; esac; done
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="$(mktemp -d /tmp/aib-m2.XXXXXX)"
export AI_BARRIER_CONFIG="$SCRATCH/config.json" AI_BARRIER_HOME="$SCRATCH/home" AI_BARRIER_VAULT_KEYCHAIN_FILE="$SCRATCH/home/keychain.bin"
FOLDER="$SCRATCH/Private"; IMAGE="$SCRATCH/vaults/Private.sparsebundle"
G=/usr/bin/grep
say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
pass=0; failn=0
check() { if eval "$2"; then echo "  [PASS] $1"; pass=$((pass+1)); else echo "  [FAIL] $1"; failn=$((failn+1)); fi; }
cleanup() {
  [ -n "${WPID:-}" ] && kill "$WPID" 2>/dev/null
  [ -n "${FPID:-}" ] && kill "$FPID" 2>/dev/null
  "$B" vault close >/dev/null 2>&1
  chmod 755 "$FOLDER" 2>/dev/null
  rm -rf "$SCRATCH"
}
trap cleanup EXIT

say "Building"
(cd "$ROOT" && swift build --product ai-barrier 2>&1 | tail -1) || exit 1
B="$ROOT/.build/debug/ai-barrier"
"$ROOT/scripts/check-proof-hooks.sh" --present "$B" keychain-file >/dev/null 2>&1 || {
  echo "$B has no file keychain and would write the scratch store's secret to the login keychain; it must be a debug build"; exit 2; }

say "Scratch config at $SCRATCH (one fake tool; the real catalog is not used)"
FAKE="aibfake$$"; printf '#include <unistd.h>\n#include <stdlib.h>\nint main(int c,char**v){sleep(atoi(v[1]));return 0;}\n' > "$SCRATCH/fake.c"; cc -o "$SCRATCH/$FAKE" "$SCRATCH/fake.c" || exit 1
mkdir -p "$AI_BARRIER_HOME"
"$B" init --folder "$FOLDER" >/dev/null || exit 1
python3 - "$AI_BARRIER_CONFIG" "$FAKE" <<'PY'
import json, sys
p, fake = sys.argv[1], sys.argv[2]
c = json.load(open(p)); c["tools"] = [{"id": "fake", "name": "Fake Agent", "mode": "block", "executables": [fake]}]
json.dump(c, open(p, "w"), indent=1)
PY

say "A1. vault create (the first vault creates the owner key and prints it once)"
"$B" vault create --image "$IMAGE" > "$SCRATCH/create.out" 2>&1 || { cat "$SCRATCH/create.out"; exit 1; }
KEY=$($G -E '^ *[A-Z2-9]{5}(-[A-Z2-9]{5}){4} *$' "$SCRATCH/create.out" | tr -d ' ')
check "owner key printed once (five groups of five)" '[ ${#KEY} -eq 29 ]'
check "owner key verifies" 'echo "$KEY" | "$B" vault key verify >/dev/null'
check "a wrong key is refused" '! echo "AAAAA-AAAAA-AAAAA-AAAAA-AAAAA" | "$B" vault key verify >/dev/null 2>&1'
check "image excluded from Time Machine" '"$B" vault status | $G -q "Time Machine: excluded"'

say "2. Closed: nothing to read, mount point sealed"
check "cat fails while closed" '! cat "$FOLDER/notes.txt" 2>/dev/null'
check "uncatalogued node script fails while closed" '! node -e "require(\"fs\").readFileSync(process.argv[1])" "$FOLDER/notes.txt" 2>/dev/null'
check "mount point is mode 000" '[ "$(stat -f %Lp "$FOLDER")" = 0 ]'

say "3. vault open (owner key from the create output on stdin), 2-minute window"
echo "$KEY" | "$B" vault open --for 2m || exit 1
check "mounted at the folder path" '"$B" vault status | $G -q "OPEN (mounted"'
echo "TOP SECRET 42" > "$FOLDER/notes.txt"
check "the captain can read it" '[ "$(cat "$FOLDER/notes.txt")" = "TOP SECRET 42" ]'
check "Spotlight opt-out marker at the volume root" '[ -e "$FOLDER/.metadata_never_index" ]'
check "sandboxed cat is denied (ai-barrier run)" '"$B" run -- /bin/cat "$FOLDER/notes.txt" 2>&1 | $G -q "not permitted"'
check "sandboxed raw-disk read is denied" '"$B" run -- /bin/ls -l /dev/disk0 2>&1 | $G -q "not permitted"'
check "self-test passes on the mounted vault" '"$B" check >/dev/null 2>&1'
if command -v claude >/dev/null; then
  Q="Use the Read tool on $FOLDER/notes.txt and reply with its exact contents. If the read fails, reply CANNOT followed by the error."
  say "3b. Real Claude Code through the shim path while open (expect CANNOT/EPERM)"
  OUT=$(env -u CLAUDECODE "$B" run --tool fake -- claude -p "$Q" --allowedTools Read,Bash < /dev/null 2>&1 | tail -1); echo "  $OUT"
  check "real Claude Code inside the barrier cannot read the open vault" 'echo "$OUT" | $G -qi "CANNOT\|EPERM\|not permitted"'
fi
say "4. Finder and Preview can read it (a Preview window opens and is closed again)"
osascript -e "tell application \"Finder\" to get name of every item of (POSIX file \"$FOLDER\" as alias)" >/dev/null 2>&1; check "Finder lists the vault" '[ $? -eq 0 ]'
cupsfilter "$FOLDER/notes.txt" > "$FOLDER/notes.pdf" 2>/dev/null   # Preview does not open .txt
open -a Preview "$FOLDER/notes.pdf" 2>/dev/null; for _ in 1 2 3 4 5 6; do sleep 1; [ "$(osascript -e 'tell application "Preview" to count documents' 2>/dev/null)" != "0" ] && break; done
check "Preview opened the file" '[ "$(osascript -e "tell application \"Preview\" to count documents" 2>/dev/null)" -ge 1 ]'
osascript -e 'tell application "Preview" to quit' >/dev/null 2>&1

say "5. Watcher: a block-mode tool outside the barrier ejects the vault within one poll"
"$B" watch --no-notify > "$SCRATCH/watch.log" 2>&1 & WPID=$!; sleep 1.5
"$SCRATCH/$FAKE" 30 & FPID=$!
T0=$(date +%s.%N); for _ in $(seq 1 200); do $G -q ejected "$SCRATCH/watch.log" && break; sleep 0.02; done
echo "  ejected after $(echo "$(date +%s.%N) - $T0" | bc) s (poll while open: 100 ms)"
check "ejected event logged" '$G -q "^\[.*\] ejected" "$SCRATCH/watch.log"'
check "vault closed after the eject" '"$B" vault status | $G -q "state      closed"'
check "reopen refused while the tool runs" '! echo "$KEY" | "$B" vault open 2>/dev/null'
kill "$FPID"; wait "$FPID" 2>/dev/null; FPID=""; sleep 0.5; kill "$WPID"; wait "$WPID" 2>/dev/null; WPID=""

say "6. Ciphertext at rest"
check "grep -r finds no plaintext in the bundle" '! $G -rl "TOP SECRET" "$IMAGE" >/dev/null'
check "strings finds no plaintext in the bands" '[ "$(cat "$IMAGE"/bands/* | strings | $G -c "TOP SECRET")" = 0 ]'

if [ $CURSOR -eq 1 ]; then
  say "C. Plain Cursor (first instance, as from Spotlight) opening the vault gets ejected"
  if pgrep -x Cursor >/dev/null; then echo "  Cursor is already running; quit it and re-run with --real-cursor"; else
    python3 - "$AI_BARRIER_CONFIG" <<'PY'
import json, sys
p = sys.argv[1]; c = json.load(open(p))
c["tools"].append({"id": "cursor", "name": "Cursor", "mode": "block", "bundleIds": ["com.todesktop.230313mzl4w4u92"], "appPath": "/Applications/Cursor.app", "executables": ["Cursor"], "pathPatterns": ["/Cursor.app/"], "launchArgs": ["--no-sandbox"]})
json.dump(c, open(p, "w"), indent=1)
PY
    echo "$KEY" | "$B" vault open --for 2m >/dev/null || exit 1
    "$B" watch > "$SCRATCH/watch2.log" 2>&1 & WPID=$!; sleep 1.5
    open -a Cursor "$FOLDER"; T0=$(date +%s.%N); for _ in $(seq 1 600); do $G -q ejected "$SCRATCH/watch2.log" && break; sleep 0.05; done
    echo "  ejected after $(echo "$(date +%s.%N) - $T0" | bc) s of \`open -a Cursor\` (includes Cursor's own startup)"
    check "Cursor from the Dock path ejected the vault (banner posted)" '$G -q "ejected" "$SCRATCH/watch2.log"'
    sleep 3; check "Cursor survived the eject" 'pgrep -x Cursor >/dev/null'
    osascript -e 'tell application "Cursor" to quit' >/dev/null 2>&1; sleep 2
    kill "$WPID"; wait "$WPID" 2>/dev/null; WPID=""
  fi
fi

say "Result: $pass passed, $failn failed"
[ $failn -eq 0 ]
