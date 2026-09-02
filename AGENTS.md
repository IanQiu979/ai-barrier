# Project agent memory

This file is the project's committed home for project-intrinsic agent knowledge: build, test, release, architecture, and sharp-edge notes that should travel with the code.

## Build / test

- `swift build` (debug) or `swift build -c release`; `swift test` runs the XCTest suite. Zero third-party dependencies; a small C shim lives in `Sources/CSandbox` because `sandbox_check()` is variadic and libproc has no Swift module.
- `scripts/demo.sh [-y]` is the end-to-end check against the real tools. Part 1 needs `claude` on PATH; `-y` launches and quits Cursor/ChatGPT.
- The unit test `testKernelDeniesSandboxedChild` actually runs `sandbox-exec`; it only passes on macOS.

## Sharp edges

- **Mechanism truth table lives in `docs/FINDINGS.md`.** Read it before proposing a different enforcement approach; permissions/ACLs, TCC, nested sandboxes and non-root read detection were all tested and their limits recorded.
- **Never run `ai-barrier watch --action kill` (or a broad `block` config) on a live machine as a test.** The captain runs other AI agents (Codex CLI lanes) deliberately; an over-broad tool catalog will kill them. Test with a scratch config containing only the tool you are launching yourself, and set `AI_BARRIER_CONFIG` / `AI_BARRIER_HOME` to a scratch dir.
- Quit GUI apps you launched with `osascript … quit`, not `pkill -f <App>.app`; the latter matches unrelated processes whose executables live under the bundle (ChatGPT.app ships node and Codex helpers).
- A second Cursor launch hands off to an already-running instance and exits 0, so a barrier'd launch must be the first instance.
- Config folder paths are compared in both literal and symlink-resolved forms (`/tmp` vs `/private/tmp`); keep that when adding path checks.
- Shims, launcher apps and the LaunchAgent embed the absolute path of the `ai-barrier` binary at install time (`Installers.selfPath()`); install from a stable copy, never from `.build/`. `Paths.home` is `NSHomeDirectory()`, which ignores `HOME=`, so scratch installs must use the `dir:` parameters, not an env override.
- Pure-JS agents (qwen, kimi, pi, gemini) are only visible through argv matching of interpreter processes (`ProcessRecord.scriptPath`); a new npm-based tool needs a `pathPatterns` entry for its package directory. Non-interpreters are deliberately never matched by their arguments.
- `ai-barrier launch` execs the GUI app in the foreground; in a script run it in the background (or via the wrapper app with `open`) or the step blocks until the app quits. When the plain app is already running it exits 1 instead.
- Under launchd, `watch --launchd` exits 0 (parks) on a missing config/folder; a non-zero exit is respawned. Keep that contract when adding startup checks.
- **Root mode needs sudo and must never be tested against the real system paths.** `install --system`, `watch --system`, `fs_usage` and `ktrace` all refuse non-root. Prove root behaviour only through `scripts/acceptance-m1.sh`, which uses `--system-root` (harness labels `*.harness`, scratch config with a single fake `cursor` tool) and removes its daemon on exit. Never `launchctl bootstrap` a plist with the real `dev.ai-barrier.watch` label from a test.
- `fs_usage -w` prints `Name.<thread id>`, not a pid, and a 16-byte comm name; `AccessAttributor` maps it back via `PROC_PIDTHREADID64INFO` (`PROC_PIDLISTTHREADS` returns handles, not those ids). `FolderLock` as root also `chown`s the folder to root; anything that touches the lock must restore owner *and* mode.

## Maintaining this file

Keep this file for knowledge useful to almost every future agent session in this project.
Do not repeat what the codebase already shows; point to the authoritative file or command instead.
Prefer rewriting or pruning existing entries over appending new ones.
When updating this file, preserve this bar for all agents and keep entries concise.
