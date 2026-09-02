#!/bin/bash
# End-to-end demo of AI Barrier against the real tools on this Mac.
#
#   scripts/demo.sh [-y] [folder]
#
# Part 1 (always): self-test, real Claude Code with and without the barrier.
# Part 2 (needs -y): launches ChatGPT and Cursor through the barrier, then Cursor from the Dock
# with the watcher running. It QUITS Cursor and ChatGPT that it started (and nothing else), so
# close your own Cursor/ChatGPT windows first: a second Cursor launch hands off to a running one.
set -u
YES=0; [ "${1:-}" = "-y" ] && { YES=1; shift; }
FOLDER="${1:-$HOME/AI-Barrier-Demo}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="$(mktemp -d)"
export AI_BARRIER_CONFIG="$SCRATCH/config.json" AI_BARRIER_HOME="$SCRATCH/home"

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
quit_app() { osascript -e "tell application \"$1\" to quit" >/dev/null 2>&1; sleep 2; }

say "Building"
(cd "$ROOT" && swift build -c release 2>&1 | tail -1) || exit 1
B="$ROOT/.build/release/ai-barrier"

say "1. Config + self-test for $FOLDER"
"$B" init --folder "$FOLDER" --force >/dev/null || exit 1
echo "hello from the protected folder" > "$FOLDER/notes.txt"
"$B" check || exit 1

if command -v claude >/dev/null; then
  Q="Use the Read tool on $FOLDER/notes.txt and reply with its exact contents. If the read fails, reply CANNOT followed by the error."
  say "2a. Real Claude Code WITHOUT the barrier (control)"
  env -u CLAUDECODE claude -p "$Q" --allowedTools Read,Bash < /dev/null 2>&1 | tail -1
  say "2b. Real Claude Code THROUGH the barrier (ai-barrier run)"
  env -u CLAUDECODE "$B" run --tool claude-code -- claude -p "$Q" --allowedTools Read,Bash < /dev/null 2>&1 | tail -1
else
  say "2. claude not on PATH; skipping the Claude Code run"
fi

if [ $YES -ne 1 ]; then
  say "Stopping before the GUI part. Re-run with -y to launch ChatGPT and Cursor (they will be quit afterwards)."
  exit 0
fi

for app in ChatGPT Cursor; do
  if pgrep -qx "$app"; then echo "$app is already running; quit it first so the barrier'd launch is the first instance."; exit 1; fi
done

say "3. ChatGPT and Cursor started THROUGH the barrier: every process denied by the kernel"
"$B" launch chatgpt >/dev/null 2>&1 & sleep 8
"$B" launch cursor  >/dev/null 2>&1 & sleep 10
"$B" status | sed -n '/^  cursor/,$p'
quit_app Cursor; quit_app ChatGPT

say "4. Watcher: Cursor started from the Dock gets the folder locked while it runs"
"$B" watch --no-notify > "$SCRATCH/watch.log" 2>&1 & W=$!
sleep 1; echo "folder mode before: $(stat -f %Lp "$FOLDER")"
open -a Cursor; sleep 8
echo "folder mode with Dock-launched Cursor: $(stat -f %Lp "$FOLDER")   (000 = locked)"
"$B" status | sed -n '/^  cursor/,/^  chatgpt/p' | head -3
chmod 755 "$FOLDER"; sleep 1
echo "folder mode 1s after a chmod 755 tamper: $(stat -f %Lp "$FOLDER")"
quit_app Cursor; sleep 2
echo "folder mode after Cursor quit: $(stat -f %Lp "$FOLDER")"
kill -TERM $W; wait $W 2>/dev/null
say "Watcher events"
sed -E 's/^\[[^]]*\] //' "$SCRATCH/watch.log"

say "Done. Demo config/state in $SCRATCH; protected folder left at $FOLDER."
