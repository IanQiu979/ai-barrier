# AI Barrier M5 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship the private, unpublished M5 implementation: multi-folder enforcement, a dark-vault SwiftUI menu-bar/Dock app, and source/release/Homebrew packaging.

**Architecture:** Replace the single folder fields in `Config` with ordered `ProtectedFolder` records while decoding the legacy shape for migration. Make enforcement, locks, vault sessions, diagnostics, and CLI commands operate on every configured folder; expose pure dashboard/onboarding state from `AIBarrierKit`, then render it in a separate SwiftUI executable target. Build and ad-hoc-sign the `.app` using deterministic shell tooling, with a dormant tag-triggered release workflow and Homebrew templates that publish nothing during this task.

**Tech Stack:** Swift 5.9, SwiftUI/AppKit, XCTest, Swift Package Manager, POSIX/libproc/Seatbelt, Bash, Ruby/Homebrew DSL, GitHub Actions.

**Spec:** `/Users/Guestyyyyyyyy/Desktop/Test/ai-barrier-progression.md` sections “M5 UI design”, “M5 visual design”, and “M5 — Menu-bar app, multi-folder, public launch (v1.0)” (binding; settled 2026-09-03)

## Global Constraints

- Keep the repository private and publish nothing.
- Never launch or activate the GUI while implementing or testing.
- Never touch installed app registration, including `/Applications/Cursor.app`.
- Keep free disk space above 15 GB and remove disposable build products after validation.
- Do not implement URL-scheme handling or change `Installers.swift` URL behavior from held M4.
- Whole-home and whole-disk protection remain out of scope.
- Tests must assert observable behavior and be seen failing before production implementation.

---

### Task 1: Multi-folder configuration and Seatbelt profile

**Files:**
- Modify: `Sources/AIBarrierKit/Config.swift`
- Modify: `Sources/AIBarrierKit/Sandbox.swift`
- Modify: `Tests/AIBarrierKitTests/AIBarrierKitTests.swift`
- Modify: `Tests/AIBarrierKitTests/VaultTests.swift`

**Interfaces:**
- Produces: `ProtectedFolder(path:mode:vault:)`, `Config(folders:watcher:tools:agentUser:)`, legacy single-folder decoding, `Config.folder(matching:)`, and `Sandbox.profile(for:)` covering every folder/image.

- [ ] Add failing tests using literal JSON that prove legacy migration, new-list round trips, duplicate/nested/whole-home rejection, selection behavior, and denial clauses for every literal/real path and vault image.
- [ ] Run the focused configuration/profile tests and confirm the missing-list behavior fails.
- [ ] Implement `ProtectedFolder`, new `Config` coding/validation/selection, and profile aggregation without changing the nine-tool global catalog.
- [ ] Run focused tests and then `swift test`.

### Task 2: Per-folder lock, vault-session, watcher, and diagnostics behavior

**Files:**
- Modify: `Sources/AIBarrierKit/FolderLock.swift`
- Modify: `Sources/AIBarrierKit/Vault.swift`
- Modify: `Sources/AIBarrierKit/Watcher.swift`
- Modify: `Sources/AIBarrierKit/Doctor.swift`
- Modify: `Sources/AIBarrierKit/SystemInstall.swift`
- Modify: `Sources/AIBarrierKit/AgentUser.swift`
- Modify: `Tests/AIBarrierKitTests/AIBarrierKitTests.swift`
- Modify: `Tests/AIBarrierKitTests/VaultTests.swift`
- Modify: `Tests/AIBarrierKitTests/RootModeTests.swift`
- Modify: `Tests/AIBarrierKitTests/AgentUserTests.swift`

**Interfaces:**
- Produces: `FolderLock.states/state(for:)/unlockAll`, `Vault.sessions/session(for:)/clearSession(folder:)`, and `Watcher.TickResult.folderStates` keyed by canonical folder path.

- [ ] Add failing tests proving two locks coexist and restore independently, two vault sessions coexist and clear independently, and a watcher tick locks/ejects each appropriate configured folder.
- [ ] Run focused tests and confirm failures are caused by the single-folder implementation.
- [ ] Implement array-backed lock/session persistence with legacy decoding; refactor watcher state transitions and cleanup per folder.
- [ ] Refactor doctor, system install, and AI-user policy checks to evaluate every folder.
- [ ] Run focused tests and then `swift test`; inspect disk space.

### Task 3: Shared dashboard/controller services and CLI multi-folder UX

