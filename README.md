# AI Barrier

Keeps local AI agent tools (Claude Code / Claude desktop, Cursor, ChatGPT desktop, Codex CLI,
Opencode, Qwen Code, Kimi Code, Pi, Gemini CLI, GitHub Copilot CLI, Windsurf, Zed, and Warp's Oz
agent) out of designated folders. On macOS, the SwiftUI app is a
dark-vault control center for folder state, live access verdicts, tool policy and the audit log;
the CLI exposes the same `AIBarrierKit` enforcement engine. On Linux, a native static CLI uses
Landlock, `/proc`, fanotify, and a separate AI account.

The enforcement question is answered and both answers are shipped.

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
* **The AI user** (M3): `sudo ai-barrier user create` makes a hidden standard macOS user `ai`;
  the shims then start CLI agents as it (`sudo -u ai`, passwordless for exactly the agent binaries)
  and the protected folder is `chmod 700` yours, so it is unreadable **by construction**: no
  watcher, no catalog entry, no sandbox. `ai-barrier grant <project>` hands the agent exactly the
  directories it works in. CLI tools only; GUI apps stay on the sandbox + vault.
* **Every GUI launch path** (M4): `ai-barrier launcher install --takeover` makes the barrier's
  wrapper the LaunchServices result for the app's real name, so Spotlight, `open -a`, and Open
  With enter the sandbox too. Its compiled launcher forwards document paths and handles GetURL
  Apple Events, so registered URL schemes enter the same barrier path.
  `launcher restore` is the tested undo; the per-user watcher reasserts an installed takeover after
  the original app's bundle version changes. LaunchServices registrations are per user, so the root
  daemon from `install --system` cannot do that repair — reassert it yourself with
  `launcher install --takeover` after such an app updates ([FINDINGS §18.4](docs/FINDINGS.md)).
* **The vault** (M8): files and folders move *into* AI Barrier — each item is its own encrypted
  APFS disk image under `~/.ai-barrier/vault/`, sealed by default. One **owner key** (25
  characters, generated once, shown once, never stored) replaced Touch ID: it is the barrier's own
  first protected thing, and typing it is the only way to open an owner-only item, move anything
  out, or see the key again. Per-item policy: **owner-only** (open read-only or for editing, idle
  auto-reseal), a **time-lock** that not even the owner key opens early and that opens on its date
  whether or not anyone is here, or both stacked ("not even me until the date"). `move in` copies,
  verifies, then removes the original; `move out` restores and keeps the M1–M7 watch on the folder.
  A per-user LaunchAgent (`vault agent install`) keeps the clock while the app is closed: it
  fires time-locks on their date — also after the Mac wakes from a sleep that spanned it — reseals
  idle items, and reports tampering with the store. The CLI is guarded: every `vault` verb except
  `list` and `status` is refused, and the refusal recorded, when an AI tool started the shell
  that runs it ([FINDINGS §21](docs/FINDINGS.md)).
* **Linux enforcement** (M7): block-mode `ai-barrier run` applies an unprivileged Landlock policy
  before `execve`, inherited by descendants. The separate-user model is ported with mode-700
  protected folders and explicit POSIX ACL grants; `/proc` supplies process attribution. Root
  `watch --system` uses fanotify `FAN_OPEN_PERM` to deny attributed opens.
* File permissions/ACLs alone **cannot** do this per *process* on macOS, only per *user*; see
  [docs/FINDINGS.md](docs/FINDINGS.md) for the evidence and the limitations of each layer.

## Build

Requires Xcode command line tools (Swift 5.9+). No third-party dependencies.

```sh
swift build -c release
cp .build/release/ai-barrier .build/release/ai-barrier-launcher ~/.local/bin/
swift test                                        # unit tests
scripts/build-app.sh                              # dist/AI Barrier.app, ad-hoc signed
```

### Linux

