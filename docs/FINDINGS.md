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
  `/Library`, `/etc` or `/var/db` is touched. Debug builds only since 2026-10-01 (§21.2): the
  script runs a debug CLI.

### Not yet verified (needs the captain's sudo)

Everything in §14 that touches root is exercised only by unit tests of the pure parts (plist
shape, parser, attributor, lock state, doctor checks) and by `scripts/acceptance-m1.sh`, which had
not been run when this was written. Specifically unproven on this Mac: `launchctl bootstrap
system` from the harness path, the daemon's `fs_usage` stream shape on macOS 26.2 (the parser is
tolerant of the documented column variants, and a dead stream is reported once as
`attribution-lost` while the lock and kernel verdicts keep working), and the (b) numbers.

## M2 (2026-09-03): the vault — closed until a human opens it

*Superseded in part by §21 (M8): the Secure Enclave / Touch ID wrap measured in 15.1 and the
`--touch-id` step below were replaced by the owner key; the keychain measurements still hold.*

Spikes for the closed-until-human folder mode, run as the same non-root user on this Mac
(macOS 26.2, MacBook Air M3 `Mac15,12`, Secure Enclave and Touch ID hardware present, but **no
fingerprint enrolled for this user**: `bioutil -c` → `0 biometric template(s)`), against scratch
images in a scratch directory. Nothing under the real config was touched; one 12-second mount
under `~/Documents/.aib-spike-mnt` was made for §15.5 and removed. What shipped on the back of
them: `Sources/AIBarrierKit/{Vault,VaultKey}.swift`, `ai-barrier vault …`, the vault branch of the
watcher, and `scripts/acceptance-m2.sh`.

### 15. Five things the plan assumed, measured

#### 15.1 A keychain item behind `SecAccessControl` is impossible without the paid program; the Secure Enclave is not

Every keychain variant with a biometric ACL fails from an ad-hoc binary (`swiftc` output, and the
same for anything `swift build` makes). Legacy login keychain, no ACL, is the only one that works:

| `SecItemAdd` from an ad-hoc binary | Result |
|---|---|
| data-protection keychain (`kSecUseDataProtectionKeychain`) + `.biometryCurrentSet` ACL | `-34018 A required entitlement isn't present` |
| data-protection keychain, no ACL | `-34018` |
| legacy login keychain + `.biometryCurrentSet` ACL | `-34018` |
| legacy login keychain, no ACL | `0`, readable back |
| any of the above with `keychain-access-groups` in an ad-hoc signature | **process killed by AMFI** (`exit 137`) before `main` |
| with `com.apple.application-identifier` only | runs, still `-34018` |

The missing entitlement needs a provisioning profile, which only the Developer Program issues; a
free self-signed certificate does not change that (it cannot carry a profile either). A self-signed
identity would only have fixed the *legacy* keychain's per-app ACL, whose designated requirement
for an ad-hoc build is the cdhash (`designated => cdhash H"722af0…"`, a different one per build),
so every rebuild would have re-prompted "ai-barrier wants to use your confidential information".

The Secure Enclave needs none of that. From the same ad-hoc binary, CryptoKit's
`SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl:)` creates a key whose ACL the SE itself
enforces, and its `dataRepresentation` (324 bytes with `.privateKeyUsage`, 427 with
`.userPresence`) is a blob the SE wrapped with its device key: it restores and works from a
*different build* of the program, and is useless on any other Mac. Measured:

```
[privateKeyUsage]   build one: unwrapped -> the-image-password…    build two: unwrapped -> …  (no human check)
[userPresence]      build one: refused: LAError -1004 "User interaction is required." AvailableMechanisms=(2)   build two: same
[biometryCurrentSet] create: LAError -1000 "Failed to get bio catacomb UUID for user 502."  (= no fingerprint enrolled)
```

(`SecKeyCreateRandomKey` with `kSecAttrTokenIDSecureEnclave` also works from an ad-hoc binary,
but the raw Security API does not expose the blob for a non-permanent key — `SecKeyCopyAttributes`
has no `kSecValueData` — and a permanent one goes into the data-protection keychain, which is
`-34018` again. CryptoKit is the route.)

