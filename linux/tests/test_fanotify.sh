#!/bin/sh
# fanotify FAN_OPEN_PERM: the attributed block tool must get EPERM *before* its open completes —
# launched by root and, separately, by an unprivileged user from a plain shell (attribution across
# uids needs CAP_SYS_PTRACE for /proc/<pid>/exe) — while an unrelated reader is allowed by the same
# running daemon. Exits 0 with a SKIP line when the environment cannot host the mechanism (no root,
# or a kernel that refuses the permission mark) and nonzero when it ran and failed to deny.
set -eu

if [ "$(uname -s)" != Linux ]; then echo "SKIP: fanotify requires Linux"; exit 77; fi
if [ "$(id -u)" -ne 0 ]; then echo "SKIP: fanotify FAN_OPEN_PERM requires root/CAP_SYS_ADMIN"; exit 0; fi
BIN=${AIB_BIN:-$(pwd)/build/ai-barrier}
ROOT=$(mktemp -d)
chmod 711 "$ROOT"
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
chmod 755 "$ROOT/protected"
printf 'fanotify-secret\n' > "$ROOT/protected/secret.txt"
chmod 644 "$ROOT/protected/secret.txt"   # DAC would allow everyone; only fanotify can say no
"$BIN" init --config "$ROOT/config.json" --folder "$ROOT/protected"
cp /bin/cat "$ROOT/aib-m7-fan-probe"; chmod 755 "$ROOT/aib-m7-fan-probe"
jq '.tools=[{"id":"fan-fixture","name":"fan fixture","mode":"block","executables":["aib-m7-fan-probe"],"pathPatterns":[],"shims":[]}]' \
    "$ROOT/config.json" > "$ROOT/new.json"
mv "$ROOT/new.json" "$ROOT/config.json"

# AIB_FANOTIFY_LAUNCH lets the service test wrap the daemon in the unit's capability bounding set.
${AIB_FANOTIFY_LAUNCH:-} "$BIN" watch --system --config "$ROOT/config.json" > "$ROOT/fan.log" 2>&1 & WATCH_PID=$!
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

deny_check() { # $1 label, $2.. command; the open must fail with EPERM and read zero bytes
    label=$1; shift
    if "$@" > "$ROOT/probe.out" 2> "$ROOT/probe.err"; then
        echo "FAIL: fanotify allowed the attributed open ($label)" >&2; exit 1
    fi
    test ! -s "$ROOT/probe.out"
    # A fanotify FAN_DENY surfaces as EPERM ("Operation not permitted"), unlike Landlock's EACCES.
    grep -Eq 'Operation not permitted|Permission denied' "$ROOT/probe.err" || { cat "$ROOT/probe.err" >&2; exit 1; }
    echo "$label: $(cat "$ROOT/probe.err")"
}

# Unrelated readers, same daemon live: must be allowed (root, then an unprivileged user).
test "$(cat "$ROOT/protected/secret.txt")" = fanotify-secret
test "$(runuser -u nobody -- cat "$ROOT/protected/secret.txt")" = fanotify-secret
# Attributed block tool launched by root from this shell.
deny_check root-launch "$ROOT/aib-m7-fan-probe" "$ROOT/protected/secret.txt"
# The same tool launched by an unprivileged user from a plain shell, i.e. outside any barrier launch path.
deny_check nobody-launch runuser -u nobody -- /bin/sh -c "'$ROOT/aib-m7-fan-probe' '$ROOT/protected/secret.txt'"

kill -TERM "$WATCH_PID"; wait "$WATCH_PID" || true; WATCH_PID=
test "$(grep -c 'kind=fanotify-denied.*tool=fan-fixture' "$ROOT/fan.log")" -eq 2
grep 'kind=fanotify-denied' "$ROOT/fan.log"

echo "PASS: fanotify denied the block tool at open for root and for an unprivileged plain-shell launch, and allowed unrelated readers"