Requires a C11 compiler and Linux kernel 5.13 or newer for Landlock. Debian/Ubuntu packaging tests
also use `file`, `dpkg`, `acl`, and `sudo`.

```sh
make linux                 # build/ai-barrier
make test                  # scratch-only Linux integration suite
make linux-static          # statically linked build/ai-barrier
scripts/package-linux.sh   # static tarball + .deb in dist/
nix build                  # same static CLI through flake.nix
```

```sh
ai-barrier init --folder "$HOME/Private"
ai-barrier run --tool claude-code -- claude       # Landlock, inherited by children
ai-barrier watch                                  # /proc detect-and-react fallback
sudo ai-barrier watch --system                    # fanotify FAN_OPEN_PERM
sudo ai-barrier user create                       # separate account `ai`
ai-barrier grant "$HOME/src/project"              # explicit collaboration tree
```

A block-mode `run` fails closed if Landlock is unavailable. The system watcher needs root with
`CAP_SYS_ADMIN` (fanotify) and `CAP_SYS_PTRACE` (to attribute other users' processes); the
`.deb` ships a hardened systemd unit with exactly those, parked until `/etc/ai-barrier/config.json`
exists. Two Landlock limits are deliberate: names inside a protected folder stay visible
(`READ_DIR` is not handled, because granting it on a parent would grant it below), and a tool run
through the barrier cannot create new entries directly in the *parent* of a protected folder
(`~` for `~/Private`) — existing files there stay writable and sibling folders are unaffected —
because a create grant on the parent would also apply inside the protected tree. With an agent
user configured, block-mode `run` delegates to that separate account instead of Landlock, because
`PR_SET_NO_NEW_PRIVS` (required by Landlock) is incompatible with the setuid `sudo` needs to switch
users. Run `scripts/acceptance-m7.sh` on the target and compare with the
[Ubuntu 24.04 LTS VM evidence](docs/evidence/m7-linux-ubuntu.md).

## Install packages

Release artifacts are prepared, not published from a developer machine. Once a release and tap
are published, the supported install paths are:

```sh
brew install IanQiu979/tap/ai-barrier
brew install --cask IanQiu979/tap/ai-barrier
curl -fsSL https://raw.githubusercontent.com/IanQiu979/ai-barrier/main/scripts/install.sh | sh
```

The formula builds the CLI from source and is the only package that puts `ai-barrier` on your
PATH. The cask installs just the ad-hoc-signed app, which uses its own bundled copy of the CLI
internally; the two can be installed together in either order, and removing one leaves the other
working. On macOS 15+, approve the app's first launch in **System Settings → Privacy & Security →
Security → Open Anyway**. The shell installer defaults to `~/.local/bin` and does not require
`sudo`.

`ai-barrier doctor` reports the version and path of the CLI on your PATH and of any app-bundled
CLI, and warns when they differ so you can update the one that is behind.

Maintainers use `scripts/package-release.sh --version <version>` to create architecture-specific
CLI/app archives plus the source archive and checksums. `scripts/render-homebrew.sh` turns those
artifacts into a pinned formula and cask. The `Prepare release` workflow never publishes on its
own: every run — tag push or manual dispatch — only builds arm64 and x86_64, runs the tests, and
uploads the archives, checksums and rendered tap files as CI artifacts.

Publishing is a separate, deliberate act:

1. Push the `v<version>` tag; the workflow builds and uploads the artifacts.
2. Download the `release-ready` artifact and inspect the archives, `checksums.txt`, formula and
   cask.
3. Re-run the workflow manually (**Run workflow**) with the tag selected as the ref and
   `publish` set to `true`. Only that run calls `gh release create`, and it refuses to publish
   from anything other than a tag ref.

## Quick start

The app's first run creates your owner key when none exists yet (nothing is saved until you
confirm you have written it down), then asks for a folder, then shows all catalogued tools set to **Block** so
only exceptions need changing. Choose **Closed until you** for a folder that stays encrypted and
unmounted until you type the owner key, or **Watched** for a normal folder that the watcher locks
while an outside AI tool runs. The window's **Barrier** section then holds today's features: **Activity**
shows current AI processes with their **Allowed** / **Denied** / **Not running** verdict and the
recent event log, **AI tools** the catalog with each tool's mode and one-click launches inside the
barrier, and **Watched folders** every protected folder with its effective state and open/close
action. That verdict is *effective* access — the Seatbelt profile, a closed vault and the folder
lock combined — so a row can read `Allowed` next to a folder shown `Closed` when the process could
lift the lock itself; the row says why. The mark in the menu bar carries the same live state
(white with a stepped seam while everything is sealed, amber with a straight seam while something
is open, red after a refusal or alert), and its popover reopens the window. The **Vault** and
**Time-locks** sections work on the real vault store under `~/.ai-barrier/vault/` (move in, open,
seal, time-lock, move out); the design and its deliberate deviations are in
[docs/design/vault-design-round-1.md](docs/design/vault-design-round-1.md).

