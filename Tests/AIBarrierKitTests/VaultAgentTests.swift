import XCTest
@testable import AIBarrierKit

/// The M8.5 vault agent against the fake image backend and the memory keychain: the clock is
/// injected, so a night's sleep is one assignment.
final class VaultAgentTests: VaultStoreTestCase {
    var sink: EventSink!
    var events: [Event] = []
    var agent: VaultAgent!
    var statusPath: String { root + "/state/vault-agent.json" }

    override func setUpWithError() throws {
        try super.setUpWithError()
        sink = EventSink(notify: true); sink.quiet = true; sink.postsBanners = false
        sink.onEmit = { [unowned self] in events.append($0) }
        agent = VaultAgent(sink: sink, store: { [unowned self] in VaultStore.storeExists(dir: store.dir) ? store : nil }, statusPath: statusPath)
        agent.now = { [unowned self] in clock }
    }

    private func kinds(_ kind: String) -> [Event] { events.filter { $0.kind == kind } }

    // MARK: Timer and wake

    func testTimeLockFiresOnTheDeadlineAndOnWakeWhenTheMacSleptThroughIt() throws {
        let key = try store.createOwnerKey()
        let opensAt = clock.addingTimeInterval(3600)
        let stacked = try store.moveIn(path: try makeSource("Stacked"), policy: VaultPolicy(ownerOnly: .edit, timeLock: VaultTimeLock(opensAt: opensAt, setAt: clock)))
        let clockOnly = try store.moveIn(path: try makeSource("ClockOnly"), policy: VaultPolicy(timeLock: VaultTimeLock(opensAt: opensAt.addingTimeInterval(600), setAt: clock)))

        // Nothing is due: the plan carries the deadline and sleeps on the sanity cadence.
        let first = agent.pass(reason: "start")
        XCTAssertTrue(first.outcome.isEmpty); XCTAssertTrue(first.storeExists)
        XCTAssertEqual(first.nextDeadline, opensAt)
        XCTAssertEqual(first.wakeAt, clock.addingTimeInterval(agent.idlePoll), "the sanity poll comes before a deadline an hour out")
        XCTAssertEqual(store.state(of: try store.item(stacked.id)), .timeLocked(opensAt: opensAt))

        // Five minutes before the date the timer would sleep exactly until it.
        clock = opensAt.addingTimeInterval(-300)
        XCTAssertEqual(agent.pass(reason: "timer").wakeAt, opensAt)

        // The Mac sleeps through both dates. The wall-clock wake lands late; the loop recognises
        // the overshoot as sleep even without the IOKit notification.
        let planned = opensAt
        clock = opensAt.addingTimeInterval(2 * 3600)
        XCTAssertTrue(VaultAgent.slept(plannedWake: planned, actual: clock, slack: agent.wakeSlack))
        XCTAssertFalse(VaultAgent.slept(plannedWake: planned, actual: planned.addingTimeInterval(5), slack: agent.wakeSlack), "a few seconds late is a timer, not a sleep")
        let wake = agent.pass(reason: "wake (the Mac powered on)")
        XCTAssertEqual(Set(wake.outcome.fired), ["Stacked", "ClockOnly"])
        XCTAssertNil(wake.nextDeadline)
        for item in [stacked, clockOnly] {
            let opened = store.activity(item: item.id).first { $0.kind == "vault-timelock-opened" }
            XCTAssertNotNil(opened, "\(item.name) records its automatic opening")
            XCTAssertTrue(opened?.detail.contains("opened automatically — nobody was asked") ?? false)
            XCTAssertNotNil(try store.item(item.id).policy.timeLock?.firedAt)
        }
        XCTAssertEqual(kinds("vault-timelock-opened").count, 2, "the store's events reach the agent's sink")
        XCTAssertTrue(kinds("vault-agent").last?.detail.hasPrefix("wake (the Mac powered on): time-lock opened:") ?? false)

        // Post-open policy: the stacked item is owner-only again (sealed, key required); the
        // clock-only one opens without anyone. The agent itself mounted nothing.
        XCTAssertTrue(images.mounted.isEmpty, "firing a time-lock never mounts the plaintext")
        let s = try store.item(stacked.id)
        XCTAssertEqual(store.state(of: s), .sealed); XCTAssertTrue(s.requiresOwnerKey)
        XCTAssertThrowsError(try store.open(s)) { XCTAssertTrue("\($0)".contains("owner-only")) }
        XCTAssertNoThrow(try store.open(s, key: key))
        let c = try store.item(clockOnly.id)
        XCTAssertFalse(c.requiresOwnerKey)
        XCTAssertNoThrow(try store.open(c))

        // Fired exactly once: a second pass (or the app's tick) finds nothing to fire.
        try store.seal(s); try store.seal(c)
        XCTAssertEqual(agent.pass(reason: "timer").outcome.fired, [])
        XCTAssertEqual(store.tick().fired, [])
        XCTAssertEqual(store.activity().filter { $0.kind == "vault-timelock-opened" }.count, 2)

        let status = try XCTUnwrap(VaultAgent.Status.load(path: statusPath))
        XCTAssertEqual(status.passes, 4); XCTAssertEqual(status.lastReason, "timer"); XCTAssertEqual(status.pid, getpid())
        XCTAssertEqual(Paths.mode(of: statusPath), 0o600)
        let raw = String(decoding: FileManager.default.contents(atPath: statusPath)!, as: UTF8.self)
        XCTAssertFalse(raw.contains(key.characters), "the status file never carries the owner key")
    }

