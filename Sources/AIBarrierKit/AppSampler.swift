import Foundation

/// Everything the menu-bar app shows, gathered in one pass.
public struct AppSample {
    public var config: Config?
    public var configLoadError: String?
    public var snapshot: DashboardSnapshot
    public var rootInstalled: Bool
    public var rootRunning: Bool
    public var userWatcherRunning: Bool
    public var rootConfigOutOfDate: Bool
    public var autostartEnabled: Bool
    public var logPath: String

    public init(config: Config?, configLoadError: String?, snapshot: DashboardSnapshot,
                rootInstalled: Bool, rootRunning: Bool, userWatcherRunning: Bool,
                rootConfigOutOfDate: Bool, autostartEnabled: Bool, logPath: String) {
        self.config = config
        self.configLoadError = configLoadError
        self.snapshot = snapshot
        self.rootInstalled = rootInstalled
        self.rootRunning = rootRunning
        self.userWatcherRunning = userWatcherRunning
        self.rootConfigOutOfDate = rootConfigOutOfDate
        self.autostartEnabled = autostartEnabled
        self.logPath = logPath
    }
}

/// Collects an `AppSample` off the main thread. Every probe is injected so the window's refresh
/// loop is testable headlessly, and so the two expensive `launchctl print` calls can run on a
/// slower cadence than the process feed: launchd state changes when the human changes it, the
/// process table changes constantly.
public final class AppSampler: @unchecked Sendable {
    public struct Probes {
        public var layout: () -> SystemLayout = { SystemLayout.current }
        public var rootInstalled: (SystemLayout) -> Bool = { $0.isInstalled }
        public var daemonRunning: (SystemLayout) -> Bool = { SystemInstall.daemonStatus(layout: $0).pid != nil }
        public var userWatcherRunning: () -> Bool = { UserWatcherOperations.live.isRunning() }
        public var userWatcherInstalled: () -> Bool = { UserWatcherOperations.live.isInstalled() }
        public var loadConfig: () throws -> Config
        public var configPath: () -> String
        public var configExists: (String) -> Bool = { Paths.exists($0) }
        public var systemConfig: (SystemLayout) -> Config? = { layout in
            guard let data = FileManager.default.contents(atPath: layout.configPath) else { return nil }
            return try? Config.decode(data)
        }
        public var processes: (Int?) -> [ProcessRecord] = ProcessScanner.snapshot
        /// The uid whose processes the window shows. `nil` would mean every account on the Mac,
        /// which the dashboard must never scan: `Sandbox.mayRead` knows nothing about the POSIX
        /// bits that already deny another human's tools.
        public var currentUid: () -> Int = { Int(getuid()) }
        public var agentUid: (String) -> Int? = { AgentUser.lookup($0).map { Int($0.uid) } }
        public var mayRead: (pid_t, String) -> Bool = Sandbox.mayRead
        public var isLocked: (String) -> Bool = FolderLock.isLocked
        public var folderOwner: (String) -> Int? = { Paths.owner(of: $0)?.uid }
        public var recordedLocks: (String) -> Set<String> = { Set(FolderLock.states(path: $0).map(\.folder)) }
        public var isMounted: (String) -> Bool = Vault.isMounted
        public var events: (String) -> [Event] = { EventLog.tail(path: $0, limit: 12) }
        public var appExists: (String) -> Bool = Paths.exists
        public var home: () -> String = { Paths.home }
        public var now: () -> Date = Date.init

        public init(loadConfig: @escaping () throws -> Config, configPath: @escaping () -> String) {
            self.loadConfig = loadConfig
            self.configPath = configPath
        }
    }

    public var probes: Probes
    /// How many samples pass between two `launchctl print` rounds. 1 means every sample.
    public let launchdEvery: Int

    private let lock = NSLock()
    private var sampleCount = 0
    private var cachedLaunchd: (rootRunning: Bool, watcherRunning: Bool, watcherInstalled: Bool)?

