import XCTest
@testable import AIBarrierKit

/// The lock-state file is a shared array mutated by independent processes (the watcher locking one
/// folder while the CLI unlocks another). These tests drive the real advisory file lock: the
/// XCTest process holds it on its own descriptor, which is exactly what another process would do.
final class FolderLockSerializationTests: XCTestCase {
    private var home = ""
    private var restoreModes: [(String, mode_t)] = []

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "aib-lockser-\(getpid())-\(UUID().uuidString)"
        setenv("AI_BARRIER_HOME", home, 1)
        try FileManager.default.createDirectory(atPath: Paths.stateDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for (path, mode) in restoreModes { chmod(path, mode) }
        restoreModes = []
        unsetenv("AI_BARRIER_HOME")
        try? FileManager.default.removeItem(atPath: home)
    }

    private func makeFolder(_ name: String) throws -> String {
        let path = home + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        chmod(path, 0o700)
        restoreModes.append((path, 0o700))
        return path
    }

    /// Regression: `lock` used to read the array, mutate it and write it back with no cross-process
    /// serialization, so a concurrent writer's record was silently dropped and its folder was left
    /// at mode 000 with no recorded original mode.
    func testConcurrentWriterCannotLoseAnotherFoldersLockRecord() throws {
        let a = try makeFolder("alpha"), b = try makeFolder("bravo")

        // Stand in for the other process: hold the advisory lock on its own descriptor.
        let fd = open(FolderLock.mutationLockPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)

        let finished = DispatchSemaphore(value: 0)
        var lockError: Error?
        DispatchQueue.global().async {
            do { try FolderLock.lock(a, takeOwnership: false) } catch { lockError = error }
            finished.signal()
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 0.5), .timedOut,
                       "a folder lock must wait for whoever else is rewriting the state array")

        // While the other side holds the lock it records its own folder.
        let other = LockState(folder: b, originalMode: 0o700, lockedAt: "2026-01-01T00:00:00Z")
        try JSONEncoder().encode([other]).write(to: URL(fileURLWithPath: Paths.lockStatePath), options: .atomic)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        close(fd)

        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success, "the waiting lock never completed")
        XCTAssertNil(lockError)
        XCTAssertEqual(Set(FolderLock.states().map(\.folder)), [a, b], "both records must survive")
        XCTAssertEqual(FolderLock.state(for: a)?.originalMode, 0o700)
        XCTAssertEqual(Paths.mode(of: a), FolderLock.lockedMode)

        XCTAssertTrue(try FolderLock.unlock(a))
        XCTAssertEqual(Paths.mode(of: a), 0o700)
        XCTAssertEqual(FolderLock.states().map(\.folder), [b], "unlocking one folder keeps the other record")
    }

    func testUnlockAllRestoresEveryFolderUnderOneHeldLock() throws {
        let a = try makeFolder("one"), b = try makeFolder("two")
        try FolderLock.lock(a, takeOwnership: false)
        try FolderLock.lock(b, takeOwnership: false)
        XCTAssertEqual(Paths.mode(of: a), FolderLock.lockedMode)
        XCTAssertEqual(try FolderLock.unlockAll(), 2)
        XCTAssertEqual(Paths.mode(of: a), 0o700)
        XCTAssertEqual(Paths.mode(of: b), 0o700)
        XCTAssertTrue(FolderLock.states().isEmpty)
    }
}

final class WatcherOpenPathsTests: XCTestCase {
    /// The same process is classified once per protected folder; enumerating its file descriptors
    /// once per folder is pure waste, so a tick must enumerate once per process.
    func testFileDescriptorsAreEnumeratedOncePerProcessPerTick() throws {
        let home = NSTemporaryDirectory() + "aib-openpaths-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let roots = ["one", "two", "three"].map { home + "/" + $0 }
        for root in roots { try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true) }
        var cfg = Config(folders: roots.map { ProtectedFolder(path: $0) },
                         tools: [ToolSpec(id: "watched", name: "Watched", mode: .alert, executables: ["snoop"])])
        cfg.watcher.notify = false
        let sink = EventSink(notify: false); sink.quiet = true; sink.postsBanners = false
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let w = Watcher(config: cfg, sink: sink)
        w.ignoredPids = []
        w.snapshot = { _ in [ProcessRecord(pid: 4242, ppid: 1, uid: Int(getuid()), name: "snoop", path: "/x/snoop")] }
        var enumerations: [pid_t] = []
        let cwd = roots[1] + "/work", openFile = roots[2] + "/notes.txt"
        w.openPaths = { pid in
            enumerations.append(pid)
            return (cwd: cwd, open: [openFile])
        }

