# AI Barrier

Keeps local AI agent tools (Claude Code, Cursor, ChatGPT desktop, Codex CLI) out of **one**
designated folder on macOS. Command-line only for now; config-file driven.

Week-1 status: the enforcement question is answered and both answers are shipped.

* **True block** (kernel-enforced, per process): any tool started *through* the barrier runs under a
  Seatbelt profile that denies every read and write under the folder. Verified against real Claude
  Code (`EPERM`), Cursor and ChatGPT (every helper process denied).
* **Detect-and-react** (fallback): a watcher spots tools started any other way, asks the kernel
  whether they could read the folder, and locks the folder (`chmod 000`) or kills them while they
  run, with Notification Center banners and a JSON event log.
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
ai-barrier shim install                           # ~/.ai-barrier/bin/{claude,cursor,cursor-agent,codex}
export PATH="$HOME/.ai-barrier/bin:$PATH"         # put it in ~/.zshrc, FIRST on PATH
ai-barrier launcher install                       # ~/Applications/"Cursor (AI Barrier).app" etc.
ai-barrier watch                                  # leave running (a LaunchAgent is a later step)
ai-barrier status                                 # who is running and what the kernel says
```

Then:

* `claude …` from any shell now starts inside the barrier (the shim re-enters `ai-barrier run`).
* Start Cursor / ChatGPT from the wrapper apps in `~/Applications`, or `ai-barrier launch cursor`.
* Anything started from the Dock or Spotlight is caught by the watcher instead.

`scripts/demo.sh` walks through all of it against the real tools.

## Commands

| Command | What it does |
|---|---|
| `init --folder <path> [--force]` | Write a default config protecting `<path>` (creates the folder) |
| `status` | Config, folder mode/lock state, and for every running AI-tool process the kernel's verdict: *denied* or *CAN READ FOLDER — outside the barrier* |
| `check` | Self-test: sandboxed `cat`/`ls`/write/nested child are denied, outside reads still work |
| `profile` | Print the generated sandbox profile |
| `run [--tool <id>] -- <cmd> …` | Run a CLI tool inside the barrier (`block`), or plainly with an event (`alert`/`off`) |
| `launch <tool-id> [args]` | Start a GUI app inside the barrier (adds `--no-sandbox` for Chromium apps) |
| `shim install\|remove\|path` | PATH shims so `claude`, `cursor`, `cursor-agent`, `codex` always enter the barrier |
| `launcher install\|remove [id…]` | Wrapper `.app` bundles in `~/Applications` for Dock launches |
| `watch [--once] [--action lock\|kill] [--ignore-pid N] [--no-notify]` | The fallback watcher |
| `lock` / `unlock` | Manually apply / clear the watcher's folder lock (`unlock` also recovers after a crash) |
| `tcc reset [tool-id]` | Revoke Documents/Desktop/Downloads grants so GUI apps re-prompt (folder must live there) |

`--config <path>` or `AI_BARRIER_CONFIG` overrides the config location; `AI_BARRIER_HOME`
overrides the state dir (`~/.ai-barrier`: shims, lock state, `events.log`).

## Config

```json
{
  "protectedFolder": "~/Documents/Private",
  "watcher": { "pollIntervalMs": 500, "blockAction": "lock", "notify": true },
  "tools": [
    { "id": "claude-code", "name": "Claude Code", "mode": "block",
      "bundleIds": ["com.anthropic.claudefordesktop"], "appPath": "/Applications/Claude.app",
      "executables": ["claude"], "pathPatterns": ["/.local/share/claude/versions/"], "shims": ["claude"] },
    { "id": "cursor",  "mode": "block", "appPath": "/Applications/Cursor.app",  "launchArgs": ["--no-sandbox"], "...": "..." },
    { "id": "chatgpt", "mode": "block", "appPath": "/Applications/ChatGPT.app", "launchArgs": ["--no-sandbox"], "...": "..." },
    { "id": "codex",   "mode": "block", "executables": ["codex"], "pathPatterns": ["/@openai/codex/"], "shims": ["codex"] }
  ]
}
```

Per tool, `mode` is `block`, `alert` or `off`:

| mode | started through the barrier | started any other way (watcher) |
|---|---|---|
| `block` | sandboxed; kernel denies the folder | folder locked (or process killed) while it runs; tamper re-lock; banner |
| `alert` | runs normally, event + banner | banner on start; `access-detected` when it holds a file/cwd inside the folder |
| `off` | ignored | ignored |

A process belongs to a tool if its executable lives under `appPath`, its name/basename is in
`executables`, or its path contains a `pathPatterns` entry. Only same-user processes are visible.

## What it cannot do (yet)

* Stop a tool that was started outside the barrier from reading the folder *before* the watcher's
  next poll, or from `chmod`-ing the lock away in that window. Both are logged.
* See individual reads. Without root or Endpoint Security, macOS exposes no per-process read
  events to user space.
* Protect a folder hard-linked elsewhere, more than one folder, OS-level AI (Spotlight, Apple
  Intelligence), or browser/cloud AI. All out of scope for week 1.
* Chromium apps run inside the barrier lose their *internal* renderer sandbox (`--no-sandbox`).

Details and evidence: [docs/FINDINGS.md](docs/FINDINGS.md).
