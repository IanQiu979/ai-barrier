import Foundation
import IOKit
import IOKit.pwr_mgt

/// The M8.5 background agent: the per-user LaunchAgent `dev.ai-barrier.vault` that keeps the
/// item vault's clock honest while the app is closed. One pass is one `VaultStore.tick` — fire
/// due time-locks (bookkeeping: the item's state was already derived from the date), reseal idle
/// sessions, seal what an unsandboxed block-mode tool could read, and report tampering — and
/// between passes it sleeps until the store's `nextDeadline`, a coarse sanity poll, or one of
/// three early wakes: the Mac powering back on (IOKit system-power notification, with a wall-clock
/// overshoot check as the belt to that brace), a change under the vault directory (kqueue), or a
/// stop signal.
///
/// It never mounts anything, never reads the keychain and never sees the owner key: firing a
/// time-lock records that the date passed and nobody was asked; the plaintext appears only when a
/// human (or, for a time-lock-only item, anyone) runs `vault open` afterwards. The watcher and the
/// app run the same `tick`, so three of them at once is safe (`flock`) and the fire record lands
/// exactly once.
public final class VaultAgent {
    /// `<state dir>/vault-agent.json`: what `doctor` reports as the agent's last run. Names of
    /// items appear here exactly as they do in the registry; never the key or a password.
    public struct Status: Codable, Equatable {
        public var pid: Int32
        public var version: String
        public var startedAt: Date
        public var lastRunAt: Date
        public var lastReason: String
        public var nextWakeAt: Date
        public var nextDeadline: Date?
        public var storeExists: Bool
        public var open: Int
        public var fired: [String]
        public var resealed: [String]
        public var ejected: [String]
        public var tampering: [String]
        public var passes: Int

        public static func load(path: String) -> Status? {
            guard let d = FileManager.default.contents(atPath: path) else { return nil }
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            return try? dec.decode(Status.self, from: d)
        }
    }

    /// What one pass decided: the tick's outcome and when to look again.
    public struct Plan: Equatable {
        public var outcome: VaultStore.TickOutcome
        public var nextDeadline: Date?
        public var wakeAt: Date
        public var storeExists: Bool
    }

    public let sink: EventSink
    /// The store to tick, or nil while none exists yet (the agent then waits for one).
    public var store: () -> VaultStore?
    /// Block-mode tools that could read the store right now; consulted only while an item is
    /// open, because it is a process scan. The CLI passes `VaultStore.liveOffenders`.
    public var offenders: () -> [String] = { [] }
    public var now: () -> Date = Date.init
    public var statusPath: String?
    /// Where the store will appear; watched while it is absent so its registry's first write
    /// wakes the agent even when the directory itself already existed.
    public var storeDir: String?
    public var version = BarrierVersion.current
    /// A store with nothing open and no deadline sooner: how often to re-check for tampering.
    public var idlePoll: TimeInterval = 300
    /// No store at all: how often to look for one (a dir watch on the state dir wakes it sooner).
    public var absentPoll: TimeInterval = 60
    /// Items open: the idle clock reads mtimes and the offender scan reads the process table.
    public var openPoll: TimeInterval = 2
    /// Waking this much after the planned moment means the Mac was asleep: the wall-clock timer
    /// fires late on power-on even when the IOKit notification does not arrive first.
    public var wakeSlack: TimeInterval = 30
    /// Two directory events within this window are one pass (a registry write is a temp file plus
    /// a rename).
    public var debounce: TimeInterval = 0.3

    public private(set) var passes = 0
    public private(set) var lastPlan: Plan?
    private var startedAt: Date?
    private var reportedTampering: Set<String> = []
    private let signalLock = NSLock()
    private var pendingReason: String?
    private var stopRequested = false
    private let wake = DispatchSemaphore(value: 0)

    public init(sink: EventSink, store: @escaping () -> VaultStore?, statusPath: String? = nil) {
        self.sink = sink; self.store = store; self.statusPath = statusPath
    }

