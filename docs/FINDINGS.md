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

## Recommended next steps (out of week-1 scope; see the week-2 revision below)

1. **Endpoint Security** (entitlement being filed by the captain): `ES_EVENT_TYPE_AUTH_OPEN`
   gives true per-process deny with attribution for *every* launch path, no wrapper required.
   That replaces both the sandbox wrapper and the watcher.
2. **Root watcher mode** in the meantime: `sudo fs_usage -w -f filesys` streams every file open
   with pid and process name, turning "could read" into "did read" alerts.
3. **Launch-path coverage**: a LaunchAgent for `ai-barrier watch`, and `ai-barrier launcher`
   wrapper apps pinned in the Dock so GUI tools start inside the barrier by habit.
4. Keep the folder under `~/Documents` so TCC is a second fence for Dock-launched GUI apps.

## Week 2 (2026-09-02): launch-path coverage without Endpoint Security

Everything below runs as the same non-root admin user and needs no entitlement. Evidence was
gathered with a scratch config/state dir (`AI_BARRIER_CONFIG`, `AI_BARRIER_HOME`) protecting a
scratch folder, so the numbers in the logs are that folder's.

### 8. LaunchAgent for the watcher (`ai-barrier autostart`)

`autostart install` writes `~/Library/LaunchAgents/dev.ai-barrier.watch.plist` running
`ai-barrier watch --launchd --config <path>` with `RunAtLoad`, `StartOnMount`, and
`KeepAlive = {SuccessfulExit = false}` — the same shape as the captain's other login items
(`com.agent1.server.plist`), which hit the respawn-loop trap with plain `KeepAlive=true` on a
permanent error. `--launchd` makes "nothing to do" (config or folder missing, e.g. an unplugged
drive) exit 0 so the job parks until the next login or mount; `StartOnMount` is what brings it back
when the drive returns. Observed:

```
$ ai-barrier autostart start          # launchctl bootstrap gui/<uid> <plist>
running (pid 63212, via launchd)
$ ai-barrier autostart stop           # launchctl bootout -> SIGTERM -> our handler -> exit 0
stopped (unloaded until next login; `autostart remove` to delete)
  mode after stop: 755                # lock released on the way out; no respawn, no process left
$ mv protected protected.away; ai-barrier autostart start
loaded but not running (last exit 0)  # launchctl print: state = not running, runs = 1
  log: ai-barrier watch: protected folder missing: …; parked until next login or volume mount
```

Installing only writes the file; `start`/`stop` are the explicit, visible steps that load and unload
it. A launchd job gets no shell environment, so the plist carries `AI_BARRIER_HOME` when one was
set at install time, and the config path is always passed explicitly.

### 9. Dock-pinnable wrapper apps (`ai-barrier launcher`)

`~/Applications/<Tool> (AI Barrier).app` is a plain bundle whose executable is a shell script that
execs `ai-barrier launch <id>`, which execs `sandbox-exec`, which execs the real app. Opened the
same way the Dock does (`open <bundle>`):

```
  cursor       Cursor           mode=block installed=yes
               pid 69859  Cursor: denied by kernel (sandboxed)
               pid 69992 (+6 helpers)  Cursor Helper: denied by kernel (sandboxed)
               pid 70066 (+1 helpers)  Cursor Helper (Plugin): denied by kernel (sandboxed)
$ lsappinfo info -only name,bundleid,executablepath <pid>
"LSDisplayName"="Cursor"  "CFBundleIdentifier"="com.todesktop.230313mzl4w4u92"
"CFBundleExecutablePath"="/Applications/Cursor.app/Contents/MacOS/Cursor"
```

Because the exec chain keeps one pid, LaunchServices identifies the running process as Cursor
itself (name, bundle id, icon), so the Dock behaves as if Cursor had been opened normally. The
wrapper copies the app's `.icns` so the pinned tile looks the same before launch.

Two behaviours around the single-instance handoff (§4) are now handled by `launch`:

