#!/bin/sh
set -eu

if [ "$(uname -s)" != Linux ]; then echo "SKIP: /proc watcher requires Linux"; exit 77; fi
BIN=${AIB_BIN:-$(pwd)/build/ai-barrier}
ROOT=$(mktemp -d)
WATCH_PID= PROBE_PID=
cleanup() {
    [ -z "$PROBE_PID" ] || kill "$PROBE_PID" 2>/dev/null || true
    [ -z "$WATCH_PID" ] || kill "$WATCH_PID" 2>/dev/null || true
    chmod 755 "$ROOT/protected" 2>/dev/null || true
    rm -rf "$ROOT"
}
trap cleanup EXIT INT TERM
mkdir "$ROOT/protected"
ORIG_MODE=$(stat -c %a "$ROOT/protected")   # whatever the umask produced; the watcher must restore exactly this
"$BIN" init --config "$ROOT/config.json" --folder "$ROOT/protected"
cat > "$ROOT/probe.c" <<'PROBE'
#include <unistd.h>
int main(void) { why: sleep(30); goto why; }
PROBE
cc -O2 "$ROOT/probe.c" -o "$ROOT/aib-m7-watch-probe"
jq '.tools=[{"id":"watch-fixture","name":"watch fixture","mode":"block","executables":["aib-m7-watch-probe"],"pathPatterns":[],"shims":[]}] | .watcher.pollIntervalMs=25 | .watcher.lockedPollIntervalMs=25' "$ROOT/config.json" > "$ROOT/new.json"
mv "$ROOT/new.json" "$ROOT/config.json"

"$BIN" watch --config "$ROOT/config.json" > "$ROOT/watch.log" 2>&1 & WATCH_PID=$!
"$ROOT/aib-m7-watch-probe" & PROBE_PID=$!
i=0
while [ "$(stat -c %a "$ROOT/protected")" != 0 ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep .025; done
test "$(stat -c %a "$ROOT/protected")" = 0
grep -q 'kind=locked.*tool=watch-fixture' "$ROOT/watch.log"

kill "$PROBE_PID" 2>/dev/null || true
wait "$PROBE_PID" 2>/dev/null || true
PROBE_PID=
i=0
while [ "$(stat -c %a "$ROOT/protected")" != "$ORIG_MODE" ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep .025; done
test "$(stat -c %a "$ROOT/protected")" = "$ORIG_MODE"
grep -q 'kind=unlocked' "$ROOT/watch.log"

echo "PASS: /proc watcher detects a named process and restores its scratch-folder lock"