        w.tick()
        XCTAssertEqual(enumerations, [4242], "three folders must not mean three fd walks")
        let detected = events.filter { $0.kind == "access-detected" }
        XCTAssertEqual(detected.count, 2, "the cached evidence is still tested against every folder")
        XCTAssertTrue(detected.contains { $0.detail.contains("cwd=" + cwd) })
        XCTAssertTrue(detected.contains { $0.detail.contains("open=" + openFile) })

        w.tick()
        XCTAssertEqual(enumerations, [4242, 4242], "the cache lives for one tick, not forever")
    }
}

final class AppSamplerTests: XCTestCase {
    private func probes(loadConfig: @escaping () throws -> Config) -> AppSampler.Probes {
        var p = AppSampler.Probes(loadConfig: loadConfig, configPath: { "/tmp/nope/config.json" })
        p.layout = { SystemLayout() }
        p.rootInstalled = { _ in false }
        p.daemonRunning = { _ in false }
        p.userWatcherRunning = { true }
        p.userWatcherInstalled = { true }
        p.processes = { _ in [] }
        p.mayRead = { _, _ in false }
        p.isLocked = { _ in false }
        p.isMounted = { _ in false }
        p.events = { _ in [] }
        p.appExists = { _ in false }
        p.configExists = { _ in false }
        p.now = { Date(timeIntervalSince1970: 0) }
        return p
    }

    /// `launchctl print` costs tens of milliseconds per call; the process feed wants a 1 s cadence
    /// and launchd state does not. The sampler must reuse the cached launchd answer in between.
    func testLaunchdStateIsPolledLessOftenThanTheProcessFeed() {
        let cfg = Config(folders: [ProtectedFolder(path: "/tmp/one")], tools: [])
        var p = probes(loadConfig: { cfg })
        var launchdProbes = 0, processProbes = 0
        p.userWatcherRunning = { launchdProbes += 1; return true }
        p.processes = { _ in processProbes += 1; return [] }
        let sampler = AppSampler(probes: p, launchdEvery: 3)

        for _ in 0..<7 { _ = sampler.sample() }
        XCTAssertEqual(processProbes, 7, "the process feed samples every tick")
        XCTAssertEqual(launchdProbes, 3, "launchd is polled on a slower cadence")
        XCTAssertTrue(sampler.sample().userWatcherRunning, "the cached answer is still reported")

        sampler.invalidateLaunchdState()
        _ = sampler.sample()
        XCTAssertEqual(launchdProbes, 4, "an action the app took itself re-probes launchd immediately")
    }

    func testSampleReportsFoldersToolVerdictsAndAConfigLoadFailure() {
        let tool = ToolSpec(id: "editor", name: "Editor", mode: .block, executables: ["Editor"])
        let cfg = Config(folders: [ProtectedFolder(path: "/tmp/one"),
                                   ProtectedFolder(path: "/tmp/vault", mode: .closedUntilHuman,
                                                   vault: VaultConfig(image: "/tmp/vault.sparsebundle"))],
                         tools: [tool])
        var p = probes(loadConfig: { cfg })
        p.currentUid = { 501 }
        p.processes = { uid in uid == 501 ? [ProcessRecord(pid: 9, ppid: 1, uid: 501, name: "Editor", path: "/x/Editor")] : [] }
        p.mayRead = { _, folder in folder == "/tmp/one" }
        p.isMounted = { $0 == "/tmp/vault" }
        let sample = AppSampler(probes: p).sample()
        XCTAssertNil(sample.configLoadError)
        XCTAssertEqual(sample.config?.folders.count, 2)
        XCTAssertEqual(sample.snapshot.folders.map(\.state), [.open, .open])
        XCTAssertEqual(sample.snapshot.activity.first?.verdict, .allowed)
        XCTAssertTrue(sample.userWatcherRunning)
        XCTAssertTrue(sample.autostartEnabled)

        var failing = probes(loadConfig: { throw BarrierError.message("bad json") })
        failing.configExists = { _ in true }
        let broken = AppSampler(probes: failing).sample()
        XCTAssertNil(broken.config)
        XCTAssertTrue(broken.configLoadError?.contains("bad json") ?? false, broken.configLoadError ?? "none")
        XCTAssertEqual(broken.snapshot.accent, .alert)
    }
}

