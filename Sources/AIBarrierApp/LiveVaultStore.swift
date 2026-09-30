import AppKit
import Combine
import AIBarrierKit

/// The running app's vault: `VaultPresentable` over the Kit's `VaultStore` (the same registry,
/// images and `flock` discipline the CLI and the watcher use). Every Kit call that can touch
/// hdiutil, the keychain or the process table runs off the main actor; the presented values are
/// rebuilt from one registry read and published only when they changed, so the 1 s sampler
/// costs one small JSON decode.
///
/// What is app-side here and not in the Kit: the wrong-key pause (three misses, then 30 s), the
/// "until this app quits" window (an idle-0 session this process seals when it terminates), and
/// the candidate owner key held in memory between "Generate my key" and Continue.
@MainActor
final class LiveVaultStore: VaultPresentable {
    @Published private(set) var items: [VaultEntry] = []
    @Published private(set) var ownerKey: OwnerKeyStatus?
    @Published var barrier = BarrierFacts(blockedToolCount: 0, browserBlockedFileCount: 0)
    @Published private(set) var activity: [VaultLogEntry] = []
    /// Why this store cannot be trusted to start over: its registry does not decode, or it is
    /// gone while item images or mount points remain. nil for a healthy or brand-new store.
    @Published private(set) var storeProblem: String?
    let isSampleData = false

    let store: AIBarrierKit.VaultStore
    /// "Now" for state and for the Kit's clock; the proof harness offsets it.
    let clock: () -> Date
    /// The M1–M7 side of a move: put a restored folder back under watch (`BarrierController.addFolder`).
    var addWatch: ((String) throws -> Void)?
    /// Called after a move changed the watched-folder list, so the watcher can be restarted.
    var foldersChanged: (() -> Void)?
    /// Recompute the browser manifest from the current folders (the move-out sheet's toggle).
    var refreshBrowserManifest: (() throws -> Void)?

    static let wrongKeyLimit = 3
    static let wrongKeyPause: TimeInterval = 30
    static let recentLimit = 8

    private var pendingKey: OwnerKey?
    private var untilQuit: Set<String> = [] { didSet { untilQuitGeneration &+= 1 } }
    private var untilQuitGeneration = 0
    private var wrongAttempts = 0
    private var pausedUntil: Date?
    private var quitObserver: NSObjectProtocol?

    /// `dir` is the store directory (`Paths.vaultDir` in the app); `controller` links moves to the
    /// barrier config and is nil only for a frozen preview model.
    convenience init(dir: String = Paths.vaultDir, controller: BarrierController? = nil, clock: @escaping () -> Date = Date.init) {
        self.init(store: AIBarrierKit.VaultStore(dir: dir), controller: controller, clock: clock)
    }