**Files:**
- Create: `Sources/AIBarrierKit/AppState.swift`
- Create: `Sources/AIBarrierKit/BarrierController.swift`
- Modify: `Sources/AIBarrierKit/Events.swift`
- Modify: `Sources/ai-barrier/main.swift`
- Create: `Tests/AIBarrierKitTests/AppStateTests.swift`
- Modify: existing test files as required for CLI-compatible APIs.

**Interfaces:**
- Produces: `KernelVerdict`, immutable dashboard snapshots, installed launch actions, event-log tailing, folder add/remove/update, and vault open/close operations suitable for both CLI and app use.
- Consumes: multi-folder config, process scanner/oracle, lock state, vault sessions, and global tool modes.

- [ ] Add failing tests proving aggregate verdicts, installed-only launches, state-accent priority, event tail ordering, folder selection, and folder-first onboarding transitions with all tools initially Block.
- [ ] Run focused tests and confirm expected failures.
- [ ] Implement pure snapshot/onboarding types and side-effecting controller seams with injectable dependencies.
- [ ] Update CLI output/check/watch/lock/unlock/vault/user/system paths to act on all folders or require `--folder` when an operation targets one folder.
- [ ] Run focused tests, `swift test`, and headless CLI smoke checks against scratch configuration only.

### Task 4: SwiftUI menu-bar and resizable Dock app

**Files:**
- Modify: `Package.swift`
- Create: `Sources/AIBarrierApp/AIBarrierApp.swift`
- Create: `Sources/AIBarrierApp/AppModel.swift`
- Create: `Sources/AIBarrierApp/DashboardView.swift`
- Create: `Sources/AIBarrierApp/OnboardingView.swift`
- Create: `Sources/AIBarrierApp/SettingsView.swift`
- Create: `Sources/AIBarrierApp/Theme.swift`

**Interfaces:**
- Consumes: app-state snapshots and `BarrierController` only; no duplicated enforcement logic.

- [ ] Add the executable target and compile-only seams; do not launch it.
- [ ] Implement the exact dark-vault palette, system/SF Mono typography split, resizable `WindowGroup`, tinted single-lock `MenuBarExtra`, two-column summary, read-only activity feed, installed-only barrier-launch buttons, recent log/full-log link, and separate gear settings pane.
- [ ] Implement first-run onboarding as folder selection/mode first, tools second with all nine Block.
- [ ] Run `swift build` and `swift test` without `open`, LaunchServices calls, or app execution.

### Task 5: Packaging and release preparation

**Files:**
- Create: `scripts/build-app.sh`
- Create: `scripts/package-release.sh`
- Create: `scripts/install.sh`
- Create: `Formula/ai-barrier.rb.in`
- Create: `Casks/ai-barrier.rb.in`
- Create: `.github/workflows/release.yml`
- Modify: `.gitignore`
- Modify: `README.md`

**Interfaces:**
- Produces: ad-hoc-signed `AI Barrier.app`, architecture-specific tarballs/checksums, release-rendered formula/cask, and a `curl | sh` installer. The release workflow is inert until a future pushed `v*` tag.

- [ ] Write shell tests/checks around scratch destinations that execute the installer path and inspect resulting executable/app bundle contracts rather than grepping source.
- [ ] Implement app bundle assembly and `codesign --sign -`; keep all output under disposable `dist/`.
- [ ] Implement release packaging, Homebrew templates, cask `caveats` with the macOS 15+ “Open Anyway” path, and tag-triggered workflow.
- [ ] Run `bash -n`, `ruby -c`, build/package into scratch output, inspect signatures/plists/archives, then remove disposable products.

### Task 6: Documentation, durable memory, and final verification

**Files:**
- Modify: `README.md`
- Modify: `AGENTS.md`

**Interfaces:**
- Documents: two-minute app/tap install path, multi-folder JSON migration, unsigned-app note, headless verification limits, and authoritative build/release commands.

- [ ] Run `/Users/Guestyyyyyyyy/firstmate/bin/fm-ensure-agents-md.sh .` and record only cross-session sharp edges discovered during M5.
- [ ] Re-read every binding M5 requirement and inspect the diff for scope violations, especially URL handling and publication.
- [ ] Run fresh `swift test`, `swift build -c release`, packaging syntax/contract checks, `git diff --check`, and disk-space checks.
- [ ] Remove build output as needed, commit all task-owned changes on `fm/ai-barrier-m5-menubar-app`, append the required `done:` status, and stop before running the later Firstmate-controlled no-mistakes pipeline.