    func testTheAgentWaitsForAStoreInsteadOfParking() throws {
        // No registry, no images: nothing to do, look again on the absent cadence — never exit.
        let idle = agent.pass(reason: "start")
        XCTAssertFalse(idle.storeExists); XCTAssertNil(idle.nextDeadline)
        XCTAssertEqual(idle.wakeAt, clock.addingTimeInterval(agent.absentPoll))
        XCTAssertEqual(agent.watchedDirectories(), [root + "/state"].filter(Paths.isDirectory), "watches the state dir so the store's creation wakes it")
        XCTAssertFalse(Paths.exists(store.registryPath), "a pass creates nothing")
        // The store appears (a `move-in` from a terminal); the next pass ticks it.
        _ = try store.createOwnerKey()
        let live = agent.pass(reason: "change under \(root)/state")
        XCTAssertTrue(live.storeExists)
        XCTAssertEqual(Set(agent.watchedDirectories()), Set([store.dir].filter(Paths.isDirectory)))
        // An empty `folders` list is the watcher's concern; the agent has no config at all.
        Config.vaultStoreExists = { VaultStore.storeExists(dir: self.store.dir) }
        defer { Config.vaultStoreExists = { VaultStore.storeExists(dir: Paths.vaultDir) } }
        XCTAssertNoThrow(try Config(folders: [], tools: []).validate())
        XCTAssertNil(Watcher.parkReason(config: Config(folders: [], tools: [])))
    }

    // MARK: Idle reseal

    func testIdleResealIsEnforcedByTheAgentAlone() throws {
        let key = try store.createOwnerKey()
        let item = try store.moveIn(path: try makeSource("Idle"), policy: VaultPolicy(ownerOnly: .edit))
        XCTAssertEqual(VaultStore.defaultIdleMinutes, 15)
        let opened = try store.open(item, mode: .edit, key: key)   // the model's 15-minute default
        let mnt = opened.session!.mountpoint
        var offenderScans = 0
        agent.offenders = { offenderScans += 1; return [] }

        let open = agent.pass(reason: "change under \(store.dir)")
        XCTAssertEqual(open.outcome.open, 1)
        XCTAssertEqual(open.wakeAt, clock.addingTimeInterval(agent.openPoll), "polls fast while something is open")
        XCTAssertEqual(open.nextDeadline, clock.addingTimeInterval(15 * 60))
        XCTAssertEqual(offenderScans, 1, "the process scan runs only while an item is open")

        clock = clock.addingTimeInterval(14 * 60)
        XCTAssertEqual(agent.pass(reason: "timer").outcome.resealed, [])
        XCTAssertNotNil(images.mounted[mnt])
        clock = clock.addingTimeInterval(2 * 60)
        let sealed = agent.pass(reason: "timer")
        XCTAssertEqual(sealed.outcome.resealed, ["Idle"])
        XCTAssertNil(images.mounted[mnt]); XCTAssertEqual(sealed.outcome.open, 0)
        XCTAssertEqual(store.activity(item: item.id).first?.detail, "idle for 15 min; resealed")
        XCTAssertEqual(sealed.wakeAt, clock.addingTimeInterval(agent.idlePoll), "nothing open: back to the sanity cadence")
        XCTAssertEqual(offenderScans, 3)
        XCTAssertEqual(agent.pass(reason: "timer").outcome.isEmpty, true)
        XCTAssertEqual(offenderScans, 3, "and no scan once everything is sealed")
    }