final class DashboardScopeTests: XCTestCase {
    private func baseProbes(_ cfg: Config) -> AppSampler.Probes {
        var p = AppSampler.Probes(loadConfig: { cfg }, configPath: { "/tmp/nope/config.json" })
        p.layout = { SystemLayout() }
        p.rootInstalled = { _ in false }
        p.userWatcherRunning = { true }
        p.userWatcherInstalled = { true }
        p.mayRead = { _, _ in true }
        p.isLocked = { _ in false }
        p.isMounted = { _ in false }
        p.events = { _ in [] }
        p.appExists = { _ in false }
        p.now = { Date(timeIntervalSince1970: 0) }
        return p
    }

    private let tool = ToolSpec(id: "claude-code", name: "Claude Code", mode: .block, executables: ["claude"])

    /// Regression: the window is the captain's view of their own machine. Scanning every uid made
    /// another account's unsandboxed tool show up as `Allowed`, because `Sandbox.mayRead` knows
    /// nothing about the POSIX bits that already deny it.
    func testOnlyTheCurrentUsersProcessesAreScanned() {
        let cfg = Config(folders: [ProtectedFolder(path: "/tmp/one")], tools: [tool])
        var p = baseProbes(cfg)
        var requested: [Int?] = []
        p.currentUid = { 501 }
        p.processes = { uid in
            requested.append(uid)
            let all = [ProcessRecord(pid: 11, ppid: 1, uid: 501, name: "claude", path: "/x/claude"),
                       ProcessRecord(pid: 22, ppid: 1, uid: 502, name: "claude", path: "/x/claude")]
            return uid == nil ? all : all.filter { $0.uid == uid }
        }
        let sample = AppSampler(probes: p).sample()
        XCTAssertEqual(requested, [501], "a nil uid would walk every pid on the Mac")
        XCTAssertEqual(sample.snapshot.activity.first?.processes.map(\.pid), [11],
                       "another account's tool is not the captain's business")
    }

    func testAgentUserProcessesAreAddedOnceAndOnlyWhenConfigured() {
        let agentCfg = Config(folders: [ProtectedFolder(path: "/tmp/one")], tools: [tool],
                              agentUser: AgentUserConfig(name: "ai"))
        var p = baseProbes(agentCfg)
        var requested: [Int?] = []
        let mine = ProcessRecord(pid: 11, ppid: 1, uid: 501, name: "claude", path: "/x/claude")
        let agent = ProcessRecord(pid: 4242, ppid: 1, uid: 599, name: "claude", path: "/x/claude")
        p.currentUid = { 501 }
        p.agentUid = { $0 == "ai" ? 599 : nil }
        p.processes = { uid in
            requested.append(uid)
            return uid == 599 ? [agent] : [mine]
        }
        let sample = AppSampler(probes: p).sample()
        XCTAssertEqual(requested, [501, 599])
        XCTAssertEqual(sample.snapshot.activity.first?.processes.map(\.pid), [11, 4242])
        XCTAssertEqual(sample.snapshot.activity.first?.verdict, .allowed, "the captain's own copy can still read")

        // An agent user that resolves to the captain's own uid must not double every row.
        var same = baseProbes(agentCfg)
        same.currentUid = { 501 }
        same.agentUid = { _ in 501 }
        same.processes = { _ in [mine] }
        same.mayRead = { _, _ in false }
        let collapsed = AppSampler(probes: same).sample()
        XCTAssertEqual(collapsed.snapshot.activity.first?.processes.map(\.pid), [11])
        XCTAssertEqual(collapsed.snapshot.activity.first?.verdict, .denied)
    }
}

final class UnlockAllPartialFailureTests: XCTestCase {
    /// Regression: `unlockAll` threw on the first folder it could not restore, so a folder whose
    /// volume had gone away stopped every other folder from coming back — and, in `uninstall`,
    /// stopped the rest of the teardown.
    func testOneUnrestorableFolderDoesNotStopTheOthers() throws {
        let home = NSTemporaryDirectory() + "aib-unlockall-\(getpid())-\(UUID().uuidString)"
        setenv("AI_BARRIER_HOME", home, 1)
        defer {
            unsetenv("AI_BARRIER_HOME")
            for path in [home + "/gone", home + "/kept"] { chmod(path, 0o700) }
            try? FileManager.default.removeItem(atPath: home)
        }
        try FileManager.default.createDirectory(atPath: Paths.stateDir, withIntermediateDirectories: true)
        let gone = home + "/gone", kept = home + "/kept"
        for path in [gone, kept] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            chmod(path, 0o700)
        }
        try FolderLock.lock(gone, takeOwnership: false)
        try FolderLock.lock(kept, takeOwnership: false)
        // The volume the first folder lived on went away while it was locked.
        chmod(gone, 0o700)
        try FileManager.default.removeItem(atPath: gone)

