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
    /// Is a configured folder present right now? Replaceable so tests need no real volume.
    public var folderExists: (String) -> Bool = { Paths.isDirectory($0) }
    /// Open-handle evidence source; replaceable so tests can count fd enumerations.
    public var openPaths: (pid_t) -> (cwd: String, open: [String]) = { ProcessScanner.openPaths(pid: $0) }
    /// M4: production injects version-based LaunchServices takeover reconciliation. It is a no-op
    /// by default so unit users of Watcher never touch the live registration database.
    public var takeoverReconciler: () throws -> Installers.TakeoverReconciliation = { .init() }
    /// Recognises the barrier's own wrapper bundles. The root daemon scans the captain's processes
    /// while its own home and state dir are root's, so `watch --system` replaces this with one that
    /// reads the captain's takeover records; otherwise a wrapper the captain installed before an
    /// upgrade reads as the tool escaping the barrier and the daemon locks the folder it is opening.
    public var isBarrierLauncher: (ProcessRecord) -> Bool = Installers.isBarrierLauncherProcess
    /// How often `takeoverReconciler` may run, in seconds; it is not part of enforcement.
    public var takeoverReconcileInterval: TimeInterval = 300
    /// Browser upload hashes are refreshed independently of the fast process polling cadence.
    public var browserManifestRefresh: () throws -> Void
    public var browserManifestInterval: TimeInterval = 10
    public var networkNoticePoll: ([ToolMatcher.Hit]) -> Void
    /// Repairs the indexing exclusion of a folder the watcher just found available. Injectable so
    /// the root daemon can hand the captain ownership of what it creates.
    public var applySpotlightExclusion: (Config) -> SpotlightProtection.MarkerRepair = {
        SpotlightProtection.ensureApplied(config: $0)
    }

    /// M8 item vault: one pass of the store per poll — seal every open item when an unsandboxed
    /// block-mode tool could read the store directory, fire due time-locks, reseal idle sessions.
    /// Injectable; the default touches the live store only once a registry exists.
    public var vaultStoreTick: (_ offenders: [String]) -> VaultStore.TickOutcome
    public var vaultStoreDir: String = Paths.vaultDir
    private var reportedVaultTampering: Set<String> = []

    // Vault mode; overridable so tests can simulate a mounted vault without hdiutil.
    public var vaultIsMounted: (String) -> Bool = Vault.isMounted
    public var vaultEject: (String) throws -> Void = { try Vault.detach(mountpoint: $0, force: true) }
    public var vaultSession: (String) -> VaultSession? = Vault.session(for:)
    public var vaultClearSession: (String) -> Void = Vault.clearSession(folder:)

    private var fdPaths: [String: String] = [:]          // "name.tid:fd" -> path, from open lines
    private var lastAccess: [String: Date] = [:]         // cooldown per (tool, path, verb, denied)
    private var reportedSourceFailure = false
    private var reportedTakeoverFailure = false
    private var reportedTakeoverFailures: Set<String> = []
    private var reportedTakeoverUnsupported = false
    private var lastTakeoverReconcile: Date?
    private var unattributed = 0

    private var knownPids: Set<pid_t> = []
    private var offendingTools: Set<String> = []
    private var containedTools: Set<String> = []
    private var alertingTools: Set<String> = []
    private var reportedAccess: Set<String> = []
    private var openPathsCache: [pid_t: (cwd: String, open: [String])] = [:]
    private var reportedMissingFolders: Set<String> = []
    private var lockedByUs: Set<String> = []
    private var lastBrowserManifestRefresh: Date?
    private var browserManifestFailureReported = false
    /// Hashing a protected tree reads every byte of it. Doing that on the tick thread stalls
    /// offender detection — and therefore the lock/kill reaction — for as long as the scan takes,
    /// exactly as a blocking resolver would stall `NetworkNoticeMonitor`.
    private var spotlightCheckedFolders: Set<String> = []
    private var spotlightFailureReported: Set<String> = []
    private let browserRefreshQueue = DispatchQueue(label: "dev.ai-barrier.browser-manifest")
    private let browserRefreshGroup = DispatchGroup()
    private let browserRefreshLock = NSLock()
    private var browserRefreshRunning = false
    private var pendingBrowserRefreshResult: Result<Void, Error>?
    /// Reused across refreshes so an unchanged protected file is stat'd, not re-hashed, every cadence.
    private let browserHashCache = BrowserHashCache()
    public private(set) var ticks = 0

    /// What the watcher does when `tool` runs outside the barrier: the tool's own `blockAction`
    /// if set, else the global `watcher.blockAction`.
    public static func effectiveAction(for tool: ToolSpec, config: Config) -> BlockAction {
        tool.blockAction ?? config.watcher.blockAction
    }
    public func action(for tool: ToolSpec) -> BlockAction { Watcher.effectiveAction(for: tool, config: config) }

    /// `browserManifestPath` is injectable because the root daemon must write the *captain's*
    /// manifest: Chrome launches the native messaging host as the login user with no
    /// `AI_BARRIER_HOME`, so it never reads the daemon's own `--system` state dir.
    public init(config: Config, sink: EventSink, ignoredPids: Set<pid_t> = [],
                browserManifestPath: String = Paths.browserManifestPath,
                browserManifestOwner: (uid: uid_t, gid: gid_t)? = nil) {
        self.config = config; self.sink = sink
        let hashCache = self.browserHashCache
        self.browserManifestRefresh = {
            _ = try BrowserProtection.refresh(config: config, path: browserManifestPath,
                                              cache: hashCache, owner: browserManifestOwner)
        }
        let networkMonitor = NetworkNoticeMonitor(config: config.network)
        self.networkNoticePoll = { networkMonitor.poll(hits: $0, sink: sink) }
        self.vaultStoreTick = { offenders in
            guard let store = VaultStore.liveIfPresent() else { return VaultStore.TickOutcome() }
            store.sink = sink
            return store.tick(offenders: offenders)
        }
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
        public var folderStates: [String: FolderTickResult] = [:]
        /// M8 item vault: what the store did this poll.
        public var vaultStore = VaultStore.TickOutcome()
    }

    public struct FolderTickResult {
        public var hits: [ToolMatcher.Hit] = []
        public var offenders: [ToolMatcher.Hit] = []
        public var contained: [ToolMatcher.Hit] = []
        public var locked = false
        public var vaultOpen = false
        public var ejected = false
    }

    /// Reasserting a takeover means parsing app Info.plists and calling `lsregister`, both far too
    /// expensive for a loop that runs every 100–500 ms — and a bundle version changes a few times a
    /// year. Poll it on its own coarse interval instead, so enforcement never waits on it.
    private func reconcileTakeoversIfDue() {
        let at = now()
        if let last = lastTakeoverReconcile, at.timeIntervalSince(last) < takeoverReconcileInterval { return }
        lastTakeoverReconcile = at
        do {
            let result = try takeoverReconciler()
            reportedTakeoverFailure = false
            if let limitation = result.unsupported, !reportedTakeoverUnsupported {
                reportedTakeoverUnsupported = true
                sink.emit(Event(kind: "takeover-repair-unavailable", detail: limitation))
            }
            for repair in result.repairs {
                sink.emit(Event(kind: "takeover-restored", tool: repair.toolId,
                                detail: "re-registered \(repair.name) takeover after app update \(repair.oldVersion) → \(repair.newVersion)"))
            }
            // Latch per tool, not per tick: a tool that keeps failing is reported once, and a tool
            // that starts failing later is still reported even while another one is stuck.
            for failure in result.failures where !reportedTakeoverFailures.contains(failure.toolId) {
                sink.emit(Event(kind: "error", tool: failure.toolId,
                                detail: "takeover repair failed for \(failure.name): \(failure.message)"))
            }
            reportedTakeoverFailures = Set(result.failures.map { $0.toolId })
        } catch where !reportedTakeoverFailure {
            reportedTakeoverFailure = true
            sink.emit(Event(kind: "error", detail: "takeover repair failed: \(error)"))
        } catch {
            // Keep enforcing and avoid repeating the same error every poll. A later success clears
            // the latch, so a new failure is still reported.
        }
    }

    /// The item vault's poll: block-mode tools that the kernel would let read the store directory
    /// (not sandboxed, not the agent user) get every open item sealed; the store's own activity
    /// trail records each item, this only latches the tampering reports so they are not repeated
    /// every poll.
    private func tickVaultStore(hits: [ToolMatcher.Hit]) -> VaultStore.TickOutcome {
        var names: [String] = []
        if Paths.isDirectory(vaultStoreDir) {
            for hit in hits where hit.tool.mode == .block && hit.process.uid != agentUid && !names.contains(hit.tool.name)
                && Sandbox.mayRead(pid: hit.process.pid, path: vaultStoreDir) {
                names.append(hit.tool.name)
            }
        }
        let outcome = vaultStoreTick(names.sorted())
        let current = Set(outcome.tampering)
        for t in current.subtracting(reportedVaultTampering).sorted() {
            sink.emit(Event(kind: "vault-tamper", detail: t), banner: "Vault store tampering: \(t)")
        }
        reportedVaultTampering = current
        return outcome
    }

    /// Why a launchd-started watcher should park (exit 0) rather than run: every configured folder
    /// is absent. An empty `folders` list is not that — the config only validates empty when the
    /// vault store exists, and the store is watched on every poll regardless of folders.
    public static func parkReason(config: Config, isDirectory: (String) -> Bool = Paths.isDirectory) -> String? {
        let missing = config.folders.filter { !isDirectory($0.folder) }
        guard !config.folders.isEmpty, missing.count == config.folders.count else { return nil }
        return "all protected folders are missing: \(missing.map(\.folder).joined(separator: ", "))"
    }

    /// One poll. Events fire on *tool-level* transitions (a Chromium app is a swarm of helper
    /// processes; nobody wants one banner per renderer).
    @discardableResult
    public func tick() -> TickResult {
        ticks += 1
        reconcileTakeoversIfDue()
        refreshBrowserManifestIfNeeded()
        openPathsCache.removeAll(keepingCapacity: true)
        var r = TickResult()
        let procs = snapshot(allUsers ? nil : Int(getuid()))
        r.hits = ToolMatcher.hits(in: procs, tools: config.tools, ignoring: ignoredPids, isBarrierLauncher: isBarrierLauncher)
        networkNoticePoll(r.hits)
        processAccessRecords(procs: procs, hits: r.hits, folders: config.folders.map(\.folder))
        let current = Set(r.hits.map { $0.process.pid })
        let previousToolIDs = Set(offendingTools.union(containedTools).union(alertingTools).compactMap(toolID(from:)))
        var nextOffending: Set<String> = [], nextContained: Set<String> = [], nextAlerting: Set<String> = []
        var killedPids: Set<pid_t> = []

        for item in config.folders {
            let folder = item.folder
            // An unmounted external volume stays configured (the CLI says so) but there is nothing
            // to classify or lock until it appears; reacting anyway logs a `lock failed` error per
            // poll and pins the menu bar red.
            guard folderExists(folder) else {
                if reportedMissingFolders.insert(folder).inserted {
                    sink.emit(Event(kind: "folder-missing", detail: "\(folder) is unavailable; it remains configured and will be protected when it mounts"))
                }
                // The folder may come back on a different volume; re-check its marker when it does.
                spotlightCheckedFolders.remove(folder)
                spotlightFailureReported.remove(folder)
                continue
            }
            if reportedMissingFolders.remove(folder) != nil {
                sink.emit(Event(kind: "folder-available", detail: "\(folder) is available again; protection resumed"))
            }
            ensureSpotlightExclusion(item)
            let vault = item.isVault
            var state = FolderTickResult(hits: r.hits)
            var offending: [String: ToolMatcher.Hit] = [:]
            var contained: [String: ToolMatcher.Hit] = [:]
            var alerting: [String: ToolMatcher.Hit] = [:]
            for hit in r.hits {
                switch hit.tool.mode {
                case .block:
                    if hit.process.uid == agentUid || !Sandbox.mayRead(pid: hit.process.pid, path: folder) {
                        state.contained.append(hit)
                        if contained[hit.tool.id] == nil { contained[hit.tool.id] = hit }
                    } else {
                        state.offenders.append(hit)
                        if offending[hit.tool.id] == nil { offending[hit.tool.id] = hit }
                    }
                case .alert:
                    if alerting[hit.tool.id] == nil { alerting[hit.tool.id] = hit }
                    checkAccess(hit, folder: folder)
                case .off:
                    break
                }
            }
            for hit in state.offenders { checkAccess(hit, folder: folder) }
            r.offenders.append(contentsOf: state.offenders)
            r.contained.append(contentsOf: state.contained)

            let mountedBefore = vault && vaultIsMounted(folder)
            for (id, hit) in offending {
                let key = transitionKey(folder: folder, tool: id)
                nextOffending.insert(key)
                guard !offendingTools.contains(key) else { continue }
                let n = state.offenders.filter { $0.tool.id == id }.count
                let act = action(for: hit.tool)
                let howToAvoid: String
                if hit.tool.appPath != nil { howToAvoid = "open it from the \"\(hit.tool.name) (AI Barrier)\" launcher (`ai-barrier launcher install`)" }
                else if let shim = hit.tool.shims.first { howToAvoid = "run `\(shim)` with the shim dir first on PATH (`ai-barrier shim install`)" }
                else { howToAvoid = "start it with `ai-barrier run --tool \(hit.tool.id) -- …`" }
                let who = "\(hit.tool.name) is running outside the barrier (\(n) process\(n == 1 ? "" : "es"), e.g. \(hit.process.basename), pid \(hit.process.pid))"
                if vault {
                    let reaction = act == .kill ? "stopping it" : (mountedBefore ? "ejecting the vault" : "the vault is closed, nothing to read")
                    sink.emit(Event(kind: "unsandboxed-tool", tool: id, pid: hit.process.pid,
                                    detail: "\(who); \(reaction) at \(folder). Next time \(howToAvoid) so the kernel denies it instead."),
                              banner: act == .kill ? "\(hit.tool.name) started outside the barrier — stopping it to protect \(shortName(folder))" : nil)
                } else {
                    sink.emit(Event(kind: "unsandboxed-tool", tool: id, pid: hit.process.pid,
                                    detail: "\(who) and could read \(folder); applying \(act.rawValue). \(act == .lock ? "Quit \(hit.tool.name) to get the folder back; " : "")Next time \(howToAvoid) so the kernel denies it instead."),
                              banner: act == .lock ? "\(hit.tool.name) started outside the barrier — \(shortName(folder)) is locked until you quit it" : "\(hit.tool.name) started outside the barrier — stopping it to protect \(shortName(folder))")
                }
            }
            for (id, hit) in contained where offending[id] == nil {
                let key = transitionKey(folder: folder, tool: id)
                nextContained.insert(key)
                if !containedTools.contains(key) {
                    let how = (agentUid != nil && hit.process.uid == agentUid!) ? "as uid \(hit.process.uid) (the agent user); POSIX denies it" : "inside the barrier; the kernel denies it"
                    sink.emit(Event(kind: "contained-tool", tool: id, pid: hit.process.pid,
                                    detail: "\(hit.tool.name) is running \(how) \(folder)"))
                }
            }
            for (id, hit) in alerting {
                let key = transitionKey(folder: folder, tool: id)
                nextAlerting.insert(key)
                if !alertingTools.contains(key) {
                    sink.emit(Event(kind: "tool-started", tool: id, pid: hit.process.pid,
                                    detail: "\(hit.tool.name) started; alert mode, \(folder) stays readable"),
                              banner: "\(hit.tool.name) is running and can read \(shortName(folder))")
                }
            }

            for hit in state.offenders where action(for: hit.tool) == .kill && killedPids.insert(hit.process.pid).inserted && kill(hit.process.pid, SIGTERM) == 0 {
                sink.emit(Event(kind: "killed", tool: hit.tool.id, pid: hit.process.pid, detail: "sent SIGTERM to \(hit.process.basename)"))
            }

            if vault {
                if mountedBefore {
                    if !offending.isEmpty {
                        let names = offending.values.map { $0.tool.name }.sorted().joined(separator: ", ")
                        do {
                            try vaultEject(folder)
                            vaultClearSession(folder)
                            state.ejected = true
                            sink.emit(Event(kind: "ejected", tool: offending.keys.sorted().first,
                                            detail: "ejected \(folder) because \(names) started outside the barrier; `ai-barrier vault open --folder \(folder)` again once it has quit"),
                                      banner: "\(names) started outside the barrier — \(shortName(folder)) was ejected")
                        } catch { sink.emit(Event(kind: "error", detail: "eject failed for \(folder): \(error)"), banner: "Could not eject \(shortName(folder)) — \(names) is running outside the barrier") }
                    } else if let session = vaultSession(folder), session.expired(at: now()) {
                        do {
                            try vaultEject(folder)
                            vaultClearSession(folder)
                            state.ejected = true
                            sink.emit(Event(kind: "vault-closed", detail: "closed \(folder): the open window ended"), banner: "\(shortName(folder)) closed — the open window ended")
                        } catch { sink.emit(Event(kind: "error", detail: "closing the expired vault \(folder) failed: \(error)")) }
                    }
                }
                state.vaultOpen = vaultIsMounted(folder)
            } else {
                let lockers = offending.filter { action(for: $0.value.tool) == .lock }
                if !lockers.isEmpty {
                    let wasTampered = FolderLock.tampered(folder)
                    if wasTampered {
                        sink.emit(Event(kind: "tamper", detail: "lock on \(folder) was removed while a tool is running; re-applying"),
                                  banner: "Lock on \(shortName(folder)) was tampered with — re-locked")
                    }
                    if !FolderLock.isLocked(folder) || wasTampered {
                        do {
                            try FolderLock.lock(folder)
                            if !lockedByUs.contains(folder) { sink.emit(Event(kind: "locked", detail: "chmod 000 \(folder) while \(lockers.keys.sorted().joined(separator: ", ")) runs")) }
                            lockedByUs.insert(folder)
                        } catch { sink.emit(Event(kind: "error", detail: "lock failed for \(folder): \(error)")) }
                    } else {
                        lockedByUs.insert(folder)
                    }
                } else if lockedByUs.contains(folder), FolderLock.isLocked(folder) {
                    do {
                        _ = try FolderLock.unlock(folder)
                        lockedByUs.remove(folder)
                        sink.emit(Event(kind: "unlocked", detail: "restored mode on \(folder); no unsandboxed lock-action tools running"),
                                  banner: "\(shortName(folder)) is yours again")
                    } catch { sink.emit(Event(kind: "error", detail: "unlock failed for \(folder): \(error)")) }
                }
                state.locked = FolderLock.isLocked(folder)
            }
            r.locked = r.locked || state.locked
            r.vaultOpen = r.vaultOpen || state.vaultOpen
            r.ejected = r.ejected || state.ejected
            r.folderStates[folder] = state
        }

        r.vaultStore = tickVaultStore(hits: r.hits)
        r.ejected = r.ejected || !r.vaultStore.ejected.isEmpty

        let runningToolIDs = Set(r.hits.map { $0.tool.id })
        for id in previousToolIDs.subtracting(runningToolIDs) {
            sink.emit(Event(kind: "tool-stopped", tool: id, detail: "\(config.tool(id: id)?.name ?? id) exited"))
        }
        offendingTools = nextOffending
        containedTools = nextContained.subtracting(nextOffending)
        alertingTools = nextAlerting

        for gone in knownPids.subtracting(current) {
            reportedAccess = reportedAccess.filter { !$0.hasPrefix("\(gone):") }
        }
        knownPids = current
        return r
    }

    /// A config written before Spotlight protection existed carries no marker, and a folder that
    /// only appears when its volume mounts never went through `init`/`spotlight apply`. Checked
    /// once per folder per availability, so a poll loop neither re-stats nor re-reports it.
    private func ensureSpotlightExclusion(_ item: ProtectedFolder) {
        guard !spotlightCheckedFolders.contains(item.folder) else { return }
        let repair = applySpotlightExclusion(Config(folders: [item], watcher: config.watcher, tools: []))
        for path in repair.applied {
            sink.emit(Event(kind: "spotlight-excluded", path: item.folder,
                            detail: "created \(path) so Spotlight (and the AI features that read its index) never indexes this folder"))
        }
        // A folder locked mode 000 by this very watcher cannot take a marker yet, so a failure is
        // retried on later polls; only the report is latched, so a permanently unwritable folder
        // does not raise an event every cadence.
        guard let failure = repair.failures.first(where: { $0.folder == item.folder }) else {
            spotlightCheckedFolders.insert(item.folder)
            spotlightFailureReported.remove(item.folder)
            return
        }
        if spotlightFailureReported.insert(failure.folder).inserted {
            sink.emit(Event(kind: "error", path: failure.folder,
                            detail: "could not exclude \(failure.folder) from Spotlight indexing: \(failure.message)"))
        }
    }

    /// Join a refresh already in flight. Tests use it so the asynchronous path is the one being
    /// exercised rather than a synchronous stand-in.
    public func waitForPendingBrowserRefresh() { browserRefreshGroup.wait() }

    private func refreshBrowserManifestIfNeeded() {
        reportBrowserRefreshResult()
        let instant = now()
        if let last = lastBrowserManifestRefresh,
           instant.timeIntervalSince(last) < browserManifestInterval { return }
        browserRefreshLock.lock()
        // A scan slower than the cadence must not queue up behind itself.
        guard !browserRefreshRunning else { browserRefreshLock.unlock(); return }
        browserRefreshRunning = true
        browserRefreshLock.unlock()
        lastBrowserManifestRefresh = instant
        let refresh = browserManifestRefresh
        browserRefreshGroup.enter()
        browserRefreshQueue.async { [browserRefreshLock, browserRefreshGroup] in
            let result: Result<Void, Error>
            do { try refresh(); result = .success(()) } catch { result = .failure(error) }
            browserRefreshLock.lock()
            self.pendingBrowserRefreshResult = result
            self.browserRefreshRunning = false
            browserRefreshLock.unlock()
            browserRefreshGroup.leave()
        }
    }

    /// Consume the last finished refresh on the tick thread, so the latch that keeps one failing
    /// refresh from emitting an event every poll stays single-threaded.
    private func reportBrowserRefreshResult() {
        browserRefreshLock.lock()
        let result = pendingBrowserRefreshResult
        pendingBrowserRefreshResult = nil
        browserRefreshLock.unlock()
        switch result {
        case .success:
            browserManifestFailureReported = false
        case .failure(let error):
            guard !browserManifestFailureReported else { return }
            browserManifestFailureReported = true
            sink.emit(Event(kind: "browser-manifest-error", detail: "could not refresh protected file hashes: \(error)"))
        case nil:
            break
        }
    }

    /// Root mode: every traced syscall on a path inside the folder becomes one `access` event per
    /// (tool, file, verb) per cooldown window. A `read`/`write` line carries only the fd, so the
    /// path is remembered from that thread's `open`. Records nobody can be blamed for (a process
    /// that is not a tool or a tool descendant) are counted, not reported.
    private func processAccessRecords(procs: [ProcessRecord], hits: [ToolMatcher.Hit], folders: [String]) {
        guard let source = accessSource else { return }
        if let f = source.failure, !reportedSourceFailure {
            reportedSourceFailure = true
            sink.emit(Event(kind: "attribution-lost", detail: "\(f); reads are no longer attributed (kernel verdicts and the lock still apply)"))
        }
        let records = source.drain()
        if records.isEmpty { return }
        let roots = Set(folders.flatMap { [$0, Paths.realpath($0)] })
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
                let ownerFolder = folders.first { Paths.isInside(p, folder: $0) || Paths.isInside(p, folder: Paths.realpath($0)) } ?? p
                sink.emit(Event(kind: "access", tool: who.tool.id, path: p, pid: who.pid,
                                detail: "\(who.tool.name) \(verbText) \(file)"),
                          banner: "\(who.tool.name) \(verbText) \(file) in \(shortName(ownerFolder))")
            }
        }
        if lastAccess.count > 4096 { lastAccess = lastAccess.filter { now().timeIntervalSince($0.value) < TimeInterval(config.watcher.accessCooldownSec) } }
        if fdPaths.count > 4096 { fdPaths.removeAll() }
    }

    /// One file-descriptor enumeration per process per tick: with several protected folders the
    /// same hit is classified once per folder, and `openPaths` walks every fd the process holds.
    private func openPathsThisTick(_ pid: pid_t) -> (cwd: String, open: [String]) {
        if let cached = openPathsCache[pid] { return cached }
        let paths = openPaths(pid)
        openPathsCache[pid] = paths
        return paths
    }

    private func checkAccess(_ h: ToolMatcher.Hit, folder: String) {
        // The kernel reports symlink-resolved paths (/private/tmp/...), so compare against both forms.
        let roots = Set([folder, Paths.realpath(folder)])
        let inside = { (p: String) in roots.contains { Paths.isInside(p, folder: $0) } }
        let (cwd, open) = openPathsThisTick(h.process.pid)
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
        let protected = config.folders.map { "\($0.folder) (\($0.mode.rawValue))" }.joined(separator: ", ")
        sink.emit(Event(kind: "watch-start", detail: "protecting \(protected); action=\(config.watcher.blockAction.rawValue); poll=\(config.watcher.pollIntervalMs)ms (\(config.watcher.lockedPollIntervalMs)ms while locked); \(allUsers ? "all users; " : "")attribution=\(accessSource == nil ? "off (needs root)" : "fs_usage"); ignoring pids \(ignoredPids.sorted())"))
        while !stopFlag() {
            let r = tick()
            if oneShot { break }
            // A mounted vault is polled at the fast cadence too: the window is bounded, and the
            // eject should land within one poll of the tool appearing.
            let active = r.locked || !r.offenders.isEmpty || r.vaultOpen || r.vaultStore.open > 0
            usleep(active ? lockedInterval : idleInterval)
        }
        for folder in lockedByUs.sorted() where (try? FolderLock.unlock(folder)) == true {
            sink.emit(Event(kind: "unlocked", detail: "watcher exiting; restored mode on \(folder)"))
        }
        sink.emit(Event(kind: "watch-stop", detail: "after \(ticks) ticks\(unattributed > 0 ? "; \(unattributed) folder accesses by non-tool processes were not attributed" : "")"))
    }

    private func shortName(_ p: String) -> String { (p as NSString).lastPathComponent }

    private func transitionKey(folder: String, tool: String) -> String { folder + "\u{1f}" + tool }
    private func toolID(from key: String) -> String? { key.split(separator: "\u{1f}", maxSplits: 1).last.map(String.init) }
}