    func testAnUnsandboxedToolSealsOpenItemsThroughTheAgent() throws {
        let key = try store.createOwnerKey()
        let item = try store.moveIn(path: try makeSource("Eject"), policy: VaultPolicy(ownerOnly: .view))
        _ = try store.open(item, key: key)
        agent.offenders = { ["Cursor"] }
        let out = agent.pass(reason: "timer").outcome
        XCTAssertEqual(out.ejected, ["Eject"]); XCTAssertTrue(images.mounted.isEmpty)
        XCTAssertEqual(store.state(of: try store.item(item.id)), .refused(reason: "ejected: Cursor started outside the barrier"))
    }

    // MARK: Tampering and the directory watch

    func testTamperingIsReportedOnceAndRecordedInTheTrail() throws {
        _ = try store.createOwnerKey()
        let item = try store.moveIn(path: try makeSource("Gone"), policy: VaultPolicy(ownerOnly: .edit))
        XCTAssertTrue(agent.pass(reason: "start").outcome.tampering.isEmpty)
        try FileManager.default.removeItem(atPath: item.image)
        try FileManager.default.createDirectory(atPath: store.itemsDir + "/stray.sparsebundle", withIntermediateDirectories: true)

        let first = agent.pass(reason: "change under \(store.itemsDir)")
        XCTAssertEqual(first.outcome.tampering.count, 2)
        XCTAssertTrue(first.outcome.tampering.contains("Gone: image missing at \(item.image)"))
        XCTAssertTrue(first.outcome.tampering.contains("unregistered entry in \(store.itemsDir): stray.sparsebundle"))
        XCTAssertEqual(kinds("vault-tamper").count, 2, "one event per line")
        XCTAssertEqual(store.activity().filter { $0.kind == "vault-tamper" }.count, 2, "and the registry's own trail carries them")
        XCTAssertNotNil(kinds("vault-tamper").first?.banner)

        let again = agent.pass(reason: "timer")
        XCTAssertEqual(again.outcome.tampering.count, 2, "still true")
        XCTAssertEqual(kinds("vault-tamper").count, 2, "not repeated every pass")
        XCTAssertEqual(store.activity().filter { $0.kind == "vault-tamper" }.count, 2)

        // The registry itself is deleted with the images still there: reported through the
        // event log only (there is no registry to write to), never recreated.
        try FileManager.default.removeItem(atPath: store.registryPath)
        let missing = agent.pass(reason: "change under \(store.dir)")
        XCTAssertEqual(missing.outcome.tampering.count, 1)
        XCTAssertTrue(missing.outcome.tampering[0].contains("registry.json is missing but the store is not empty"))
        XCTAssertEqual(kinds("vault-tamper").count, 3)
        XCTAssertFalse(Paths.exists(store.registryPath), "a missing registry is never recreated")
        XCTAssertTrue(missing.storeExists, "leftovers still count as a store to guard")
    }