        let result = try FolderLock.unlockAllReporting()
        XCTAssertEqual(result.restored.map(\.folder), [kept], "the reachable folder must still come back")
        XCTAssertEqual(Paths.mode(of: kept), 0o700)
        XCTAssertEqual(result.failures.map(\.state.folder), [gone])
        XCTAssertTrue(result.failures[0].recovery.contains("chmod 700 \(gone)"), result.failures[0].recovery)
        XCTAssertEqual(FolderLock.states().map(\.folder), [gone], "the unrestorable record is kept, not silently dropped")
        XCTAssertThrowsError(try FolderLock.unlockAll(), "the throwing helper still reports the failure")
    }
}

final class WatcherUnavailableFolderTests: XCTestCase {
    /// Regression: an unmounted external volume stayed in `folders`, so every tick tried to lock it,
    /// `FolderLock.lock` threw `not a directory`, and the watcher logged an uncooled `error` event
    /// ten times a second — which also pins the menu-bar accent red.
    func testAnAbsentFolderIsInertUntilItAppears() throws {
        let home = NSTemporaryDirectory() + "aib-absent-\(getpid())-\(UUID().uuidString)"
        setenv("AI_BARRIER_HOME", home, 1)
        let present = home + "/present", later = home + "/later"
        try FileManager.default.createDirectory(atPath: present, withIntermediateDirectories: true)
        chmod(present, 0o700)
        defer {
            unsetenv("AI_BARRIER_HOME")
            for path in [present, later] { chmod(path, 0o700) }
            try? FileManager.default.removeItem(atPath: home)
        }

        var cfg = Config(folders: [ProtectedFolder(path: present), ProtectedFolder(path: later)],
                         tools: [ToolSpec(id: "mine", name: "Mine", mode: .block, executables: ["offender"])])
        cfg.watcher.notify = false
        cfg.watcher.blockAction = .lock
        let sink = EventSink(notify: false); sink.quiet = true; sink.postsBanners = false
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let w = Watcher(config: cfg, sink: sink)
        w.ignoredPids = []
        // A real unsandboxed pid: the kernel oracle says it may read either path, present or not.
        w.snapshot = { _ in [ProcessRecord(pid: getpid(), ppid: 1, uid: Int(getuid()), name: "offender", path: "/x/offender")] }

        for _ in 0..<3 { w.tick() }

        XCTAssertTrue(events.filter { $0.kind == "error" }.isEmpty,
                      events.filter { $0.kind == "error" }.map(\.detail).joined(separator: "; "))
        XCTAssertEqual(events.filter { $0.kind == "folder-missing" }.count, 1,
                       "an unavailable folder is reported once, not once per poll")
        XCTAssertTrue(FolderLock.isLocked(present), "the folder that is here must still be protected")
        XCTAssertFalse(FolderLock.isLocked(later))
        XCTAssertEqual(Set(w.tick().folderStates.keys), [present], "only the available folder is classified")
        XCTAssertEqual(w.config.folders.map(\.folder), [present, later], "the absent folder stays configured")

        // The volume mounts.
        try FileManager.default.createDirectory(atPath: later, withIntermediateDirectories: true)
        chmod(later, 0o700)
        events.removeAll()
        let resumed = w.tick()
        XCTAssertEqual(events.first { $0.kind == "folder-available" }?.detail.contains(later), true)
        XCTAssertEqual(Set(resumed.folderStates.keys), [present, later])
        XCTAssertTrue(FolderLock.isLocked(later), "protection resumes as soon as the folder appears")

        XCTAssertEqual(try FolderLock.unlockAll(), 2)
    }
}

