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
        var cfg = Config(folders: [ProtectedFolder(path: "/tmp/one"),
                                   ProtectedFolder(path: "/tmp/two"),
                                   ProtectedFolder(path: "/tmp/three")],
                         tools: [ToolSpec(id: "watched", name: "Watched", mode: .alert, executables: ["snoop"])])
        cfg.watcher.notify = false
        let sink = EventSink(notify: false); sink.quiet = true; sink.postsBanners = false
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let w = Watcher(config: cfg, sink: sink)
        w.ignoredPids = []
        w.snapshot = { _ in [ProcessRecord(pid: 4242, ppid: 1, uid: Int(getuid()), name: "snoop", path: "/x/snoop")] }
        var enumerations: [pid_t] = []
        w.openPaths = { pid in
            enumerations.append(pid)
            return (cwd: "/tmp/two/work", open: ["/tmp/three/notes.txt"])
        }

        w.tick()
        XCTAssertEqual(enumerations, [4242], "three folders must not mean three fd walks")
        let detected = events.filter { $0.kind == "access-detected" }
        XCTAssertEqual(detected.count, 2, "the cached evidence is still tested against every folder")
        XCTAssertTrue(detected.contains { $0.detail.contains("cwd=/tmp/two/work") })
        XCTAssertTrue(detected.contains { $0.detail.contains("open=/tmp/three/notes.txt") })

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
        p.processes = { uid in uid == nil ? [ProcessRecord(pid: 9, ppid: 1, uid: 501, name: "Editor", path: "/x/Editor")] : [] }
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
