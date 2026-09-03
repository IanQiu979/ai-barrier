import Foundation

/// Polling watcher. Each tick:
///  1. scan same-user processes and match them to configured tools;
///  2. for block-mode tools, ask the kernel whether each process may read the folder — a process
///     already inside the barrier's sandbox needs nothing further; an unsandboxed one triggers the
///     configured block action (lock the folder / kill the process);
///  3. for alert-mode tools, notify on start and whenever a process holds an open file or its
///     working directory inside the folder (the only access evidence available without root);
///  4. re-apply the lock if something removed it;
///  5. (root mode) turn the `fs_usage` stream into `access` events: which tool read which file.
///
/// For a `closed-until-human` folder (vault) step 2's reaction changes: the folder is never
/// chmod-locked; while the vault is mounted an unsandboxed block-mode tool gets it ejected
/// (`hdiutil detach -force`), and an expired open window is closed the same way. Unmounted, there
/// is nothing to read, so an offender is only logged.
public final class Watcher {
    public let config: Config
    public let sink: EventSink
    public var ignoredPids: Set<pid_t>
    public var oneShot = false
    /// Scan every user's processes (root daemon) instead of only our own uid's.
    public var allUsers = false
    /// M3: uid of the agent user. A block-mode tool running as that uid is contained by
    /// construction (POSIX denies it the folder), whatever `sandbox_check` says — the kernel
    /// oracle only reflects Seatbelt and TCC, not mode bits.
    public var agentUid: Int?
    /// Process source; replaceable so tests can feed a synthetic table.
    public var snapshot: (Int?) -> [ProcessRecord] = ProcessScanner.snapshot
    /// Where `access` records come from; nil (non-root) means only open-handle evidence.
    public var accessSource: AccessSource? {
        didSet { if let s = accessSource { ignoredPids.formUnion(s.ownPids) } }
    }
    public var now: () -> Date = Date.init

    // Vault mode; overridable so tests can simulate a mounted vault without hdiutil.
    public var vaultIsMounted: (String) -> Bool = Vault.isMounted
    public var vaultEject: (String) throws -> Void = { try Vault.detach(mountpoint: $0, force: true) }
    public var vaultSession: () -> VaultSession? = Vault.session
    public var vaultClearSession: () -> Void = Vault.clearSession

    private var fdPaths: [String: String] = [:]          // "name.tid:fd" -> path, from open lines
    private var lastAccess: [String: Date] = [:]         // cooldown per (tool, path, verb, denied)
    private var reportedSourceFailure = false
    private var unattributed = 0

    private var knownPids: Set<pid_t> = []
    private var offendingTools: Set<String> = []
    private var containedTools: Set<String> = []
    private var alertingTools: Set<String> = []
    private var reportedAccess: Set<String> = []
    private var lockedByUs = false
    public private(set) var ticks = 0

    /// What the watcher does when `tool` runs outside the barrier: the tool's own `blockAction`
    /// if set, else the global `watcher.blockAction`.
    public static func effectiveAction(for tool: ToolSpec, config: Config) -> BlockAction {
        tool.blockAction ?? config.watcher.blockAction
    }
    public func action(for tool: ToolSpec) -> BlockAction { Watcher.effectiveAction(for: tool, config: config) }

    public init(config: Config, sink: EventSink, ignoredPids: Set<pid_t> = []) {
        self.config = config; self.sink = sink
        var ignore = ignoredPids
        ignore.insert(getpid())
        // Never react to the shell/terminal/agent that launched the watcher itself.
        for a in ProcessScanner.ancestors(of: getpid()) { ignore.insert(a) }
        self.ignoredPids = ignore
    }

    public struct TickResult {
        public var hits: [ToolMatcher.Hit] = []
        public var offenders: [ToolMatcher.Hit] = []   // block-mode, unsandboxed, can read folder
        public var contained: [ToolMatcher.Hit] = []   // block-mode, kernel says denied
        public var locked = false
        /// Vault mode: mounted at the end of this tick.
        public var vaultOpen = false
        /// Vault mode: this tick ejected the volume.
        public var ejected = false
    }

