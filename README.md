# AI Barrier

Keeps local AI agent tools (Claude Code / Claude desktop, Cursor, ChatGPT desktop, Codex CLI,
Opencode, Qwen Code, Kimi Code, Pi, Gemini CLI) out of **one** designated folder on macOS.
Command-line only for now; config-file driven.

Week-1 status: the enforcement question is answered and both answers are shipped.

* **True block** (kernel-enforced, per process): any tool started *through* the barrier runs under a
  Seatbelt profile that denies every read and write under the folder. Verified against real Claude
  Code (`EPERM`), Cursor and ChatGPT (every helper process denied).
* **Detect-and-react** (fallback): a watcher spots tools started any other way, asks the kernel
  whether they could read the folder, and locks the folder (`chmod 000`) or kills them while they
  run, with Notification Center banners and a JSON event log.
* **Root install mode** (M1): `sudo ai-barrier install --system` turns the watcher into a root
  LaunchDaemon with root-owned binary/config/lock state, so an agent running as you cannot stop it,
  edit it or chmod the lock away, and `fs_usage` attribution logs *who read what*:
  `access tool=cursor path=…/notes.txt`. `ai-barrier doctor` audits the install.
* File permissions/ACLs alone **cannot** do this on macOS; see [docs/FINDINGS.md](docs/FINDINGS.md)
  for the evidence and the limitations of each layer.

## Build

Requires Xcode command line tools (Swift 5.9+). No third-party dependencies.

```sh
swift build -c release
cp .build/release/ai-barrier ~/.local/bin/       # or anywhere on PATH
swift test                                        # unit tests
```

## Quick start

```sh
ai-barrier init --folder ~/Documents/Private      # writes ~/.config/ai-barrier/config.json
ai-barrier check                                  # proves the sandbox denies the folder on this Mac
ai-barrier shim install                           # ~/.ai-barrier/bin/{claude,cursor,codex,qwen,…} for tools that are installed
export PATH="$HOME/.ai-barrier/bin:$PATH"         # put it in ~/.zshrc, FIRST on PATH
ai-barrier launcher install                       # ~/Applications/"Cursor (AI Barrier).app" etc. — drag them to the Dock
ai-barrier autostart install                      # LaunchAgent for the watcher …
ai-barrier autostart start                        # … started now and at every login
ai-barrier status                                 # who is running and what the kernel says
```

Run those from the copy on PATH, not from `.build/`: shims, launchers and the LaunchAgent embed the
binary's absolute path (the installers warn if it is a build directory).

Then:

* `claude …` from any shell now starts inside the barrier (the shim re-enters `ai-barrier run`).
* Open Cursor / ChatGPT / Claude from the "(AI Barrier)" tiles in the Dock. They are ordinary app
  bundles that exec `ai-barrier launch <id>`; once the app is up the Dock shows it as the real app.
  If the plain app is already running, the tile refuses with a banner instead of silently handing
  off to the unsandboxed instance.
* Anything still started outside the barrier (Spotlight, `open -a`, another agent) is caught by the
  watcher, which launchd keeps running.

`scripts/demo.sh` walks through all of it against the real tools.

### Hardened (root) install

```sh
sudo ~/.local/bin/ai-barrier install --system   # one sudo: root LaunchDaemon + root-owned files + notify agent
ai-barrier doctor                               # ownership, daemon state, shim order, unshimmed tools
/Library/PrivilegedHelperTools/ai-barrier shim install   # re-point shims at the root-owned binary
```

`install --system` copies the binary to `/Library/PrivilegedHelperTools/ai-barrier`, your config
(with `~` resolved) to `/etc/ai-barrier/config.json`, and writes
`/Library/LaunchDaemons/dev.ai-barrier.watch.plist`; all root:wheel, 755/644. Lock state and
`events.log` live in `/var/db/ai-barrier/` (the log is world-readable). The per-user LaunchAgent
from `autostart` is retired, and a small per-user helper (`~/Library/LaunchAgents/dev.ai-barrier.notify.plist`,
`ai-barrier notify-agent`) tails the daemon's log and posts its banners, because a root daemon has
no Notification Center session. Re-run the install after editing your config;
`sudo ai-barrier uninstall --system` reverts everything and restores the folder.