The equivalent CLI path is:

```sh
ai-barrier init --folder ~/Documents/Private      # writes ~/.config/ai-barrier/config.json
ai-barrier check                                  # proves the sandbox denies the folder on this Mac
ai-barrier shim install                           # ~/.ai-barrier/bin/{claude,cursor,codex,qwen,…} for tools that are installed
export PATH="$HOME/.ai-barrier/bin:$PATH"         # put it in ~/.zshrc, FIRST on PATH
ai-barrier launcher install --takeover            # Spotlight, open -a, Open With, and Dock resolve through the barrier
ai-barrier autostart install                      # LaunchAgent for the watcher …
ai-barrier autostart start                        # … started now and at every login
ai-barrier status                                 # who is running and what the kernel says
```

Run those from the copy on PATH, not from `.build/`: shims, launchers and the LaunchAgent embed the
binary's absolute path (the installers warn if it is a build directory).

Then:

* `claude …` from any shell now starts inside the barrier (the shim re-enters `ai-barrier run`).
* Open Cursor / ChatGPT / Claude from the Dock, Spotlight, `open -a`, or Open With. LaunchServices
  resolves the real display name to a local wrapper whose compiled helper invokes
  `ai-barrier launch <id>`, passing on the document you opened or the URL from a GetURL Apple Event
  ([FINDINGS §18.1](docs/FINDINGS.md)). If the plain app is already running, the wrapper refuses with
  a banner instead of silently handing off to the unsandboxed instance. Run
  `ai-barrier launcher restore [tool-id...]` to remove takeover wrappers and immediately restore the
  original app registrations; if a wrapper was deleted by hand, restore re-registers the original so
  the name still resolves. Restore only ever touches a registration for a tool AI Barrier recorded a
  takeover for, so running it on a machine that never took anything over changes nothing; it always
  attempts every selected tool, reports each failure, and exits non-zero if any failed. Reinstalling
  an existing takeover is transactional: failure restores the previous wrapper and keeps its record.
* Anything still started outside the barrier (for example, another agent invoking the original
  bundle by its absolute path) is caught by the watcher, which launchd keeps running.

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
root (`--system-root`, which only a debug build has, so the script runs the debug CLI), then
removes it.

### The AI user (M3): deny by construction

```sh
sudo ~/.local/bin/ai-barrier user create      # hidden standard user `ai`, sudoers rule, config mirror, chmod 700 the folder
ai-barrier grant ~/Developer/my-project       # ACLs: `ai` may read/write this tree; you keep write on what it creates
cd ~/Developer/my-project && claude           # the shim runs `sudo -u ai claude …`; the terminal stays yours
ai-barrier user status                        # what exists, what is granted, what `ai` can see in your home
ai-barrier revoke ~/Developer/my-project      # take the tree back
sudo ai-barrier user remove                   # delete the user, its home, the sudoers file, every grant
```