    /// A move-in wakes the agent (its image is being written under the store) long before the item
    /// is registered; the half-built image is staged outside `items/`, so it is never tampering.
    func testAMoveInInProgressIsNotTampering() throws {
        let key = try store.createOwnerKey()
        var during: VaultAgent.Plan?
        images.duringCopy = { [unowned self] in during = agent.pass(reason: "change under \(store.dir)") }
        let item = try store.moveIn(path: try makeSource("Fresh"), policy: VaultPolicy(ownerOnly: .edit))
        images.duringCopy = nil
        XCTAssertEqual(during?.outcome.tampering, [], "the staged image is not an unregistered entry")
        XCTAssertTrue(item.image.hasPrefix(store.itemsDir + "/"))
        XCTAssertTrue(Paths.isDirectory(item.image))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.stagingDir), [], "staging is emptied by the registration")
        XCTAssertTrue(agent.pass(reason: "timer").outcome.tampering.isEmpty)
        XCTAssertTrue(kinds("vault-tamper").isEmpty)
        XCTAssertNotNil(try store.open(item, key: key).session, "the renamed image still opens with its password")
    }

    func testTheDirectoryWatchWakesOnAChangeAndDropsAVanishedDirectory() throws {
        let dir = root + "/watched"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let changed = expectation(description: "change")
        changed.assertForOverFulfill = false
        var seen: [String] = []
        let lock = NSLock()
        let watch = DirectoryWatch(queue: DispatchQueue(label: "test.watch")) { p in
            lock.lock(); seen.append(p); lock.unlock(); changed.fulfill()
        }
        defer { watch.cancelAll() }
        watch.watch([dir, root + "/absent"])
        try "x".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
        wait(for: [changed], timeout: 5)
        lock.lock(); XCTAssertEqual(seen.first, dir); lock.unlock()

        // Re-arming is idempotent, and a removed directory's watch goes with it.
        watch.watch([dir])
        let gone = expectation(description: "delete")
        gone.assertForOverFulfill = false
        let watch2 = DirectoryWatch(queue: DispatchQueue(label: "test.watch2")) { _ in gone.fulfill() }
        defer { watch2.cancelAll() }
        watch2.watch([dir])
        try FileManager.default.removeItem(atPath: dir)
        wait(for: [gone], timeout: 5)
    }

    func testTheRunLoopWakesOnSignalAndStopsOnRequest() throws {
        _ = try store.createOwnerKey()
        agent.now = Date.init
        agent.idlePoll = 3600
        let done = DispatchSemaphore(value: 0)
        let thread = Thread { [agent] in agent!.run(handleSignals: false); done.signal() }
        thread.start()
        // The start pass, then an early wake, then a stop — none of them waits for the hour.
        let deadline = Date().addingTimeInterval(5)
        while agent.passes < 1 && Date() < deadline { usleep(10_000) }
        usleep(500_000)   // let any pass the first one's own writes woke land first
        let before = agent.passes
        agent.signal("change under \(store.dir)")
        // `pass` counts itself first and writes the status file last: wait for the file.
        while VaultAgent.Status.load(path: statusPath)?.lastReason != "change under \(store.dir)" && Date() < deadline { usleep(10_000) }
        XCTAssertEqual(VaultAgent.Status.load(path: statusPath)?.lastReason, "change under \(store.dir)")
        XCTAssertEqual(agent.passes, before + 1)
        agent.requestStop()
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success, "stops promptly instead of sleeping out the timer")
        XCTAssertEqual(kinds("vault-agent-start").count, 1); XCTAssertEqual(kinds("vault-agent-stop").count, 1)
    }

    func testWithNoStoreTheAgentsOwnStatusWriteNeverWakesItButTheStoreAppearingDoes() throws {
        try FileManager.default.createDirectory(atPath: store.dir, withIntermediateDirectories: true)
        agent.now = Date.init
        agent.storeDir = store.dir
        agent.absentPoll = 0.5
        agent.idlePoll = 3600
        let done = DispatchSemaphore(value: 0)
        let thread = Thread { [agent] in agent!.run(handleSignals: false); done.signal() }
        thread.start()
        defer { agent.requestStop(); _ = done.wait(timeout: .now() + 5) }
        // Two absent-store polls write the status file into the watched state dir; a self-woken
        // agent would pass every debounce (~3 per second) instead of once per poll.
        usleep(2_000_000)
        let passes = agent.passes
        XCTAssertGreaterThanOrEqual(passes, 2, "the absent-store poll still runs")
        XCTAssertLessThanOrEqual(passes, 6, "own status writes must not wake the agent")
        XCTAssertNotEqual(VaultAgent.Status.load(path: statusPath)?.lastReason.hasPrefix("change under"), true)

        agent.absentPoll = 3600
        usleep(700_000)
        let before = agent.passes
        _ = try store.createOwnerKey()
        let deadline = Date().addingTimeInterval(5)
        while VaultAgent.Status.load(path: statusPath)?.storeExists != true && Date() < deadline { usleep(10_000) }
        XCTAssertGreaterThan(agent.passes, before)
        XCTAssertEqual(VaultAgent.Status.load(path: statusPath)?.storeExists, true, "the store's creation is noticed without waiting out the poll")
        XCTAssertEqual(VaultAgent.Status.load(path: statusPath)?.lastReason.hasPrefix("change under"), true)
    }

    // MARK: Doctor and the LaunchAgent

    func testDoctorReportsInstallStateAndLastRun() throws {
        let plist = "/tmp/x/dev.ai-barrier.vault.plist"
        let now = clock
        func check(_ exists: Bool, _ agent: Installers.AgentStatus, _ st: VaultAgent.Status?, store: Bool = true) -> Doctor.Check {
            Doctor.vaultAgentChecks(plistPath: plist, plistExists: exists, agent: agent, status: st, storeExists: store, label: "dev.ai-barrier.vault", now: now, logTail: ["last line"])[0]
        }
        let none = Installers.AgentStatus(loaded: false, pid: nil, lastExit: nil)
        XCTAssertEqual(check(false, none, nil).verdict, .warn, "a store with no agent is a warning")
        XCTAssertTrue(check(false, none, nil).detail.contains("vault agent install"))
        XCTAssertEqual(check(false, none, nil, store: false).verdict, .info)
        XCTAssertEqual(check(true, none, nil).verdict, .warn)
        XCTAssertTrue(check(true, none, nil).detail.contains("not loaded"))
        let parked = check(true, .init(loaded: true, pid: nil, lastExit: 0), nil)
        XCTAssertEqual(parked.verdict, .warn); XCTAssertTrue(parked.detail.contains("last line"))
        XCTAssertEqual(check(true, .init(loaded: true, pid: 42, lastExit: nil), nil).verdict, .warn)
        let fresh = VaultAgent.Status(pid: 42, version: "9.9.9", startedAt: now, lastRunAt: now.addingTimeInterval(-60), lastReason: "timer",
                                      nextWakeAt: now.addingTimeInterval(240), nextDeadline: now.addingTimeInterval(3600), storeExists: true,
                                      open: 1, fired: [], resealed: [], ejected: [], tampering: [], passes: 7)
        let running = check(true, .init(loaded: true, pid: 42, lastExit: nil), fresh)
        XCTAssertEqual(running.verdict, .pass)
        XCTAssertTrue(running.detail.contains("last run") && running.detail.contains("next deadline") && running.detail.contains("9.9.9"))
        var stale = fresh; stale.nextWakeAt = now.addingTimeInterval(-900)
        let overdue = check(true, .init(loaded: true, pid: 42, lastExit: nil), stale)
        XCTAssertEqual(overdue.verdict, .warn); XCTAssertTrue(overdue.detail.contains("overdue"))

        // The live wrapper against a scratch layout where nothing is installed.
        let layout = SystemLayout.harness(root: root + "/sys")
        let account = Account(name: "tester", uid: 999_999, gid: 20, home: root + "/home")
        let live = Doctor.vaultAgentChecks(layout: layout, account: account, now: now)
        XCTAssertEqual(live.count, 1)
        XCTAssertTrue(live[0].detail.contains("not installed"), live[0].detail)
    }

    func testVaultAgentPlistShapeAndIdempotentInstallRemove() throws {
        let layout = SystemLayout.harness(root: root + "/sys")
        let p = Installers.vaultAgentPlist(layout: layout, barrier: "/opt/ai-barrier", home: root + "/home", environment: [:])
        XCTAssertTrue(p.contains("<key>Label</key><string>dev.ai-barrier.vault.harness</string>"))
        XCTAssertTrue(p.contains("<string>/opt/ai-barrier</string>"))
        for arg in ["vault", "agent", "run", "--launchd"] { XCTAssertTrue(p.contains("<string>\(arg)</string>"), arg) }
        XCTAssertTrue(p.contains("<key>RunAtLoad</key><true/>"))
        XCTAssertTrue(p.contains("<key>SuccessfulExit</key><false/>"), "respawn only a crash; a clean stop parks")
        XCTAssertFalse(p.contains("StartOnMount"), "no folder to wait for; the store lives in the state dir")
        XCTAssertFalse(p.contains("EnvironmentVariables"))
        XCTAssertTrue(p.contains(root + "/sys/Logs/vault-agent.log"))
        XCTAssertNoThrow(try PropertyListSerialization.propertyList(from: p.data(using: .utf8)!, format: nil))
        let scratch = Installers.vaultAgentPlist(layout: layout, barrier: "/opt/ai-barrier", home: root,
                                                 environment: Installers.vaultAgentEnvironment(["AI_BARRIER_HOME": "/tmp/h", "AI_BARRIER_VAULT_KEYCHAIN_FILE": "/tmp/k", "PATH": "/x"]))
        XCTAssertTrue(scratch.contains("<key>AI_BARRIER_HOME</key><string>/tmp/h</string>"))
        XCTAssertTrue(scratch.contains("<key>AI_BARRIER_VAULT_KEYCHAIN_FILE</key><string>/tmp/k</string>"))
        XCTAssertFalse(scratch.contains("PATH"))
        XCTAssertEqual(Installers.vaultAgentEnvironment(["AI_BARRIER_HOME": ""]), [:])

        // install twice, remove twice: the second of each is a no-op, never an error.
        let home = root + "/home"
        let path = try Installers.installVaultAgent(layout: layout, home: home, barrier: "/opt/ai-barrier")
        XCTAssertEqual(path, layout.vaultAgentPlistPath(home: home))
        XCTAssertEqual(try Installers.installVaultAgent(layout: layout, home: home, barrier: "/opt/ai-barrier"), path)
        XCTAssertTrue(Paths.exists(path))
        XCTAssertFalse(Installers.vaultAgentStatus(layout: layout, uid: 999_999).loaded, "an unused fake uid is never loaded")
        XCTAssertTrue(try Installers.removeVaultAgent(layout: layout, home: home, uid: 999_999))
        XCTAssertFalse(Paths.exists(path))
        XCTAssertFalse(try Installers.removeVaultAgent(layout: layout, home: home, uid: 999_999))

        // The root install writes the captain's plist against the root-owned binary, and under
        // the harness keeps its agent on a scratch state dir rather than the real store.
        let account = Account(name: "tester", uid: getuid(), gid: getgid(), home: home)
        let sys = try SystemInstall.installVaultAgent(layout: layout, account: account)
        let written = String(decoding: FileManager.default.contents(atPath: sys)!, as: UTF8.self)
        XCTAssertTrue(written.contains("<string>\(layout.binaryPath)</string>"))
        XCTAssertTrue(written.contains("<key>AI_BARRIER_HOME</key><string>\(root)/sys/captain-state</string>"))
        XCTAssertEqual(Paths.mode(of: sys), 0o644)
    }
}

