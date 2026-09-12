#!/bin/sh
# fanotify FAN_OPEN_PERM: the attributed block tool must get EACCES *before* its open completes,
# while an unrelated reader is allowed by the same running daemon. Exits 0 with a SKIP line when the
# environment cannot host the mechanism (no root, or a kernel that refuses the permission mark), and
# nonzero when the mechanism ran and failed to deny.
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

kernel_perm_config() {
    # Permission events exist only when the kernel was built with CONFIG_FANOTIFY_ACCESS_PERMISSIONS.
    if [ -r /proc/config.gz ]; then
        zcat /proc/config.gz | grep -E '^(# )?CONFIG_FANOTIFY_ACCESS_PERMISSIONS' || echo "CONFIG_FANOTIFY_ACCESS_PERMISSIONS absent from /proc/config.gz"
    elif [ -r "/boot/config-$(uname -r)" ]; then
        grep -E '^(# )?CONFIG_FANOTIFY_ACCESS_PERMISSIONS' "/boot/config-$(uname -r)" || echo "CONFIG_FANOTIFY_ACCESS_PERMISSIONS absent from /boot/config-$(uname -r)"
    else
        echo "kernel config not readable (no /proc/config.gz or /boot/config-$(uname -r))"
    fi
}

mkdir "$ROOT/protected"
printf 'fanotify-secret\n' > "$ROOT/protected/secret.txt"
"$BIN" init --config "$ROOT/config.json" --folder "$ROOT/protected"
cp /bin/cat "$ROOT/aib-m7-fan-probe"
jq '.tools=[{"id":"fan-fixture","name":"fan fixture","mode":"block","executables":["aib-m7-fan-probe"],"pathPatterns":[],"shims":[]}]' \
    "$ROOT/config.json" > "$ROOT/new.json"
mv "$ROOT/new.json" "$ROOT/config.json"

"$BIN" watch --system --once --config "$ROOT/config.json" > "$ROOT/fan.log" 2>&1 & WATCH_PID=$!
i=0
while ! grep -q 'kind=fanotify-ready' "$ROOT/fan.log" 2>/dev/null && kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep .025; done
if ! kill -0 "$WATCH_PID" 2>/dev/null; then
    rc=0; wait "$WATCH_PID" || rc=$?
    WATCH_PID=
    if grep -q 'fanotify.*Operation not permitted' "$ROOT/fan.log"; then
        echo "SKIP: root lacks CAP_SYS_ADMIN for FAN_OPEN_PERM: $(tail -n 1 "$ROOT/fan.log")"
        exit 0
    fi
    if grep -q 'fanotify_mark.*Invalid argument' "$ROOT/fan.log"; then
        echo "SKIP: kernel $(uname -r) refused the FAN_OPEN_PERM mark: $(tail -n 1 "$ROOT/fan.log"); $(kernel_perm_config)"
        exit 0
    fi
    cat "$ROOT/fan.log" >&2
    exit "${rc:-1}"
fi

# Unrelated reader, same daemon live: must be allowed.
test "$(cat "$ROOT/protected/secret.txt")" = fanotify-secret
# Attributed block tool: must be denied at open, before any byte is read.
if "$ROOT/aib-m7-fan-probe" "$ROOT/protected/secret.txt" > "$ROOT/probe.out" 2> "$ROOT/probe.err"; then
    echo "FAIL: fanotify allowed the attributed open" >&2; exit 1
fi
test ! -s "$ROOT/probe.out"
grep -q 'Permission denied' "$ROOT/probe.err"
wait "$WATCH_PID"; WATCH_PID=
grep -q 'kind=fanotify-denied.*tool=fan-fixture' "$ROOT/fan.log"

echo "PASS: fanotify denied the block tool at open and allowed an unrelated reader"