`user create` prints the five things it is about to change and asks first. What then exists on
your Mac: the account (`sysadminctl`, hidden from the login window, random discarded password, in
`staff`, shell `/bin/zsh`, home `/Users/ai` with a copy of your `~/.claude/{settings.json,CLAUDE.md,
commands,agents,skills}` and similar per-tool config, plus a `.gitconfig` carrying your git identity
and `safe.directory = *`); `/etc/sudoers.d/ai-barrier-ai`, which lets *you* run the installed
agent binaries (`~/.local/bin/claude`, …) as `ai` without a password and nothing else;
`"agentUser": {"name": "ai"}` in your config; and `~/.ai-barrier/grants.json`. Re-run
`sudo ai-barrier user sudoers` after installing a new tool, `sudo ai-barrier user sync` after
changing your tool config.

With `agentUser` set, `ai-barrier run` (and so every shim) becomes
`sudo -n -H -u ai --preserve-env=TERM,LANG,…,GIT_AUTHOR_*,ANTHROPIC_API_KEY,CLAUDE_CODE_OAUTH_TOKEN -- <real binary> …`
instead of `sandbox-exec`. The denial is the folder's mode bits, so the tool's own inner sandbox
works again and no catalog entry is needed for a new tool: anything running as `ai` cannot read a
700 folder of yours. The watcher treats a catalogued tool running as *you* as an offender exactly
as before and one running as `ai` as contained. `ai-barrier status` lists the agent's processes.

What breaks for an agent running as `ai`, and the fix for each:

| Breaks | Why | Fix |
|---|---|---|
| Authentication (Claude Code, Codex, …) | `ai` has no keychain and cannot read your `~/.claude/.credentials.json` | `claude setup-token` as yourself and `export CLAUDE_CODE_OAUTH_TOKEN=…` (or `ANTHROPIC_API_KEY`) in your shell; the shim preserves it. Or once: `sudo -u ai -H claude /login`, which stores the token in `/Users/ai/.claude` |
| git identity / "dubious ownership" | `~ai/.gitconfig` is not yours; git refuses repos owned by another user | `user create` seeds `[user]` from your `.gitconfig` and `safe.directory = *`; `GIT_AUTHOR_*` env is preserved too |
| SSH (push, `git@github.com`) | your ssh-agent socket and keys are yours (700/600) | HTTPS remotes with a token (`gh auth` as `ai`, or `GIT_ASKPASS`), or a separate deploy key in `/Users/ai/.ssh` |
| Editing files the agent created | they are owned by `ai`, mode 644 | already handled: `grant` adds an inheritable ACL entry for *you* on the tree |
| A project outside a granted tree | POSIX says read-only or nothing | `ai-barrier grant <dir>`; `run` warns when the cwd is not granted |
| A project under a 700 directory of yours | `ai` cannot traverse the parent | `grant` prints the `chmod +a "ai allow search" <parent>` to run (traverse without listing) |
| Anything you left group-readable in `~` | your home is 750 `staff`, and every local user is in `staff` | `ai-barrier user status` lists it; `chmod 700` what is private (`~/.ssh` is 755 by default on some setups) |
| GUI apps (Cursor, ChatGPT) as `ai` | another uid has no WindowServer/LaunchServices session | not supported; they keep the sandbox launchers and the vault |

`scripts/acceptance-m3.sh` proves all of it on your Mac with a throwaway user `aiharness` and a
scratch project, then removes them (`--real-claude` runs the real Claude Code through the shim
against the folder, expecting `EACCES`, and against the project, expecting a read and a write).

## Commands