final class CommandLineHelpTests: XCTestCase {
    private func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ai-barrier")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "ai-barrier is not built beside the tests")
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// Regression: `--help` fell through to the unknown-command branch and exited 2, because the
    /// parser turns every `--flag` into a flag and the switch only ever saw an empty positional.
    func testEveryHelpSpellingExitsZeroAndPrintsTheUsage() throws {
        for spelling in [["help"], ["-h"], ["--help"]] {
            let result = try run(spelling)
            XCTAssertEqual(result.status, 0, "ai-barrier \(spelling.joined()) exited \(result.status)\n\(result.output)")
            XCTAssertTrue(result.output.contains("usage: ai-barrier"), result.output)
            // Every dispatched command must be listed; `version` and `notify-agent` were missing.
            for command in ["notify-agent", "version"] {
                XCTAssertTrue(result.output.contains(command), "help does not list \(command)\n\(result.output)")
            }
        }
        let unknown = try run(["definitely-not-a-command"])
        XCTAssertNotEqual(unknown.status, 0, "an unknown command must still fail")
    }

    /// `doctor` compares this string against the app-bundled copy's, so both spellings must work
    /// and print exactly the version and nothing else.
    func testVersionPrintsTheBuildVersion() throws {
        for spelling in [["version"], ["--version"]] {
            let result = try run(spelling)
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), BarrierVersion.current)
        }
    }
}

final class RecoveryKeyPreservationTests: XCTestCase {
    /// Regression: a vault's recovery key is shown once. Wrapping the whole action in a
    /// `Result` meant a throw *after* `createVault` succeeded — `launchd refused to stop the
    /// existing AI Barrier watcher` is the real one — discarded the key with the error.
    func testAKeyPublishedBeforeAFailureSurvivesTheFailure() {
        let outcome = BarrierAction.run { publish in
            publish("recovery-key-1234")
            throw BarrierError.message("launchd refused to stop the existing AI Barrier watcher")
        }
        XCTAssertEqual(outcome.recoveryKey, "recovery-key-1234", "the vault exists; its only way back must survive")
        XCTAssertEqual("\(outcome.error!)", "launchd refused to stop the existing AI Barrier watcher",
                       "and the failure is still reported")
    }

    func testOutcomeCarriesOnlyWhatHappened() {
        let clean = BarrierAction.run { publish in publish("key-only") }
        XCTAssertEqual(clean.recoveryKey, "key-only")
        XCTAssertNil(clean.error)

        let failedEarly = BarrierAction.run { _ in throw BarrierError.message("nothing was created") }
        XCTAssertNil(failedEarly.recoveryKey)
        XCTAssertNotNil(failedEarly.error)

        let quiet = BarrierAction.run { _ in }
        XCTAssertNil(quiet.recoveryKey)
        XCTAssertNil(quiet.error)
    }
}

final class DoctorCLIVersionTests: XCTestCase {
    private func checks(path: String, present: Set<String>, versions: [String: String]) -> [Doctor.Check] {
        Doctor.cliVersionChecks(path: path,
                                appPaths: ["/Applications/AI Barrier.app/Contents/MacOS/ai-barrier"],
                                isExecutable: { present.contains($0) },
                                version: { versions[$0] })
    }

    private let app = "/Applications/AI Barrier.app/Contents/MacOS/ai-barrier"

    func testMismatchedInstallsAreReportedWithBothPathsAndVersions() {
        let result = checks(path: "/opt/homebrew/bin:/usr/bin",
                            present: ["/opt/homebrew/bin/ai-barrier", app],
                            versions: ["/opt/homebrew/bin/ai-barrier": "1.0.0", app: "1.2.0"])
        let mismatch = result.first { $0.name == "cli versions differ" }
        XCTAssertEqual(mismatch?.verdict, .warn)
        for fragment in ["1.0.0", "1.2.0", "/opt/homebrew/bin/ai-barrier", app] {
            XCTAssertTrue(mismatch?.detail.contains(fragment) ?? false, mismatch?.detail ?? "no mismatch check")
        }
        XCTAssertTrue(result.contains { $0.name == "cli on PATH" && $0.detail.contains("/opt/homebrew/bin/ai-barrier") })
        XCTAssertTrue(result.contains { $0.name == "app-bundled cli" && $0.detail.contains("1.2.0") })
        XCTAssertNil(result.first { $0.name == "cli versions agree" })
    }

    func testMatchingInstallsPass() {
        let result = checks(path: "/usr/local/bin",
                            present: ["/usr/local/bin/ai-barrier", app],
                            versions: ["/usr/local/bin/ai-barrier": "1.0.0", app: "1.0.0"])
        XCTAssertEqual(result.first { $0.name == "cli versions agree" }?.verdict, .pass)
        XCTAssertNil(result.first { $0.name == "cli versions differ" })
    }