    /// The production agent for a state dir: the live store under it, status beside it.
    public convenience init(sink: EventSink, stateDir: String = Paths.stateDir) {
        let dir = stateDir + "/vault"
        self.init(sink: sink, store: { VaultStore.liveIfPresent(dir: dir) }, statusPath: Paths.vaultAgentStatusPath(stateDir: stateDir))
        storeDir = dir
    }

    /// Late enough past the planned wake that the Mac must have slept in between.
    public static func slept(plannedWake: Date, actual: Date, slack: TimeInterval) -> Bool {
        actual.timeIntervalSince(plannedWake) > slack
    }

    /// The pid of an agent whose status file names a live `ai-barrier` process, however it was
    /// started (launchd or a terminal). Nil when the file is missing or the pid was reused.
    public static func livePid(statusPath: String = Paths.vaultAgentStatusPath()) -> pid_t? {
        guard let st = Status.load(path: statusPath), kill(st.pid, 0) == 0,
              let p = ProcessScanner.record(pid: st.pid), p.basename == "ai-barrier" || p.name == "ai-barrier" else { return nil }
        return st.pid
    }

    // MARK: One pass

    /// Tick the store once and decide when to look again. Safe to call from anywhere; the loop,
    /// the wake sources and `vault agent run --once` all come through here.
    @discardableResult
    public func pass(reason: String) -> Plan {
        passes += 1
        let at = now()
        if startedAt == nil { startedAt = at }
        var plan: Plan
        if let s = store() {
            s.sink = sink
            let anyOpen = s.items().contains { $0.session != nil }
            let out = s.tick(offenders: anyOpen ? offenders() : [])
            let current = Set(out.tampering)
            let fresh = current.subtracting(reportedTampering).sorted()
            s.reportTampering(fresh)
            reportedTampering = current
            let next = s.nextDeadline()
            var wakeAt = at.addingTimeInterval(out.open > 0 ? openPoll : idlePoll)
            // A deadline `tick` could not clear (a detach that failed) is in the past; retry on
            // the open cadence rather than spinning.
            if let n = next, n < wakeAt { wakeAt = max(n, at.addingTimeInterval(1)) }
            plan = Plan(outcome: out, nextDeadline: next, wakeAt: wakeAt, storeExists: true)
            // One log line per pass that changed something (or newly found tampering), plus the
            // start and every wake; a quiet pass leaves only the status file behind.
            let changed = !out.fired.isEmpty || !out.resealed.isEmpty || !out.ejected.isEmpty || !fresh.isEmpty
            if changed || reason.hasPrefix("wake") || reason == "start" {
                sink.emit(Event(kind: "vault-agent", detail: summary(of: plan, reason: reason)))
            }
        } else {
            reportedTampering = []
            plan = Plan(outcome: VaultStore.TickOutcome(), nextDeadline: nil, wakeAt: at.addingTimeInterval(absentPoll), storeExists: false)
            if reason == "start" { sink.emit(Event(kind: "vault-agent", detail: "no vault store yet; waiting for one")) }
        }
        lastPlan = plan
        writeStatus(plan, reason: reason, at: at)
        return plan
    }

    public func summary(of plan: Plan, reason: String) -> String {
        let o = plan.outcome
        var parts: [String] = []
        if !o.fired.isEmpty { parts.append("time-lock opened: \(o.fired.joined(separator: ", ")) — nobody was asked") }
        if !o.resealed.isEmpty { parts.append("resealed: \(o.resealed.joined(separator: ", "))") }
        if !o.ejected.isEmpty { parts.append("ejected: \(o.ejected.joined(separator: ", "))") }
        if !o.tampering.isEmpty { parts.append("tampering: \(o.tampering.count)") }
        if parts.isEmpty { parts.append("nothing due") }
        let next = plan.nextDeadline.map { "next deadline \(VaultStore.clock($0))" } ?? "no deadline"
        return "\(reason): \(parts.joined(separator: "; ")); \(o.open) open; \(next); next look \(VaultStore.clock(plan.wakeAt))"
    }