| Command | What it does |
|---|---|
| `init --folder <path> [--force]` | Write a default config protecting `<path>` (creates the folder); add further folders in the app |
| `status` | Config, every folder's mode/lock state, and every running AI-tool process with its aggregate kernel verdict |
| `check` | Self-test every configured folder: sandboxed `cat`/`ls`/write/nested child are denied, outside reads still work |
| `profile` | Print the generated sandbox profile |
| `run [--tool <id>] -- <cmd> …` | Run a CLI tool inside the barrier (`block`), or plainly with an event (`alert`/`off`) |
| `launch <tool-id> [args]` | Start a GUI app inside the barrier (adds `--no-sandbox` for Electron/Chromium apps); refuses if an unsandboxed instance is already running |
| `shim install\|remove\|path` | PATH shims so `claude`, `cursor`, `cursor-agent`, `codex`, `opencode`, `qwen`, `kimi`, `pi`, `gemini`, `copilot`, `windsurf`, `zed`, and `oz` always enter the barrier (only for tools that are installed) |
| `launcher install [--takeover] [id…]` | Wrapper `.app` bundles in `~/Applications`; `--takeover` registers them under each real app name for Spotlight, `open -a`, and Open With |
| `launcher remove [id…]` / `launcher restore [id…]` | Remove ordinary Dock wrappers / undo takeover and restore original LaunchServices registration |
| `autostart install\|start\|stop\|remove\|status` | LaunchAgent (`~/Library/LaunchAgents/dev.ai-barrier.watch.plist`) that runs `watch` at login and on volume mount; log in `~/Library/Logs/ai-barrier/watch.log` |
| `install --system [--config <p>] [--user <login>]` | (sudo) Root LaunchDaemon `/Library/LaunchDaemons/dev.ai-barrier.watch.plist`, root-owned binary/config/state, `fs_usage` read attribution, per-user notify agent and per-user vault agent (both on the root-owned binary); supersedes `autostart` |
| `uninstall --system` | (sudo) Stop and remove the system install, restoring the folder's owner/mode if locked |
| `doctor` | Ownership of every root-owned piece, daemon state, the vault store and the vault agent's install state and last run, shim order on PATH, catalogued tools installed but not shimmed, launcher wrappers that cannot be proven ours or can no longer reach `ai-barrier`, PATH-vs-app CLI version drift; exit 1 on any FAIL |
| `version` | Print the version this binary reports (also `--version`) |
| `notify-agent [--log <p>]` | What the per-user LaunchAgent runs: tails the daemon's `events.log` and posts its banners |
| `watch [--once] [--action lock\|kill] [--ignore-pid N] [--no-notify] [--launchd]` | The fallback watcher (`--launchd`: exit 0 and park when the config/folder is missing) |
| `lock --folder <path-or-name>` / `unlock --folder <path-or-name>` | Manually apply / clear one watch-folder lock; the selector is optional with one configured folder |
| `vault key create\|show\|verify\|repair\|status` | The owner key: created once (also by the first `move-in` / `vault create`) and printed once; `show` prints it only after it is typed; `repair` restores the keychain store secret from the registry |
| `vault list [--json]` | Every vault item with its policy (`Owner-only · Edit`, `Owner-only + Time-lock`, `Time-lock`) and state (sealed / open / time-locked / refused) |
| `vault move-in <path> [--owner-only view\|edit] [--time-lock <date\|30d>] [-y]` | Copy a file or folder into its own encrypted image, verify the copy, register it, **then** remove the original; policies stack. A symlink is refused (it would leave the target behind); a watched folder leaves the config with it, even the last one (the watcher then guards only the vault store; `move-out` puts the watch back), and a closed-until-human folder vault is refused (open it and move in what is on it) |
| `vault move-out <item> [--to <path>] [--no-watch]` | Owner key; restores the item (default: where it came from) and keeps the M1–M7 watch on a restored folder; refused while time-locked |
| `vault open <item> [--edit] [--idle 15m\|0]` | Mount an item at `~/.ai-barrier/vault/open/<name>`, read-only unless `--edit` (and the policy allows it); owner key for owner-only items; reseals when idle |
| `vault seal <item>\|--all` | Eject now |
| `vault timelock <item> --until <date\|30d> [--no-key-after]` | One-way: the date only moves later, not even the owner key opens it early; it opens on the date whether or not the app is running; `--no-key-after` (owner key required) drops the owner-only half for after |
| `vault activity [<item>] [--n 50]` | The vault's own trail, including `opened automatically — nobody was asked` and every refused `vault` command |
| `vault agent install\|start\|stop\|remove\|status` | LaunchAgent (`~/Library/LaunchAgents/dev.ai-barrier.vault.plist`, log in `~/Library/Logs/ai-barrier/vault-agent.log`) that fires time-locks on their date (and on wake, when the Mac slept through it), reseals idle items and reports tampering with the store while the app is closed; `install` writes and loads it, both idempotent; `status` shows its last run. It reads no config, needs no keychain, never sees the owner key and never mounts anything |
| `vault create\|migrate\|open\|close\|status\|rewrap [--folder <path-or-name>]` | The M2 `closed-until-human` folder (image mounted at the folder path): create / move contents in, open it with the owner key for a window, close, report; `rewrap` moves an M2 Touch ID-wrapped image to the owner key by typing its recovery key once |
| `tcc reset [tool-id]` | Revoke Documents/Desktop/Downloads grants so GUI apps re-prompt (folder must live there) |
| `user create [--name ai] [-y]` | (sudo) Hidden standard macOS user for CLI agents + `/etc/sudoers.d/ai-barrier-<name>` + config mirror into its home + `chmod 700` the folder + `agentUser` in your config |
| `user remove [--keep-home] [--force] [-y]` | (sudo) Revoke every grant, delete the sudoers file, the user and its home, drop `agentUser` |
| `user sudoers` / `user sync` | (sudo) Rewrite the sudoers rule from the installed tools / re-copy your tool config into the agent's home |
| `user status` | Account, sudoers scope, folder sealed, every grant's ACL and reachability, what the agent can see in your home |
| `grant <dir> …` / `revoke <dir> … \| --all` | ACL entries giving the agent user a project tree (inherited by new files; you keep write on what it creates), recorded in `~/.ai-barrier/grants.json` |

