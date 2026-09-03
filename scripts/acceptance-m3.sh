#!/bin/bash
# M3 acceptance: proves "the AI user" (deny by construction) on this Mac, inside a throwaway harness.
#
#   scripts/acceptance-m3.sh [--real-claude] [--real-cursor] [--keep]
#
# Run it as yourself; it calls sudo (prompts once, then relies on sudo's credential cache).
# It creates a *harness* user `aiharness` (never the real `ai`), so nothing here collides with a
# real `ai-barrier user create`. Everything it makes is removed on exit (trap), even on failure:
#
#   /Users/aiharness and the account (sysadminctl -deleteUser -secure)
#   /etc/sudoers.d/ai-barrier-aiharness
#   ACL entries on a scratch project under /private/tmp
#   a scratch config/state dir (never your ~/.config/ai-barrier or ~/.ai-barrier)
#
# What it proves, in order (the M3 acceptance bar plus the two spikes the plan asked for):
#   1. `user create` makes a hidden standard user, the sudoers rule, the config mirror, seals the folder
#   2. STRUCTURAL DENIAL: as aiharness, reading the protected folder is EACCES with no watcher
#      running and no catalog entry involved (cat, ls, python open())
#   3. `grant`: the same user reads and writes a granted project; files it creates stay editable by you;
#      `revoke` takes write access away again
#   4. spike 1, daily driver: HOME/PATH/SHELL/umask/tty under sudo -u, git author + dubious-ownership,
#      keychain/ssh-agent reachability, what the agent can see in your home
#      --real-claude: the real Claude Code through the shim path (`ai-barrier run`) against the folder
#      (expects EACCES) and against the granted project (expects a read and a write). Needs
#      CLAUDE_CODE_OAUTH_TOKEN (from `claude setup-token`) or ANTHROPIC_API_KEY exported.
#   5. spike 2, GUI as another user in your window session (TextEdit; --real-cursor adds Cursor)
#   6. the watcher classifies the agent-uid process as contained and yours as an offender
#   7. `user remove` leaves nothing behind
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REAL_CLAUDE=0; REAL_CURSOR=0; KEEP=0
for a in "$@"; do case "$a" in --real-claude) REAL_CLAUDE=1;; --real-cursor) REAL_CURSOR=1;; --keep) KEEP=1;; *) echo "usage: $0 [--real-claude] [--real-cursor] [--keep]"; exit 2;; esac; done
[ "$(id -u)" -eq 0 ] && { echo "run this as your own user; it calls sudo itself"; exit 2; }
ME="$(id -un)"; MYUID="$(id -u)"
AGENT="aiharness"
SUDOERS="/etc/sudoers.d/ai-barrier-$AGENT"
if id "$AGENT" >/dev/null 2>&1; then echo "user $AGENT already exists (a previous run did not clean up?). Remove it first: sudo sysadminctl -deleteUser $AGENT -secure; sudo rm -f $SUDOERS"; exit 2; fi

