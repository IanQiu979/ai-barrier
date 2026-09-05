#!/bin/sh
set -eu

case "$(uname -s)" in
  Linux) ;;
  *) echo "SKIP: Linux-only config/proc test"; exit 77 ;;
esac

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BIN=${AIB_BIN:-$ROOT/build/ai-barrier}
TMP=$(mktemp -d)
PROBE_PID=
cleanup() {
  if [ -n "$PROBE_PID" ]; then kill "$PROBE_PID" 2>/dev/null || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP/protected"
"$BIN" init --config "$TMP/config.json" --folder "$TMP/protected"

jq -e '.folders == [{"path": $folder, "mode": "open-until-ai"}]' \
  --arg folder "$TMP/protected" "$TMP/config.json" >/dev/null
jq -e '.watcher.pollIntervalMs == 500 and .watcher.blockAction == "lock"' \
  "$TMP/config.json" >/dev/null

cat >"$TMP/probe.c" <<'EOF'
#include <unistd.h>
int main(void) { sleep(30); return 0; }
EOF
cc -O2 "$TMP/probe.c" -o "$TMP/aib-m7-proc-probe"
jq '.tools = [{
  "id":"m7-probe", "name":"M7 proc probe", "mode":"block",
  "executables":["aib-m7-proc-probe"], "pathPatterns":[], "shims":[]
}]' "$TMP/config.json" >"$TMP/config.next"
mv "$TMP/config.next" "$TMP/config.json"

"$TMP/aib-m7-proc-probe" &
PROBE_PID=$!
sleep 0.1
STATUS=$("$BIN" status --config "$TMP/config.json")
printf '%s\n' "$STATUS"
printf '%s\n' "$STATUS" | grep -F "tool=m7-probe pid=$PROBE_PID" >/dev/null
printf '%s\n' "$STATUS" | grep -F "folder=$TMP/protected" >/dev/null

echo "PASS: config round-trip and /proc executable attribution"