Every `vault` verb except `list` and `status` is refused — one line, exit 1, a `vault-refused`
record in the trail — when a catalogued AI tool is in the caller's process tree or its
environment carries an AI marker (`CLAUDECODE`, `AI_AGENT`); the vault takes orders only from a
terminal no AI tool started ([FINDINGS §21.2](docs/FINDINGS.md) records what that does and does not catch).

`--config <path>` or `AI_BARRIER_CONFIG` overrides the config location; `AI_BARRIER_HOME`
overrides the state dir (`~/.ai-barrier`: shims, lock state, `events.log`, the launcher/takeover
install records `launcher restore` needs, and the `vault/` store: `registry.json`, one
`items/<id>.sparsebundle` per item, built under `staging/` during a move-in, `open/<name>` mount
points). The vault's *store secret* — what
lets a time-lock-only item open without a human once its date has passed — is one generic-password
item in the login keychain (`dev.ai-barrier.vault`); in debug builds only,
`AI_BARRIER_VAULT_KEYCHAIN_FILE=<path>` puts it in a mode-600 file instead, for scratch runs and
acceptance scripts (a release build does not know the variable). Back up
`~/.ai-barrier/vault/` yourself: Time Machine skips the images, and the owner key alone opens
nothing without the registry's wrapped material. In debug builds only, `--system-root <dir>` /
`AI_BARRIER_SYSTEM_ROOT` prefixes every system-install path and suffixes the launchd labels with
`.harness`; it exists for `scripts/acceptance-m1.sh`, not for real installs, and a release build
does not know either.

## Config

