# Project agent memory

This file is the project's committed home for project-intrinsic agent knowledge: build, test, release, architecture, and sharp-edge notes that should travel with the code.

## Build / test

- `swift build` (debug) or `swift build -c release`; `swift test` runs the XCTest suite. Zero third-party dependencies; a small C shim lives in `Sources/CSandbox` because `sandbox_check()` is variadic and libproc has no Swift module.
- `scripts/demo.sh [-y]` is the end-to-end check against the real tools. Part 1 needs `claude` on PATH; `-y` launches and quits Cursor/ChatGPT.
- `scripts/acceptance-m2.sh` proves the vault (M2) against a scratch config: part A needs no human (opens with the recovery key); `--touch-id` needs an enrolled fingerprint and someone at the sensor; `--real-cursor` launches and quits Cursor.
- `scripts/acceptance-m3.sh` proves the AI user (M3): needs sudo, creates and removes a harness user `aiharness` and `/etc/sudoers.d/ai-barrier-aiharness`; `--real-claude` needs `CLAUDE_CODE_OAUTH_TOKEN` (from `claude setup-token`) or `ANTHROPIC_API_KEY` exported.
- `scripts/test-packaging.sh` builds and verifies the ad-hoc-signed app bundle and release archives, installs the CLI from a local archive, and renders syntax-checked tap files without launching the GUI. `scripts/package-release.sh` packages one host architecture; `.github/workflows/release.yml` assembles arm64 and x86_64 artifacts.
- The unit test `testKernelDeniesSandboxedChild` actually runs `sandbox-exec`; it only passes on macOS.

## Sharp edges

- **Mechanism truth table lives in `docs/FINDINGS.md`.** Read it before proposing a different enforcement approach; permissions/ACLs, TCC, nested sandboxes and non-root read detection were all tested and their limits recorded.
- **Never run `ai-barrier watch --action kill` (or a broad `block` config) on a live machine as a test.** The captain runs other AI agents (Codex CLI lanes) deliberately; an over-broad tool catalog will kill them. Test with a scratch config containing only the tool you are launching yourself, and set `AI_BARRIER_CONFIG` / `AI_BARRIER_HOME` to a scratch dir.
- Quit GUI apps you launched with `osascript … quit`, not `pkill -f <App>.app`; the latter matches unrelated processes whose executables live under the bundle (ChatGPT.app ships node and Codex helpers).
- A second Cursor launch hands off to an already-running instance and exits 0, so a barrier'd launch must be the first instance.
- Config folder paths are compared in both literal and symlink-resolved forms (`/tmp` vs `/private/tmp`); keep that when adding path checks.
- Config is multi-folder from M5 onward (`folders`); legacy `protectedFolder` configs migrate on decode. The Seatbelt profile is global, but lock and vault session state are per-folder arrays with legacy single-record decoding. Commands that act on one folder use `--folder <path-or-unique-name>` when more than one is configured.
- The M5 app restarts its per-user LaunchAgent after every policy/folder mutation; saving config alone does not update a running watcher's in-memory `Config`. With a root install, app policy editing is disabled and `sudo ai-barrier install --system` is the explicit sync path. Vault session mutations use both in-process and `flock` serialization because independent auto-close helpers update the shared session array.
- Shims, launcher apps and the LaunchAgent embed the absolute path of the `ai-barrier` binary at install time (`Installers.selfPath()`); install from a stable copy, never from `.build/`. `Paths.home` is `NSHomeDirectory()`, which ignores `HOME=`, so scratch installs must use the `dir:` parameters, not an env override.
- Pure-JS agents (qwen, kimi, pi, gemini) are only visible through argv matching of interpreter processes (`ProcessRecord.scriptPath`); a new npm-based tool needs a `pathPatterns` entry for its package directory. Non-interpreters are deliberately never matched by their arguments.
- `ai-barrier launch` execs the GUI app in the foreground; in a script run it in the background (or via the wrapper app with `open`) or the step blocks until the app quits. When the plain app is already running it exits 1 instead.
- Under launchd, `watch --launchd` exits 0 (parks) on a missing config/folder; a non-zero exit is respawned. Keep that contract when adding startup checks.
- **Root mode needs sudo and must never be tested against the real system paths.** `install --system`, `watch --system`, `fs_usage` and `ktrace` all refuse non-root. Prove root behaviour only through `scripts/acceptance-m1.sh`, which uses `--system-root` (harness labels `*.harness`, scratch config with a single fake `cursor` tool) and removes its daemon on exit. Never `launchctl bootstrap` a plist with the real `dev.ai-barrier.watch` label from a test.
- `fs_usage -w` prints `Name.<thread id>`, not a pid, and a 16-byte comm name; `AccessAttributor` maps it back via `PROC_PIDTHREADID64INFO` (`PROC_PIDLISTTHREADS` returns handles, not those ids). `FolderLock` as root also `chown`s the folder to root; anything that touches the lock must restore owner *and* mode.
- **Vault (`closed-until-human`) facts, evidence in `docs/FINDINGS.md` §15.** The image password is wrapped by a Secure Enclave key (CryptoKit, `VaultKey.swift`), not the keychain: any `SecAccessControl` keychain item is `-34018` from an ad-hoc binary and the entitlement that fixes it needs the paid program. `vault open` needs a human at the prompt, so scripted tests open with `--recovery` and the key `vault create` prints; unit tests use `VaultKey.Presence.none`, which config cannot express. `presence: biometry` cannot even be created on a Mac with no enrolled fingerprint (this one, as of 2026-09-03) — use `--presence biometry-or-password` in scratch. A closed mount point is sealed mode 000, so `rm -rf` a scratch tree needs `chmod` first. Check `hdiutil info` before finishing: never leave a scratch image attached, and `pgrep -f 'vault autoclose'` for leftover helpers.
- The vault's watcher reaction is `hdiutil detach -force`; it is exercised with a scratch config whose catalog is a compiled sleeper (a copied `/bin/sleep` run from some directories is SIGKILLed as a relocated platform binary).
- **AI user (M3) facts, evidence in `docs/FINDINGS.md` §16–17.** Everything that touches the account needs root (`sysadminctl`, `/etc/sudoers.d`, mirroring into another home, `sudo -u`), so it is proven only by `scripts/acceptance-m3.sh`, which the captain runs; it creates and deletes a harness user `aiharness`, never the real `ai`. Unit tests use the `daemon` account as the ACL stand-in: an ACE cannot name a user that does not exist. `grant`/`revoke` walk the tree with `find -type d|f` on purpose (`chmod -R` follows symlinks when setting ACLs); removing an ACE from a directory never removes the inherited copies on its children. Under `sudo`, `AI_BARRIER_CONFIG`/`AI_BARRIER_HOME` are dropped by `env_reset`; the script passes them as `sudo VAR=… cmd`, and root-side code must use `Paths.stateDir(home:)`/`captainAccount`, never `Paths.stateDir`. `user create --name` is the only way to get a non-`ai` user; the M3 script depends on it.

## Maintaining this file

Keep this file for knowledge useful to almost every future agent session in this project.
Do not repeat what the codebase already shows; point to the authoritative file or command instead.
Prefer rewriting or pruning existing entries over appending new ones.
When updating this file, preserve this bar for all agents and keep entries concise.