* Opening the tile while the barrier'd instance is running hands off to it (exit 0), as before.
* Opening the tile while a **plain** instance is running used to hand off silently, leaving the
  user believing they were inside the barrier while the watcher kept the folder locked. It now
  refuses (exit 1, `launch-refused` event, Notification Center banner):
  `Cursor is already running outside the barrier (pid 70416, Cursor). Quit it, then open Cursor (AI Barrier) again.`

Since a Dock launch carries no environment, a non-default config path or `AI_BARRIER_HOME` is baked
into the wrapper script at install time, like the LaunchAgent. `Claude.app` is Electron (it ships
`Claude Helper (GPU).app`), so its catalog entry now passes `--no-sandbox` like Cursor; that
launch was not exercised here (Claude desktop is the captain's live app).

### 10. Catalog: pure-JS agents need argv, not the executable path

Also installed on this Mac: Opencode (`opencode-ai`, a Mach-O binary named `opencode.exe`),
Qwen Code (`@qwen-code/qwen-code`), Kimi Code (`@moonshot-ai/kimi-code`) and Pi
(`@earendil-works/pi-coding-agent`). The last three are JS entrypoints: to `proc_pidpath` they are
just `/opt/homebrew/bin/node`, so neither `executables` nor `pathPatterns` could ever match them.
`sysctl KERN_PROCARGS2` (same-user, no privileges) exposes argv, and for interpreter processes
(`node`, `bun`, `deno`, `python*`) the first non-flag absolute argument is the script; it is matched
by basename (the npm bin symlink is called `qwen`) and by literal/realpath package directory.
Non-interpreters are never attributed by their arguments, so `vim ~/.npm-global/bin/qwen` is not
"qwen", and relative script paths are ignored rather than guessed.

```
$ node ./qwen &                      # any script whose path ends in /qwen
$ ai-barrier status
  qwen         Qwen Code        mode=block installed=yes
               pid 61781  node: CAN READ FOLDER — outside the barrier
$ ai-barrier run --tool qwen -- qwen --version
0.22.3                               # runs inside the barrier like any CLI
```

Gemini CLI (`@google/gemini-cli`) is in the catalog on the same pattern but is not installed here.
`shim install` now skips tools that are not installed, so absent catalog entries cost nothing.
Caveat for shimmed CLIs that sandbox their *own* shell commands with Seatbelt (Codex CLI does on
macOS; Claude Code can): the kernel refuses nested profiles (§4), so inside the barrier that inner
sandbox cannot be applied and those tools will either fall back or fail to run commands. Not
measured here; check before shimming a lane that relies on it.

### 11. The lock's blast radius

The lock is `chmod 000` on the folder, so it locks the owner out too. Nothing available to a
same-user process can narrow that per process (that is §1 again), so week 2 attacked duration and
frequency instead:

| Change | Effect |
|---|---|
| `lockedPollIntervalMs` (default 100 ms, idle stays 500 ms) | Lock lifts within ~100 ms of the offending tool exiting instead of up to 500 ms; idle CPU unchanged |
| Per-tool `blockAction` | A tool set to `kill` never triggers the lock; the folder is locked only while a *lock*-action tool is the offender. Observed: with `qwen: kill`, the fake qwen was SIGTERMed and the `locked … while …` line lists only the lock-action tools |
| `launch` refuses a plain running instance | Removes the case where the user thinks they are inside the barrier but the lock stays on |
| Banners say what to do | "…is locked until you quit it" on lock, "…is yours again" on unlock, and the event names the launcher/shim to use next time |
| Dock tiles + shims + LaunchAgent | Fewer launches happen outside the barrier in the first place |

What remains, and matters on this Mac: every block-mode CLI agent that other automation starts
(the captain's Codex and Claude Code lanes) is an offender for as long as it runs, so with the
default catalog the folder is effectively locked whenever a lane is active. During testing the
scratch folder was locked by `claude-code`, `codex` and a `node_repl` process inside ChatGPT.app
for the whole run. The honest options are: start those lanes through the shims (they are then
contained and cost nothing — subject to the nested-sandbox caveat in §10), or set those tools to
`alert` and accept no protection from them. Faster idle polling does not help this case and was
left at 500 ms.

### 12. Should the protected folder live under `~/Documents`?

Recommendation: **yes, for GUI apps, as long as the captain's projects stay outside `~/Documents`**
(they do: the standing rule puts projects under `~/Developer`). Reasoning from what is already
measured:

* `sandbox_check` reflects TCC (§4, §6), and the watcher's "offender" test is exactly
  `sandbox_check(pid, file-read-data, folder)`. A Dock-launched Cursor/ChatGPT/Claude that has been
  denied Documents therefore shows as `denied by kernel (TCC)` and is *contained*: no lock, the
  captain keeps the folder, and no wrapper is needed for that launch. That is the biggest lock-UX
  win available without root, and it costs one "Don't Allow" click per app.
* It is a fence per app bundle for the whole of `~/Documents`, not per folder: the same "Don't
  Allow" also keeps Cursor out of every other Documents file, which is fine only if no Cursor
  project lives there.
* It does nothing for CLI tools: `claude`, `codex`, `qwen` inherit whatever the terminal app was
  granted, and the captain's terminal certainly has Documents access. Shims remain the mechanism
  for those.
* It is one click from gone: "Allow" on the prompt (or Full Disk Access for the app) lifts the
  fence until `ai-barrier tcc reset`. Nothing can *set* a deny programmatically (§ table).
* `~/Desktop` and `~/Downloads` get the same treatment; `~/Documents` is the least likely to have
  the app legitimately opened there.

Not re-tested this week (needs clicking the TCC prompt); §5 is the evidence that the deny takes
effect. No folder was moved.

### Revised next steps

1. Endpoint Security (unchanged; needs the entitlement).
2. Root watcher mode via `fs_usage` (unchanged).
3. ~~LaunchAgent and Dock wrappers~~ — shipped (§8, §9).
4. Move the folder under `~/Documents` and `tcc reset` the GUI apps once (§12).
5. Start automation-driven agent lanes through the shims, after checking their own sandboxing
   still works inside ours (§10/§11).

## M1 (2026-09-03): hardened root install mode

Goal: an AI agent running as the captain cannot switch the barrier off, and the log says who read
what. Mechanism: POSIX ownership by root, the launchd system domain, `fs_usage`. Built on this Mac
**without** sudo (the session had no password), so the spikes below split into what was measured
as a normal user and what `scripts/acceptance-m1.sh` measures the first time the captain runs it.

### 13. Spikes

**(a) A non-root user cannot bootout or signal a system-domain job — confirmed.** launchd checks
the caller before it even looks the label up, so this was provable without installing anything:

```
$ launchctl bootout system/dev.ai-barrier.spike-nonexistent
Boot-out failed: 1: Operation not permitted          # system domain: refused before lookup
$ launchctl kill SIGTERM system/dev.ai-barrier.spike-nonexistent
Not privileged to signal service.
$ launchctl bootout gui/502/dev.ai-barrier.spike-nonexistent
Boot-out failed: 3: No such process                  # own domain: the lookup happens
```

`launchctl print system/<label>` *is* readable as a normal user, which is what `doctor` and
`status` use to report the daemon's pid without sudo. And `kill(2)` on a root process from a
non-root uid is EPERM by POSIX; the acceptance script asserts both.

**(b) `fs_usage` cost — not measured here.** `fs_usage` and `ktrace` both refuse to run as
non-root (`'fs_usage' must be run as root...`), and this session could not sudo. The acceptance
script prints lifetime `%cpu`/rss of `fs_usage` and the daemon at idle and after activity, and
`--real-cursor` samples it while Cursor has the scratch file open. **The numbers are still owed.**

**(c) `fs_usage`, as settled, with two format facts from its man page that shaped the parser:**
wide mode appends the kernel **thread id** to the process name (`Cursor.1234567`), not the pid,
and the name is the 16-byte comm (`Cursor Helper (P`); long pathnames are trimmed from the *left*
by default and from the right with `-F`. `ktrace trace --ndjson` would give raw kdebug records
with pids but no decoded pathnames (that is what fs_usage adds on top of the same kdebug stream), so
it would not be cheaper, only more work. Decision: `fs_usage -w -e -F -f filesys`, no process
list (so it never has to be restarted as tools come and go), everything filtered by path in the
daemon.

### 14. What the root mode does, and how attribution gets back to a pid

* **Layout.** `/Library/PrivilegedHelperTools/ai-barrier` (the daemon's and the shims' binary),
  `/etc/ai-barrier/config.json`, `/var/db/ai-barrier/{lock.json,events.log}`,
  `/Library/LaunchDaemons/dev.ai-barrier.watch.plist`, all root:wheel 755/644. Chosen over
  `/Library/Application Support` and `/Library/Logs` because those are group-admin writable: an
  admin-user process could `mv` a root-owned subdirectory aside and plant its own binary for
  launchd to respawn. The parents used here are root-only.
* **Lock = chown root + chmod 000.** `chmod` is permitted to the owner or root, so a chmod-only
  lock can always be undone by the folder's owner (§7, §11). Taking ownership closes that; the
  original uid/gid/mode are recorded in the root-owned `lock.json` and restored on unlock, on
  daemon exit, and by `uninstall --system`. `FolderLock.tampered` now also fires when the owner is
  no longer root.
* **All users' processes.** As root the scanner snapshots every uid; `sandbox_check`, `libproc`
  and `KERN_PROCARGS2` all work across users for root, so the block/alert/contained logic is
  unchanged.
* **Attribution.** Each fs_usage line inside the folder is matched to the daemon's own process
  table: tool processes plus their descendants (a `cat` under Claude Code is Claude Code). Name
  match is exact, or prefix when the record name is 16 bytes (comm truncation). Several same-named
  candidates are disambiguated by asking the kernel who owns the thread:
  `proc_pidinfo(pid, PROC_PIDTHREADID64INFO, tid)` succeeds only for the pid the 64-bit thread id
  belongs to (`PROC_PIDLISTTHREADS` returns port handles, not those ids — measured, see
  `testKernelThreadLookupOnSelf`). `read`/`write` lines carry only an fd, so the path is remembered
  from that thread's `open`. Metadata-only calls are dropped; one `access` per (tool, file, verb)
  per `accessCooldownSec`. Denied attempts (`[  1]` from a sandbox, `[ 13]` from the lock) are
  logged as `was denied …`, no banner.
* **Banners.** A LaunchDaemon has no UI session, so the daemon writes the banner text into the
  event's JSON and `ai-barrier notify-agent` (LaunchAgent `dev.ai-barrier.notify`, per user) tails
  the log and posts it. Killing the helper loses banners, never enforcement.
* **Harness.** `--system-root <dir>` / `AI_BARRIER_SYSTEM_ROOT` prefixes the whole layout and
  suffixes the labels with `.harness`, so the acceptance script bootstraps a throwaway daemon into
  the real system domain from a root-owned scratch root and removes it on exit. Nothing under
  `/Library`, `/etc` or `/var/db` is touched.

### Not yet verified (needs the captain's sudo)

Everything in §14 that touches root is exercised only by unit tests of the pure parts (plist
shape, parser, attributor, lock state, doctor checks) and by `scripts/acceptance-m1.sh`, which had
not been run when this was written. Specifically unproven on this Mac: `launchctl bootstrap
system` from the harness path, the daemon's `fs_usage` stream shape on macOS 26.2 (the parser is
tolerant of the documented column variants, and a dead stream is reported once as
`attribution-lost` while the lock and kernel verdicts keep working), and the (b) numbers.