    func testWithoutAnAppOrWithoutAPathCLIThereIsNothingToCompare() {
        let cliOnly = checks(path: "/usr/local/bin", present: ["/usr/local/bin/ai-barrier"],
                             versions: ["/usr/local/bin/ai-barrier": "1.0.0"])
        XCTAssertEqual(cliOnly.first { $0.name == "app-bundled cli" }?.verdict, .info)
        XCTAssertNil(cliOnly.first { $0.name.hasPrefix("cli versions") })

        let appOnly = checks(path: "/usr/local/bin", present: [app], versions: [app: "1.0.0"])
        XCTAssertEqual(appOnly.first { $0.name == "cli on PATH" }?.verdict, .warn)
        XCTAssertNil(appOnly.first { $0.name == "cli versions differ" })
    }

    /// The two installs really are independent processes: read the version by running the binary.
    func testVersionIsReadByRunningTheBinary() throws {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ai-barrier").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "ai-barrier is not built beside the tests")
        XCTAssertEqual(Doctor.cliVersion(of: binary), BarrierVersion.current)
        XCTAssertNil(Doctor.cliVersion(of: "/bin/echo"), "a binary that echoes something that is not a version reports nothing")
        XCTAssertNil(Doctor.cliVersion(of: "/usr/bin/false"), "a binary that fails reports nothing")
        XCTAssertNil(Doctor.cliVersion(of: binary + "-does-not-exist"))
    }
}

final class EffectiveVerdictTests: XCTestCase {
    private let tool = ToolSpec(id: "cursor", name: "Cursor", mode: .block, executables: ["Cursor"])
    private let watched = "/tmp/watched", vault = "/tmp/vault"

    private func config() -> Config {
        Config(folders: [ProtectedFolder(path: watched),
                         ProtectedFolder(path: vault, mode: .closedUntilHuman,
                                         vault: VaultConfig(image: "/tmp/vault.sparsebundle"))],
               tools: [tool])
    }

    private func process(uid: Int, pid: pid_t = 7) -> ProcessRecord {
        ProcessRecord(pid: pid, ppid: 1, uid: uid, name: "Cursor", path: "/x/Cursor")
    }

    private func verdict(process: ProcessRecord, mayRead: @escaping (pid_t, String) -> Bool,
                         locked: Bool, vaultMounted: Bool, owner: Int?) -> ToolActivity {
        DashboardSnapshot.make(config: config(), processes: [process], mayRead: mayRead,
                               isLocked: { locked && $0 == self.watched },
                               isMounted: { vaultMounted && $0 == self.vault },
                               folderOwner: { _ in owner },
                               events: [], appExists: { _ in false },
                               now: Date(timeIntervalSince1970: 0)).activity[0]
    }

    /// A process the kernel already denies is Denied whatever else is true.
    func testSandboxedProcessIsDenied() {
        let row = verdict(process: process(uid: 501), mayRead: { _, _ in false },
                          locked: false, vaultMounted: true, owner: 501)
        XCTAssertEqual(row.verdict, .denied)
        XCTAssertNil(row.note)
    }