```json
{
  "folders": [
    { "path": "~/Documents/Private", "mode": "open-until-ai" },
    { "path": "~/Documents/Journal", "mode": "closed-until-human",
      "vault": { "image": "~/Library/Application Support/ai-barrier/vaults/Journal.sparsebundle", "windowMinutes": 30 } }
  ],
  "watcher": { "pollIntervalMs": 500, "lockedPollIntervalMs": 100, "blockAction": "lock", "notify": true, "accessCooldownSec": 10 },
  "agentUser": { "name": "ai", "preserveEnv": ["TERM", "LANG", "GIT_AUTHOR_NAME", "CLAUDE_CODE_OAUTH_TOKEN", "..."] },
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

The older single-folder `protectedFolder`/`mode`/`vault` shape is migrated when it is loaded and
is written back as `folders`. Tool policy remains one global list: a tool's Block/Alert/Off state
applies to every folder. Vault commands that target a multi-folder config accept
`--folder <path-or-name>`; the selector is optional when exactly one folder is configured.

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

The M7 Linux evidence is from an Ubuntu 24.04 LTS **VM** running Ubuntu's own kernel, with real
Claude Code and Codex CLI: Landlock, `/proc`, the AI user, fanotify `FAN_OPEN_PERM` (including the
shipped systemd unit denying an unprivileged plain-shell launch), the `.deb` and the Nix flake all
passed there. Physical Ubuntu hardware has not been exercised; that row stays open in
[the evidence table](docs/evidence/m7-linux-ubuntu.md).

* Stop a tool that was started outside the barrier from reading the folder *before* the watcher's
  next poll. Without the root install it also cannot stop a same-user process from `chmod`-ing the
  lock away in that window; with it the folder is root's while locked, so it can. Both are logged.
* Lock the folder for the tool but not for you. The lock is `chmod 000`, which no same-user
  mechanism can scope per process. What the build does instead: lifts the lock within ~100 ms of
  the tool exiting, lets `kill`-action tools avoid the lock entirely, and makes the sandboxed
  launch the default path (shims, launcher wrappers, LaunchAgent) so the lock rarely fires. On a Mac that
  deliberately runs other agents (e.g. Codex or Claude Code lanes started by automation), those
  keep the folder locked for as long as they run unless they are started through the shims or set
  to `alert`; see [docs/FINDINGS.md](docs/FINDINGS.md) §11.
* See individual reads without root. The root install attributes them through `fs_usage`; the
  per-user watcher still cannot, because macOS exposes no per-process read events to user space.
  `fs_usage` names the *thread*, not the pid, and truncates very long paths (we keep the front, so
  the folder match is reliable and the file name may be cut).
* Protect a folder hard-linked elsewhere, the whole home/disk, OS-level AI (Spotlight, Apple
  Intelligence), or browser/cloud AI. Those broader surfaces remain out of scope.
* Keep a vault item closed *from you*. A time-lock is enforced by AI Barrier's own policy (the
  app, the watcher and the vault agent all derive it from the date), not by cryptography: the
  owner key still wraps the image password, so the owner with custom code could open it early.
  Agents are the threat model, not the owner. A time-lock *alone* is sealed by the clock, not by
  your key: after its date it opens with nobody present, so stack Owner-only on it if it must be
  unreadable to anything running as you until then. While an item is open for editing, anything
  running as you can read the mount point until it reseals; the M1–M7 barrier guards it and the
  activity trail records every eject.
* Tell a deliberately hostile agent from you at the `vault` CLI. The terminal guard is lineage
  plus environment markers; a child orphaned to launchd with a scrubbed environment shows neither
  ([FINDINGS §21.2](docs/FINDINGS.md)). The owner key, which no agent has, is the line that holds.
* Catalogue **VS Code Copilot**. It has no process of its own — it runs inside
  `Code Helper (Plugin).app`, the one extension host VS Code shares with every installed extension
  — so no path match names Copilot without also treating an ESLint or Python workspace as an AI
  agent. It is left out rather than shipped over-broad
  ([FINDINGS §18.6](docs/FINDINGS.md)); the GitHub Copilot **CLI** is catalogued as usual.
* Chromium apps run inside the barrier lose their *internal* renderer sandbox (`--no-sandbox`).

Details and evidence: [docs/FINDINGS.md](docs/FINDINGS.md).