As root the watcher (a) sees every user's processes, (b) locks by **chown root + chmod 000**, so
the owner can no longer `chmod` it back (only root can), and (c) runs `fs_usage -w -e -F -f filesys`
and turns every open/read/write/list inside the folder by a tool process — or any descendant of one,
so Claude Code's `cat` counts as Claude Code — into an `access` event, e.g.
`access tool=cursor path=/Users/me/Documents/Private/notes.txt pid=4242 Cursor read notes.txt`.
Denied attempts (sandboxed tool, or the lock) are logged too, without a banner. One event per
(tool, file, verb) per `watcher.accessCooldownSec` (default 10). Metadata-only calls (`stat`,
`close`, …) are not reported.

`scripts/acceptance-m1.sh` proves all of this on your Mac with a throwaway daemon under a scratch
root (`--system-root`), then removes it.

## Commands

| Command | What it does |
|---|---|
| `init --folder <path> [--force]` | Write a default config protecting `<path>` (creates the folder) |
| `status` | Config, folder mode/lock state, and for every running AI-tool process the kernel's verdict: *denied* or *CAN READ FOLDER — outside the barrier* |
| `check` | Self-test: sandboxed `cat`/`ls`/write/nested child are denied, outside reads still work |
| `profile` | Print the generated sandbox profile |
| `run [--tool <id>] -- <cmd> …` | Run a CLI tool inside the barrier (`block`), or plainly with an event (`alert`/`off`) |
| `launch <tool-id> [args]` | Start a GUI app inside the barrier (adds `--no-sandbox` for Electron/Chromium apps); refuses if an unsandboxed instance is already running |
| `shim install\|remove\|path` | PATH shims so `claude`, `cursor`, `cursor-agent`, `codex`, `opencode`, `qwen`, `kimi`, `pi`, `gemini` always enter the barrier (only for tools that are installed) |
| `launcher install\|remove [id…]` | Wrapper `.app` bundles in `~/Applications` to pin in the Dock |
| `autostart install\|start\|stop\|remove\|status` | LaunchAgent (`~/Library/LaunchAgents/dev.ai-barrier.watch.plist`) that runs `watch` at login and on volume mount; log in `~/Library/Logs/ai-barrier/watch.log` |
| `install --system [--config <p>] [--user <login>]` | (sudo) Root LaunchDaemon `/Library/LaunchDaemons/dev.ai-barrier.watch.plist`, root-owned binary/config/state, `fs_usage` read attribution, per-user notify agent; supersedes `autostart` |
| `uninstall --system` | (sudo) Stop and remove the system install, restoring the folder's owner/mode if locked |
| `doctor` | Ownership of every root-owned piece, daemon state, shim order on PATH, catalogued tools installed but not shimmed; exit 1 on any FAIL |
| `notify-agent [--log <p>]` | What the per-user LaunchAgent runs: tails the daemon's `events.log` and posts its banners |
| `watch [--once] [--action lock\|kill] [--ignore-pid N] [--no-notify] [--launchd]` | The fallback watcher (`--launchd`: exit 0 and park when the config/folder is missing) |
| `lock` / `unlock` | Manually apply / clear the watcher's folder lock (`unlock` also recovers after a crash) |
| `tcc reset [tool-id]` | Revoke Documents/Desktop/Downloads grants so GUI apps re-prompt (folder must live there) |

`--config <path>` or `AI_BARRIER_CONFIG` overrides the config location; `AI_BARRIER_HOME`
overrides the state dir (`~/.ai-barrier`: shims, lock state, `events.log`). `--system-root <dir>` /
`AI_BARRIER_SYSTEM_ROOT` prefixes every system-install path and suffixes the launchd labels with
`.harness`; it exists for `scripts/acceptance-m1.sh`, not for real installs.

## Config