    /// One poll. Events fire on *tool-level* transitions (a Chromium app is a swarm of helper
    /// processes; nobody wants one banner per renderer).
    @discardableResult
    public func tick() -> TickResult {
        ticks += 1
        let folder = config.folder
        var r = TickResult()
        let procs = snapshot(allUsers ? nil : Int(getuid()))
        r.hits = ToolMatcher.hits(in: procs, tools: config.tools, ignoring: ignoredPids)
        processAccessRecords(procs: procs, hits: r.hits, folder: folder)
        let current = Set(r.hits.map { $0.process.pid })

        var offending: [String: ToolMatcher.Hit] = [:]
        var contained: [String: ToolMatcher.Hit] = [:]
        var alerting: [String: ToolMatcher.Hit] = [:]
        for h in r.hits {
            switch h.tool.mode {
            case .block:
                if let a = agentUid, h.process.uid == a {
                    r.contained.append(h)
                    if contained[h.tool.id] == nil { contained[h.tool.id] = h }
                } else if Sandbox.mayRead(pid: h.process.pid, path: folder) {
                    r.offenders.append(h)
                    if offending[h.tool.id] == nil { offending[h.tool.id] = h }
                } else {
                    r.contained.append(h)
                    if contained[h.tool.id] == nil { contained[h.tool.id] = h }
                }
            case .alert:
                if alerting[h.tool.id] == nil { alerting[h.tool.id] = h }
                checkAccess(h, folder: folder)
            case .off:
                break
            }
        }
        for h in r.offenders { checkAccess(h, folder: folder) }

        let vault = config.isVault
        let mountedBefore = vault && vaultIsMounted(folder)
        for (id, h) in offending where !offendingTools.contains(id) {
            let n = r.offenders.filter { $0.tool.id == id }.count
            let act = action(for: h.tool)
            let howToAvoid: String
            if h.tool.appPath != nil { howToAvoid = "open it from the \"\(h.tool.name) (AI Barrier)\" launcher (`ai-barrier launcher install`)" }
            else if let shim = h.tool.shims.first { howToAvoid = "run `\(shim)` with the shim dir first on PATH (`ai-barrier shim install`)" }
            else { howToAvoid = "start it with `ai-barrier run --tool \(h.tool.id) -- …`" }
            let who = "\(h.tool.name) is running outside the barrier (\(n) process\(n == 1 ? "" : "es"), e.g. \(h.process.basename), pid \(h.process.pid))"
            if vault {
                // The reaction is the eject below (or the kill); the folder is never chmod-locked.
                let reaction = act == .kill ? "stopping it" : (mountedBefore ? "ejecting the vault" : "the vault is closed, nothing to read")
                sink.emit(Event(kind: "unsandboxed-tool", tool: id, pid: h.process.pid,
                                detail: "\(who); \(reaction). Next time \(howToAvoid) so the kernel denies it instead."),
                          banner: act == .kill ? "\(h.tool.name) started outside the barrier — stopping it to protect \(shortName(folder))" : nil)
                continue
            }
            sink.emit(Event(kind: "unsandboxed-tool", tool: id, pid: h.process.pid,
                            detail: "\(who) and could read \(folder); applying \(act.rawValue). \(act == .lock ? "Quit \(h.tool.name) to get the folder back; " : "")Next time \(howToAvoid) so the kernel denies it instead."),
                      banner: act == .lock
                        ? "\(h.tool.name) started outside the barrier — \(shortName(folder)) is locked until you quit it"
                        : "\(h.tool.name) started outside the barrier — stopping it to protect \(shortName(folder))")
        }
        for (id, h) in contained where offending[id] == nil && !containedTools.contains(id) {
            let how = (agentUid != nil && h.process.uid == agentUid!) ? "as uid \(h.process.uid) (the agent user); POSIX denies it" : "inside the barrier; the kernel denies it"
            sink.emit(Event(kind: "contained-tool", tool: id, pid: h.process.pid,
                            detail: "\(h.tool.name) is running \(how) \(folder)"))
        }
        for (id, h) in alerting where !alertingTools.contains(id) {
            sink.emit(Event(kind: "tool-started", tool: id, pid: h.process.pid,
                            detail: "\(h.tool.name) started; alert mode, folder stays readable"),
                      banner: "\(h.tool.name) is running and can read \(shortName(folder))")
        }
        let running = Set(offending.keys).union(contained.keys).union(alerting.keys)
        for id in offendingTools.union(containedTools).union(alertingTools).subtracting(running) {
            sink.emit(Event(kind: "tool-stopped", tool: id, detail: "\(config.tool(id: id)?.name ?? id) exited"))
        }
        offendingTools = Set(offending.keys)
        containedTools = Set(contained.keys).subtracting(offending.keys)
        alertingTools = Set(alerting.keys)

        // Each offender gets its own tool's action; the folder is locked only while at least one
        // lock-action tool is outside the barrier, so a kill-action tool never costs the captain
        // access to the folder.
        for h in r.offenders where action(for: h.tool) == .kill && kill(h.process.pid, SIGTERM) == 0 {
            sink.emit(Event(kind: "killed", tool: h.tool.id, pid: h.process.pid, detail: "sent SIGTERM to \(h.process.basename)"))
        }
        if vault {
            // Any block-mode tool outside the barrier ejects the volume, whatever its lock/kill
            // action: the kill above may not land (a swarm, a respawning helper) and the data is
            // what matters. An expired window is closed the same way, without a banner about tools.
            if mountedBefore {
                if !offending.isEmpty {
                    let names = offending.values.map { $0.tool.name }.sorted().joined(separator: ", ")
                    do {
                        try vaultEject(folder)
                        vaultClearSession()
                        r.ejected = true
                        sink.emit(Event(kind: "ejected", tool: offending.keys.sorted().first, detail: "ejected \(folder) because \(names) started outside the barrier; `ai-barrier vault open` again once it has quit"),
                                  banner: "\(names) started outside the barrier — \(shortName(folder)) was ejected")
                    } catch { sink.emit(Event(kind: "error", detail: "eject failed: \(error)"), banner: "Could not eject \(shortName(folder)) — \(names) is running outside the barrier") }
                } else if let s = vaultSession(), s.folder == folder, s.expired(at: now()) {
                    do {
                        try vaultEject(folder)
                        vaultClearSession()
                        r.ejected = true
                        sink.emit(Event(kind: "vault-closed", detail: "closed \(folder): the open window ended"), banner: "\(shortName(folder)) closed — the open window ended")
                    } catch { sink.emit(Event(kind: "error", detail: "closing the expired vault failed: \(error)")) }
                }
            }
            r.vaultOpen = vaultIsMounted(folder)
        } else {
            let lockers = offending.filter { action(for: $0.value.tool) == .lock }
            let want = !lockers.isEmpty
            if want {
                if FolderLock.tampered(folder) {
                    sink.emit(Event(kind: "tamper", detail: "lock on \(folder) was removed while a tool is running; re-applying"),
                              banner: "Lock on \(shortName(folder)) was tampered with — re-locked")
                }
                if !FolderLock.isLocked(folder) || FolderLock.tampered(folder) {
                    do {
                        try FolderLock.lock(folder)
                        if !lockedByUs { sink.emit(Event(kind: "locked", detail: "chmod 000 \(folder) while \(lockers.keys.sorted().joined(separator: ", ")) runs")) }
                        lockedByUs = true
                    } catch { sink.emit(Event(kind: "error", detail: "lock failed: \(error)")) }
                }
            } else if lockedByUs && FolderLock.isLocked(folder) {
                do {
                    _ = try FolderLock.unlock(folder)
                    lockedByUs = false
                    sink.emit(Event(kind: "unlocked", detail: "restored mode on \(folder); no unsandboxed lock-action tools running"),
                              banner: "\(shortName(folder)) is yours again")
                } catch { sink.emit(Event(kind: "error", detail: "unlock failed: \(error)")) }
            }
        }
        r.locked = !vault && FolderLock.isLocked(folder)

        for gone in knownPids.subtracting(current) {
            reportedAccess = reportedAccess.filter { !$0.hasPrefix("\(gone):") }
        }
        knownPids = current
        return r
    }