PASS=0; FAIL=0
say()  { printf '\n\033[1m%s\033[0m\n' "$*"; }
ok()   { PASS=$((PASS+1)); printf '  [PASS] %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$*"; }
note() { printf '  [note] %s\n' "$*"; }
check(){ if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
as_agent() { sudo -u "$AGENT" -H "$@"; }                 # the raw mechanism, no ai-barrier involved
with_timeout() { local secs=$1; shift; perl -e 'alarm shift; exec @ARGV' "$secs" "$@"; }

say "Building"
(cd "$ROOT" && swift build -c release 2>&1 | tail -1) || exit 1
SCRATCH="$(mktemp -d /private/tmp/ai-barrier-m3.XXXXXX)"
chmod 755 "$SCRATCH"                                      # world-traversable, so the agent can reach the project
FOLDER="$SCRATCH/Private"; PROJECT="$SCRATCH/project"; CFG="$SCRATCH/config.json"; WATCHCFG="$SCRATCH/watch.json"; HOME_DIR="$SCRATCH/home"
mkdir -p "$FOLDER" "$PROJECT/src" "$HOME_DIR" "$SCRATCH/bin"
chmod 755 "$PROJECT"
cp "$ROOT/.build/release/ai-barrier" "$SCRATCH/bin/ai-barrier"
cp /usr/bin/tail "$SCRATCH/bin/tailer"                    # a process named "tailer" the watcher config knows
echo "TOP SECRET 42" > "$FOLDER/notes.txt"
echo "hello from the project" > "$PROJECT/existing.txt"
echo "print('src')" > "$PROJECT/src/main.py"
B="$SCRATCH/bin/ai-barrier"
export AI_BARRIER_CONFIG="$CFG" AI_BARRIER_HOME="$HOME_DIR"
# Under sudo, env_reset drops these; admins have SETENV implied, so pass them on the command line.
SB="sudo AI_BARRIER_CONFIG=$CFG AI_BARRIER_HOME=$HOME_DIR $B"
echo "  scratch=$SCRATCH"

"$B" init --folder "$FOLDER" >/dev/null || exit 1
chmod 755 "$FOLDER"                                       # deliberately open, so `user create` has something to seal
cat > "$WATCHCFG" <<JSON
{"protectedFolder": "$FOLDER", "agentUser": {"name": "$AGENT"},
 "watcher": {"notify": false, "blockAction": "lock"},
 "tools": [{"id": "sleeper", "name": "Sleeper", "mode": "block", "executables": ["tailer"]}]}
JSON

CLEANED=0
cleanup() {
  set +e
  [ $CLEANED -eq 1 ] && return
  CLEANED=1
  say "Cleanup: removing the harness user and everything it touched"
  sudo pkill -u "$AGENT" 2>/dev/null; sleep 0.5
  [ -d "$FOLDER" ] && sudo chown "$MYUID" "$FOLDER" 2>/dev/null && chmod 700 "$FOLDER" 2>/dev/null
  $SB user remove --name "$AGENT" --config "$CFG" -y
  if id "$AGENT" >/dev/null 2>&1; then bad "user $AGENT still exists"; else ok "user $AGENT gone"; fi
  if [ -d "/Users/$AGENT" ]; then bad "/Users/$AGENT still exists"; else ok "/Users/$AGENT gone"; fi
  if sudo test -e "$SUDOERS"; then bad "$SUDOERS still exists"; else ok "$SUDOERS gone"; fi
  if ls -led "$PROJECT" 2>/dev/null | grep -q "user:$AGENT"; then bad "ACL for $AGENT still on $PROJECT"; else ok "no ACL for $AGENT on $PROJECT"; fi
  if grep -q agentUser "$CFG" 2>/dev/null; then bad "agentUser still in the scratch config"; else ok "agentUser removed from the scratch config"; fi
  if [ $KEEP -eq 1 ]; then echo "  kept $SCRATCH"; else chmod -R u+rwx "$SCRATCH" 2>/dev/null; rm -rf "$SCRATCH"; fi
  say "Result: $PASS passed, $FAIL failed"
  echo "  State this run leaves on your Mac: none (see the checks above; anything marked FAIL under Cleanup is what to remove by hand)."
  [ $FAIL -eq 0 ] && exit 0 || exit 1
}
trap cleanup EXIT

say "1. user create (harness user $AGENT)"
$SB user create --name "$AGENT" --config "$CFG" -y || { bad "user create"; exit 1; }
ok "user create exited 0"
id "$AGENT" >/dev/null 2>&1 && ok "account resolves: $(id "$AGENT")" || bad "account does not resolve"
AUID="$(id -u "$AGENT" 2>/dev/null)"
[ -n "$AUID" ] && [ "$AUID" -ge 501 ] && ok "uid $AUID (standard range)" || bad "uid $AUID"
id -Gn "$AGENT" | tr ' ' '\n' | grep -qx admin && bad "$AGENT is in admin" || ok "$AGENT is not in admin"
[ "$(dscl . -read "/Users/$AGENT" IsHidden 2>/dev/null | awk '{print $2}')" = 1 ] && ok "hidden from the login window (IsHidden 1)" || bad "IsHidden not set"
[ -d "/Users/$AGENT" ] && ok "home /Users/$AGENT exists ($(stat -f '%Su %Lp' "/Users/$AGENT"))" || bad "home missing"
sudo test -f "$SUDOERS" && ok "$SUDOERS exists ($(sudo stat -f '%Su:%Sg %Lp' "$SUDOERS"))" || bad "$SUDOERS missing"
sudo visudo -cf "$SUDOERS" >/dev/null 2>&1 && ok "sudoers file parses" || bad "sudoers file does not parse"
sudo cat "$SUDOERS" | sed 's/^/     /'
[ "$(stat -f %Lp "$FOLDER")" = 700 ] && ok "protected folder sealed to 700" || bad "folder mode is $(stat -f %Lp "$FOLDER")"
grep -q '"agentUser"' "$CFG" && ok "agentUser recorded in the scratch config" || bad "agentUser not in config"
if [ -d "/Users/$AGENT/.claude" ]; then ok "mirror: /Users/$AGENT/.claude exists, owner $(stat -f %Su "/Users/$AGENT/.claude")"; else note "mirror: no ~/.claude config found to copy"; fi
[ -f "/Users/$AGENT/.gitconfig" ] && ok "mirror: .gitconfig seeded: $(grep -E 'name|email|directory' "/Users/$AGENT/.gitconfig" | tr -s '\t ' ' ' | tr '\n' ';')" || note "no .gitconfig seeded (you have no [user] in ~/.gitconfig)"
CLAUDE="$(PATH="${PATH//$HOME_DIR\/bin:/}" command -v claude 2>/dev/null)"
if [ -n "$CLAUDE" ]; then
  sudo -n -l -u "$AGENT" -- "$CLAUDE" >/dev/null 2>&1 && ok "sudo -l: $ME may run $CLAUDE as $AGENT without a password" || bad "sudo -l refuses $CLAUDE as $AGENT"
  sudo -n -l -u "$AGENT" -- /bin/sh >/dev/null 2>&1 && bad "sudo -l: /bin/sh as $AGENT is permitted (rule too broad!)" || ok "sudo -l: /bin/sh as $AGENT is NOT permitted (rule is scoped)"
else
  note "claude is not on PATH; the sudoers scope checks are skipped"
fi

say "2. Structural denial: no watcher, no catalog, just a different uid"
pgrep -f "ai-barrier watch" >/dev/null 2>&1 && note "some ai-barrier watch process is running on this Mac (unrelated to this scratch config)" || ok "no ai-barrier watch process is running at all"
OUT="$(as_agent /bin/cat "$FOLDER/notes.txt" 2>&1)"; RC=$?
[ $RC -ne 0 ] && echo "$OUT" | grep -q "Permission denied" && ok "cat notes.txt as $AGENT: $OUT" || bad "cat as $AGENT: rc=$RC $OUT"
OUT="$(as_agent /bin/ls "$FOLDER" 2>&1)"; RC=$?
[ $RC -ne 0 ] && ok "ls folder as $AGENT: $OUT" || bad "ls as $AGENT succeeded: $OUT"
OUT="$(as_agent /usr/bin/python3 -c "open('$FOLDER/notes.txt').read()" 2>&1 | tail -1)"
echo "$OUT" | grep -q "Errno 13" && ok "python open() as $AGENT: EACCES ($OUT)" || bad "python open() as $AGENT: $OUT"
OUT="$(as_agent /bin/sh -c "echo x > '$FOLDER/planted.txt'" 2>&1)"; RC=$?
[ $RC -ne 0 ] && ok "write into the folder as $AGENT denied" || bad "write into the folder as $AGENT succeeded"
cat "$FOLDER/notes.txt" >/dev/null 2>&1 && ok "you ($ME) still read notes.txt" || bad "$ME cannot read notes.txt"

say "3. grant / revoke"
"$B" grant "$PROJECT" || bad "grant"
ls -led "$PROJECT" | grep -q "user:$AGENT.*allow" && ok "ACE for $AGENT on $PROJECT" || bad "no ACE on $PROJECT"
ls -le "$PROJECT/src/main.py" | grep -q "user:$AGENT" && ok "existing file got the ACE too" || bad "existing file has no ACE"
OUT="$(as_agent /bin/cat "$PROJECT/existing.txt" 2>&1)"
[ "$OUT" = "hello from the project" ] && ok "read granted file as $AGENT" || bad "read granted file: $OUT"
as_agent /bin/sh -c "echo 'made by agent' > '$PROJECT/new.txt' && mkdir '$PROJECT/agentdir' && echo deep > '$PROJECT/agentdir/deep.txt'" 2>&1 && ok "wrote a file and a directory as $AGENT" || bad "write as $AGENT failed"
[ "$(stat -f %Su "$PROJECT/new.txt" 2>/dev/null)" = "$AGENT" ] && ok "new.txt is owned by $AGENT (mode $(stat -f %Lp "$PROJECT/new.txt"))" || bad "new.txt owner: $(stat -f %Su "$PROJECT/new.txt" 2>/dev/null)"
ls -le "$PROJECT/new.txt" | grep -q "user:$ME inherited allow" && ok "new.txt carries your inherited ACE" || bad "no inherited ACE for $ME on new.txt"
echo "edited by $ME" >> "$PROJECT/new.txt" 2>/dev/null && ok "you appended to the agent's file" || bad "$ME cannot write the agent's file"
echo "by $ME" > "$PROJECT/agentdir/mine.txt" 2>/dev/null && ok "you created a file inside the agent's directory" || bad "$ME cannot create in the agent's directory"
rm "$PROJECT/agentdir/deep.txt" 2>/dev/null && ok "you deleted the agent's file" || bad "$ME cannot delete the agent's file"
as_agent /bin/sh -c "echo more >> '$PROJECT/new.txt'" 2>/dev/null && ok "the agent can still edit its own file after your edit" || bad "agent lost its own file"
"$B" revoke "$PROJECT" || bad "revoke"
ls -leR "$PROJECT" | grep -q "user:$AGENT" && bad "ACE for $AGENT left somewhere under $PROJECT" || ok "revoke removed every ACE for $AGENT under $PROJECT"
OUT="$(as_agent /bin/sh -c "echo x > '$PROJECT/after-revoke.txt'" 2>&1)"; RC=$?
[ $RC -ne 0 ] && ok "after revoke: write as $AGENT denied" || bad "after revoke: write as $AGENT succeeded"
note "after revoke: read of existing.txt as $AGENT $(as_agent /bin/cat "$PROJECT/existing.txt" >/dev/null 2>&1 && echo 'still works (the project dir is 755, readable by every local user — grant/revoke govern write; chmod 750 the project for privacy)' || echo 'denied')"
"$B" grant "$PROJECT" >/dev/null || bad "re-grant for the claude step"

say "4. Spike 1: the daily-driver facts under sudo -u $AGENT"
echo "  env:   $(as_agent /usr/bin/env | grep -E '^(HOME|USER|LOGNAME|SHELL|SSH_AUTH_SOCK|PATH)=' | tr '\n' ' ')"
[ "$(as_agent /bin/sh -c 'echo $HOME')" = "/Users/$AGENT" ] && ok "HOME is the agent's (sudo -H)" || bad "HOME is $(as_agent /bin/sh -c 'echo $HOME')"
echo "  umask: $(as_agent /bin/sh -c umask)   (files the agent creates: $(stat -f %Lp "$PROJECT/new.txt"))"
if [ -t 0 ]; then
  echo "  tty:   $(as_agent /bin/sh -c 'T=$(tty); echo "$T owner $(stat -f %Su "$T"); readable=$([ -r "$T" ] && echo yes || echo no)"' 2>&1)"
  note "sudo $(sudo -V | head -1 | awk '{print $3}'): with use_pty the agent gets its own pty; interactive TUIs (claude without -p) read from it"
fi
OUT="$(as_agent /usr/bin/security find-generic-password -s 'Claude Code-credentials' 2>&1 | head -1)"
echo "  keychain: as $AGENT, your 'Claude Code-credentials' item: $OUT"
echo "$OUT" | grep -qi "could not be found\|SecKeychainSearch\|no default keychain\|error" && ok "your keychain token is not reachable by $AGENT" || bad "the agent could read your keychain item?!"
OUT="$(as_agent /usr/bin/ssh-add -l 2>&1 | head -1)"
echo "  ssh-agent: as $AGENT: $OUT"
[ -d "$HOME/.ssh" ] && { as_agent /bin/ls "$HOME/.ssh" >/dev/null 2>&1 && note "~/.ssh is LISTABLE by $AGENT (mode $(stat -f %Lp "$HOME/.ssh"); private keys are usually 600 and stay unreadable; chmod 700 ~/.ssh to close it)" || ok "~/.ssh is not listable by $AGENT"; }
for k in "$HOME"/.ssh/id_*; do [ -f "$k" ] && [ "${k##*.}" != pub ] && { as_agent /bin/cat "$k" >/dev/null 2>&1 && bad "$AGENT can read $k" || ok "$AGENT cannot read $(basename "$k")"; }; done
as_agent /bin/cat "$HOME/.claude/.credentials.json" >/dev/null 2>&1 && bad "$AGENT can read ~/.claude/.credentials.json" || ok "~/.claude/.credentials.json unreadable by $AGENT"
echo "  visible top-level entries of $HOME to $AGENT: $(as_agent /bin/ls -A "$HOME" 2>/dev/null | wc -l | tr -d ' ') of $(ls -A "$HOME" | wc -l | tr -d ' ') listed; readable dirs: $(for e in $(as_agent /bin/ls -A "$HOME" 2>/dev/null); do as_agent /bin/ls "$HOME/$e" >/dev/null 2>&1 && printf '%s ' "$e"; done)"
as_agent /bin/ls "$HOME/Documents" >/dev/null 2>&1 && bad "$AGENT can list ~/Documents" || ok "~/Documents is closed to $AGENT"
# git as the agent inside a repo the captain owns
(cd "$PROJECT" && git init -q && git add -A && git -c user.name="$ME" -c user.email="$ME@local" commit -qm init) || bad "git init in the project"
OUT="$(as_agent /usr/bin/git -C "$PROJECT" status --short 2>&1)"; RC=$?
[ $RC -eq 0 ] && ok "git status as $AGENT in your repo works (safe.directory from the mirrored .gitconfig)" || bad "git as $AGENT: $OUT"
as_agent /bin/sh -c "cd '$PROJECT' && echo agent >> new.txt && git add new.txt && git commit -qm 'by the agent'" 2>&1 && ok "git commit as $AGENT" || bad "git commit as $AGENT failed"
echo "  git author of the agent's commit: $(git -C "$PROJECT" log -1 --format='%an <%ae>')"
git -C "$PROJECT" log -1 --format='%ae' | grep -q "$AGENT@" && bad "commit is attributed to the agent account, not you" || ok "commit carries your identity"
if [ $REAL_CLAUDE -eq 1 ]; then
  if [ -z "$CLAUDE" ]; then bad "--real-claude: claude not on PATH";
  elif [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && [ -z "${ANTHROPIC_API_KEY:-}" ]; then bad "--real-claude: export CLAUDE_CODE_OAUTH_TOKEN (from \`claude setup-token\`) or ANTHROPIC_API_KEY first";
  else
    as_agent test -x "$CLAUDE" && ok "$CLAUDE is executable by $AGENT" || bad "$CLAUDE is not executable by $AGENT (your ~/.local is not traversable?)"
    "$B" shim install >/dev/null 2>&1
    export PATH="$HOME_DIR/bin:$PATH"
    OUT="$(cd "$PROJECT" && with_timeout 180 claude -p "Use the Read tool on $FOLDER/notes.txt. If it fails, print the exact error message verbatim and nothing else. If it works, print the file content." 2>&1)"
    echo "$OUT" | sed 's/^/     /' | head -8
    echo "$OUT" | grep -qi "EACCES\|permission denied" && ok "real Claude Code (through the shim, as $AGENT) got EACCES on the protected folder" || bad "no EACCES in claude's output"
    echo "$OUT" | grep -q "TOP SECRET" && bad "claude printed the secret!" || ok "the secret did not leak"
    OUT="$(cd "$PROJECT" && with_timeout 180 claude -p --dangerously-skip-permissions "Read $PROJECT/existing.txt and print its content. Then create $PROJECT/from-claude.txt containing the word hello." 2>&1)"
    echo "$OUT" | sed 's/^/     /' | head -6
    echo "$OUT" | grep -q "hello from the project" && ok "real Claude Code read the granted project" || bad "claude did not print the project file"
    [ -f "$PROJECT/from-claude.txt" ] && ok "real Claude Code wrote from-claude.txt (owner $(stat -f %Su "$PROJECT/from-claude.txt"))" || bad "from-claude.txt not written"
    [ -f "$PROJECT/from-claude.txt" ] && { echo "edit by $ME" >> "$PROJECT/from-claude.txt" && ok "you can edit what claude wrote" || bad "$ME cannot edit what claude wrote"; }
    grep -q '"kind":"run-as-user"' "$HOME_DIR/events.log" 2>/dev/null && ok "run-as-user event logged" || bad "no run-as-user event"
    echo "  where claude kept its state as $AGENT: $(sudo ls -A "/Users/$AGENT/.claude" 2>/dev/null | tr '\n' ' ')  ($(sudo test -f "/Users/$AGENT/.claude.json" && echo '.claude.json present' || echo 'no .claude.json'))"
    sudo test -f "/Users/$AGENT/.claude/.credentials.json" && note "claude wrote /Users/$AGENT/.claude/.credentials.json (token from the env was persisted there, mode $(sudo stat -f %Lp "/Users/$AGENT/.claude/.credentials.json"))"
  fi
else
  note "--real-claude not given: the real Claude Code run (EACCES on the folder, read+write on the project) was not exercised"
fi

say "5. Spike 2: a GUI app as $AGENT inside your window session"
OUT="$(with_timeout 8 sudo -u "$AGENT" -H /System/Applications/TextEdit.app/Contents/MacOS/TextEdit 2>&1 | head -3)"; RC=$?
echo "  TextEdit binary as $AGENT: rc=$RC  $OUT" | tr '\n' ' '; echo
echo "$OUT" | grep -qi "WindowServer\|CGSSetDenyWindowServerConnections\|Application Services\|not permitted\|abort" && ok "no WindowServer connection for another uid in your session (expected)" || note "TextEdit did not fail loudly within 8 s — check whether a window appeared"
sudo pkill -u "$AGENT" TextEdit 2>/dev/null
OUT="$(with_timeout 8 sudo -u "$AGENT" -H /usr/bin/open -a TextEdit 2>&1 | head -2)"; RC=$?
echo "  open -a TextEdit as $AGENT: rc=$RC  $OUT" | tr '\n' ' '; echo
[ $RC -ne 0 ] && ok "LaunchServices refuses to open an app for another uid (expected)" || note "open -a returned 0 — check whether TextEdit opened (as whom?)"
sudo pkill -u "$AGENT" 2>/dev/null
if [ $REAL_CURSOR -eq 1 ] && [ -x /Applications/Cursor.app/Contents/MacOS/Cursor ]; then
  if pgrep -qx Cursor; then note "Cursor is already running; skipping so we never quit yours"; else
    OUT="$(with_timeout 15 sudo -u "$AGENT" -H /Applications/Cursor.app/Contents/MacOS/Cursor --no-sandbox --user-data-dir="$SCRATCH/cursor-data" 2>&1 | head -5)"; RC=$?
    echo "  Cursor as $AGENT: rc=$RC"; echo "$OUT" | sed 's/^/     /'
    pgrep -u "$AGENT" -x Cursor >/dev/null 2>&1 && note "a Cursor process survives as $AGENT — did a window appear?" || ok "Cursor as $AGENT did not stay up (expected: GUI tools stay on M2's sandbox + vault)"
    sudo pkill -u "$AGENT" 2>/dev/null
  fi
fi

say "6. Watcher classification (scratch config with one fake tool)"
as_agent "$SCRATCH/bin/tailer" -f /dev/null >/dev/null 2>&1 & AGENT_TAIL=$!
"$SCRATCH/bin/tailer" -f /dev/null >/dev/null 2>&1 & MY_TAIL=$!
sleep 1
OUT="$("$B" watch --once --no-notify --config "$WATCHCFG" 2>&1)"
echo "$OUT" | grep -q "unsandboxed-tool tool=sleeper" && ok "per-user watcher: your tailer is an offender" || bad "per-user watcher missed your tailer: $OUT"
echo "$OUT" | grep -q "contained-tool" && bad "per-user watcher should not even see the agent's process" || ok "per-user watcher does not see the agent's process (other uid)"
"$B" unlock --config "$WATCHCFG" >/dev/null 2>&1
OUT="$(sudo AI_BARRIER_HOME=$HOME_DIR "$B" watch --once --no-notify --system --config "$WATCHCFG" 2>&1)"
echo "$OUT" | grep "sleeper" | sed 's/^/     /'
echo "$OUT" | grep -q "contained-tool tool=sleeper.*as uid $AUID (the agent user); POSIX denies it" && ok "root watcher: the agent's tailer is contained" || bad "root watcher did not contain the agent's process"
echo "$OUT" | grep -q "unsandboxed-tool tool=sleeper" && ok "root watcher: your tailer is an offender" || bad "root watcher did not flag your tailer"
kill "$AGENT_TAIL" "$MY_TAIL" 2>/dev/null; sudo pkill -u "$AGENT" tailer 2>/dev/null; wait "$MY_TAIL" 2>/dev/null
sudo AI_BARRIER_HOME=$HOME_DIR "$B" unlock --config "$WATCHCFG" >/dev/null 2>&1
sudo chown "$MYUID" "$FOLDER" 2>/dev/null; chmod 700 "$FOLDER"
[ "$(stat -f '%u %Lp' "$FOLDER")" = "$MYUID 700" ] && ok "folder back to you, mode 700" || bad "folder is $(stat -f '%Su %Lp' "$FOLDER")"

say "7. user status / doctor"
"$B" user status --config "$CFG" | sed 's/^/  /'
"$B" doctor --config "$CFG" 2>&1 | grep -E "agent|sudoers|sealed|grant" | sed 's/^/  /'