    /// A closed vault is unmounted ciphertext: nothing to read, whatever the kernel oracle says.
    func testClosedVaultAloneDeniesEvenAnUnsandboxedProcess() {
        let onlyVault = Config(folders: [ProtectedFolder(path: vault, mode: .closedUntilHuman,
                                                         vault: VaultConfig(image: "/tmp/vault.sparsebundle"))],
                               tools: [tool])
        let closed = DashboardSnapshot.make(config: onlyVault, processes: [process(uid: 501)],
                                            mayRead: { _, _ in true }, isLocked: { _ in false },
                                            isMounted: { _ in false }, folderOwner: { _ in 501 },
                                            events: [], appExists: { _ in false }, now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(closed.activity[0].verdict, .denied)

        let open = DashboardSnapshot.make(config: onlyVault, processes: [process(uid: 501)],
                                          mayRead: { _, _ in true }, isLocked: { _ in false },
                                          isMounted: { _ in true }, folderOwner: { _ in 501 },
                                          events: [], appExists: { _ in false }, now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(open.activity[0].verdict, .allowed, "a mounted vault really is readable")
    }

    /// Regression: a chmod-000 folder rendered `Closed` while its tool row still read `Allowed`.
    func testAnUnprivilegedProcessIsDeniedByThePosixLock() {
        let row = verdict(process: process(uid: 502), mayRead: { _, _ in true },
                          locked: true, vaultMounted: false, owner: 501)
        XCTAssertEqual(row.verdict, .denied, "mode 000 denies a process that is neither root nor the owner")
        XCTAssertNil(row.note)
    }

    /// ...but the lock is not a denial for whoever can lift it: claiming otherwise would be a
    /// false sense of safety.
    func testTheOwnerAndRootAreNotFalselyDenied() {
        let owner = verdict(process: process(uid: 501), mayRead: { _, _ in true },
                            locked: true, vaultMounted: false, owner: 501)
        XCTAssertEqual(owner.verdict, .allowed, "the folder's owner can chmod the lock away")
        XCTAssertEqual(owner.note?.contains("watched"), true, owner.note ?? "no note explaining the Closed badge")

        let root = verdict(process: process(uid: 0), mayRead: { _, _ in true },
                           locked: true, vaultMounted: false, owner: 501)
        XCTAssertEqual(root.verdict, .allowed, "root ignores mode bits")
        XCTAssertNotNil(root.note)
    }

    func testAToolThatIsNotRunningStaysNotRunning() {
        let row = DashboardSnapshot.make(config: config(), processes: [], mayRead: { _, _ in true },
                                         isLocked: { _ in true }, isMounted: { _ in false },
                                         folderOwner: { _ in 501 }, events: [], appExists: { _ in false },
                                         now: Date(timeIntervalSince1970: 0)).activity[0]
        XCTAssertEqual(row.verdict, .notRunning)
        XCTAssertNil(row.note)
    }
}

final class ActionPresentationTests: XCTestCase {
    /// Regression: `recoveryKey` and `errorMessage` flipped in one update, and SwiftUI presents at
    /// most one modal — the sheet carrying the one-time key could be the one it dropped.
    func testTheErrorWaitsUntilTheRecoveryKeyIsAcknowledged() {
        var presentation = ActionPresentation()
        presentation.present(recoveryKey: "key-1234", error: "launchd refused to stop the existing AI Barrier watcher")
        XCTAssertEqual(presentation.recoveryKey, "key-1234")
        XCTAssertNil(presentation.error, "the alert must not compete with the key sheet")

        presentation.acknowledgeRecoveryKey()
        XCTAssertNil(presentation.recoveryKey)
        XCTAssertEqual(presentation.error, "launchd refused to stop the existing AI Barrier watcher",
                       "the failure is still reported, just after the key")

        presentation.dismissError()
        XCTAssertNil(presentation.error)
    }

    func testAnErrorWithoutAKeyShowsImmediately() {
        var presentation = ActionPresentation()
        presentation.present(recoveryKey: nil, error: "not a directory")
        XCTAssertEqual(presentation.error, "not a directory")
        XCTAssertNil(presentation.recoveryKey)

        presentation.present(recoveryKey: "key", error: nil)
        XCTAssertEqual(presentation.recoveryKey, "key")
        presentation.acknowledgeRecoveryKey()
        XCTAssertNil(presentation.error, "nothing was deferred, so nothing appears afterwards")
    }
}

final class ReleaseVersionTests: XCTestCase {
    private func runScript(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("scripts/barrier-version.sh")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: script.path), "packaging scripts are not present")
        let p = Process()
        p.executableURL = script
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// Regression: `doctor`'s drift warning compared two copies of a constant no release path ever
    /// updated. Packaging now refuses a version the binaries would not report.
    func testPackagingRefusesAVersionTheBinariesDoNotReport() throws {
        let reported = try runScript([])
        XCTAssertEqual(reported.status, 0, reported.output)
        XCTAssertEqual(reported.output.trimmingCharacters(in: .whitespacesAndNewlines), BarrierVersion.current,
                       "the packaging scripts and the binaries must read one version")

        let agreeing = try runScript([BarrierVersion.current])
        XCTAssertEqual(agreeing.status, 0, agreeing.output)

        let drifted = try runScript(["9.9.9"])
        XCTAssertNotEqual(drifted.status, 0, "a tag that drifts from the code must fail the build")
        XCTAssertTrue(drifted.output.contains(BarrierVersion.current), drifted.output)
    }
}

final class ClosedBadgeNoteOrderTests: XCTestCase {
    private let tool = ToolSpec(id: "cursor", name: "Cursor", mode: .block, executables: ["Cursor"])
    private let open = "/tmp/Notes", locked = "/tmp/Private", alsoLocked = "/tmp/Archive"