    /// Root mode: every traced syscall on a path inside the folder becomes one `access` event per
    /// (tool, file, verb) per cooldown window. A `read`/`write` line carries only the fd, so the
    /// path is remembered from that thread's `open`. Records nobody can be blamed for (a process
    /// that is not a tool or a tool descendant) are counted, not reported.
    private func processAccessRecords(procs: [ProcessRecord], hits: [ToolMatcher.Hit], folder: String) {
        guard let source = accessSource else { return }
        if let f = source.failure, !reportedSourceFailure {
            reportedSourceFailure = true
            sink.emit(Event(kind: "attribution-lost", detail: "\(f); reads are no longer attributed (kernel verdicts and the lock still apply)"))
        }
        let records = source.drain()
        if records.isEmpty { return }
        let roots = Set([folder, Paths.realpath(folder)])
        let inside = { (p: String) in roots.contains { Paths.isInside(p, folder: $0) } }
        var candidates: [AccessAttributor.Candidate]? = nil
        for rec in records {
            let key = "\(rec.processName).\(rec.tid):\(rec.fd ?? -1)"
            var path = rec.path
            if path == nil, rec.fd != nil { path = fdPaths[key] }
            if rec.call.lowercased().hasPrefix("close") { fdPaths[key] = nil; continue }
            guard let p = path, inside(p) else { continue }
            if rec.call.lowercased().hasPrefix("open"), rec.errno == nil, rec.fd != nil { fdPaths[key] = p }
            guard let verb = rec.verb else { continue }
            if candidates == nil { candidates = AccessAttributor.candidates(procs: procs, hits: hits, ignoring: ignoredPids) }
            guard let who = AccessAttributor.attribute(rec, candidates: candidates!) else { unattributed += 1; continue }
            let denied = rec.errno != nil
            let ck = "\(who.tool.id)|\(p)|\(verb.rawValue)|\(denied)"
            let t = now()
            if let last = lastAccess[ck], t.timeIntervalSince(last) < TimeInterval(config.watcher.accessCooldownSec) { continue }
            lastAccess[ck] = t
            let file = shortName(p)
            let verbText: String
            switch verb { case .read: verbText = "read"; case .listed: verbText = "listed"; case .wrote: verbText = "wrote" }
            if denied {
                sink.emit(Event(kind: "access", tool: who.tool.id, path: p, pid: who.pid,
                                detail: "\(who.tool.name) was denied (\(rec.call), errno \(rec.errno!)) \(verb == .listed ? "listing" : verb == .wrote ? "writing" : "reading") \(file)"))
            } else {
                sink.emit(Event(kind: "access", tool: who.tool.id, path: p, pid: who.pid,
                                detail: "\(who.tool.name) \(verbText) \(file)"),
                          banner: "\(who.tool.name) \(verbText) \(file) in \(shortName(folder))")
            }
        }
        if lastAccess.count > 4096 { lastAccess = lastAccess.filter { now().timeIntervalSince($0.value) < TimeInterval(config.watcher.accessCooldownSec) } }
        if fdPaths.count > 4096 { fdPaths.removeAll() }
    }