// MARK: - The terminal guard

final class CallerLineageTests: VaultStoreTestCase {
    let tools = Config.defaultTools()

    private func rec(_ pid: pid_t, _ ppid: pid_t, _ path: String, args: [String] = []) -> ProcessRecord {
        ProcessRecord(pid: pid, ppid: ppid, uid: 501, name: (path as NSString).lastPathComponent, path: path, args: args)
    }

    func testAPlainTerminalLineageIsAllowedAndACataloguedAncestorIsRefused() {
        let terminal: [pid_t: ProcessRecord] = [
            100: rec(100, 1, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"),
            200: rec(200, 100, "/usr/bin/login"),
            300: rec(300, 200, "/bin/zsh"),
        ]
        XCTAssertNil(CallerLineage.aiTool(ancestors: [300, 200, 100], records: terminal, tools: tools))

        // Claude Code's versioned binary, as it appears in a real lineage (basename is a version).
        var agent = terminal
        agent[400] = rec(400, 300, "/Users/ian/.local/share/claude/versions/2.1.278")
        agent[500] = rec(500, 400, "/bin/zsh")
        let hit = CallerLineage.aiTool(ancestors: [500, 400, 300, 200, 100], records: agent, tools: tools)
        XCTAssertEqual(hit?.tool.id, "claude-code"); XCTAssertEqual(hit?.process.pid, 400)

        // A pure-JS agent is `node <script>`; the script identifies it. A gap in the records (an
        // ancestor that exited) is skipped, not treated as a tool.
        var js = terminal
        js[400] = rec(400, 300, "/opt/homebrew/bin/node", args: ["node", "/Users/ian/.npm-global/lib/node_modules/@qwen-code/qwen-code/dist/index.js"])
        XCTAssertEqual(CallerLineage.aiTool(ancestors: [600, 400, 300], records: js, tools: tools)?.tool.id, "qwen")

        // `mode: off` is still an AI tool for the vault, and the barrier's own wrapper is not.
        var off = tools; off[0].mode = .off
        XCTAssertEqual(CallerLineage.aiTool(ancestors: [400], records: agent, tools: off)?.tool.id, "claude-code")
        XCTAssertNil(CallerLineage.aiTool(ancestors: [400], records: agent, tools: tools, isBarrierLauncher: { _ in true }))
    }

    func testTheCatalogSurvivesAnEmptyOrCustomConfigAndTheEnvironmentIsTheSecondSignal() {
        let merged = CallerLineage.catalog(configTools: [])
        XCTAssertEqual(merged.map(\.id), tools.map(\.id), "an emptied `tools` list does not empty the guard")
        let custom = ToolSpec(id: "claude-code", name: "My Claude", mode: .alert, executables: ["claude"])
        let withCustom = CallerLineage.catalog(configTools: [custom, ToolSpec(id: "mine", name: "Mine", mode: .block, executables: ["mine"])])
        XCTAssertEqual(withCustom.first?.name, "My Claude", "the config's entry wins over the built-in with the same id")
        XCTAssertEqual(withCustom.filter { $0.id == "claude-code" }.count, 1)
        XCTAssertTrue(withCustom.contains { $0.id == "cursor" })

        XCTAssertEqual(CallerLineage.aiTool(environment: ["CLAUDECODE": "1"], tools: tools)?.tool.id, "claude-code")
        XCTAssertEqual(CallerLineage.aiTool(environment: ["CLAUDECODE": "1"], tools: tools)?.process.pid, 0)
        XCTAssertEqual(CallerLineage.aiTool(environment: ["AI_AGENT": "lane"], tools: tools)?.tool.name, "an AI agent (AI_AGENT is set)")
        XCTAssertNil(CallerLineage.aiTool(environment: ["CLAUDECODE": "", "PATH": "/bin"], tools: tools))
        // The live check: a scrubbed environment and a chain the caller controls.
        XCTAssertNil(CallerLineage.aiTool(tools: tools, pid: 1, environment: [:]), "launchd has no ancestors")
    }

    func testGuardedVerbsAndTheRefusalRecord() throws {
        for verb in ["list", "status", "autoclose", ""] { XCTAssertFalse(CallerLineage.isGuarded(vaultVerb: verb), verb) }
        for verb in ["open", "move-in", "move-out", "seal", "timelock", "key", "activity", "agent", "create", "migrate", "close", "rewrap", "tick"] {
            XCTAssertTrue(CallerLineage.isGuarded(vaultVerb: verb), verb)
        }
        let hit = ToolMatcher.Hit(process: rec(400, 300, "/Users/ian/.local/share/claude/versions/2.1.278"), tool: tools[0])
        let message = CallerLineage.refusalMessage(hit: hit, verb: "open")
        XCTAssertTrue(message.hasPrefix("refused — AI tool in caller lineage: Claude Code (pid 400, 2.1.278)"))
        XCTAssertTrue(message.contains("`ai-barrier vault open`"))
        XCTAssertTrue(CallerLineage.refusalMessage(hit: CallerLineage.aiTool(environment: ["CLAUDECODE": "1"], tools: tools)!, verb: "seal").contains("(environment marker)"))

        // No store: nothing is written. A store: the trail carries the refusal with a banner.
        store.recordCallerRefusal(hit: hit, verb: "open")
        XCTAssertFalse(Paths.exists(store.registryPath))
        let key = try store.createOwnerKey()
        var banners: [String] = []
        let sink = EventSink(notify: true); sink.quiet = true; sink.postsBanners = false
        sink.onEmit = { if let b = $0.banner { banners.append(b) } }
        store.sink = sink
        store.recordCallerRefusal(hit: hit, verb: "open")
        let a = try XCTUnwrap(store.activity().first)
        XCTAssertEqual(a.kind, "vault-refused"); XCTAssertNil(a.itemID)
        XCTAssertEqual(a.detail, message)
        XCTAssertEqual(banners, ["Claude Code tried `ai-barrier vault open` — refused"])
        XCTAssertFalse(a.detail.contains(key.characters))
        // A retry loop is one record per minute; a different verb or a later minute is another.
        store.recordCallerRefusal(hit: hit, verb: "open")
        XCTAssertEqual(store.activity().filter { $0.kind == "vault-refused" }.count, 1)
        store.recordCallerRefusal(hit: hit, verb: "seal")
        XCTAssertEqual(store.activity().filter { $0.kind == "vault-refused" }.count, 2)
        clock = clock.addingTimeInterval(61)
        store.recordCallerRefusal(hit: hit, verb: "open")
        XCTAssertEqual(store.activity().filter { $0.kind == "vault-refused" }.count, 3)
    }

    /// The real binary, refused by a scratch catalog that names this very test runner as a tool,
    /// and allowed for `list`. The allowed *guarded* run is only meaningful when the runner is
    /// not itself under an AI tool (a human's `swift test`); under one it is skipped honestly.
    func testTheCLIRefusesAGuardedVerbUnderACataloguedAncestorAndAllowsList() throws {
        let binary = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent().appendingPathComponent("ai-barrier").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "CLI not built")
        _ = try store.createOwnerKey()
        let me = ProcessInfo.processInfo.processName
        let runner = ToolSpec(id: "test-runner", name: "Test Runner", mode: .block, executables: [me])
        let cfgPath = root + "/config.json"
        try Config(folders: [], tools: [runner]).encoded().write(to: URL(fileURLWithPath: cfgPath))
        let stateDir = (store.dir as NSString).deletingLastPathComponent

        func run(_ args: [String], tools: Bool) throws -> (status: Int32, output: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: binary)
            p.arguments = args + ["--config", tools ? cfgPath : root + "/missing.json"]
            var env: [String: String] = ["PATH": "/usr/bin:/bin", "HOME": ProcessInfo.processInfo.environment["HOME"] ?? root,
                                         "AI_BARRIER_HOME": stateDir, "AI_BARRIER_VAULT_KEYCHAIN_FILE": root + "/kc"]
            env["TMPDIR"] = ProcessInfo.processInfo.environment["TMPDIR"]
            p.environment = env
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            try p.run()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return (p.terminationStatus, out)
        }
        let refused = try run(["vault", "activity"], tools: true)
        XCTAssertEqual(refused.status, 1)
        XCTAssertTrue(refused.output.contains("refused — AI tool in caller lineage: Test Runner (pid \(getpid()), \(me))"), refused.output)
        XCTAssertEqual(store.activity().first?.kind, "vault-refused")
        XCTAssertTrue(store.activity().first?.detail.contains("`ai-barrier vault activity`") ?? false)

        let listed = try run(["vault", "list"], tools: true)
        XCTAssertEqual(listed.status, 0, listed.output)
        XCTAssertTrue(listed.output.contains("Owner key  created"))
        XCTAssertEqual(store.activity().filter { $0.kind == "vault-refused" }.count, 1, "`list` is not a refusal")

        try XCTSkipIf(CallerLineage.aiTool(tools: Config.defaultTools(), environment: [:]) != nil,
                      "this test runner is itself under a catalogued AI tool; the allowed lineage is proven above")
        let allowed = try run(["vault", "activity"], tools: false)
        XCTAssertEqual(allowed.status, 0, allowed.output)
        XCTAssertTrue(allowed.output.contains("vault-refused"), "the earlier refusal shows in the trail: \(allowed.output)")
    }
}