    private func activity(folders: [String], locked lockedSet: Set<String>) -> ToolActivity {
        DashboardSnapshot.make(config: Config(folders: folders.map { ProtectedFolder(path: $0) }, tools: [tool]),
                               processes: [ProcessRecord(pid: 7, ppid: 1, uid: 501, name: "Cursor", path: "/x/Cursor")],
                               mayRead: { _, _ in true },
                               isLocked: { lockedSet.contains($0) },
                               isMounted: { _ in false },
                               folderOwner: { _ in 501 },
                               events: [], appExists: { _ in false },
                               now: Date(timeIntervalSince1970: 0)).activity[0]
    }

    /// Regression: the explanation was collected inside a short-circuiting `contains`, so with an
    /// unlocked folder listed first the locked one rendered `Closed` next to an unexplained
    /// `Allowed`. The note must not depend on where a folder sits in the config.
    func testEveryReadableClosedFolderIsNamedWhateverTheConfigOrder() {
        let lockedFirst = activity(folders: [locked, open], locked: [locked])
        let lockedLast = activity(folders: [open, locked], locked: [locked])
        XCTAssertEqual(lockedFirst.verdict, .allowed)
        XCTAssertEqual(lockedLast.verdict, .allowed)
        XCTAssertEqual(lockedLast.note, lockedFirst.note, "the note is order-independent")
        XCTAssertEqual(lockedFirst.note?.contains("Private"), true, lockedFirst.note ?? "no note")
    }

    func testEveryLiftableLockIsNamedNotJustTheFirst() {
        let row = activity(folders: [locked, alsoLocked], locked: [locked, alsoLocked])
        XCTAssertEqual(row.verdict, .allowed)
        XCTAssertEqual(row.note?.contains("Private"), true, row.note ?? "no note")
        XCTAssertEqual(row.note?.contains("Archive"), true, row.note ?? "no note")
    }

    func testNoNoteWhenNothingIsLocked() {
        XCTAssertNil(activity(folders: [open, locked], locked: []).note)
    }
}

final class PresentationQueueTests: XCTestCase {
    /// Regression: an error raised while a key was still unacknowledged was shown immediately,
    /// putting the alert and the key sheet on screen in one update — the race this type prevents.
    func testAnErrorRaisedWhileAKeyIsPendingWaitsItsTurn() {
        var presentation = ActionPresentation()
        presentation.present(recoveryKey: "key-1", error: nil)
        presentation.present(recoveryKey: nil, error: "the watcher could not be started")
        XCTAssertEqual(presentation.recoveryKey, "key-1")
        XCTAssertNil(presentation.error, "the key sheet must stay the only modal")

        presentation.acknowledgeRecoveryKey()
        XCTAssertEqual(presentation.error, "the watcher could not be started")
    }

    /// Regression: a stale deferred error replaced the freshly shown one on acknowledgement.
    func testTheNewestDeferredErrorWins() {
        var presentation = ActionPresentation()
        presentation.present(recoveryKey: "key-1", error: "stale")
        presentation.present(recoveryKey: nil, error: "newer")
        presentation.acknowledgeRecoveryKey()
        XCTAssertEqual(presentation.error, "newer")
    }

    func testAKeyIsNeverOverwrittenByAnother() {
        var presentation = ActionPresentation()
        presentation.present(recoveryKey: "key-1", error: nil)
        presentation.present(recoveryKey: "key-2", error: "second action failed")
        XCTAssertEqual(presentation.recoveryKey, "key-1", "the unread key stays on screen first")
        XCTAssertNil(presentation.error)

        presentation.acknowledgeRecoveryKey()
        XCTAssertEqual(presentation.recoveryKey, "key-2", "and the second key is not lost")
        XCTAssertNil(presentation.error, "still no competing alert")

        presentation.acknowledgeRecoveryKey()
        XCTAssertNil(presentation.recoveryKey)
        XCTAssertEqual(presentation.error, "second action failed")
    }

    func testStartingAnActionDropsAnErrorQueuedBehindAKey() {
        var presentation = ActionPresentation()
        presentation.present(recoveryKey: "key-1", error: "belongs to the finished action")
        presentation.beginAction()
        presentation.acknowledgeRecoveryKey()
        XCTAssertNil(presentation.error, "a stale error must not surface after the next action starts")
        XCTAssertNil(presentation.recoveryKey)
    }
}