    private func checkAccess(_ h: ToolMatcher.Hit, folder: String) {
        // The kernel reports symlink-resolved paths (/private/tmp/...), so compare against both forms.
        let roots = Set([folder, Paths.realpath(folder)])
        let inside = { (p: String) in roots.contains { Paths.isInside(p, folder: $0) } }
        let (cwd, open) = ProcessScanner.openPaths(pid: h.process.pid)
        var evidence: [String] = []
        if inside(cwd) { evidence.append("cwd=\(cwd)") }
        for p in open where inside(p) { evidence.append("open=\(p)") }
        for e in evidence {
            let key = "\(h.process.pid):\(e)"
            if reportedAccess.insert(key).inserted {
                sink.emit(Event(kind: "access-detected", tool: h.tool.id, pid: h.process.pid, detail: "\(h.process.basename) has \(e)"),
                          banner: "\(h.tool.name) is accessing \(shortName(folder))")
            }
        }
    }

    /// Run until `stopFlag` becomes true, unlocking on the way out.
    ///
    /// Polls faster whenever the folder is actually locked (or, in kill mode, an offender was just
    /// seen) than while idle: the lock itself cannot be scoped narrower than the whole folder
    /// without root (see docs/FINDINGS.md), so the only lever left to shrink the captain's lockout
    /// is ending it sooner once the offending tool exits.
    public func run(stopFlag: () -> Bool) {
        let idleInterval = UInt32(config.watcher.pollIntervalMs) * 1000
        let lockedInterval = UInt32(min(config.watcher.pollIntervalMs, max(config.watcher.lockedPollIntervalMs, 20))) * 1000
        sink.emit(Event(kind: "watch-start", detail: "protecting \(config.folder) (\(config.mode.rawValue)\(config.isVault ? ", offenders eject the vault" : "")); action=\(config.watcher.blockAction.rawValue); poll=\(config.watcher.pollIntervalMs)ms (\(config.watcher.lockedPollIntervalMs)ms while locked); \(allUsers ? "all users; " : "")attribution=\(accessSource == nil ? "off (needs root)" : "fs_usage"); ignoring pids \(ignoredPids.sorted())"))
        while !stopFlag() {
            let r = tick()
            if oneShot { break }
            // A mounted vault is polled at the fast cadence too: the window is bounded, and the
            // eject should land within one poll of the tool appearing.
            let active = r.locked || !r.offenders.isEmpty || r.vaultOpen
            usleep(active ? lockedInterval : idleInterval)
        }
        if lockedByUs, (try? FolderLock.unlock(config.folder)) == true {
            sink.emit(Event(kind: "unlocked", detail: "watcher exiting; restored mode on \(config.folder)"))
        }
        sink.emit(Event(kind: "watch-stop", detail: "after \(ticks) ticks\(unattributed > 0 ? "; \(unattributed) folder accesses by non-tool processes were not attributed" : "")"))
    }

    private func shortName(_ p: String) -> String { (p as NSString).lastPathComponent }
}