    private func writeStatus(_ plan: Plan, reason: String, at: Date) {
        guard let path = statusPath else { return }
        let st = Status(pid: getpid(), version: version, startedAt: startedAt ?? at, lastRunAt: at, lastReason: reason,
                        nextWakeAt: plan.wakeAt, nextDeadline: plan.nextDeadline, storeExists: plan.storeExists, open: plan.outcome.open,
                        fired: plan.outcome.fired, resealed: plan.outcome.resealed, ejected: plan.outcome.ejected,
                        tampering: plan.outcome.tampering, passes: passes)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(st) else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        chmod(path, 0o600)
    }

    // MARK: Loop

    /// Wake the loop early. The first reason wins until the loop consumes it.
    public func signal(_ reason: String) {
        signalLock.lock()
        if pendingReason == nil { pendingReason = reason }
        signalLock.unlock()
        wake.signal()
    }

    public func requestStop() {
        signalLock.lock(); stopRequested = true; signalLock.unlock()
        wake.signal()
    }

    private func takeReason() -> String? {
        signalLock.lock(); defer { signalLock.unlock() }
        let r = pendingReason; pendingReason = nil
        return r
    }

    private var shouldStop: Bool {
        signalLock.lock(); defer { signalLock.unlock() }
        return stopRequested
    }

    /// Run until stopped. `stopFlag` is checked at every wake; `handleSignals` also turns
    /// SIGTERM/SIGINT/SIGHUP (launchd's `bootout`, logout) into a prompt, clean exit 0.
    public func run(stopFlag: () -> Bool = { false }, handleSignals: Bool = true) {
        let queue = DispatchQueue(label: "dev.ai-barrier.vault-agent")
        var signalSources: [DispatchSourceSignal] = []
        if handleSignals {
            for sig in [SIGTERM, SIGINT, SIGHUP] {
                Darwin.signal(sig, SIG_IGN)
                let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
                src.setEventHandler { [weak self] in self?.requestStop() }
                src.resume()
                signalSources.append(src)
            }
        }
        let power = PowerWakeSource(queue: queue) { [weak self] in self?.signal("wake (the Mac powered on)") }
        let dirs = DirectoryWatch(queue: queue) { [weak self] path in self?.signal("change under \(path)") }
        let ver = version
        sink.emit(Event(kind: "vault-agent-start", detail: "ai-barrier \(ver) vault agent pid \(getpid()); wake sources: \(power == nil ? "timer only (IOKit power registration failed)" : "IOKit power, timer") + directory watch"))
        if power == nil { sink.emit(Event(kind: "error", detail: "could not register for system power notifications; time-locks still fire on the wall-clock timer after wake")) }
        var plan = pass(reason: "start")
        while !(stopFlag() || shouldStop) {
            dirs.watch(watchedDirectories())
            let interval = max(plan.wakeAt.timeIntervalSince(now()), 0.05)
            let woken = wake.wait(wallTimeout: .now() + interval) == .success
            if stopFlag() || shouldStop { break }
            let actual = now()
            var reason: String
            if let pending = takeReason() { reason = pending }
            else if woken { continue }   // a second signal for a pass already made
            else if VaultAgent.slept(plannedWake: plan.wakeAt, actual: actual, slack: wakeSlack) {
                reason = "wake (the clock jumped \(Int(actual.timeIntervalSince(plan.wakeAt))) s past the timer)"
            } else { reason = "timer" }
            if reason.hasPrefix("change under") {
                // Drain the burst a single registry write produces before ticking once.
                _ = wake.wait(wallTimeout: .now() + debounce)
                if let later = takeReason(), later.hasPrefix("wake") { reason = later }
                // With no store the state dir is watched, and the agent's own status write lands
                // there: only a store that has actually appeared is worth a pass.
                if reason.hasPrefix("change under"), !plan.storeExists, store() == nil { continue }
            }
            if stopFlag() || shouldStop { break }
            plan = pass(reason: reason)
        }
        dirs.cancelAll()
        power?.cancel()
        signalSources.forEach { $0.cancel() }
        sink.emit(Event(kind: "vault-agent-stop", detail: "after \(passes) pass\(passes == 1 ? "" : "es")"))
    }