    public init(probes: Probes, launchdEvery: Int = 10) {
        self.probes = probes
        self.launchdEvery = max(1, launchdEvery)
    }

    /// Drop the cached launchd state so the next sample re-probes it. Called after the app itself
    /// installs, starts or removes a watcher, where waiting out the slow cadence would show stale
    /// autostart state.
    public func invalidateLaunchdState() {
        lock.lock()
        cachedLaunchd = nil
        lock.unlock()
    }

    private func launchdState(layout: SystemLayout, rootInstalled: Bool) -> (rootRunning: Bool, watcherRunning: Bool, watcherInstalled: Bool) {
        lock.lock()
        let due = cachedLaunchd == nil || sampleCount % launchdEvery == 0
        let cached = cachedLaunchd
        sampleCount += 1
        lock.unlock()
        if !due, let cached { return cached }
        let fresh = (rootRunning: rootInstalled && probes.daemonRunning(layout),
                     watcherRunning: rootInstalled ? false : probes.userWatcherRunning(),
                     watcherInstalled: probes.userWatcherInstalled())
        lock.lock()
        cachedLaunchd = fresh
        lock.unlock()
        return fresh
    }

    public func sample() -> AppSample {
        let layout = probes.layout()
        let rootInstalled = probes.rootInstalled(layout)
        let launchd = launchdState(layout: layout, rootInstalled: rootInstalled)
        let logPath = rootInstalled ? layout.eventLogPath : Paths.eventLogPath
        let autostart = rootInstalled ? launchd.rootRunning : launchd.watcherInstalled

        let loaded: Config
        do {
            loaded = try probes.loadConfig()
        } catch {
            let path = probes.configPath()
            let message = probes.configExists(path) ? "The existing config at \(path) could not be loaded: \(error)" : nil
            let empty = DashboardSnapshot(folders: [], activity: [], launchTools: [], events: [],
                                          accent: message == nil ? .protected : .alert)
            return AppSample(config: nil, configLoadError: message, snapshot: empty,
                             rootInstalled: rootInstalled, rootRunning: launchd.rootRunning,
                             userWatcherRunning: launchd.watcherRunning, rootConfigOutOfDate: false,
                             autostartEnabled: autostart, logPath: logPath)
        }

        let mine = probes.currentUid()
        var processes = probes.processes(mine)
        var agentUid: Int?
        if let name = loaded.agentUser?.name, let uid = probes.agentUid(name) {
            agentUid = uid
            if uid != mine {
                var seen = Set(processes.map(\.pid))
                for record in probes.processes(uid) where seen.insert(record.pid).inserted {
                    processes.append(record)
                }
            }
        }
        let rootLocks = rootInstalled ? probes.recordedLocks(layout.lockStatePath) : []
        var snapshot = DashboardSnapshot.make(config: loaded, processes: processes,
                                              mayRead: probes.mayRead,
                                              isLocked: { rootInstalled ? rootLocks.contains($0) : self.probes.isLocked($0) },
                                              isMounted: probes.isMounted,
                                              folderOwner: probes.folderOwner,
                                              events: probes.events(logPath),
                                              appExists: probes.appExists,
                                              now: probes.now(),
                                              agentUid: agentUid)
        if (rootInstalled && !launchd.rootRunning) || (!rootInstalled && !launchd.watcherRunning) { snapshot.accent = .alert }
        var outOfDate = false
        if rootInstalled {
            outOfDate = probes.systemConfig(layout).map { loaded.resolvingHome(probes.home()) != $0 } ?? true
            if outOfDate { snapshot.accent = .alert }
        }
        return AppSample(config: loaded, configLoadError: nil, snapshot: snapshot,
                         rootInstalled: rootInstalled, rootRunning: launchd.rootRunning,
                         userWatcherRunning: launchd.watcherRunning, rootConfigOutOfDate: outOfDate,
                         autostartEnabled: autostart, logPath: logPath)
    }
}