    /// Tests hand in a store over a fake image backend and a memory keychain.
    init(store: AIBarrierKit.VaultStore, controller: BarrierController?, clock: @escaping () -> Date) {
        self.store = store
        self.clock = clock
        store.now = clock
        if let controller {
            store.barrier = VaultBarrierLink(watchedFolder: { try controller.releasableFolder(at: $0) },
                                             removeWatch: { try controller.removeFolder(path: $0) })
            addWatch = { try controller.addFolder(path: $0, mode: .openUntilAI) }
        }
        apply(Snapshot(registry: store.registry(), problem: LiveVaultStore.problem(of: store), untilQuitGeneration: untilQuitGeneration))
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sealUntilQuitSessions() }
        }
    }

    /// The barrier config the app currently sees: offenders for `open`, the sink for banners.
    func configure(config: Config?) {
        guard let config else { store.offenders = { [] }; return }
        let dir = store.dir
        store.offenders = { AIBarrierKit.VaultStore.liveOffenders(config: config, vaultDir: dir) }
        if store.sink == nil {
            let sink = EventSink(notify: config.watcher.notify)
            sink.quiet = true
            store.sink = sink
        } else {
            store.sink?.notify = config.watcher.notify
        }
    }

    // MARK: Refresh

    /// One registry read off the main actor. When a deadline has passed (a due time-lock, an
    /// idle session) the store ticks first, so the app fires and reseals on its own even when
    /// no watcher runs; the watcher does the same under the same lock.
    func refresh() async {
        apply(await readSnapshot())
    }

    /// One registry read, stamped with the "until this app quits" set it was started under: a
    /// read that began before an open recorded its session must not un-own that session.
    struct Snapshot {
        var registry: VaultRegistry
        var problem: String?
        var untilQuitGeneration: Int
    }

    func readSnapshot() async -> Snapshot {
        let store = self.store, now = clock(), generation = untilQuitGeneration
        let (registry, problem) = await Task.detached(priority: .utility) { () -> (VaultRegistry, String?) in
            if let due = store.nextDeadline(), due <= now { _ = store.tick() }
            return (store.registry(), LiveVaultStore.problem(of: store))
        }.value
        return Snapshot(registry: registry, problem: problem, untilQuitGeneration: generation)
    }

    /// The same two tampering readings `tick` and `doctor` report, in the same words.
    nonisolated static func problem(of store: AIBarrierKit.VaultStore) -> String? {
        if store.registryCorrupt { return "\(store.registryPath) does not decode; nothing is overwritten — restore it from a backup" }
        return store.missingRegistryTampering
    }

    func apply(_ snapshot: Snapshot) {
        let registry = snapshot.registry, problem = snapshot.problem
        if snapshot.untilQuitGeneration == untilQuitGeneration {
            let owned = untilQuit.intersection(registry.items.filter { $0.session?.idleMinutes == 0 }.map(\.id))
            if owned != untilQuit { untilQuit = owned }
        }
        let now = clock()
        let trail = Array(registry.activity.reversed())
        let key = registry.ownerKey.map { OwnerKeyStatus(setAt: $0.createdAt) }
        var entries: [VaultEntry] = []
        if key != nil {
            let keyLog = trail.filter { $0.itemID == nil && $0.kind.hasPrefix("vault-key") }.prefix(LiveVaultStore.recentLimit)
            entries.append(VaultEntry(id: LiveVaultStore.ownerKeyEntryID, name: "Owner key", kind: .ownerKey, sizeBytes: 0, itemCount: nil,
                                      policy: VaultEntryPolicy(access: nil, timeLock: nil), state: .sealed, lastOpened: nil, mountPath: "",
                                      recent: keyLog.map { LiveVaultStore.log($0, withItem: false) }))
        }
        entries += registry.items.map { entry($0, now: now, trail: trail) }
        let whole = trail.prefix(200).map { LiveVaultStore.log($0, withItem: true) }
        if entries != items { items = entries }
        if key != ownerKey { ownerKey = key }
        if whole != activity { activity = whole }
        if problem != storeProblem { storeProblem = problem }
    }

    static let ownerKeyEntryID = "owner-key"

    private func entry(_ item: VaultItem, now: Date, trail: [VaultActivity]) -> VaultEntry {
        let lock = item.policy.timeLock.map {
            VaultEntryTimeLock(opensAt: $0.opensAt, openedAt: $0.firedAt ?? (now >= $0.opensAt ? $0.opensAt : nil),
                               requireOwnerKeyAfter: item.policy.ownerOnly != nil, sealedAt: $0.setAt)
        }
        let policy = VaultEntryPolicy(access: item.policy.ownerOnly.map(LiveVaultStore.mode), timeLock: lock,
                                      idleMinutes: item.session?.idleMinutes ?? AIBarrierKit.VaultStore.defaultIdleMinutes)
        let state: VaultEntryState
        switch item.state(at: now) {
        case .sealed: state = .sealed
        case .open(let mode, let resealsAt): state = .open(mode: LiveVaultStore.mode(mode), resealsAt: resealsAt)
        case .timeLocked(let opensAt): state = .timeLocked(opensAt: opensAt)
        case .refused(let reason): state = .refused(reason: reason)
        }
        let recent = trail.filter { $0.itemID == item.id }.prefix(LiveVaultStore.recentLimit).map { LiveVaultStore.log($0, withItem: false) }
        return VaultEntry(id: item.id, name: item.name, kind: item.kind == .folder ? .folder : .file, sizeBytes: item.bytes,
                          itemCount: item.kind == .folder ? item.entries : nil, policy: policy, state: state, lastOpened: item.lastOpenedAt,
                          mountPath: PathDisplay.abbreviate(item.session?.mountpoint ?? store.openDir + "/" + item.name),
                          originalPath: item.originalPath, recent: recent, sealsWhenAppQuits: untilQuit.contains(item.id))
    }

    static func mode(_ access: VaultAccess) -> VaultAccessMode { access == .edit ? .edit : .view }
    static func access(_ mode: VaultAccessMode) -> VaultAccess { mode == .edit ? .edit : .view }

    /// The registry's trail as the inspector's "Recent" and the Activity screen read it: a bold
    /// verb, the rest of the sentence, red when something was refused or went wrong.
    static func log(_ a: VaultActivity, withItem: Bool) -> VaultLogEntry {
        var title: String, detail = a.detail, alert = false
        let clauses = a.detail.components(separatedBy: "; ")
        switch a.kind {
        case "vault-opened":
            title = a.detail.contains("for editing") ? "Opened for editing" : "Opened read-only"
            detail = a.detail.contains("(owner key)") ? "with the owner key" : "without a key"
            if a.detail.contains("until sealed") { detail += " · until sealed" }
            else if let match = a.detail.range(of: #"\((\d+) min\)"#, options: .regularExpression) {
                detail += " · reseals after \(a.detail[match].filter(\.isNumber)) min idle"
            }
        case "vault-sealed":
            if a.detail.hasPrefix("idle for") {
                title = "Resealed"; detail = "after \(a.detail.filter(\.isNumber)) min idle"
            } else if a.detail.hasPrefix("this app quit") {
                title = "Resealed"; detail = "when the app quit"
            } else if a.detail.hasPrefix("sealed on request") {
                title = "Sealed"; detail = a.detail.contains("everything") ? "by you · Seal everything" : "by you"
            } else {
                title = "Sealed"
            }
        case "vault-ejected": title = "Ejected"; alert = true
        case "vault-open-refused": title = "Refused"; alert = true
        case "vault-timelock-set":
            title = "Time-locked"
            detail = clauses[0] + (clauses.contains { $0.contains("required again after") } ? " · owner key required after" : "")
        case "vault-timelock-opened":
            title = "Opened automatically"
            detail = "nobody was asked" + (clauses.dropFirst().first.map { " · " + $0 } ?? "")
        case "vault-extended": title = "Extended"
        case "vault-moved-in":
            title = "Moved in"
            if let arrow = a.detail.range(of: " → vault (") {
                let source = PathDisplay.abbreviate(String(a.detail[..<arrow.lowerBound]))
                let rest = a.detail[arrow.upperBound...]
                let policy = rest.prefix { $0 != ")" }
                detail = "from \(source) · \(policy)"
                if let verified = clauses.last, verified.hasPrefix("copy verified") { detail += " · " + verified.dropFirst("copy verified, ".count) + " verified" }
            }
        case "vault-moved-out":
            title = "Moved out"
            if let arrow = a.detail.range(of: "vault → ") {
                let target = clauses[0][arrow.upperBound...]
                let kept = target.contains("(barrier watch kept on)")
                detail = "to " + PathDisplay.abbreviate(String(target.replacingOccurrences(of: " (barrier watch kept on)", with: ""))) + (kept ? " · barrier watch kept on" : "")
            }
        case "vault-watch-removed": title = "Left the watched folders"
        case "vault-original-remains": title = "Original remains"; alert = true
        case "vault-key-created": title = "Owner key created"; detail = "shown once, never stored"
        case "vault-key-refused": title = "Owner key refused"; alert = true
        case "vault-key-repaired": title = "Keychain repaired"
        case "vault-rewrapped": title = "Rewrapped"
        case "error": title = "Error"; alert = true
        default: title = a.kind.replacingOccurrences(of: "vault-", with: "").replacingOccurrences(of: "-", with: " ").capitalized
        }
        if withItem, let name = a.itemName { title = "\(name) · \(title)" }
        return VaultLogEntry(id: UUID(uuidString: a.id) ?? UUID(), time: a.at, title: title, detail: detail, isAlert: alert)
    }

    // MARK: Owner key

    func generateOwnerKey() async throws -> String {
        let store = self.store
        try await offMain { if let problem = LiveVaultStore.problem(of: store) { throw BarrierError.message(problem) } }
        let key = OwnerKey.generate()
        pendingKey = key
        return key.characters
    }

    func commitOwnerKey() async throws {
        guard let key = pendingKey else { throw VaultUIError.noKeyGenerated }
        let store = self.store
        try await offMain {
            if let problem = LiveVaultStore.problem(of: store) { throw BarrierError.message(problem) }
            try store.createOwnerKey(using: key)
        }
        pendingKey = nil
        await refresh()
    }

    func revealOwnerKey(_ typed: String) async throws -> String {
        let key = try await checkedKey(typed)
        return try presented { try store.show(key) }
    }

    /// Parse and verify a typed key, counting misses: after three the store refuses for 30 s
    /// whatever is typed, so nothing driving the UI can grind through the alphabet. A miss is
    /// recorded in the vault's trail by the Kit (`vault-key-refused`).
    private func checkedKey(_ typed: String) async throws -> OwnerKey {
        let now = clock()
        if let until = pausedUntil, now < until { throw VaultUIError.paused(seconds: Int(until.timeIntervalSince(now).rounded(.up))) }
        pausedUntil = nil
        guard let key = OwnerKey(typed), (try? store.unlock(key)) != nil else {
            await refresh()   // the Kit recorded the refusal; show it
            wrongAttempts += 1
            if wrongAttempts >= LiveVaultStore.wrongKeyLimit {
                wrongAttempts = 0
                pausedUntil = now.addingTimeInterval(LiveVaultStore.wrongKeyPause)
                throw VaultUIError.paused(seconds: Int(LiveVaultStore.wrongKeyPause))
            }
            throw VaultUIError.wrongKey(attemptsLeft: LiveVaultStore.wrongKeyLimit - wrongAttempts)
        }
        wrongAttempts = 0
        return key
    }

    // MARK: Items

    private func kitItem(_ id: VaultEntry.ID) throws -> VaultItem {
        guard id != LiveVaultStore.ownerKeyEntryID else { throw VaultUIError.ownerKeyIsNotAnItem }
        return try presented { try store.item(id) }
    }

    /// The Kit throws `BarrierError`, whose sentence lives in `description`, not
    /// `localizedDescription`; the views show the latter.
    private func presented<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch let error as BarrierError { throw VaultUIError.failed("\(error)") }
    }

    func moveIn(sourcePath: String, policy: VaultEntryPolicy) async throws {
        let now = clock()
        let kitPolicy = VaultPolicy(ownerOnly: policy.access.map(LiveVaultStore.access),
                                    timeLock: policy.timeLock.map { VaultTimeLock(opensAt: $0.opensAt, setAt: now) })
        let store = self.store
        let item = try await offMain { try store.moveIn(path: sourcePath, policy: kitPolicy) }
        if item.wasWatched { foldersChanged?() }
        await refresh()
    }

    func moveOut(id: VaultEntry.ID, destinationPath: String, keepBarrier: Bool,
                 removeFromBrowserManifest: Bool, ownerKey typed: String) async throws {
        let item = try kitItem(id)
        let key = try await checkedKey(typed)
        let store = self.store, addWatch = self.addWatch
        // The item keeps its own name under the chosen destination folder.
        let destination = (destinationPath as NSString).appendingPathComponent(item.name)
        let result = try await offMain { try store.moveOut(item, key: key, to: destination, keepBarrierWatch: keepBarrier, addWatch: addWatch) }
        if result.watched { foldersChanged?() }
        // The browser manifest is derived from the watched folders: recomputing it now drops the
        // hashes of a folder that left the watch list; leaving it alone keeps them blocked until
        // the watcher's next refresh.
        if removeFromBrowserManifest, let refresh = refreshBrowserManifest { try? refresh() }
        await refresh()
    }

    func open(id: VaultEntry.ID, mode: VaultAccessMode, window: OpenWindow, ownerKey typed: String) async throws {
        let item = try kitItem(id)
        let key: OwnerKey? = item.requiresOwnerKey ? try await checkedKey(typed) : nil
        let store = self.store, access = LiveVaultStore.access(mode)
        _ = try await offMain { try store.open(item, mode: access, idleMinutes: window.rawValue, key: key) }
        if window == .untilQuit { untilQuit.insert(id) } else { untilQuit.remove(id) }
        await refresh()
    }

    func seal(id: VaultEntry.ID) async throws {
        let item = try kitItem(id)
        let store = self.store
        try await offMain { try store.seal(item) }
        untilQuit.remove(id)
        await refresh()
    }

    func sealEverything() async throws {
        let store = self.store
        _ = await Task.detached(priority: .userInitiated) { store.sealAll(reason: "sealed on request (everything)") }.value
        untilQuit.removeAll()
        await refresh()
    }

    /// Sessions opened "until this app quits" have no idle window; this process is what ends them.
    func sealUntilQuitSessions() {
        for id in untilQuit {
            if let item = try? store.item(id) { try? store.seal(item, reason: "this app quit; resealed") }
        }
        untilQuit.removeAll()
    }

    func extend(id: VaultEntry.ID, minutes: Int) async throws {
        let item = try kitItem(id)
        let store = self.store
        try await offMain { try store.extend(item, minutes: minutes) }
        await refresh()
    }

    func createTimeLock(id: VaultEntry.ID, opensAt: Date, requireOwnerKeyAfter: Bool, ownerKey typed: String?) async throws {
        let item = try kitItem(id)
        let dropping = !requireOwnerKeyAfter && item.policy.ownerOnly != nil
        let key: OwnerKey? = dropping ? try await checkedKey(typed ?? "") : nil
        let store = self.store
        try await offMain { try store.timeLock(item, until: opensAt, requireOwnerKeyAfter: requireOwnerKeyAfter, access: .view, key: key) }
        await refresh()
    }

    private func offMain<T>(_ work: @escaping () throws -> T) async throws -> T {
        do { return try await Task.detached(priority: .userInitiated) { try work() }.value }
        catch let error as BarrierError { throw VaultUIError.failed("\(error)") }
    }
}
