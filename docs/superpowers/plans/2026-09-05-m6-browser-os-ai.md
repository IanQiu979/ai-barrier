# AI Barrier M6 Browser and OS AI Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add honest OS-AI/indexing coverage, hash-based Chrome upload blocking, and alert-only AI endpoint telemetry.

**Architecture:** Persist per-folder Spotlight policy and a path-free hash manifest in AIBarrierKit. Serve the manifest to a stable-ID MV3 extension through Chrome native messaging, while the existing watcher refreshes hashes and joins catalogued pids to `lsof` connections. Keep all enforcement claims bounded to what each mechanism actually proves.

**Tech Stack:** Swift 5.9/Foundation/CryptoKit/XCTest, Chrome Manifest V3 JavaScript/Web Crypto/native messaging, POSIX shell acceptance scripts, `chrome-devtools-axi` headless Chrome.

**Spec:** `docs/superpowers/specs/2026-09-05-m6-browser-os-ai-design.md`

## Global Constraints

- Do not spend money, publish the extension, sign up for a store account, or change repository visibility.
- Browser validation uses `chrome-devtools-axi` with its default `--headless=new`; never activate a GUI app.
- Do not modify `Installers.swift` URL-scheme behavior or touch `/Applications/Cursor.app`.
- Safari and true network blocking remain M8 work.
- Keep free disk space above 15 GB and remove task build artifacts if necessary.
- Hash matching is the browser mechanism; web pages never receive protected filesystem paths.

---

### Task 1: Spotlight policy and doctor truth

**Files:**
- Create: `Sources/AIBarrierKit/SpotlightProtection.swift`
- Modify: `Sources/AIBarrierKit/Config.swift`
- Modify: `Sources/AIBarrierKit/BarrierController.swift`
- Modify: `Sources/AIBarrierKit/Doctor.swift`
- Modify: `Sources/ai-barrier/main.swift`
- Test: `Tests/AIBarrierKitTests/M6SpotlightTests.swift`

**Interfaces:**
- Produces: `IndexingPolicy`, `SpotlightProtection.apply(to:policy:)`, and `Doctor.spotlightChecks(config:)`.

- [ ] Write tests that require marker creation, `.noindex` renaming/config persistence, legacy default decoding, closed-vault messaging, and the informational Screen Time limitation.
- [ ] Run `swift test --filter M6SpotlightTests` and confirm missing-symbol or behavior failures.
- [ ] Implement the config field, filesystem transaction, CLI command, and doctor checks.
- [ ] Re-run the focused tests and the full Swift suite.

### Task 2: Content hash manifest, native host, and explicit grants

**Files:**
- Create: `Sources/AIBarrierKit/BrowserProtection.swift`
- Modify: `Sources/AIBarrierKit/Paths.swift`
- Modify: `Sources/AIBarrierKit/Watcher.swift`
- Modify: `Sources/ai-barrier/main.swift`
- Test: `Tests/AIBarrierKitTests/M6BrowserProtectionTests.swift`

**Interfaces:**
- Produces: `BrowserHashManifest`, `BrowserProtection.refresh(config:path:)`,
  `BrowserProtection.blockedHashes`, `NativeMessage.read/write`, and browser CLI subcommands.

- [ ] Write tests against real temporary files proving equal bytes at renamed paths have one hash, unrelated bytes differ, grants remove only one hash, closed-vault hashes persist, and native framing round-trips.
- [ ] Run `swift test --filter M6BrowserProtectionTests` and confirm the new behavior is absent.
- [ ] Implement atomic manifest refresh, grants, native messaging, watcher throttling, and CLI entry points.
- [ ] Re-run focused and full Swift tests.

### Task 3: Manifest V3 extension

**Files:**
- Create: `BrowserExtension/manifest.json`
- Create: `BrowserExtension/service-worker.js`
- Create: `BrowserExtension/content-script.js`
- Create: `BrowserExtension/options.html`
- Create: `BrowserExtension/options.js`
- Create: `BrowserExtension/README.md`
- Create: `BrowserExtension/tests/content-script.test.js`
- Create: `scripts/test-browser-extension.js`

**Interfaces:**
- Consumes: native host name `dev.ai_barrier.browser` and response `{blockedHashes:[String]}`.
- Produces: capture/hold/hash/redispatch logic and configurable `domains` storage.

- [ ] Write Node tests for hostname matching, protected-file decisions, unrelated-file pass-through, and deduplication; confirm failure before the module exists.
- [ ] Add the fixed-key MV3 manifest, service worker/native-host bridge, content script, options page, and local-install documentation.
- [ ] Run the JavaScript tests and syntax-check every extension script.

### Task 4: Alert-only network notices

**Files:**
- Create: `Sources/AIBarrierKit/NetworkNotice.swift`
- Modify: `Sources/AIBarrierKit/Watcher.swift`
- Modify: `Sources/AIBarrierKit/Config.swift`
- Test: `Tests/AIBarrierKitTests/M6NetworkNoticeTests.swift`

**Interfaces:**
- Produces: `NetworkNoticeConfig`, `LsofConnection.parse(_:)`, and
  `NetworkNoticeMonitor.poll(processes:tools:sink:)`.

- [ ] Write tests with representative `lsof -Fpcn` records proving pid/remote parsing, endpoint-only matching, tool attribution, deduplication, and zero enforcement side effects.
- [ ] Run the focused test and confirm it fails for absent production types.
- [ ] Implement the parser, resolver cache, polling throttle, watcher integration, and `network-notice` event.
- [ ] Re-run focused and full Swift tests.

### Task 5: Real headless Chrome acceptance and documentation

**Files:**
- Create: `scripts/acceptance-m6.sh`
- Modify: `README.md`
- Modify: `docs/FINDINGS.md`
- Modify: `AGENTS.md`

**Interfaces:**
- Consumes: unpacked extension directory, stable extension ID, hash manifest format, and `chrome-devtools-axi`.
- Produces: a repeatable, focus-safe acceptance gate.

- [ ] Build a temporary protected file, renamed same-byte copy, and unrelated file; prime the unpacked extension in an isolated Chrome profile without installing or publishing anything.
- [ ] Use only `chrome-devtools-axi` to open `chatgpt.com`, install a test drop target in-page, dispatch real `File` objects, and assert blocked/blocked/allowed plus banner text and handler counts.
- [ ] Run `scripts/acceptance-m6.sh` and retain exact output as verification evidence.
- [ ] Document the vault-first OS story, Screen Time limitation, unpacked install, explicit hash grants, configurable domains, and alert-only network scope.
- [ ] Run `swift test`, `swift build -c release`, extension tests, the headless acceptance test, `scripts/test-packaging.sh`, disk-floor check, and `git diff --check`.