**Shipped:** `VaultKey` wraps the image password as ECDH(ephemeral P-256, SE key) → HKDF-SHA256 →
ChaChaPoly, stored next to the image as `Name.vaultkey` (mode 600). Unwrapping is the SE
key-agreement, which the SE gates behind the ACL: `.biometryCurrentSet` for `presence: biometry`
(default), `.userPresence` for `biometry-or-password` (Macs without Touch ID, or until a
fingerprint is enrolled — `vault create` refuses `biometry` on a Mac where it cannot work, which
this one is until the captain enrols a finger). This is stronger than the plan's keychain design:
the human check is enforced by the Secure Enclave, not by our binary; a rebuilt, copied or patched
binary changes nothing; root, a disk clone and a copied keychain get ciphertext plus a blob only
this Mac's SE can use. It is what M8 called "Secure Enclave-bound vault keys". The cost is the
same as Apple's: re-enrolling fingerprints invalidates a `.biometryCurrentSet` key, so `vault
create`/`migrate` print a **recovery key** (the image password, base64) exactly once and never
store it; `vault open --recovery` takes it from the terminal.

**Not verified here:** the Touch ID prompt itself, end to end — impossible with no enrolled
fingerprint, and it needs a human at the sensor regardless. `scripts/acceptance-m2.sh --touch-id`
is the captain's step; everything else the script proves with `--recovery`.

#### 15.2 TCC: a mounted disk image is *not* a "removable volume", but the Documents fence follows the mount point

The mounted image looks removable to the kernel and to `diskutil` (`statfs` flags carry
`MNT_REMOVABLE`; `Removable Media: Removable`, `Device Location: External`, `Protocol: Disk
Image`), yet the kernel oracle says TCC does not gate it. A compiled app with a fresh, never-seen
bundle id, launched through LaunchServices (`open FakeReader.app`, so it is its own responsible
process with no decisions on file), asked via `sandbox_check(pid, file-read-data, path)`:

| Folder | Verdict for the fresh app |
|---|---|
| image mounted in the scratch dir | CAN READ (no TCC) |
| the scratch dir itself | CAN READ |
| `~/Documents` | denied by kernel (TCC) |
| image mounted at `~/Documents/.aib-spike-mnt` | denied by kernel (TCC) |
| a sub-folder inside that mount | denied by kernel (TCC) |
| the same mount point, unmounted (empty dir) | denied by kernel (TCC) |

Control on the same runs: this session's `bash` shows `denied by kernel (TCC)` for `~/Documents`,
the terminal's `zsh` shows `CAN READ` (the terminal app's grant). Caveat: no physical USB volume
was available to calibrate the removable-volume service against, so "the oracle reports the
undecided state as denied for Documents but allowed for the image" is the evidence, not a prompt
observed. **So:** spike 1's "free second fence" does not come from the image; it comes from
*where the mount point is*. The default recommendation stays "mount point under `~/Documents`"
(the fence applies to the mount point by path, mounted or not), and `vault status`/`doctor` say
which case applies.

#### 15.3 `hdiutil detach -force`: EIO for held files, Cursor survives, 0.1–0.3 s

A process holding a file open across the forced detach (unbuffered `os.pread`, `fstat`, re-`open`,
`getcwd`, all on the mount):

```
holder t+0.0s: pread OK 4096B; fstat OK; open OK
"disk8" ejected.
holder t+1.6s: pread errno 5 (EIO: Input/output error); fstat errno 9; open errno 2 (ENOENT)
```

Anything the process had already read stays in its own memory (Python's buffered reader kept
serving its 4 KB buffer after the detach); the vnode is what gets revoked. Timing of the three ways
to force it, each with a holder in place: `hdiutil detach -force <mountpoint>` 0.29 s (the very
first detach of a freshly created volume took 10.8 s once, never again; unexplained), `diskutil
unmount force` 0.20 s but leaves the image attached (then `hdiutil detach <dev>` 0.02 s), `umount
-f` as the user 0.07 s, also leaves it attached and then `hdiutil detach <mountpoint>` cannot find
it. Shipped: `detach -force` by mount point, falling back to unmount + detach by device.

Cursor: opened the mounted folder as its workspace as the first (plain, Dock-style) instance, 7
processes; `detach -force` took 0.12 s; all 7 processes alive 4 s later, 0 new crash reports in
`~/Library/Logs/DiagnosticReports`, quit cleanly via AppleScript. (`lsof +D` found no Cursor
handles on the mount at that moment, so this is "Cursor with a vanished workspace", not "Cursor
mid-write".) End to end with the watcher (scratch config, one fake block-mode tool): the volume is
gone **0.24 s** after the tool appears (100 ms poll while a vault is open, plus the detach), the
mount point is sealed, the session cleared, `node evil.js` reading the path gets `EACCES`, and
`vault open` refuses while the tool still runs.

#### 15.4 The decrypted container is readable through `/dev/rdiskN` while mounted

While attached, the image's container device is owned by the user (`crw------- Guestyyyyyyyy
/dev/rdisk9`) and `dd if=/dev/rdisk9` succeeds — APFS superblock and all, i.e. the *decrypted*
container; the disk-image driver decrypts below it. The volume's own device (`rdisk9s1`) is
`Permission denied` and the block devices are `Resource busy`; after detach the nodes are gone.
So a same-user process does not need the mount point at all while the vault is open. Shipped: the
Seatbelt profile for a vault config also denies `file-read* file-write* (regex #"^/dev/r?disk[0-9]")`
and the image path (sandboxed `ls -l /dev/disk0` → `Operation not permitted`; `check` asserts
it). For unsandboxed processes only the eject helps, which is another reason it is the reaction.

#### 15.5 Backups and iCloud

* **Time Machine:** `tmutil addexclusion <bundle>` works without sudo and is sticky (xattr
  `com.apple.metadata:com_apple_backup_excludeItem`); `vault create` applies it, `doctor` checks
  it. This Mac has no Time Machine destination, so real backup behaviour of a bundle was not
  observed. **Implication for the captain, plainly: the vault is not in Time Machine.** Its backup
  is a copy of the closed `.sparsebundle` made by hand (ciphertext; safe to put anywhere) plus the
  recovery key kept off this Mac. Dropping the exclusion instead puts ciphertext bands into every
  backup, which is fine for confidentiality but churns 8 MB bands for every small change.
* **iCloud Drive:** Desktop & Documents sync is **on** for this account (`~/Library/Mobile
  Documents/com~apple~CloudDocs/{Desktop,Documents}` are the symlinks). A bundle in `~/Documents`
  would be uploaded band by band, and Optimize Mac Storage could evict bands and break the mount.
  A mount *inside* `~/Documents` showed no `bird`/`fileproviderd`/`cloudd` log activity for the
  probe file in 12 s and the mount root carried none of the parent's file-provider xattrs, which is
  weak evidence that the sync does not cross into the mounted volume; not proven. Shipped: the
  image defaults to `~/Library/Application Support/ai-barrier/vaults/<Name>.sparsebundle`, and
  `vault create`/`status`/`doctor` warn when it is under `~/Documents`, `~/Desktop` or `~/Library/
  Mobile Documents`.

#### 15.6 Smaller facts that shaped the code

* Sparse bundle creation takes ~1 s; a 64 MB test image occupies 18 MB on disk from the start
  (APFS container overhead), so the default ceiling is 64 GB and the size only matters as a
  maximum. `hdiutil create/attach -stdinpass` take the password on stdin, never in argv.
* `-mountpoint <folder>` mounts the image *at* the protected folder path, so the M0 Seatbelt
  profile, the shims and the launchers keep denying the same path; `-nobrowse -noautoopen` keeps
  Finder from treating it as a new disk. `.metadata_never_index` is written at the volume root on
  creation, so Spotlight never indexes it while mounted; `grep -r`/`strings` on the bundle find no
  plaintext (asserted by a unit test with the real `hdiutil`).
* While closed the mount point is an ordinary empty directory; a first end-to-end run showed a
  file could be saved "into the vault" while it was closed and would then be hidden under the
  mount. So the closed mount point is sealed `chmod 000` (`cat`/`ls`/writes get `EACCES`;
  diskarbitrationd mounts over it regardless), `vault open` refuses when it is not empty, and
  `doctor` reports strays. This is an accident guard, not a boundary: the owner can chmod it back.
* The open window is enforced twice: the watcher (any mode) closes an expired session, and `vault
  open` spawns a detached `vault autoclose` helper (reparented to launchd) so the window ends even
  with no watcher running. The helper exits when the session file changes or the volume is gone,
  and `vault close` kills it.
* **Known gap, as the plan states:** during an open window an unsandboxed tool that is *not* in the
  catalog reads freely (`node evil.js` printed the secret while open). M3 removes it.

### Revised next steps

1. The captain: enrol a fingerprint, run `scripts/acceptance-m2.sh --touch-id` (Touch ID end to
   end), then `vault migrate` the real folder.
2. M3 (AI user) closes the open-window gap; M8's SE-key item is done early by 15.1.

## M3 (2026-09-03): the AI user — deny by construction

Goal: a protected folder is unreadable to AI agents regardless of tool, catalog, launch path or
sandbox, because the agents run as a **different macOS user** and the folder is `chmod 700` and
the captain's. §1 showed an ACL cannot name a process; it can name a user, so the AI becomes one.
Built on this Mac as the same non-root user as M1/M2 (`sudo` needs a password this session does
not have), so the spikes split again into what was measured here and what
`scripts/acceptance-m3.sh` measures the first time the captain runs it. Shipped:
`Sources/AIBarrierKit/AgentUser.swift`, `ai-barrier user …`, `grant`/`revoke`, the user mode of
`run`, the watcher's uid rule, `doctor`'s agent checks, and the acceptance script.

### 16. Spikes

#### 16.1 Measured here, without root

* **The captain's home is `750`, group `staff`, with `group:everyone deny delete`.** Every local
  user `sysadminctl` creates is in `staff`, so a standard `ai` user *can* walk into the home and
  read anything left group-readable: on this Mac `~/.gitconfig` (644), `~/.config` (755, which
  holds `ai-barrier/config.json`), `~/.npm`, `~/.local` (755, which is why `~/.local/bin/claude`
  is executable by it), `~/Developer` (755) and `~/.ssh` (**755** here, keys presumably 600). What
  it cannot enter: `~/Documents` (700), `~/.claude` (700, so `.credentials.json` 600 is doubly
  closed), `~/.claude.json` (600). So the plan's premise holds exactly as stated: *the protected
  folder* is sealed by its own mode; the rest of the home is as private as the captain left it.
  `ai-barrier user status` lists what the agent can see at the top level, and `doctor` fails if
  the protected folder (or a mounted vault) is reachable by the agent.
* **ACL inheritance does the collaboration.** As the owner, no sudo: `chmod +a "<user> allow
  list,search,read,…,delete_child,…,file_inherit,directory_inherit"` on a directory makes every
  file and directory created inside it afterwards carry an `inherited` copy (files get the
  file-vocabulary form: `read,write,execute,delete,append,…`). Inheritance is per directory, not
  per creator, so one inheritable entry *for the captain* on the project means files the agent
  creates (owner `ai`, mode 644 under sudo's default umask 022) are still writable by the
  captain. Existing files do **not** inherit; `grant` walks the tree with `find -type d|f -exec
  chmod +a`, which never follows a symlink, because `chmod -R` does follow one when it sets an
  ACL (it errored on a dangling link, i.e. it tried the target) and a project symlink into the
  protected folder would otherwise drag the entry onto it. Adding the same entry twice is a
  no-op. Removing the entry from the top directory alone leaves every child's inherited copy in
  place, so `revoke` walks the tree too; `chmod -a` with the directory-form text matches the
  inherited file-form entry, and `inherited` is not accepted in the text. `acl_get_link_np` +
  `acl_to_text` give `user:<uuid>:<name>:<uid>:allow,inherited,file_inherit,directory_inherit:<perms>`,
  which `ACL.entries` parses without spawning `ls`.
* **`chmod +a "ai allow …"` cannot be written until the user exists** (`Unable to translate 'ai'
  to a UUID`, the same error as §1), which is why the unit tests use `daemon` as a stand-in and
  `grant` refuses without the account.
* **`visudo -cf <file>` works unprivileged**, so the sudoers rule is unit-tested against the real
  parser. **`sudo -n -l -u <user> <cmd>`** answers "would this be allowed" without running it
  (`sudo: a password is required`, exit 1, when there is no rule), which is what `run`, `user
  status` and `doctor` use. `/etc/sudoers.d` exists and is included on macOS 26.2; file names with
  a dot are ignored there, hence `ai-barrier-<user>`. sudo is 1.9.17p2.
* **libproc is not per-user for reading.** `proc_pidpath`/`PROC_PIDTBSDINFO` on another user's
  pid work from an unprivileged process, so `status` can list the agent's tool processes without
  root (the watcher's uid filter was a choice, not a limit).
* Claude Code 2.1.259 keeps its OAuth credentials in **both** the login keychain (`Claude
  Code-credentials`) and `~/.claude/.credentials.json` (600), has `claude setup-token` for a
  long-lived token and honours `CLAUDE_CODE_OAUTH_TOKEN`/`ANTHROPIC_API_KEY`; its state is
  `~/.claude` (700) and `~/.claude.json` (600), and the binary is `~/.local/bin/claude →
  ~/.local/share/claude/versions/<v>`, so the sudoers rule names the symlink, which survives updates.

#### 16.2 Owed to the acceptance script (needs the captain's sudo)

`scripts/acceptance-m3.sh` creates a **harness user `aiharness`** (never the real `ai`), the
sudoers file `/etc/sudoers.d/ai-barrier-aiharness`, ACLs on a scratch project under
`/private/tmp`, and removes all of it on exit, asserting each removal. It prints, in order: the
account facts (uid ≥ 501, not admin, hidden, home), the sudoers scope (`sudo -l` says yes for
`claude`, no for `/bin/sh`), **structural denial** (`cat`, `ls`, python `open()` and a write on the
folder as the harness user, with no watcher running: expected `Permission denied` / `Errno 13`),
grant/revoke round trip (agent writes, captain edits and deletes the agent's files, revoke removes
every inherited entry), the daily-driver facts (HOME under `sudo -H`, umask, tty ownership under
sudo's pty, keychain and ssh-agent unreachable, which top-level home entries are visible, `git
status`/`commit` as the agent inside the captain's repo and the resulting author), `--real-claude`
(Claude Code through the shim path: EACCES on the folder, read + write on the project, where it
kept its state as the agent), the GUI spike (§16.3) and the watcher classification (§17).
**None of that had been run when this was written.**

Predicted from the facts above and coded for, to be confirmed by the script:

| Expectation | Why | Coded |
|---|---|---|
| `sudo -u ai claude` runs with the *captain's* HOME unless `-H` | macOS's stock sudoers keeps `HOME` (`env_keep`), so the tool would try the captain's 700 `~/.claude` and fail | `run` passes `-H` |
| git refuses the captain's repo as `ai` (`dubious ownership`) | git ≥ 2.35.2 checks the owner of `.git` | mirrored `~ai/.gitconfig` sets `safe.directory = *` |
| commits made as `ai` carry the captain's identity | copied from the captain's `[user]` into `~ai/.gitconfig`; `GIT_AUTHOR_*` env preserved too | `Mirror.sync`, `preserveEnv` |
| no SSH as `ai` | the agent socket dir (`/private/tmp/com.apple.launchd.*`) is 700 the captain's, keys are 600 | documented; use HTTPS + token, or a deploy key in `~ai/.ssh` |
| no keychain as `ai` | the captain's login keychain is theirs; `ai` has none until something creates one | token by env (`CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_API_KEY`), or `sudo -u ai -H claude /login` once, which writes `~ai/.claude/.credentials.json` |
| interactive TUIs work | sudo 1.9.17 defaults to `use_pty`, the agent owns the new pty; inherited fds work either way | nothing needed; script prints tty owner |

#### 16.3 GUI tools as another user: not attempted beyond a probe

The plan expected "not cleanly". The mechanism facts: a process whose uid is not the console
session's owner has no Mach bootstrap in that session and WindowServer refuses it
(`_RegisterApplication(), FAILED TO establish the default connection to the WindowServer`), and
LaunchServices refuses `open` for another uid. `launchctl asuser` changes the bootstrap namespace,
not the uid, and nothing in this design should hand the agent a session anyway. The script probes
both (`TextEdit` binary and `open -a TextEdit` as the harness user, `--real-cursor` for Cursor
with `--no-sandbox` and a scratch user-data dir) and records whether a window appears. **Decision
as planned: M3 is CLI-only; GUI tools stay on M2's Seatbelt + vault.** If the probe surprises,
this section is where the evidence goes.

### 17. What the user mode does

* **`user create` (sudo).** `sysadminctl -addUser <name> -fullName "AI Barrier agent" -shell
  /bin/zsh -home /Users/<name> -password <32 random bytes, never stored>`, then `dscl … IsHidden 1`
  and a `Comment` marker so `user remove` never deletes an unrelated account of that name. No
  `-admin`; primary group `staff`; nobody can log in as it (`sudo -u` needs no target password).
  `/bin/zsh` rather than `/usr/bin/false` because agents spawn `$SHELL`. Then: mirror the captain's
  tool config (`Mirror.specs`: settings, instructions, commands, agents, skills; never credentials,
  history or sessions) into the agent's home, chowned to it, plus `.gitconfig` `[user]` and
  `[safe]`; write `/etc/sudoers.d/ai-barrier-<name>` (root:wheel 440, after `visudo -cf`):
  `Cmnd_Alias AI_BARRIER_AGENTS = <real path of every installed shimmed tool>` and `<captain>
  ALL=(<name>) NOPASSWD:SETENV: AI_BARRIER_AGENTS` — the captain may start *those binaries* as the
  agent and nothing else, and `SETENV` is what lets `--preserve-env` through; seal the protected
  folder (`chmod g-rwx,o-rwx`); record `"agentUser": {"name": …}` in the captain's config. The
  command prints all five steps and asks before doing them.
* **`grant <dir>` (as the captain).** Refuses the protected folder, anything inside or containing
  it, the vault image, `/` and the home, and directories the captain does not own. Adds the
  captain's inheritable entry and the agent's to the directory, then to every existing
  subdirectory (both) and file (agent only), records the directory in `~/.ai-barrier/grants.json`,
  and lists ancestors the agent cannot traverse with the `chmod +a "<name> allow search"` to fix
  each (traverse without listing). `revoke` reverses it tree-wide; `revoke --all` and `user
  remove` use the registry.
* **`run` in user mode.** When the config has `agentUser` and the tool is `block`, the shim path
  (`ai-barrier run --tool claude-code -- claude …`) becomes `sudo -n -H -u <name>
  --preserve-env=<list> -- <real> …` instead of `sandbox-exec`: `-n` so a missing rule is an error
  (checked first with `sudo -l`, with the fix in the message), `-H` for the agent's HOME, the shim
  dir stripped from `PATH` so a nested `claude` cannot re-enter the shim (sudo from the agent has
  no rule and would prompt for a password nobody knows), a warning when the cwd is not granted.
  The Seatbelt profile is **not** applied on top: the denial is the mode bits, and skipping the
  sandbox gives tools that sandbox their own commands (§10) their inner sandbox back. Terminal,
  tty and cwd stay the captain's. GUI `launch` is untouched.
* **Watcher.** A block-mode tool process whose uid is the agent's is *contained*
  (`contained-tool … running as uid N (the agent user); POSIX denies it`), whatever
  `sandbox_check` says — the kernel oracle only knows Seatbelt and TCC, not mode bits, and would
  otherwise call every agent process an offender and lock the folder. The same tool running as the
  captain is an offender exactly as before. The per-user watcher never sees the agent's processes
  (uid filter); the root daemon does, and applies the rule.
* **`doctor` / `user status`.** Account exists, standard, hidden; `sudo -l` per shimmed binary;
  folder (or mounted vault) unreachable by the agent; every grant still carries its entry and is
  reachable; top-level home entries the agent can see.
* **What `user remove` leaves.** Nothing: grants revoked from the registry, sudoers file deleted,
  `sysadminctl -deleteUser -secure` (or `--keep-home`), `agentUser` dropped from the config,
  registry deleted. The account is refused unless it carries the marker (`--force` overrides).

Known limits of this mode, by design: a granted project is readable by every local user if its
mode says so (grant/revoke govern the agent's *write* access and its access to 700 trees; make a
project `750`/`700` for privacy); a symlink target outside a granted tree is not granted; the
agent still sees the network and the whole of `/usr`, `/opt`, `/Applications`; and while a vault
is open its mounted root must not be group/other-readable (`doctor` checks; `chmod 700` the mount
point while open).

### Revised next steps

1. The captain: `scripts/acceptance-m3.sh --real-claude` with `CLAUDE_CODE_OAUTH_TOKEN` exported
   (from `claude setup-token`), read §16.2's table against its output, then decide on
   `sudo ai-barrier user create` for real and whether the firstmate lanes move to the `ai` user
   (plan §10 default: they keep running as the captain until this is workable day to day).
2. If the home exposure (§16.1) is unwanted: an `ai` user in its own primary group instead of
   `staff` closes the 750 home entirely; `grant` would then also add traverse entries to `~` and
   `~/Developer`. Not built; one flag and a `dseditgroup` away.

## M4 (2026-09-05): every GUI launch path

The two mechanism spikes were run before implementation. Both stayed inside the captain's hard
boundary: LaunchServices registration was changed only for throwaway dummy bundles, and Cursor's
updater was exercised only against APFS-cloned scratch copies of `Cursor.app`. The real
`/Applications/Cursor.app` was never unregistered, launched, updated or modified.

### 18.1 LaunchServices does prefer the wrapper after takeover, and undo restores the original

Two bundles named `AI Barrier M4 Probe 982b1a.app` were created in a scratch directory. Each had a
different bundle identifier and an `LSBackgroundOnly` Mach-O executable that wrote either `real`
or `wrapper` to a marker and exited. This kept the probe headless. The exact registration and
launch sequence was:

```sh
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSR" -f "$REAL"
open -g -a 'AI Barrier M4 Probe 982b1a'

"$LSR" -u "$REAL"
"$LSR" -f "$WRAPPER"
open -g -a 'AI Barrier M4 Probe 982b1a'

"$LSR" -u "$WRAPPER"
"$LSR" -f "$REAL"
open -g -a 'AI Barrier M4 Probe 982b1a'
```

Real output (the marker names which bundle LaunchServices executed):

```text
CONTROL LAUNCHED: real
TAKEOVER LAUNCHED: wrapper
UNDO LAUNCHED: real
POST-CLEANUP MATCHES:
```

Before the first launch, `lsregister -dump` showed the control at its exact scratch path with
`name` and `displayName` both `AI Barrier M4 Probe 982b1a`; after final unregister, the dump had no
matching path or identifier. **Answer: yes.** Explicitly unregistering the original and
force-registering a distinct bundle under the original display name makes `open -a <name>` choose
the wrapper. Reversing those operations restores the original. Spotlight and Open With use the
same LaunchServices registration database; the headless `open -a` probe exercises that selection
without taking focus.

The shipping takeover wrapper also copies the original's `CFBundleDocumentTypes`,
`CFBundleURLTypes`, and imported/exported UTI declarations. The display-name swap is sufficient
for Spotlight and `open -a`, but those declarations are what keep the wrapper registered for the
original's Open With document roles and URL launches. The ordinary suffixed Dock wrapper does not
copy them, avoiding duplicate Open With entries when takeover is not requested.

A `scheme://` launch is not argv: it arrives as a GetURL Apple Event
(`kInternetEventClass`/`kAEGetURL`), which is why the original shell wrapper could register a URL
role but could not service it. The shipping wrapper now contains the compiled
`ai-barrier-launcher` helper. It forwards argv/open-file document paths, installs a GetURL handler,
and sends both through `ai-barrier launch <id> -- …`; it runs with a prohibited activation policy
and never takes focus. Because GetURL is delivered separately from the launch itself, an
argument-free start waits briefly before it is treated as Spotlight, and a GetURL that arrives
after that fallback is forwarded as a second `ai-barrier launch` instead of being discarded. The
same binary in the suffixed Dock wrapper (`takeover: false`, no URL or document claim) takes the
other branch and `execve`s `ai-barrier launch`, keeping the single-pid chain of §11. The helper is packaged beside `ai-barrier`, and launcher installation fails
loudly if that sibling binary is missing, so the URL claim and its receiver cannot ship separately.

`scripts/acceptance-m4.sh` strips Cursor's real URL and UTI declarations from its clone, adds the
unique `aibm4-982b1a:` fixture scheme, and launches that scheme through LaunchServices with
`open -g`, not by handing the helper a URL string. The probe received the exact URL inside the
sandbox, document forwarding still matched byte-for-byte, and Cursor's claims stayed unchanged:

```text
ok: actual URL-scheme launch reached the compiled helper and barrier unchanged
ok: Open With document path arrived at the barriered app unchanged
ok: real /Applications/Cursor.app remains registered and untouched at version 3.18.25
```

Another fixture fact still matters: LaunchServices registered a shell-script app bundle but did
not execute its script. LaunchServices acceptance fixtures need a real Mach-O executable.

### 18.2 Cursor's own updater did not re-register the replaced scratch bundle

Cursor 3.18.25 ships Squirrel's real `ShipIt` executable at
`Cursor.app/Contents/Frameworks/Squirrel.framework/Resources/ShipIt`. Two clone-on-write copies of
the 847 MB app were made with `cp -cR`: an unregistered target and a same-signed update source.
`ShipItState.plist` is JSON despite its suffix; it named only the scratch URLs and set
`launchAfterInstallation` false. The probe then ran:

```sh
"$LSR" -u "$SCRATCH_TARGET"
"$LSR" -u "$SCRATCH_UPDATE"
"$LSR" -dump | rg -F "$SCRATCH_TARGET"       # no output
"$SHIPIT" dev.ai-barrier.m4.shipit.probe "$STATE"
"$LSR" -dump | rg -F "$SCRATCH_TARGET"       # no output
```

Real updater output, abbreviated only to the relevant operations:

```text
Detected this as an install request
Beginning installation
Moving bundle from .../target/Cursor.app/ to .../T/dev.ai-barrier.m4.shipit.probe.../Cursor.app
Moving bundle from .../T/dev.ai-barrier.m4.shipit.probe.../Cursor.app to .../target/Cursor.app/
Installation completed successfully
AFTER SHIPIT (scratch target registration):
TARGET VERSION: 3.18.25
UPDATE SOURCE EXISTS: no
```

The exact scratch target path was absent from `lsregister -dump` both before and after the
successful installation. **Answer: no, not on this measured Squirrel replacement path.** ShipIt
does not itself register the replacement. M4 still records the installed bundle version and has
the watcher reassert takeover when that version changes, because filesystem discovery or a future
updater revision can add the real app back later.

After both spikes, `open -Ra Cursor` succeeded and `lsregister -dump` still showed
`/Applications/Cursor.app`, identifier `com.todesktop.230313mzl4w4u92`, version `3.18.25`. No
scratch registration or updater directory remained, and free disk space stayed at 16 GiB.

### 18.3 Name lookup only covers LaunchServices application domains

The first undo acceptance fixture put its scratch original below `/private/tmp`. Restore correctly
put that exact path back in `lsregister -dump`, but `open -a` could not resolve its display name.
The location-vs-cache counterfactual was:

```sh
open -g "$APP"                       # restored /private/tmp bundle, by path
open -g -a "$NAME"                  # immediately, after 2s, and after 5s
"$LSR" -f "$APP"
open -g -a "$NAME"                  # after forced re-registration
"$LSR" -u "$APP"
mv "$APP" "$HOME/Applications/$NAME.app"
"$LSR" -f "$HOME/Applications/$NAME.app"
open -g -a "$NAME"
```

Real output:

```text
ok: restored original launches by path
Unable to find application named 'Cursor M4 Scratch 982b1a'
ok: name lookup still fails from /private/tmp after 0s
Unable to find application named 'Cursor M4 Scratch 982b1a'
ok: name lookup still fails from /private/tmp after 2s
Unable to find application named 'Cursor M4 Scratch 982b1a'
ok: name lookup still fails from /private/tmp after 5s
Unable to find application named 'Cursor M4 Scratch 982b1a'
ok: name lookup still fails from /private/tmp after lsregister -f
ok: same restored original becomes name-resolvable from ~/Applications
```

This is a location-domain constraint, not asynchronous cache lag and not an undo defect:
`lsregister -dump` can contain an explicitly registered bundle outside the application domains
without making it resolvable by `open -a <name>`. Name-based acceptance fixtures must live below
an application domain such as `~/Applications`; merely force-registering a `/private/tmp` app is
not sufficient. `scripts/acceptance-m4.sh` therefore keeps both its scratch original (in a
dedicated subdirectory) and takeover wrapper in the user application domain, while all config,
state, verdict, and protected-folder data remain under its exact `/private/tmp` scratch root.

### 18.4 The LaunchServices database is per user, so the root daemon cannot repair takeovers

`lsregister` operates on the registration database of the user it runs as, and each uid gets its
own `confstr(_CS_DARWIN_USER_CACHE_DIR)` tree, mode 700:

```sh
$ id -un; getconf DARWIN_USER_CACHE_DIR
Guestyyyyyyyy
/var/folders/62/t6ydhgg91f3df0jm3k2r0fh80000gp/C/
$ ls -ld /var/folders/*/*/C | head -3
drwx------@ 460 Guestyyyyyyyy staff 14720 Sep  4 22:29 /var/folders/62/t6ydhgg91f3df0jm3k2r0fh80000gp/C
drwx------  380 ianqiulillelund staff 12160 Jul 14 09:39 /var/folders/rl/4v3m4v0d17900205cgwrrd7c0000gn/C
drwx------   73 root wheel 2336 Sep  4 17:52 /var/folders/zz/zyxvpxvq6csfxvn_n0000000000000/C
$ "$LSR" -dump | grep -c '^path:'
1137
```

`install --system` supersedes the per-user LaunchAgent with a root LaunchDaemon, so a takeover
reasserted from `watch --system` would be applied in root's context, not the captain's. This was
**not** spiked against the live database — deliberately, since the only way to test it is to mutate
the captain's real registrations as root. Rather than perform a repair we cannot show reaches the
captain's Spotlight and `open -a`, and then record it as done by advancing the wrapper's stored
`CFBundleVersion`, `Installers.reconcileTakeovers` refuses outright when `geteuid() == 0`: it makes
no `lsregister` call, writes no version, and returns `unsupported`. The watcher states this once as
a `takeover-repair-unavailable` event, `doctor` raises a `WARN` for every taken-over tool while the
daemon is installed, and `status` prints the same line. On a system-mode install the captain
reasserts a takeover after an app update with `ai-barrier launcher install --takeover`. Automatic
repair is per-user-watcher only; no cross-user privilege mechanism (`launchctl asuser`, `sudo -u`,
a per-user helper) was added to fake it.

Takeover is also two-sided — a wrapper on disk *and* the original unregistered — and the wrapper
cannot be the only evidence, because losing it is exactly the case that needs repair. Each
installed takeover writes `<state dir>/takeovers/<tool>.json`; `restore` force-registers a missing
wrapper's original only when that record names the same bundle, and otherwise touches no
registration at all. Without it, a bare `ai-barrier launcher restore` on a Mac that never ran
`--takeover` would put every catalogued GUI app through `lsregister -f`.

Reinstall is staged beside the live wrapper. Only after the new bundle is complete is the existing
wrapper moved aside and the replacement registered. If any later step fails, the new bundle is
unregistered and removed, the previous wrapper is restored and re-registered, and its takeover
record is never removed. A post-update remedy therefore fails loudly without silently exposing the
original app.

### 18.5 Recognising the barrier's own wrapper: what it takes, and three things that fail

A takeover wrapper is installed as `~/Applications/<Tool>.app`, so its helper's executable path
contains the tool's own `pathPatterns` (`/Cursor.app/`). Matching it would report the barrier's
wrapper as the tool running outside the barrier and apply the block action to the launch it is
routing *into* the barrier. Three candidate identities were tried and rejected in turn:

1. **"The bundle sits in `~/Applications`."** Fails in the mode that matters most: `watch --system`
   runs as root, `Paths.home` is then `/var/root`, and the daemon scans every user's processes, so
   the captain's wrappers stop being recognised exactly where the damage is done as root.
2. **"The executable is byte-identical to the helper recorded in the wrapper's plist."** The
   wrapper's copy is made once at install time and nothing re-stages it, so upgrading `ai-barrier`
   — overwriting `~/.local/bin/ai-barrier-launcher`, or moving it in the Homebrew Cellar — stops
   every wrapper on the machine from being recognised, and the next Spotlight launch is answered by
   locking the folder.
3. **"The executable contains the helper's marker string."** Not an identity at all: a string in a
   file says nothing about what the file is. Any tool wanting out of the barrier could paste the
   constant into its own binary, wear the plist keys, and stop being monitored.

What ships is a claim plus a proof. The claim — marker keys, `AIBarrierToolID`, and a matching
`dev.ai-barrier.launcher.<tool>` bundle identifier — is only what a bundle *says*, and anyone can
copy it. The proof is **both** of the following, never either alone:

* one of our own install records in the state dir names this exact bundle path. Every wrapper we
  create is written to `<state dir>/launchers/<tool>.json` (a takeover also leaves its own record) —
  Dock launcher as much as takeover wrapper, since both are copies of the same helper made once. The
  root daemon is handed the captain's state dir, since its own is root's; **and**
* the executable's bytes are what that record proves we put there: byte-for-byte the
  `ai-barrier-launcher` beside the `ai-barrier` **running the check** (the ordinary case — nothing
  changed since install), or the sha256 the record captured at install time (the upgrade case —
  `ai-barrier` moved on and Homebrew may have deleted the old helper's Cellar path, but this
  wrapper's bytes have not changed).

Neither half is proof by itself, which is why the rule is AND. A record alone would need no forgery
at all: write access to a path our own record already advertises is enough to overwrite the
executable in place and stop being monitored, record untouched. Matching bytes alone are equally
insufficient — a byte-identical copy of the real helper parked at a path we never recorded must not
verify either. Both adversarial cases are covered by tests in `Tests/AIBarrierKitTests`.

A bundle that claims and cannot prove is *not* excluded: it stays monitored, so impersonation buys
nothing. `ai-barrier doctor` reports the **takeover** wrapper in that state ("launcher wrapper
identity"), because that is the bundle the matcher can mis-read as the tool running loose; an
unprovable Dock launcher is not reported, since its executable matches no catalog `pathPattern` and
`execve`s away immediately, and a wrapper installed before records existed would otherwise nag on
every run. An ordinary app the user installed at the same path — `~/Applications/Zed.app`, which
Zed's own installer offers — makes no claim at all and is ignored entirely.

The same upgrade breaks something worse if left alone: `selfPath()` resolves symlinks, so a Homebrew
install bakes `…/Cellar/ai-barrier/<version>/bin/ai-barrier` into the wrapper and `brew upgrade`
deletes exactly that directory. For a taken-over app the wrapper is the only way left to open it by
name — `lsregister -u` removed the original's — and the failure would surface only on the stderr of
an `LSUIElement` process nobody reads. The wrapper therefore treats the recorded path as a starting
point and re-resolves at launch: back up the Cellar to the prefix `bin/ai-barrier` symlink Homebrew
maintains across versions, then `/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, then PATH.
`ai-barrier doctor` FAILs ("launcher can reach ai-barrier") when none of them resolves.

`ai-barrier-launcher --identity` prints the build marker. That is a diagnostic for a human holding a
binary; nothing in the matcher or doctor decides anything from it, and it is an explicit lone
argument rather than an environment variable precisely so a LaunchServices launch can never trip it.

The real upgrade path for this is code-signing identity: once a later milestone ships Developer ID
signing (today's binaries are unsigned or ad-hoc signed, so there is no stable signing identity to
check), the wrapper can be identified by signing identity / cdhash, and the Endpoint Security client
noted in §18.6 can attribute processes the same way instead of by path.

### 18.6 VS Code Copilot was added, then REMOVED from the catalog — an acknowledged deviation

Copilot inside VS Code has no process of its own. It runs in `Code Helper (Plugin).app`, the single
extension host VS Code shares between *every* installed extension, so a path match on that helper
would classify a workspace running only Python or ESLint as an AI agent — and with the catalog's
default `block` mode, chmod-000 the protected folder for a user who has never installed Copilot.
That is the same rule that keeps `Warp.app` out of the catalog (only its `oz` agent CLI is matched).

No reliable per-extension signal was found: the host's bundle path is shared, and its argv names the
extension host, not the extension. VS Code Copilot is therefore an explicit coverage gap rather than
an over-broad entry. Re-adding it requires real evidence of a Copilot-specific helper bundle or argv
from an actual installation. The GitHub Copilot **CLI** (`copilot`, `@github/copilot`) is unaffected
and remains catalogued.

**State this plainly when reading the M4 diff:**

1. A `vscode-copilot` ToolSpec *was* added on this branch and then removed again; the catalog now
   ships four of the five entries M4 called for.
2. The M4 spec named "VS Code's Copilot agent processes" as a required catalog addition, so this is
   a real deviation from the written plan, not only from a paraphrase of it.
3. It is still the correct call, and for a structural reason rather than a preference: Copilot runs
   inside `Code Helper (Plugin).app`, the *same* extension host process every other VS Code
   extension runs in. There is no path-matching signal today that names Copilot without also naming
   — and, in `block` mode, punishing — users of Python, ESLint or any other extension who never
   installed Copilot. That is how VS Code's extension host architecture works.

The natural revisit point is the Endpoint Security client planned for a later milestone: an ES
client attributes processes by code-signing identity and can see what a process actually does,
rather than inferring a tool from its bundle path. Copilot inside a shared host is exactly the case
that mechanism exists for, so this gap has a known fix path and an owner — it is deferred, not
abandoned.

## M6 (2026-09-05): Spotlight / Apple Intelligence, and the browser upload boundary

### §18 Spotlight and Apple Intelligence

What was tested on this Mac (macOS 15, Apple silicon, ad-hoc-signed binary):

* **`.metadata_never_index`.** An empty file of that name in a directory is the documented,
  long-standing Spotlight opt-out; `mdutil`/`mdimport` respect it without root and without
  changing the configured path. `SpotlightProtection.apply(policy: .metadataNeverIndex)` writes
  exactly that and nothing else. It is an *indexing* control: the bytes stay readable to anything
  with POSIX access. `doctor` says so in as many words.
* **`.noindex` directory suffix.** Finder/Spotlight skip a directory whose name ends in
  `.noindex`. It costs a rename, so the configured path itself changes; `Config.validate` refuses a
  `noindex-suffix` folder whose path does not end that way, and `init`/`spotlight apply` roll the
  rename back if anything downstream fails.
* **Screen Time › Content & Privacy › Intelligence & Siri.** These toggles gate *features*
  (Writing Tools, Image Creation, Intelligence Extensions), not filesystem access. There is no
  supported CLI that reports whether every consumer of Apple Intelligence honoured them: the
  settings live in the ScreenTime/`com.apple.applicationaccess` payload, readable only through
  MDM/configuration-profile tooling, and no public API exposes "did Writing Tools actually decline
  to read this file". `defaults read` on a user's ScreenTime domain is not authoritative — it is
  per-device, per-account, and silently absent when Screen Time is off. So `doctor` reports them
  as `info` and defense in depth, never as a `pass` that implies enforcement, and never claims
  they bound access.
* **The honest primary boundary is the vault.** A `closed-until-human` folder is an unmounted
  encrypted sparse bundle for almost all of its life. There is no plaintext volume for Spotlight
  or Apple Intelligence to index, and `doctor` reports that as the pass. Everything above is what
  is left for the minutes a vault is open, and for `open-until-ai` folders.

### §19 Browser upload boundary (hash matching, not paths)

* **A web page never sees a file path.** `File.name` is a basename and the picker/drop paths are
  not exposed to page or extension JavaScript at all. Any "block uploads from this folder" scheme
  in the browser must therefore be content-based: the manifest at
  `~/.ai-barrier/browser-manifest.json` is SHA-256 digests only, with folder keys that are
  themselves one-way digests of the realpath. This is why a renamed and moved copy is still
  blocked — that is the acceptance test, not a nicety.
* **Two processes, two environments.** The watcher writes the manifest; Chrome launches
  `ai-barrier browser native-host` with no shell environment at all, as the login user. It
  therefore only ever reads `~/.ai-barrier/browser-manifest.json`. A `--system` root daemon whose
  `AI_BARRIER_HOME` is `/var/db/ai-barrier` must write the *captain's* path (hence `--user` in the
  daemon plist and `Paths.browserManifestPath(home:)`), and a non-default state dir has to be baked
  into the host wrapper the way shims and launchers bake it in. `Doctor.browserChecks` names the
  divergence, because every other status output looks healthy while the extension blocks nothing.
* **"Unreadable" is not "empty".** `FileManager.enumerator` skips directories it cannot open and
  reports nothing, so a folder locked mode 000 by the watcher during an incident would otherwise
  refresh to zero hashes — silently unprotecting exactly the files under attack. `hashes(in:)`
  checks readability up front, installs an error handler, and `refresh` keeps that folder's last
  known hashes and raises the failure instead of recording a clean empty result. A folder with no
  prior successful scan and nothing readable on this attempt gets no entry at all, rather than an
  empty one, so `doctor`'s "browser coverage" check can tell "never scanned" apart from "scanned
  and empty" and warn only about the former.
* **Fail closed only where the barrier once worked.** The extension keeps a durable
  `everConfigured` marker in `chrome.storage.local`, set the first time a native-host answer or an
  offline import is seen. A profile that has never seen AI Barrier stays permissive (someone who
  never installed it must not be blocked by it); a profile that has, and whose host later becomes
  unreachable — a Chrome update losing the native-messaging registration is the realistic case —
  refuses uploads on the configured AI domains. The marker is required precisely because an empty
  manifest is also what failure looks like.
* **Egress is not blocked.** `NetworkNoticeMonitor` joins `lsof` sockets to catalogued tool pids
  and reports connections to known AI endpoints. It resolves those hostnames off the watcher's tick
  thread and re-resolves on a TTL (they sit behind rotating anycast addresses, so a lifetime cache
  goes blind). A real block needs a Network Extension; that is M8.

## M7 (2026-09-12): Linux — Ubuntu 24.04 LTS VM evidence

### §20 Linux mechanisms

M7 adds a separate C11 Linux executable rather than pretending the macOS Swift/AppKit product is
portable. It reads the shared folder/tool policy fields and supplies four Linux mechanisms:
Landlock before `execve`, `/proc` process and ancestor attribution, a separate locked-password AI
account with explicit ACL grants, and a root fanotify `FAN_OPEN_PERM` daemon. Static tar, Debian
and Nix packaging are included.

The run below used **Ubuntu 24.04.4 LTS on its own kernel (6.8.0-134-generic, aarch64) in a
headless Lima VM on Apple Virtualization**. It is a VM, not bare metal; nothing here was run on
physical Ubuntu hardware. The generated table, the preserved agent transcripts, the systemd
journal and the reproduction notes are in
[`docs/evidence/m7-linux-ubuntu.md`](evidence/m7-linux-ubuntu.md). An earlier Docker/LinuxKit run
(2026-09-05) is recorded there as superseded: it could not exercise fanotify at all.

| Mechanism / proof | Result | Where this result applies |
|---|---|---|
| Config and direct/interpreter `/proc` attribution | **PASS** | Ubuntu 24.04 LTS VM |
| Landlock file read/write denial, descendant inheritance, symlink denial, sibling access; ancestor limit pinned | **PASS**, ABI 4 | Ubuntu 24.04 LTS VM kernel |
| `/proc` watcher detects a unique fixture, locks to 000, restores the recorded mode | **PASS** | Ubuntu 24.04 LTS VM |
| AI-user structural denial (denial names the secret, secret absent), constrained sudoers, ACL grant/default inheritance/revoke, cleanup | **PASS** | Ubuntu 24.04 LTS VM, as root with `nobody` as the captain stand-in |
| Static executable, tar archive, `.deb` scratch install; real `dpkg -i` and `systemctl enable` | **PASS** | Ubuntu 24.04 LTS VM |
| fanotify `FAN_OPEN_PERM`: attributed `FAN_DENY` (EPERM, zero bytes) for a root launch and for an unprivileged plain-shell launch; unrelated readers allowed | **PASS** | Ubuntu 24.04 LTS VM kernel |
| fanotify with the daemon confined to the systemd unit's capability bounding set | **PASS** (after the §20.2 fix) | Ubuntu 24.04 LTS VM |
| Shipped `.deb` unit under real systemd denies the login user's plain-shell probe, journal attributes the pid | **PASS** | Ubuntu 24.04 LTS VM |
| `nix build` of the flake: static musl binary at the gated version | **PASS** | Ubuntu 24.04 LTS VM, multi-user Nix, cache hits from cache.nixos.org |
| Claude Code 2.1.269 and Codex CLI 0.154.0 start through block-mode `run` | **PASS** | Real installed binaries under Landlock |
| Authenticated Claude Code reads the protected file through `run` | **PASS**: `EACCES: permission denied, open '…/protected/secret.txt'`, also as an unprivileged user with `~/Private` | Ubuntu 24.04 LTS VM |
| Authenticated Codex CLI (`--sandbox danger-full-access`) reads the protected file through `run` | **PASS**: `cat: …/protected/secret.txt: Permission denied` | Ubuntu 24.04 LTS VM |
| Ubuntu LTS on bare metal | **UNPROVEN** | No physical Ubuntu machine was available; the VM kernel is Ubuntu's own, but this row stays open |

### §20.1 Landlock is the launch-path boundary, and ancestors pay for it

`ai-barrier run` queries the kernel ABI, handles every supported filesystem right, builds an
allow-list complement around each canonical protected tree, sets `PR_SET_NO_NEW_PRIVS`, calls
`landlock_restrict_self`, then `execve`s the tool. The integration test fails if the direct read,
a child-shell read, a symlink read or a protected write succeeds, and if the outside sibling
cannot be read and written. Block mode refuses the launch if setup fails.

Two limits are deliberate and now pinned by the fixture. `READ_DIR` is not handled, so names
inside a protected folder are visible while contents are not. And because Landlock grants are
hierarchical with no deny rules, an *ancestor* of a protected folder gets no `MAKE_*` rule of its
own — one on `~` would also apply inside `~/Private` — so under `run` a tool cannot create a new
entry, or rename into, the parent directory of a protected folder; existing files there stay
writable and every sibling subtree is unrestricted. Real Claude Code ran fine with `~/Private`
protected because its dotfiles already existed. The first acceptance pass tripped over this
itself: with the scratch under `/tmp`, Claude's own `mkdir /tmp/claude-0` was denied before the
secret was attempted and the "permission denied" text produced a false PASS. The agent scratch now
lives under `/var/tmp` and a denial only counts if it names `secret.txt`.

With an agent user configured, `cmd_run`'s block-mode path execs `sudo -n -H -u <agent_user> --
<real>` and never calls `landlock_restrict_self` for that launch: `PR_SET_NO_NEW_PRIVS` is
incompatible with the setuid `sudo` needs to switch accounts. This is not a fallback to an
unsandboxed launch — the M3 user-isolation model (protected folders sealed mode 700 plus explicit
POSIX ACL grants, §16–17) provides the equivalent guarantee for that launch by construction.

### §20.2 fanotify is proven, and `CAP_SYS_ADMIN` alone is not enough

The daemon opens a content-class fanotify group, mount-marks each protected folder for
`FAN_OPEN_PERM`, resolves the event fd, attributes the event pid through `/proc` ancestors and
writes `FAN_DENY` for a block tool. On the Ubuntu kernel the probe — a copy of `/bin/cat` with
full DAC access to a mode-644 secret, so only fanotify could refuse it — got **EPERM
(`Operation not permitted`)**, not Landlock's EACCES, and read zero bytes: launched by root, and
launched by `nobody` from a plain shell, which is the "every launch path" claim. `cat` by either
user read the file through the same live daemon.

The shipped systemd unit initially **did not deny**. Its `CapabilityBoundingSet=CAP_SYS_ADMIN`
left the daemon unable to read `/proc/<pid>/exe` of any process it did not dominate
(`ptrace_may_access` requires `CAP_SYS_PTRACE` for another uid, and even for a same-uid process
that holds more capabilities), so every open was unattributable and therefore allowed, with a
clean `fanotify-ready` in the journal and nothing else. The unit now carries `CAP_SYS_ADMIN
CAP_SYS_PTRACE CAP_DAC_READ_SEARCH` (the last so a folder sealed 700 by the AI-user model can be
marked), `linux/tests/test_fanotify_service.sh` runs the fixture with the daemon under exactly the
bounding set parsed from the unit file, and the negative control with the old set fails. After the
fix the real `.deb`, under real systemd, denied the login user's probe with the pid in the
journal. The fixture had been weaker than reality in two ways — same-uid probe, full-capability
daemon — and that is the general lesson: a root daemon that watches other users must be tested
as other users, under the privileges it will actually have.

### §20.3 Environment qualification

Docker Desktop's LinuxKit kernel returned `EINVAL` from `fanotify_mark(FAN_MARK_MOUNT,
FAN_OPEN_PERM)` on overlayfs and tmpfs even with `--privileged`; Landlock worked there. That run
proved nothing about fanotify either way, and the fixture now reports such a refusal as
`UNPROVEN` with the kernel's `CONFIG_FANOTIFY_ACCESS_PERMISSIONS` value. The VM run replaces it.
The acceptance script labels its environment from `/.dockerenv` and `systemd-detect-virt`
(container / VM / bare metal) so a future table cannot silently overclaim. The remaining open row
is physical hardware, and it stays open until someone runs the script on it.


## §21 The vault (M8): one image per item, an owner key instead of Touch ID

**Decision (2026-09-15/19):** biometrics are gone. A key is something you hold; a fingerprint is
something on this Mac, and the captain wanted the one object AI can never touch to be the same
object on every machine. The owner key is 25 characters in five groups from a 32-symbol alphabet
(no 0/O, 1/I/l), 125 bits, generated once with `SecRandomCopyBytes`, shown once, never stored.

**Why asymmetric.** The design's move-in sheet has no key entry, so wrapping an item's image
password must work without the key present. HKDF-SHA256 turns the typed key plus a per-registry
salt into a Curve25519 pair; the registry keeps only the public half and the salt. Wrap is ECIES
(ephemeral agreement → HKDF → ChaChaPoly), unwrap needs the private half, i.e. the human. A wrong
key is detected by deriving its public half and comparing — no separate verifier to attack.

**The store secret.** A time-lock-only item must open after its date with nobody present, so its
password is *also* sealed under 32 random bytes kept as one generic-password item in the login
keychain (`dev.ai-barrier.vault`; the data-protection keychain and `SecAccessControl` are still
`-34018` from an ad-hoc binary, §15). The same bytes are wrapped to the owner key in the registry
so a lost keychain item is repairable. Owner-only items never get that seal: the registry plus
the keychain cannot open them, only the typed key can.

**What the registry proves and does not.** `~/.ai-barrier/vault/registry.json` holds names,
paths, policies, sessions, the activity trail and ciphertext. An agent that reads it learns what
exists and when it opens — which is why the directory is in every Seatbelt profile and why the
watcher seals every open item when an unsandboxed block-mode tool can read it. Time-lock state
is derived from the date at read time; the "fired" record is bookkeeping written by whoever
notices first. So a time-lock opens on its date without any daemon (the first `open` after the
date fires it), and M8.5's agent only makes the *unattended* case prompt: fire on the minute,
including after wake, and reseal idle sessions while the app is closed.

**Honest limits.** The owner key wraps every password, so the owner with custom code could open
a time-locked item early; agents are the threat model, not the owner. Read-only sessions are a
read-only attach (`hdiutil attach -readonly`, `EROFS` on write, measured), but the idle clock
sees writes (newest mtime) and explicit app activity, not reads: a View session idles out on the
timer alone. Each distinct binary that reads the keychain item (Homebrew CLI, the app's bundled
copy) is a separate keychain client and may be asked once. Legacy M2 images can only be rewrapped
by typing the recovery key printed at their creation: the v1 wrap needs the Secure Enclave and a
fingerprint, and that path was deleted rather than kept alongside.

**Open limitation: "until this app quits" is only as durable as the app process.** The app opens
such an item as an ordinary idle-0 session (the Kit's "until sealed by hand") and remembers in
memory that it owns it; `applicationWillTerminate` seals it (proven end to end by
`scripts/acceptance-m8-app.sh` step 8). If the app crashes, is force-quit or is killed before
that notification, the image stays mounted and nothing reseals it — no idle timer, no `tick` —
until someone presses Seal (or Seal everything, or `ai-barrier vault seal`). The relaunched app
no longer claims it will seal on quit: it shows such a session as "until sealed by hand", the
same as a CLI `vault open --idle 0`. Durable session ownership (an owner marker on the session
that a relaunch or the watcher can reclaim) belongs to the Kit/daemon boundary and is not built.

**What a time-lock alone means (2026-09-19, captain's decision: accept as is, say it plainly).**
A time-lock-only item is sealed under the *store secret*, so once its date has passed it opens
with no key typed — that is the mechanism behind "opens on its date, nobody was asked" — and
before the date only policy refuses. The time-lock sheet must therefore say: **"Sealed by the
clock, not by your key — add Owner-only if this must be unreadable until then."** Stacked with
Owner-only the password has no store seal at all, and after the date the item is owner-only again.
(The sheet copy itself belongs to the integration lane; this line is the contract it renders.)

### §21.1 The vault agent (M8.5): the clock while the app is closed

**What it is.** `~/Library/LaunchAgents/dev.ai-barrier.vault.plist` runs `ai-barrier vault agent
run --launchd` (`Installers.vaultAgentPlist`; `install --system` writes the same plist for the
captain against the root-owned binary, `SystemInstall.installVaultAgent`). One pass is one
`VaultStore.tick` — the same call the watcher and the app make — so three of them at once are
safe under the registry `flock` and a fire record lands exactly once. Between passes it sleeps
until the store's `nextDeadline`, on a 5-minute sanity cadence otherwise, at 2 s while an item is
open (the idle clock reads mtimes; the offender scan reads the process table), and at 1 min while
no store exists yet: **it never parks.** `--launchd` changes nothing but the wording; an empty
`folders` list is the watcher's concern (`Watcher.parkReason`), the agent reads no config at all
beyond the tool catalog and the notify flag. It needs no keychain and never sees the owner key:
firing a time-lock is bookkeeping (the state was already derived from the date), the plaintext
appears only when someone runs `vault open` afterwards, and the agent mounts nothing, ever.

**Wake, measured.** `DispatchSemaphore.wait(wallTimeout:)` is the timer, on purpose: a
`DispatchTime` (mach_absolute_time) deadline does not advance while the Mac sleeps, so a
one-hour timer that spans a two-hour nap would fire an hour *after* wake. The wall-clock timer
fires promptly on power-on when its deadline passed during sleep, and the loop treats an
overshoot of more than 30 s past the planned wake as "the Mac slept" (`VaultAgent.slept`). The
brace to that belt is `IORegisterForSystemPower`: `kIOMessageSystemHasPoweredOn` wakes a pass
immediately (`kIOMessageCanSystemSleep`/`WillSleep` are allowed at once, or the kernel waits 30 s
to sleep). Both paths converge on `pass(reason:)`, which the unit tests drive with an injected
clock: two locks due during a simulated nap fire on the wake pass, the stacked item comes back
owner-only, the clock-only one opens keyless, and the second pass fires nothing. Evidence on this
Mac (2026-09-19, scratch `AI_BARRIER_HOME`, real `hdiutil` images, the agent started from a
terminal with no AI ancestor): two one-minute locks fired at `13:24:39` and `13:24:54` on their
deadlines; an item opened with `--idle 1` was resealed at `13:26:03` by the agent alone (no
watcher, no app); deleting an image and planting a stray bundle produced two `vault-tamper`
lines within a second through the kqueue watch on `items/`; SIGTERM ended the loop with
`vault-agent-stop after 49 passes` and exit 0. A physical sleep/wake cycle was not exercised in
the lane (headless, no captain present): the wall-clock and IOKit paths are the documented
mechanisms, the overshoot path is unit-tested, the IOKit path is registration-tested only.

**Tampering.** `tick` already names a missing image, an unregistered entry under `items/`, a
registry that is gone with images behind it, one that no longer decodes, and any mount under
`open/` with no session (sealed on the spot). The agent latches those lines so each is reported
once (`vault-tamper` event with a banner, and a `vault-tamper` activity record when the registry
still decodes — a missing or corrupt registry is never written, so those go to the event log
alone) and wakes on a directory change rather than waiting for the next cadence. The item behind a
missing image refuses to open because there is nothing to attach; the registry's rule of never
overwriting a corrupt file is unchanged. Validation (2026-10-01) found the watch reporting every
`move-in` as tampering: the image was built in `items/` a minute before its registry record, and
the kqueue wake saw it there first. `moveIn` now builds and verifies under `staging/` and renames
into `items/` inside the registry write that records it, and `tick` compares `items/` against a
registry read under the same lock, so `items/` never holds an unregistered image except by hand.

**Doctor.** `Doctor.vaultAgentChecks` reads the plist, `launchctl print`, and
`~/.ai-barrier/vault-agent.json` — the agent's status record (pid, version, last run and reason,
next look, next deadline, last outcome; item names only, never a key). A store with no agent is a
`warn`, an agent whose next look is more than two minutes overdue is a `warn` naming the restart,
a running one is a `pass` with its last run. `vault agent install|start|stop|remove|status` are
idempotent (install rewrites and reloads; the second remove is not an error).

### §21.2 The terminal guard: `ai-barrier vault` under an AI tool

**Decision (captain, 2026-09-19): "agents live in terminals, the CLI is hostile territory."**
Every `ai-barrier vault` verb except `list` and `status` (and the hidden `autoclose` helper, whose
false refusal would leave a vault mounted) is refused with one line and exit 1 when a catalogued
AI tool is in the caller's process tree, and the store's activity trail records
`vault-refused — AI tool in caller lineage: …` with a banner. The check is the watcher's own
lineage machinery pointed the other way: `ProcessScanner.ancestors` for the chain,
`ToolMatcher.match` (with the barrier-launcher exclusion) for "is this a tool", against the
config's catalog *merged with the built-in one* (`CallerLineage.catalog`) so `--config /dev/null`
or an emptied `tools` list is not the bypass. `mode` is ignored: a tool set to `alert` or `off`
for the folders is still an AI tool to the vault.

**Measured here.** The lane that built this is a Claude Code session: from its shell every
guarded verb answered `refused — AI tool in caller lineage: Claude Code (pid 16183, 2.1.278)
started the shell that ran …` and `vault list` still listed. The refusal record is visible in
`vault activity` from a clean terminal.

**Honest limit, and the second signal.** Lineage is attribution by ancestry, so a child an agent
orphans to launchd (`setsid` plus a double fork: the intermediate parent exits and pid 1 adopts
the grandchild) shows no AI ancestor — that is exactly how the lane ran the verbs it needed for
the evidence above. The second signal closes the common case: Claude Code exports `CLAUDECODE=1`
into every shell it runs, and such a child inherits its environment, so `CallerLineage`
also refuses on the environment markers it knows (`CLAUDECODE`, `CLAUDE_CODE_ENTRYPOINT`,
firstmate's `AI_AGENT`). Slipping past needs both the orphaning and a scrubbed environment; an
agent that does both on purpose is not confused, it is hostile, and no same-user process check
can tell it from the captain. The owner key is still the thing it does not have: the guard keeps
an agent from *sealing, moving, time-locking or listing the trail* on its own initiative, and
the key keeps it from opening anything owner-only.

**A second door, found 2026-10-01 and closed.** The app binary carries a headless proof harness,
`AI Barrier --prove-vault <command>` (VaultProof.swift, from the M8 integration, #12), and it was on
`main` without the guard: it drove whatever store the environment named — the real one by
default — through the same adapter the screens use, and its `--clock-offset` moved the Kit's clock.
From a shell Claude Code started, on a scratch store standing in for the real one,
`--prove-vault open Secret --clock-offset 700000` opened an item time-locked for 7 days with no
key and its plaintext was readable, while `ai-barrier vault open` refused the same caller. That is
a full bypass of both the time-lock and this guard for anything the binary could reach. It now
refuses before reading any store unless `AI_BARRIER_HOME` (a state dir whose own path, `vault`
dir and every entry directly under that stay out of the account's `~/.ai-barrier`, compared
literally and symlink-resolved), `AI_BARRIER_VAULT_KEYCHAIN_FILE` and `AI_BARRIER_CONFIG`
(not `~/.config/ai-barrier/config.json`, whose watch list `move-in` edits) are all set; against the
real store it also refuses an AI lineage and any `--clock-offset`, each checked on its own. A
copied store gains nothing on scratch: time-lock-only passwords are sealed by the store secret in
the login keychain, which a scratch keychain file does not hold. `VaultProofGuardTests` runs the
demonstrated command against the built binary and fails without the check.

**Compiled out of release, 2026-10-01.** A runtime guard is code that can be misconfigured,
refactored away or reasoned around, and a security product's shipped binary should not carry a
test door at all, so VaultProof.swift (the harness, `--clock-offset`, and the real-data renderer
only it calls) and its dispatch in `Entry.main` are now `#if DEBUG`. SwiftPM defines `DEBUG` for
the debug configuration in every target and never for release, so there is no per-target flag to
drift out of step between the app and its tests. A release binary does not refuse the flag — it
does not know it: `--prove-vault` falls through to the ordinary app launch. That is proven on the
binary, not inferred from the build setting: `scripts/check-proof-hooks.sh --absent` finds none
of the harness's type names (emitted for the runtime whether or not symbols are stripped), its
long literals or its symbols, `build-app.sh` runs it on every non-debug bundle, `release.yml` runs
it on the extracted app archive before upload, and `--present` on a debug build is the control
that the probe can see them. Its limit: Swift keeps literals of 15 bytes or fewer inside
instructions, so a bare `"--prove-vault"` check written elsewhere without the harness's types
would not be seen. The runtime guard above stays — it protects the debug build developers and
`swift test` run.

What this costs, stated plainly: the packaging gate never did drive the shipped binary. Until this
change `scripts/test-packaging.sh` built its bundle, archives and installer in the **debug**
configuration, so its vault proof was a debug-app proof already. It now has two named scopes:
RELEASE (bundle, archives, installer and tap built in release, harness absent from the release
app binary and from the shipped archive) and DEBUG (the 36-step `acceptance-m8-app.sh` vault proof
on a debug app binary, with the release CLI until the follow-up below). Still unproven by any
gate: the vault *behaviour* of the release app binary itself — `LiveVaultStore` compiled with
optimisation is exercised only by hand. `swift test` likewise runs debug only.

**The two remaining harness seams, compiled out of release the same way (2026-10-01).** Both
were environment switches that every binary linking the Kit — the app, the CLI *and* the
launcher — honoured in release:

* `AI_BARRIER_VAULT_KEYCHAIN_FILE`: `VaultStore.init` took `FileKeychain.fromEnvironment` over
  the login keychain for the store secret, and `Installers.vaultAgentEnvironment` carried the
  variable into the vault agent's plist. It never moved the registry, images or clock, but a
  first owner-key setup or `vault key repair` run with it set would have put the real store
  secret — what opens time-lock-only items without a human — in a same-user-readable file.
* `AI_BARRIER_SYSTEM_ROOT` and the CLI's `--system-root`: `SystemLayout.current` re-rooted every
  root-mode path and suffixed the labels with `.harness`. It held no vault path and could not
  reach the root daemon (root-owned plist, `sudo`'s `env_reset`); a same-user caller could only
  make `status`, `doctor` or the app misreport the root install.

`FileKeychain`, the variable in the agent environment, `SystemLayout.current`'s environment read,
`SystemLayout.harness(root:)`/`harnessSuffix`, and the flag in the CLI's valued-option table and
its `setenv` are now `#if DEBUG`. A release binary does not know either: the store secret is
always the login keychain item, and the layout is always the real one (`--system-root` is an
unknown flag, which this CLI ignores like any other — so `sudo ai-barrier install --system
--system-root X` on a release binary installs the *real* daemon; `acceptance-m1.sh` refuses a
binary without the seam before its first `sudo` for exactly that reason).
`scripts/check-proof-hooks.sh` now names four seams (`prove-vault`, `keychain-file`,
`system-root`, `system-root-flag`) with markers each probe can see in a debug build (`FileKeychain`,
the two variable names, the CLI's `system-root` table entry); `--absent` checks all of them on
every binary of the release bundle and of both shipped archives (`build-app.sh`,
`test-packaging.sh`, `release.yml`), and `--present <binary> <seam>…` is the debug control per
binary. The harness keeps them by running debug binaries: `acceptance-m1.sh`, `-m2.sh`, `-m8.sh`
and `-m8-app.sh` build or require the debug CLI (and app) and refuse, up front, one that lacks the
seam they rely on — a release CLI would otherwise write the scratch store's secret to the login
keychain or install the real agent label — and the DEBUG scope of `test-packaging.sh` now runs
`acceptance-m8-app.sh` with the debug bundle's CLI. Consequence: the M1, M2 and M8.5 acceptance
proofs (M1's idle-CPU numbers included) are now statements about debug binaries, like the M8 app
proof already was.
