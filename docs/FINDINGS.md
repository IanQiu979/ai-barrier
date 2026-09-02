# Findings: can macOS keep one AI tool out of one folder?

Week-1 investigation for AI Barrier, run on macOS 26.2 (25C56), Apple Silicon, as a normal
admin user **without** sudo, against the real tools: Claude Code 2.1.258, Cursor (Homebrew cask,
bundle `com.todesktop.230313mzl4w4u92`), ChatGPT desktop 26.818 (bundle `com.openai.codex`,
ships the Codex agent), and the standalone Codex CLI (`@openai/codex`).

## Short answer

| Mechanism | Per-process? | Result | Where it applies |
|---|---|---|---|
| POSIX permissions / ACLs (`chmod`, `chmod +a`) | **No** | Principals are users and groups only. `chmod +a "Claude Code deny read"` fails with `Unable to translate 'Claude' to a UUID`. Every AI tool runs as the captain's own user, so nothing here can tell Claude Code apart from Finder. | Nowhere useful |
| Seatbelt sandbox (`/usr/bin/sandbox-exec`) | **Yes** | Kernel-enforced `deny file-read* file-write* (subpath …)`. Real Claude Code gets `EPERM: operation not permitted` reading the folder; Cursor and ChatGPT launched inside it are denied in every helper process. Inherited by all children; symlinks resolved; `ln` inside the sandbox denied. | Only processes **started through the barrier** (shim, `run`, `launch`, wrapper app) |
| TCC (Privacy & Security → Files and Folders) | Per app bundle | Gates only `~/Documents`, `~/Desktop`, `~/Downloads`, iCloud and removable volumes. CLI tools inherit whatever their terminal app was granted. `tccutil reset` works without sudo (forces a re-prompt) but cannot programmatically *deny*. | GUI apps, if the folder lives in one of those locations |
| Detect-and-react watcher (libproc + `sandbox_check`) | Detects yes; blocks only crudely | Sees every tool process within one poll (default 500 ms), asks the kernel whether it *could* read the folder, then `chmod 000`s the folder while such a tool lives, or kills it. Same-user processes can undo `chmod`; the watcher re-applies within one poll and reports tampering. Actual *reads* are invisible without root. | Everything launched outside the barrier (Dock, Spotlight, `open`, Claude Code started by the Claude desktop app) |

**So: true blocking is real, but only for launches we control. Everything else is
detect-and-react.** Both are shipped and both are exercised by `scripts/demo.sh`.

## Evidence

### 1. ACLs cannot name a process

```
$ chmod +a "Claude Code deny read" protected
chmod: Unable to translate 'Claude' to a UUID
```

### 2. Seatbelt denies per process and inherits

```
$ sandbox-exec -p '(version 1)(allow default)(deny file-read* file-write* (subpath "/…/protected"))' \
    /bin/sh -c "/bin/sh -c 'cat /…/protected/secret.txt; ls /…/protected'"
cat: /…/protected/secret.txt: Operation not permitted
ls: /…/protected: Operation not permitted
$ … /bin/cat /…/outside.txt        # sibling file is fine
hi
$ … /bin/cat /…/link/secret.txt    # symlink into the folder: denied
$ … /bin/ln /…/protected/secret.txt /…/hard2.txt   # cannot create a hard link from inside
ln: …: Operation not permitted
```

Known hole: a hard link that already exists *outside* the folder is a different path and is not
denied. The barrier cannot fix this; do not keep hard links to protected files elsewhere.

### 3. Real Claude Code

```
$ claude -p "Use the Read tool on …/protected/notes.txt …"                # unsandboxed control
TOP SECRET 42
$ PATH="$HOME/.ai-barrier/bin:$PATH" claude -p "Use the Read tool on …"    # through the shim
CANNOT: EPERM: operation not permitted, open '/private/tmp/…/protected/notes.txt'
```

### 4. Real Cursor and ChatGPT, via the kernel oracle

`sandbox_check(pid, "file-read-data", SANDBOX_FILTER_PATH, path)` asks the kernel whether a given
process may read a path right now. It is what `ai-barrier status` prints per process.

```
# launched through the barrier (ai-barrier launch cursor / chatgpt)
Cursor                pid=24920 sandboxed=1 read(protected)=DENIED   read(outside)=ALLOWED
Cursor Helper (Plugin) pid=25058 sandboxed=1 read(protected)=DENIED
ChatGPT               pid=8659  sandboxed=1 read(protected)=DENIED
Codex (Service)       pid=8738  sandboxed=1 read(protected)=DENIED

# launched from the Dock (open -a)
Cursor                pid=88295 sandboxed=0 read(protected)=ALLOWED   <- watcher locks the folder
```

