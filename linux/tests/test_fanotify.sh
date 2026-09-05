#!/bin/sh
set -eu

if [ "$(uname -s)" != Linux ]; then echo "SKIP: fanotify requires Linux"; exit 77; fi
if [ "$(id -u)" -ne 0 ]; then echo "SKIP: fanotify FAN_OPEN_PERM requires root/CAP_SYS_ADMIN"; exit 0; fi
BIN=${AIB_BIN:-$(pwd)/build/ai-barrier}
ROOT=$(mktemp -d)
WATCH_PID=
cleanup() {
    [ -z "$WATCH_PID" ] || kill "$WATCH_PID" 2>/dev/null || true
    rm -rf "$ROOT"
}
trap cleanup EXIT INT TERM
mkdir "$ROOT/protected"
printf 'fanotify-secret\n' > "$ROOT/protected/secret.txt"
"$BIN" init --config "$ROOT/config.json" --folder "$ROOT/protected"
cat > "$ROOT/probe.c" <<'PROBE'
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc != 2) return 2;
    int fd = open(argv[1], O_RDONLY);
    if (fd < 0) { perror("open"); return errno == EACCES ? 13 : 1; }
    close(fd); return 0;
}
PROBE
cc -O2 "$ROOT/probe.c" -o "$ROOT/aib-m7-fan-probe"
jq '.tools=[{"id":"fan-fixture","name":"fan fixture","mode":"block","executables":["aib-m7-fan-probe"],"pathPatterns":[],"shims":[]}]' "$ROOT/config.json" > "$ROOT/new.json"
mv "$ROOT/new.json" "$ROOT/config.json"

"$BIN" watch --system --once --config "$ROOT/config.json" > "$ROOT/fan.log" 2>&1 & WATCH_PID=$!
i=0
while ! grep -q 'kind=fanotify-ready' "$ROOT/fan.log" 2>/dev/null && kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep .025; done
if ! kill -0 "$WATCH_PID" 2>/dev/null; then
    wait "$WATCH_PID" || rc=$?
    WATCH_PID=
    if grep -q 'fanotify.*Operation not permitted' "$ROOT/fan.log"; then
        echo "SKIP: Docker/root lacks CAP_SYS_ADMIN for FAN_OPEN_PERM"
        exit 0
    fi
    cat "$ROOT/fan.log" >&2
    exit "${rc:-1}"
fi

test "$(cat "$ROOT/protected/secret.txt")" = fanotify-secret
if "$ROOT/aib-m7-fan-probe" "$ROOT/protected/secret.txt" 2> "$ROOT/probe.err"; then
    echo "FAIL: fanotify allowed the attributed open" >&2; exit 1
else
    test "$?" -eq 13
fi
grep -q 'Permission denied' "$ROOT/probe.err"
wait "$WATCH_PID"; WATCH_PID=
grep -q 'kind=fanotify-denied.*tool=fan-fixture' "$ROOT/fan.log"

echo "PASS: fanotify denied the block tool at open and allowed an unrelated reader"