    /// The directories whose change should wake a pass: the store and its two subtrees when they
    /// exist, else the state dir and the store dir so the store's creation is noticed.
    func watchedDirectories() -> [String] {
        guard let s = store() else {
            let parent = statusPath.map { ($0 as NSString).deletingLastPathComponent } ?? Paths.stateDir
            var dirs = [parent]
            if let d = storeDir, d != parent { dirs.append(d) }
            return dirs.filter(Paths.isDirectory)
        }
        return [s.dir, s.itemsDir, s.openDir].filter(Paths.isDirectory)
    }
}

// MARK: - Wake sources

/// `IORegisterForSystemPower`: the kernel tells us when the Mac is about to sleep (we must allow
/// it promptly, or it waits 30 s) and when it has powered on again, which is when a time-lock that
/// came due during sleep must fire.
final class PowerWakeSource {
    private var port: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var rootPort: io_connect_t = 0
    private let onWake: () -> Void

    // IOMessage.h builds these with a function-like macro Swift does not import:
    // iokit_common_msg(x) = sys_iokit (0xe0000000) | sub_iokit_common (0) | x.
    static let canSystemSleep: UInt32 = 0xe000_0270
    static let systemWillSleep: UInt32 = 0xe000_0280
    static let systemHasPoweredOn: UInt32 = 0xe000_0300

    init?(queue: DispatchQueue, onWake: @escaping () -> Void) {
        self.onWake = onWake
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(refcon, &port, { refcon, _, messageType, argument in
            guard let refcon else { return }
            let me = Unmanaged<PowerWakeSource>.fromOpaque(refcon).takeUnretainedValue()
            me.handle(messageType, argument: argument)
        }, &notifier)
        guard rootPort != 0, let port else { return nil }
        IONotificationPortSetDispatchQueue(port, queue)
    }

    private func handle(_ messageType: UInt32, argument: UnsafeMutableRawPointer?) {
        switch messageType {
        case PowerWakeSource.canSystemSleep, PowerWakeSource.systemWillSleep:
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))
        case PowerWakeSource.systemHasPoweredOn:
            onWake()
        default:
            break
        }
    }

    func cancel() {
        guard rootPort != 0 else { return }
        IODeregisterForSystemPower(&notifier)
        IOServiceClose(rootPort)
        if let port { IONotificationPortDestroy(port) }
        rootPort = 0; self.port = nil
    }
}

/// kqueue on the vault directories: an image deleted or replaced, the registry rewritten, a
/// mount point appearing under `open/`. A deleted or renamed directory drops its watch; the loop
/// re-arms whatever exists before every sleep.
final class DirectoryWatch {
    private let queue: DispatchQueue
    private let onChange: (String) -> Void
    private let lock = NSLock()
    private var sources: [String: DispatchSourceFileSystemObject] = [:]

    init(queue: DispatchQueue, onChange: @escaping (String) -> Void) { self.queue = queue; self.onChange = onChange }

    func watch(_ dirs: [String]) {
        lock.lock(); defer { lock.unlock() }
        for (path, src) in sources where !dirs.contains(path) { src.cancel(); sources[path] = nil }
        for d in dirs where sources[d] == nil {
            let fd = open(d, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename, .attrib], queue: queue)
            src.setEventHandler { [weak self, weak src] in
                guard let self, let src else { return }
                if !src.data.intersection([.delete, .rename]).isEmpty { self.drop(d) }
                self.onChange(d)
            }
            src.setCancelHandler { close(fd) }
            src.resume()
            sources[d] = src
        }
    }

    private func drop(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        sources[path]?.cancel(); sources[path] = nil
    }

    func cancelAll() {
        lock.lock(); defer { lock.unlock() }
        sources.values.forEach { $0.cancel() }
        sources.removeAll()
    }
}