Two gotchas found on the way:

* **Nested sandboxes are refused by the kernel** (`sandbox-exec: sandbox_apply: Operation not
  permitted`). Chromium-based apps (Cursor, ChatGPT's "Codex Framework", Claude desktop) try to
  sandbox their own renderer/GPU/network helpers at startup and crash (`GPU process isn't usable.
  Goodbye.`) inside ours. They run fine with `--no-sandbox`, which the catalog passes for them.
  **Trade-off:** that switches off the app's *internal* renderer sandbox, so a compromised web view
  inside Cursor/ChatGPT would have the app's full (non-folder) access. Acceptable for week 1; flag
  it for the captain.
* **Single-instance handoff.** If Cursor is already running, a second launch just forwards to the
  existing (unsandboxed) instance and exits 0. The barrier'd launch must be the *first* instance.

### 5. ChatGPT desktop is not App-Sandboxed

Its Info.plist and entitlements carry `com.apple.security.app-sandbox = **false**`; it is a
Chromium app bundling the Codex agent, `codex-code-mode-host`, and computer-use helpers. Nothing
Apple-side keeps it out of user files. TCC denied it `~/Documents` after `tccutil reset`, which is
the only OS-level lever for a Dock-launched instance.

### 6. What a non-root watcher can and cannot see

| Signal | Works? |
|---|---|
| Process appears/disappears (`proc_listallpids`) | Yes, within one poll |
| "Could this pid read the folder?" (`sandbox_check`) | Yes, also reflects TCC |
| Open file handles and cwd inside the folder (`proc_pidinfo` PROC_PIDLISTFDS) | Yes, for handles held longer than a poll |
| A single fast `read()` | **No.** FSEvents does not report reads; `EVFILT_VNODE` has no read event; APFS did not bump `atime` on repeat reads in testing |
| Who read what (attribution) | **No** without root (`fs_usage`) or Endpoint Security |

### 7. Watcher behaviour, observed

```
unsandboxed-tool tool=cursor  Cursor is running outside the barrier … applying lock
locked chmod 000 <folder> while cursor runs
tamper lock on <folder> was removed while a tool is running; re-applying      (after chmod 755)
tool-stopped tool=cursor Cursor exited
unlocked restored mode on <folder>; no unsandboxed block-mode tools running
contained-tool tool=cursor Cursor is running inside the barrier; the kernel denies it <folder>   (no lock)
```

Limitations of the lock: it locks *the captain* out too while the tool runs; a same-user process
can `chmod` it back and win a race of one poll interval; the lock is on the folder only, so files
already open stay open.

## Not tested

* Claude desktop app launched through the barrier (it was the captain's live app during the run;
  it is Electron so it takes the same `--no-sandbox` path as Cursor).
* Cursor's agent panel actually reading a file (needs a signed-in account). Kernel verdicts on
  every Cursor process stand in for that.
* `--action kill` against ChatGPT; verified against Cursor only.
* Root-only options.

## Incident during testing

A watcher kill-mode test was run with a config generated before a matcher fix, which attributed
the standalone Codex CLI to the ChatGPT entry. It SIGTERMed two `codex` processes that were not
started by the test (pids 48554, 14844), very likely other firstmate lanes' agents. Lessons baked
into the tool: kill mode prints a loud warning listing the tools it will hit, the catalog now
keeps Codex CLI as its own entry, and `scripts/demo.sh` only quits apps it launched itself.

## Recommended next steps (out of week-1 scope)

1. **Endpoint Security** (entitlement being filed by the captain): `ES_EVENT_TYPE_AUTH_OPEN`
   gives true per-process deny with attribution for *every* launch path, no wrapper required.
   That replaces both the sandbox wrapper and the watcher.
2. **Root watcher mode** in the meantime: `sudo fs_usage -w -f filesys` streams every file open
   with pid and process name, turning "could read" into "did read" alerts.
3. **Launch-path coverage**: a LaunchAgent for `ai-barrier watch`, and `ai-barrier launcher`
   wrapper apps pinned in the Dock so GUI tools start inside the barrier by habit.
4. Keep the folder under `~/Documents` so TCC is a second fence for Dock-launched GUI apps.