```json
{
  "protectedFolder": "~/Documents/Private",
  "watcher": { "pollIntervalMs": 500, "lockedPollIntervalMs": 100, "blockAction": "lock", "notify": true, "accessCooldownSec": 10 },
  "tools": [
    { "id": "claude-code", "name": "Claude Code", "mode": "block",
      "bundleIds": ["com.anthropic.claudefordesktop"], "appPath": "/Applications/Claude.app",
      "executables": ["claude"], "pathPatterns": ["/.local/share/claude/versions/"], "launchArgs": ["--no-sandbox"], "shims": ["claude"] },
    { "id": "cursor",  "mode": "block", "appPath": "/Applications/Cursor.app",  "launchArgs": ["--no-sandbox"], "blockAction": "kill", "...": "..." },
    { "id": "chatgpt", "mode": "block", "appPath": "/Applications/ChatGPT.app", "launchArgs": ["--no-sandbox"], "...": "..." },
    { "id": "codex",   "mode": "block", "executables": ["codex"], "pathPatterns": ["/@openai/codex/"], "shims": ["codex"] },
    { "id": "qwen",    "mode": "block", "executables": ["qwen"],  "pathPatterns": ["/@qwen-code/qwen-code/"], "shims": ["qwen"] }
  ]
}
```

`watcher.pollIntervalMs` is the idle cadence; `lockedPollIntervalMs` is used while the folder is
locked so the lock lifts within ~100 ms of the offending tool exiting. `blockAction` (`lock` or
`kill`) is the watcher's reaction to a block-mode tool running outside the barrier; a tool may
override it with its own `blockAction`. The folder is locked only while a *lock*-action tool is
the offender, so `"blockAction": "kill"` on a GUI app you only ever open from its Dock tile means
that app never costs you access to the folder. Keep `lock` (the default) for anything other
automation starts on purpose — `kill` SIGTERMs those sessions too.

Per tool, `mode` is `block`, `alert` or `off`:

| mode | started through the barrier | started any other way (watcher) |
|---|---|---|
| `block` | sandboxed; kernel denies the folder | folder locked (or process killed) while it runs; tamper re-lock; banner |
| `alert` | runs normally, event + banner | banner on start; `access-detected` when it holds a file/cwd inside the folder; with the root install, `access` for every real read |
| `off` | ignored | ignored |

A process belongs to a tool if its executable lives under `appPath`, its name/basename is in
`executables`, or its path contains a `pathPatterns` entry. For interpreter processes (`node`,
`bun`, `deno`, `python`) the script they run stands in for the executable, so a pure-JS agent
such as `node ~/.npm-global/bin/qwen` matches by the script's basename (`executables`) or by its
package directory (`pathPatterns`, checked against the symlink-resolved path too). Only same-user
processes are visible.

## What it cannot do (yet)

* Stop a tool that was started outside the barrier from reading the folder *before* the watcher's
  next poll. Without the root install it also cannot stop a same-user process from `chmod`-ing the
  lock away in that window; with it the folder is root's while locked, so it can. Both are logged.
* Lock the folder for the tool but not for you. The lock is `chmod 000`, which no same-user
  mechanism can scope per process. What the build does instead: lifts the lock within ~100 ms of
  the tool exiting, lets `kill`-action tools avoid the lock entirely, and makes the sandboxed
  launch the default path (shims, Dock tiles, LaunchAgent) so the lock rarely fires. On a Mac that
  deliberately runs other agents (e.g. Codex or Claude Code lanes started by automation), those
  keep the folder locked for as long as they run unless they are started through the shims or set
  to `alert`; see [docs/FINDINGS.md](docs/FINDINGS.md) §11.
* See individual reads without root. The root install attributes them through `fs_usage`; the
  per-user watcher still cannot, because macOS exposes no per-process read events to user space.
  `fs_usage` names the *thread*, not the pid, and truncates very long paths (we keep the front, so
  the folder match is reliable and the file name may be cut).
* Protect a folder hard-linked elsewhere, more than one folder, OS-level AI (Spotlight, Apple
  Intelligence), or browser/cloud AI. All out of scope for week 1.
* Chromium apps run inside the barrier lose their *internal* renderer sandbox (`--no-sandbox`).

Details and evidence: [docs/FINDINGS.md](docs/FINDINGS.md).
