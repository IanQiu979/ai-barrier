import Foundation
import CryptoKit
import Security

// MARK: - Model

public enum VaultItemKind: String, Codable { case file, folder }

/// How far an owner-only item may be opened, and the mode a session was opened in.
public enum VaultAccess: String, Codable, CaseIterable {
    /// Read-only attach: no edit, no exfil-by-edit.
    case view
    /// Read-write for the session; auto-reseals on close or idle.
    case edit
}

/// A fire date in the item's metadata. While `opensAt` is in the future nothing opens the item,
/// not even the owner key (one-way door). `firedAt` is bookkeeping: who noticed the date pass
/// first (daemon, watcher, app or CLI) records the automatic opening exactly once.
public struct VaultTimeLock: Codable, Equatable {
    public var opensAt: Date
    public var setAt: Date
    public var firedAt: Date?
    public init(opensAt: Date, setAt: Date, firedAt: Date? = nil) { self.opensAt = opensAt; self.setAt = setAt; self.firedAt = firedAt }
}

/// The access policy of one item. Both halves may be set at once ("not even me until the date").
/// An item with neither would be openable by anything running as the user, so `moveIn` refuses it.
public struct VaultPolicy: Codable, Equatable {
    /// Only the human with the owner key opens it, and at most this far.
    public var ownerOnly: VaultAccess?
    public var timeLock: VaultTimeLock?
    public init(ownerOnly: VaultAccess? = nil, timeLock: VaultTimeLock? = nil) { self.ownerOnly = ownerOnly; self.timeLock = timeLock }

    public var isEmpty: Bool { ownerOnly == nil && timeLock == nil }

    /// "Owner-only · Edit", "Owner-only + Time-lock", "Time-lock" — the policy column of the list.
    public var summary: String {
        var parts: [String] = []
        if let a = ownerOnly { parts.append("Owner-only · \(a == .edit ? "Edit" : "View")") }
        if timeLock != nil { parts.append("Time-lock") }
        return parts.joined(separator: " + ")
    }
}

public struct VaultOpenSession: Codable, Equatable {
    public var id: String
    public var mode: VaultAccess
    public var mountpoint: String
    public var openedAt: Date
    /// 0 = until sealed by hand.
    public var idleMinutes: Int
    public var lastActivityAt: Date

    public init(id: String = UUID().uuidString, mode: VaultAccess, mountpoint: String, openedAt: Date, idleMinutes: Int, lastActivityAt: Date) {
        self.id = id; self.mode = mode; self.mountpoint = mountpoint; self.openedAt = openedAt; self.idleMinutes = idleMinutes; self.lastActivityAt = lastActivityAt
    }
    /// nil = until sealed by hand.
    public var resealsAt: Date? { idleMinutes > 0 ? lastActivityAt.addingTimeInterval(TimeInterval(idleMinutes * 60)) : nil }
    public func idle(at now: Date) -> Bool { resealsAt.map { now >= $0 } ?? false }
}

public struct VaultRefusal: Codable, Equatable {
    public var at: Date
    public var reason: String
    public init(at: Date, reason: String) { self.at = at; self.reason = reason }
}

public enum VaultItemState: Equatable {
    case sealed
    case open(mode: VaultAccess, resealsAt: Date?)
    case timeLocked(opensAt: Date)
    case refused(reason: String)

    public var label: String {
        switch self {
        case .sealed: return "Sealed"
        case .open(let mode, _): return mode == .edit ? "Open · editing" : "Open · read-only"
        case .timeLocked: return "Time-locked"
        case .refused: return "Refused"
        }
    }
}

public struct VaultItem: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var kind: VaultItemKind
    /// Where it came from and where `move out` restores it by default.
    public var originalPath: String
    /// The encrypted sparse bundle, absolute.
    public var image: String
    public var createdAt: Date
    public var policy: VaultPolicy
    public var session: VaultOpenSession?
    /// Set when an open was refused or the watcher ejected the item; cleared by the next
    /// successful owner action. Shown as the red light.
    public var refusal: VaultRefusal?
    public var entries: Int
    public var bytes: Int64
    public var lastOpenedAt: Date?
    /// True when `originalPath` was one of the M1–M7 watched folders at move-in: its config entry
    /// left with it, and `moveOut` (with `keepBarrierWatch`) puts the watch back.
    public var wasWatched: Bool

    public init(id: String = UUID().uuidString, name: String, kind: VaultItemKind, originalPath: String, image: String, createdAt: Date,
                policy: VaultPolicy, session: VaultOpenSession? = nil, refusal: VaultRefusal? = nil, entries: Int = 0, bytes: Int64 = 0,
                lastOpenedAt: Date? = nil, wasWatched: Bool = false) {
        self.id = id; self.name = name; self.kind = kind; self.originalPath = originalPath; self.image = image; self.createdAt = createdAt
        self.policy = policy; self.session = session; self.refusal = refusal; self.entries = entries; self.bytes = bytes
        self.lastOpenedAt = lastOpenedAt; self.wasWatched = wasWatched
    }

    enum CodingKeys: String, CodingKey { case id, name, kind, originalPath, image, createdAt, policy, session, refusal, entries, bytes, lastOpenedAt, wasWatched }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(VaultItemKind.self, forKey: .kind)
        originalPath = try c.decode(String.self, forKey: .originalPath)
        image = try c.decode(String.self, forKey: .image)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        policy = try c.decode(VaultPolicy.self, forKey: .policy)
        session = try c.decodeIfPresent(VaultOpenSession.self, forKey: .session)
        refusal = try c.decodeIfPresent(VaultRefusal.self, forKey: .refusal)
        entries = try c.decodeIfPresent(Int.self, forKey: .entries) ?? 0
        bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
        lastOpenedAt = try c.decodeIfPresent(Date.self, forKey: .lastOpenedAt)
        wasWatched = try c.decodeIfPresent(Bool.self, forKey: .wasWatched) ?? false
    }

    public func isTimeLocked(at now: Date) -> Bool { policy.timeLock.map { now < $0.opensAt } ?? false }

    /// Effective state. The clock wins over everything (a time-locked item cannot be open); an
    /// open session wins over a stale refusal.
    public func state(at now: Date) -> VaultItemState {
        if let tl = policy.timeLock, now < tl.opensAt { return .timeLocked(opensAt: tl.opensAt) }
        if let s = session { return .open(mode: s.mode, resealsAt: s.resealsAt) }
        if let r = refusal { return .refused(reason: r.reason) }
        return .sealed
    }

    /// Whether opening needs the owner key right now: always for owner-only; a time-lock-only item
    /// needs nobody once its date has passed.
    public var requiresOwnerKey: Bool { policy.ownerOnly != nil }
}

public struct VaultActivity: Codable, Equatable, Identifiable {
    public var id: String
    public var at: Date
    public var itemID: String?
    public var itemName: String?
    public var kind: String
    public var detail: String
    public init(id: String = UUID().uuidString, at: Date, itemID: String?, itemName: String?, kind: String, detail: String) {
        self.id = id; self.at = at; self.itemID = itemID; self.itemName = itemName; self.kind = kind; self.detail = detail
    }
}

/// Per-item wrapped passwords. `ownerWrapped` always exists (the owner key can open everything and
/// is how `move out` and `rewrap` get the password). `storeSealed` exists only for items whose
/// policy has no owner-only half: a time-lock-only item must open without a human once its date
/// passes, so its password is also sealed under the store secret from the keychain.
public struct VaultItemSecrets: Codable, Equatable {
    public var ownerWrapped: WrappedSecret
    public var storeSealed: Data?
    public init(ownerWrapped: WrappedSecret, storeSealed: Data?) { self.ownerWrapped = ownerWrapped; self.storeSealed = storeSealed }
}

/// `registry.json`: metadata plus wrapped (ciphertext) material only. Without the owner key or the
/// keychain's store secret nothing in this file opens anything, which is why it may live next to
/// the images — and why the whole directory is still barrier-protected: an agent reading it learns
/// item names and dates, and that is already more than it should.
public struct VaultRegistry: Codable, Equatable {
    public var version: Int
    public var ownerKey: OwnerKeyRecord?
    /// The keychain's store secret, wrapped to the owner key, so a lost keychain item is
    /// repairable by the human (`vault key repair`).
    public var storeSecretWrapped: WrappedSecret?
    public var items: [VaultItem]
    public var secrets: [String: VaultItemSecrets]
    public var activity: [VaultActivity]

    public static let currentVersion = 1
    public static let activityCap = 500

    public init() { version = VaultRegistry.currentVersion; items = []; secrets = [:]; activity = [] }

    enum CodingKeys: String, CodingKey { case version, ownerKey, storeSecretWrapped, items, secrets, activity }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        ownerKey = try c.decodeIfPresent(OwnerKeyRecord.self, forKey: .ownerKey)
        storeSecretWrapped = try c.decodeIfPresent(WrappedSecret.self, forKey: .storeSecretWrapped)
        items = try c.decodeIfPresent([VaultItem].self, forKey: .items) ?? []
        secrets = try c.decodeIfPresent([String: VaultItemSecrets].self, forKey: .secrets) ?? [:]
        activity = try c.decodeIfPresent([VaultActivity].self, forKey: .activity) ?? []
    }
}

// MARK: - Injectable edges

/// The one keychain item the store owns: 32 random bytes, app-only access. Tests use the memory
/// shim; nothing under test ever touches the login keychain.
public protocol VaultKeychain {
    func readStoreSecret() throws -> Data?
    func writeStoreSecret(_ secret: Data) throws
    func deleteStoreSecret() throws
}

public final class MemoryKeychain: VaultKeychain {
    public var secret: Data?
    public var failReads = false
    public init(secret: Data? = nil) { self.secret = secret }
    public func readStoreSecret() throws -> Data? {
        if failReads { throw BarrierError.message("keychain unavailable (test)") }
        return secret
    }
    public func writeStoreSecret(_ s: Data) throws { secret = s }
    public func deleteStoreSecret() throws { secret = nil }
}

/// A generic-password item in the login keychain (`kSecClassGenericPassword`). This works from an
/// ad-hoc-signed binary; the data-protection keychain and any `SecAccessControl` would not
/// (docs/FINDINGS.md §15). The account name carries a digest of the store directory so a scratch
/// `AI_BARRIER_HOME` never reads the live secret. Each distinct binary (the Homebrew CLI, the
/// app's bundled copy) is a separate keychain client, so macOS may ask once per binary.
public struct SystemKeychain: VaultKeychain {
    public static let service = "dev.ai-barrier.vault"
    public let account: String

    public init(storeDir: String) {
        let digest = SHA256.hash(data: Data(Paths.realpath(storeDir).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        account = "store-secret-\(digest)"
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: SystemKeychain.service, kSecAttrAccount as String: account]
    }

    public func readStoreSecret() throws -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return nil }
        guard st == errSecSuccess else { throw BarrierError.message("keychain read failed (\(st)): \(SecCopyErrorMessageString(st, nil).map { String($0) } ?? "?")") }
        return out as? Data
    }

    public func writeStoreSecret(_ secret: Data) throws {
        var add = query
        add[kSecValueData as String] = secret
        add[kSecAttrLabel as String] = "AI Barrier vault store secret"
        var st = SecItemAdd(add as CFDictionary, nil)
        if st == errSecDuplicateItem {
            st = SecItemUpdate(query as CFDictionary, [kSecValueData as String: secret] as CFDictionary)
        }
        guard st == errSecSuccess else { throw BarrierError.message("keychain write failed (\(st)): \(SecCopyErrorMessageString(st, nil).map { String($0) } ?? "?")") }
    }

    public func deleteStoreSecret() throws {
        let st = SecItemDelete(query as CFDictionary)
        guard st == errSecSuccess || st == errSecItemNotFound else { throw BarrierError.message("keychain delete failed (\(st))") }
    }
}

#if DEBUG
/// Scratch runs only (`AI_BARRIER_VAULT_KEYCHAIN_FILE=<path>`): the store secret in a mode-600
/// file instead of the login keychain, so an acceptance script or a demo against a scratch
/// `AI_BARRIER_HOME` never adds an item to the captain's keychain or prompts. Never the default.
/// Debug builds only: a release binary does not know the variable, so the store secret of a
/// shipped build is always the login keychain item (`scripts/check-proof-hooks.sh`, FINDINGS §21.2).
public struct FileKeychain: VaultKeychain {
    public let path: String
    public init(path: String) { self.path = path }
    public static var fromEnvironment: FileKeychain? {
        guard let p = ProcessInfo.processInfo.environment["AI_BARRIER_VAULT_KEYCHAIN_FILE"], !p.isEmpty else { return nil }
        return FileKeychain(path: Paths.expand(p))
    }
    public func readStoreSecret() throws -> Data? { FileManager.default.contents(atPath: path) }
    public func writeStoreSecret(_ secret: Data) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try secret.write(to: URL(fileURLWithPath: path), options: .atomic)
        chmod(path, 0o600)
    }
    public func deleteStoreSecret() throws { try? FileManager.default.removeItem(atPath: path) }
}
#endif

/// Image lifecycle, so the many policy/state tests need no hdiutil while a few integration tests
/// prove the real thing.
public struct VaultImageBackend {
    public var create: (_ image: String, _ volumeName: String, _ sizeMB: Int, _ password: String) throws -> Void
    public var attach: (_ image: String, _ mountpoint: String, _ password: String, _ readOnly: Bool) throws -> Void
    public var detach: (_ mountpoint: String, _ force: Bool) throws -> Void
    public var isMounted: (_ mountpoint: String) -> Bool
    public var copyAndVerify: (_ source: String, _ dest: String) throws -> Int
    public var newestModification: (_ mountpoint: String) -> Date?

    public init(create: @escaping (String, String, Int, String) throws -> Void,
                attach: @escaping (String, String, String, Bool) throws -> Void,
                detach: @escaping (String, Bool) throws -> Void,
                isMounted: @escaping (String) -> Bool,
                copyAndVerify: @escaping (String, String) throws -> Int,
                newestModification: @escaping (String) -> Date?) {
        self.create = create; self.attach = attach; self.detach = detach; self.isMounted = isMounted
        self.copyAndVerify = copyAndVerify; self.newestModification = newestModification
    }

    public static let live = VaultImageBackend(
        create: { try Vault.create(image: $0, volumeName: $1, sizeMB: $2, password: $3) },
        attach: { try Vault.attach(image: $0, mountpoint: $1, password: $2, readOnly: $3) },
        detach: { try Vault.detach(mountpoint: $0, force: $1) },
        isMounted: { Vault.isMounted($0) },
        copyAndVerify: { try Vault.copyAndVerify(from: $0, to: $1) },
        newestModification: { Vault.newestModification(under: $0) })
}

/// The M1–M7 barrier's side of a move: `moveIn` mirrors `moveOut`'s `addWatch`. `watchedFolder`
/// answers with the config entry for a path (literal or symlink-resolved) or nil, and throws when
/// the entry exists but cannot be released (the only protected folder); `removeWatch` drops the
/// entry and saves the config. The CLI/app pass `BarrierController`; tests inject closures.
public struct VaultBarrierLink {
    public var watchedFolder: (String) throws -> ProtectedFolder?
    public var removeWatch: (String) throws -> Void
    public init(watchedFolder: @escaping (String) throws -> ProtectedFolder?, removeWatch: @escaping (String) throws -> Void) {
        self.watchedFolder = watchedFolder; self.removeWatch = removeWatch
    }
}

// MARK: - Store

/// The M8 vault: one encrypted image per item, an owner key instead of Touch ID, per-item policy
/// (owner-only view/edit, time-lock, stacked), open/seal with an idle window, move in/out, and the
/// activity trail. Everything the daemon, the CLI and the app do goes through here, serialized
/// with the same `flock` discipline as the other shared state files.
public final class VaultStore {
    public let dir: String
    public var keychain: VaultKeychain
    public var images: VaultImageBackend
    public var now: () -> Date = Date.init
    /// Optional global event log / banners; the registry keeps its own activity trail regardless.
    public var sink: EventSink?
    /// Tools running outside the barrier that could read the open item the moment it mounts; an
    /// open is refused while any exist. Injected from the CLI/app with `VaultStore.liveOffenders`.
    public var offenders: () -> [String] = { [] }
    /// The barrier config, when there is one, so a watched folder's entry leaves with it.
    public var barrier: VaultBarrierLink?
    /// Sparse ceiling for new item images; sparse bundles allocate on use.
    public var imageSizeMB = Vault.defaultSizeMB
    /// Random source for the owner key and the store secret; injectable for deterministic tests only.
    public var random: (Int) -> [UInt8] = OwnerKey.secureRandom

    public static let defaultIdleMinutes = 15

    public var registryPath: String { dir + "/registry.json" }
    var lockPath: String { dir + "/registry.lock" }
    public var itemsDir: String { dir + "/items" }
    public var openDir: String { dir + "/open" }
    /// Where `moveIn` builds and verifies a new image before it is registered. `items/` only ever
    /// holds registered images, so an entry the registry does not name there is tampering, never
    /// a move-in in progress.
    public var stagingDir: String { dir + "/staging" }

    public init(dir: String = Paths.vaultDir, keychain: VaultKeychain? = nil, images: VaultImageBackend = .live) {
        self.dir = dir
        #if DEBUG
        self.keychain = keychain ?? FileKeychain.fromEnvironment ?? SystemKeychain(storeDir: dir)
        #else
        self.keychain = keychain ?? SystemKeychain(storeDir: dir)
        #endif
        self.images = images
    }

    /// The store whose directory exists, or nil when nothing has ever been set up. The registry
    /// is deliberately not the test: a store with a deleted or undecodable `registry.json` still
    /// has images and possibly mounted volumes under `open/`, and the watcher must keep
    /// sealing those and reporting the tampering rather than treating the store as absent.
    public static func liveIfPresent(dir: String = Paths.vaultDir, keychain: VaultKeychain? = nil, images: VaultImageBackend = .live) -> VaultStore? {
        storeExists(dir: dir) ? VaultStore(dir: dir, keychain: keychain, images: images) : nil
    }

    /// The one definition of "a vault store exists" shared by the watcher, `Config.validate`,
    /// the launchd park decision and `doctor`: its registry exists, or images / mount points
    /// remain under it with the registry gone (which is tampering to guard, not absence).
    public static func storeExists(dir: String = Paths.vaultDir) -> Bool {
        Paths.exists(dir + "/registry.json") || !leftovers(dir: dir).isEmpty
    }

    /// Entries under `items/` and `open/` (absolute paths), which the registry should account for.
    static func leftovers(dir: String) -> [String] {
        [dir + "/items", dir + "/open"].flatMap { d in
            ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter { $0 != ".DS_Store" }.sorted().map { d + "/" + $0 }
        }
    }

    /// The tampering line for a registry that is gone while the store is not empty; nil otherwise.
    public var missingRegistryTampering: String? {
        guard !exists else { return nil }
        let left = VaultStore.leftovers(dir: dir)
        guard !left.isEmpty else { return nil }
        return "\(registryPath) is missing but the store is not empty (\(left.count) entr\(left.count == 1 ? "y" : "ies") under \(dir): \(left.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))); restore it from a backup"
    }

    public var exists: Bool { Paths.exists(registryPath) }

    // MARK: Registry I/O

    public func registry() -> VaultRegistry {
        guard let data = FileManager.default.contents(atPath: registryPath) else { return VaultRegistry() }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(VaultRegistry.self, from: data)) ?? VaultRegistry()
    }

    /// True when a registry file exists but does not decode: tampering or corruption, which
    /// `tick` and `doctor` report rather than silently starting over.
    public var registryCorrupt: Bool {
        guard let data = FileManager.default.contents(atPath: registryPath) else { return false }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(VaultRegistry.self, from: data)) == nil
    }

    func write(_ r: VaultRegistry) throws {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        chmod(dir, 0o700)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(r).write(to: URL(fileURLWithPath: registryPath), options: .atomic)
        chmod(registryPath, 0o600)
    }

    /// Every mutation: read, mutate, write under the file lock (re-entrant per thread).
    @discardableResult
    func mutate<T>(_ body: (inout VaultRegistry) throws -> T) throws -> T {
        try StateLock.withFileLock(lockPath) {
            if registryCorrupt { throw BarrierError.message("\(registryPath) does not decode; refusing to overwrite it (restore it from a backup or move it aside)") }
            var r = registry()
            let out = try body(&r)
            try write(r)
            return out
        }
    }

    // MARK: Activity

    func record(_ r: inout VaultRegistry, item: VaultItem?, kind: String, detail: String, banner: String? = nil) {
        let at = now()
        r.activity.append(VaultActivity(at: at, itemID: item?.id, itemName: item?.name, kind: kind, detail: detail))
        if r.activity.count > VaultRegistry.activityCap { r.activity.removeFirst(r.activity.count - VaultRegistry.activityCap) }
        sink?.emit(Event(kind: kind, path: item?.name, detail: detail), banner: banner)
    }

    /// Newest first; `item` filters to one item.
    public func activity(limit: Int = 100, item: String? = nil) -> [VaultActivity] {
        let all = registry().activity.filter { item == nil || $0.itemID == item }
        return Array(all.suffix(limit).reversed())
    }

    /// The terminal guard's trail: a catalogued AI tool in the CLI's ancestry asked for a
    /// guarded verb and was refused (`CallerLineage`). Recorded only when a registry exists and
    /// decodes; nothing is created for a store that does not exist, and the refusal itself never
    /// depends on the record landing.
    ///
    /// The same refusal repeated within a minute is one record: the trail is capped, and an
    /// agent retrying in a loop must not push a tampering line out of it (the event log keeps
    /// every attempt regardless).
    public func recordCallerRefusal(hit: ToolMatcher.Hit, verb: String) {
        guard exists else { return }
        let detail = CallerLineage.refusalMessage(hit: hit, verb: verb)
        let at = now()
        try? mutate { r in
            if let last = r.activity.last(where: { $0.kind == "vault-refused" }), last.detail == detail, at.timeIntervalSince(last.at) < 60 { return }
            record(&r, item: nil, kind: "vault-refused", detail: detail,
                   banner: "\(hit.tool.name) tried `ai-barrier vault \(verb)` — refused")
        }
    }

    /// The agent's trail for tampering `tick` found (a missing image, an unregistered entry):
    /// one `vault-tamper` event with a banner per line, recorded in the registry's activity when
    /// it still decodes and through the event log alone when it is corrupt or missing, since
    /// that registry is never overwritten.
    public func reportTampering(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        let banner = { (line: String) in "Vault store tampering: \(line)" }
        if exists && !registryCorrupt {
            let recorded: Bool? = try? mutate { r in
                for line in lines { record(&r, item: nil, kind: "vault-tamper", detail: line, banner: banner(line)) }
                return true
            }
            if recorded == true { return }
        }
        for line in lines { sink?.emit(Event(kind: "vault-tamper", detail: line), banner: banner(line)) }
    }

    // MARK: Owner key

    public var ownerKeyRecord: OwnerKeyRecord? { registry().ownerKey }
    public var hasOwnerKey: Bool { ownerKeyRecord != nil }

    /// First run: generate the owner key and the keychain store secret. The key is returned once
    /// and never stored; refuses if one already exists (there is no "regenerate" — that would
    /// orphan every wrapped password).
    public func createOwnerKey() throws -> OwnerKey {
        let key = OwnerKey.generate(random: random)
        try createOwnerKey(using: key)
        return key
    }

    /// Register `key` (generated by the caller with `OwnerKey.generate`) as the owner key. The
    /// app's first-run screen needs this split: it shows a candidate and persists nothing until
    /// the human has acknowledged writing it down, so a quit before Continue leaves no key behind.
    /// Same refusal as `createOwnerKey()` when a key already exists.
    public func createOwnerKey(using key: OwnerKey) throws {
        try mutate { r in
            guard r.ownerKey == nil else { throw BarrierError.message("an owner key already exists (created \(r.ownerKey!.createdAt)); it cannot be regenerated") }
            let rec = OwnerKeyRecord.make(for: key, now: now(), random: random)
            let secret = Data(random(32))
            try keychain.writeStoreSecret(secret)
            r.ownerKey = rec
            r.storeSecretWrapped = try VaultKey.wrap(secret: secret, toOwner: rec.publicKey)
            record(&r, item: nil, kind: "vault-key-created", detail: "owner key created; shown once, never stored")
        }
    }

    /// The owner key, created now if there is none. `created` tells the caller to show it once.
    public func ensureOwnerKey() throws -> (key: OwnerKey?, created: Bool) {
        if hasOwnerKey { return (nil, false) }
        return (try createOwnerKey(), true)
    }

    public func verify(_ key: OwnerKey) -> Bool { ownerKeyRecord?.matches(key) ?? false }

    /// Verify the typed key; the returned unlock carries the private half for one operation.
    public func unlock(_ key: OwnerKey) throws -> OwnerUnlock {
        guard let rec = ownerKeyRecord else { throw BarrierError.message("no owner key exists yet; `ai-barrier vault key create`") }
        guard rec.matches(key) else {
            try? mutate { r in self.record(&r, item: nil, kind: "vault-key-refused", detail: "an owner key was typed that does not match") }
            throw BarrierError.message("that is not the owner key")
        }
        return OwnerUnlock(privateKey: key.privateKey(salt: rec.salt), key: key)
    }

    /// "Show owner key" in Settings: typing it is the price of seeing it, otherwise anything
    /// driving the UI could read it.
    public func show(_ key: OwnerKey) throws -> String { try unlock(key).key.formatted }

    /// The store secret from the keychain, or a clear error naming the repair.
    func storeSecret() throws -> Data {
        guard let s = try keychain.readStoreSecret() else {
            throw BarrierError.message("the vault's keychain item is missing; `ai-barrier vault key repair` restores it with the owner key")
        }
        return s
    }

    /// Re-create the keychain item from its owner-wrapped copy in the registry.
    public func repairStoreSecret(key: OwnerKey) throws {
        let unlock = try self.unlock(key)
        let r = registry()
        guard let wrapped = r.storeSecretWrapped else { throw BarrierError.message("the registry has no wrapped store secret") }
        try keychain.writeStoreSecret(try VaultKey.unwrap(wrapped, with: unlock))
        try mutate { r in record(&r, item: nil, kind: "vault-key-repaired", detail: "keychain store secret restored from the registry") }
    }

    // MARK: Items

    public func items() -> [VaultItem] { registry().items }

    /// By id, or by a unique name.
    public func item(_ ref: String) throws -> VaultItem {
        let all = items()
        if let byID = all.first(where: { $0.id == ref }) { return byID }
        let byName = all.filter { $0.name == ref }
        guard byName.count == 1, let one = byName.first else {
            throw BarrierError.message(byName.isEmpty ? "no vault item matches \(ref)" : "\(byName.count) vault items are named \(ref); use the id (`ai-barrier vault list`)")
        }
        return one
    }

    public func state(of item: VaultItem) -> VaultItemState { item.state(at: now()) }

    /// The password of an item, by whichever route the policy allows.
    func password(for item: VaultItem, in r: VaultRegistry, unlock: OwnerUnlock?) throws -> String {
        guard let secrets = r.secrets[item.id] else { throw BarrierError.message("no wrapped password for \(item.name); the registry was edited") }
        if let u = unlock { return String(decoding: try VaultKey.unwrap(secrets.ownerWrapped, with: u), as: UTF8.self) }
        guard let sealed = secrets.storeSealed else { throw BarrierError.message("\(item.name) is owner-only; the owner key is required") }
        return String(decoding: try VaultKey.open(sealed, storeSecret: try storeSecret()), as: UTF8.self)
    }

    func wrapPassword(_ password: String, policy: VaultPolicy, in r: VaultRegistry) throws -> VaultItemSecrets {
        guard let rec = r.ownerKey else { throw BarrierError.message("no owner key exists yet; `ai-barrier vault key create`") }
        let data = Data(password.utf8)
        let owner = try VaultKey.wrap(secret: data, toOwner: rec.publicKey)
        let store = policy.ownerOnly == nil ? try VaultKey.seal(data, storeSecret: try storeSecret()) : nil
        return VaultItemSecrets(ownerWrapped: owner, storeSealed: store)
    }

    func tempMount(_ tag: String) -> String { NSTemporaryDirectory() + "ai-barrier-vault-\(tag)-\(getpid())-\(UUID().uuidString.prefix(8))" }

    /// A detached mount point is left sealed (mode 000) by `Vault.detach`; give it its bits back
    /// so it can go.
    static func removeMountDir(_ path: String) {
        chmod(path, 0o700)
        try? FileManager.default.removeItem(atPath: path)
    }

    // MARK: Move in

    /// Copy `path` into a new item image, verify the copy, register the item, THEN remove the
    /// original. A verification failure leaves the original untouched and no item behind.
    public func moveIn(path: String, policy: VaultPolicy) throws -> VaultItem {
        let source = Paths.expand(path)
        guard !policy.isEmpty else { throw BarrierError.message("choose a policy: owner-only (view or edit) and/or a time-lock") }
        if let tl = policy.timeLock, tl.opensAt <= now() { throw BarrierError.message("the time-lock date must be in the future") }
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: source) {
            throw BarrierError.message("\(source) is a symlink to \(target); move in the target itself, or the plaintext would stay behind")
        }
        guard Paths.exists(source) else { throw BarrierError.message("nothing at \(source)") }
        let real = Paths.realpath(source)
        guard !Paths.isInside(real, folder: Paths.realpath(dir)) else { throw BarrierError.message("\(source) is inside the vault store itself") }
        guard real != Paths.realpath(Paths.home), real != "/" else { throw BarrierError.message("refusing to move the whole home directory into the vault") }
        let watched = try barrier?.watchedFolder(source)
        if let w = watched, w.isVault {
            throw BarrierError.message("\(source) is a closed-until-human folder vault (a mount point; its files are in \(w.vault?.imagePath ?? "its image")); `ai-barrier vault open --folder \(w.name)` (or `vault rewrap`) and move in what is on it")
        }
        if Paths.isDirectory(source), Vault.isMounted(source) { throw BarrierError.message("\(source) is a mount point; move in what is on it, not the mount") }
        guard hasOwnerKey else { throw BarrierError.message("no owner key exists yet; `ai-barrier vault key create`") }

        let kind: VaultItemKind = Paths.isDirectory(source) ? .folder : .file
        let name = (source as NSString).lastPathComponent
        let id = UUID().uuidString
        let image = itemsDir + "/\(id).sparsebundle"
        let staged = stagingDir + "/\(id).sparsebundle"
        let password = Vault.generatePassword()
        let mnt = tempMount("in")
        var entries = 0
        var mounted = false
        do {
            for d in [itemsDir, stagingDir] {
                try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
                chmod(d, 0o700)
            }
            try images.create(staged, name, imageSizeMB, password)
            try FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)
            try images.attach(staged, mnt, password, false)
            mounted = true
            entries = try images.copyAndVerify(source, kind == .folder ? mnt : mnt + "/" + name)
            try images.detach(mnt, false)
            mounted = false
            VaultStore.removeMountDir(mnt)
        } catch {
            if mounted { try? images.detach(mnt, true) }
            VaultStore.removeMountDir(mnt)
            try? FileManager.default.removeItem(atPath: staged)
            throw BarrierError.message("move in failed, nothing was removed from \(source): \(error)")
        }
        let bytes = VaultStore.size(of: source)
        var item = VaultItem(id: id, name: name, kind: kind, originalPath: source, image: image, createdAt: now(), policy: policy, entries: entries, bytes: bytes,
                             wasWatched: watched != nil)
        do {
            // The image enters `items/` under the same lock as its registry record, so `tick` and
            // `doctor` never see it there unregistered.
            try mutate { r in
                r.secrets[id] = try wrapPassword(password, policy: policy, in: r)
                try FileManager.default.moveItem(atPath: staged, toPath: image)
                r.items.append(item)
                record(&r, item: item, kind: "vault-moved-in", detail: "\(source) → vault (\(policy.summary)); copy verified, \(entries) entr\(entries == 1 ? "y" : "ies")")
                if let tl = policy.timeLock {
                    record(&r, item: item, kind: "vault-timelock-set", detail: "opens \(VaultStore.clock(tl.opensAt)) whether or not anyone is here\(policy.ownerOnly != nil ? "; the owner key is required again after" : "")")
                }
            }
        } catch {
            try? FileManager.default.removeItem(atPath: staged)
            try? FileManager.default.removeItem(atPath: image)
            throw BarrierError.message("move in failed, nothing was removed from \(source): \(error)")
        }
        // Only now, with the verified copy registered, does the original go — its barrier watch first,
        // so no lock record outlives the folder.
        if let w = watched {
            do {
                try barrier?.removeWatch(w.folder)
                try? mutate { r in record(&r, item: item, kind: "vault-watch-removed", detail: "\(source) left the protected folders; `move out` puts the watch back") }
            } catch {
                try? mutate { r in record(&r, item: item, kind: "vault-original-remains", detail: "the barrier watch on \(source) could NOT be removed: \(error)") }
                throw BarrierError.message("\(name) is in the vault, but \(source) is still a protected folder in the config and its plaintext is still there: \(error). Remove the entry and the folder by hand.")
            }
        }
        do {
            try VaultStore.removeTree(source)
        } catch {
            try? mutate { r in record(&r, item: item, kind: "vault-original-remains", detail: "the original at \(source) could NOT be removed: \(error)") }
            throw BarrierError.message("\(name) is in the vault, but the plaintext original at \(source) could not be removed: \(error). Delete it by hand.")
        }
        item.refusal = nil
        return item
    }

    // MARK: Move out

    public struct MoveOutResult: Equatable {
        public var restoredPath: String
        public var watched: Bool
        public var note: String?
    }

    /// Restore an item outside the vault. Needs the owner key; the item must be sealed and not
    /// time-locked. `addWatch` is how the M1–M7 barrier watch is kept on a restored folder
    /// (the CLI/app pass `BarrierController.addFolder`); a file cannot be a watched folder.
    public func moveOut(_ item: VaultItem, key: OwnerKey, to destination: String? = nil, keepBarrierWatch: Bool = true,
                        addWatch: ((String) throws -> Void)? = nil) throws -> MoveOutResult {
        let unlock = try self.unlock(key)
        let fresh = try self.item(item.id)
        switch fresh.state(at: now()) {
        case .timeLocked(let at): throw BarrierError.message("\(fresh.name) is time-locked until \(VaultStore.clock(at)); not even the owner key moves it out early")
        case .open: throw BarrierError.message("\(fresh.name) is open; seal it first")
        default: break
        }
        let dest = destination.map { Paths.expand($0) } ?? fresh.originalPath
        guard !Paths.exists(dest) else { throw BarrierError.message("\(dest) already exists; choose another destination") }
        guard !Paths.isInside(Paths.realpath(dest), folder: Paths.realpath(dir)) else { throw BarrierError.message("the destination is inside the vault store") }
        let r = registry()
        let pw = try password(for: fresh, in: r, unlock: unlock)
        let mnt = tempMount("out")
        var mounted = false
        do {
            try FileManager.default.createDirectory(atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)
            try images.attach(fresh.image, mnt, pw, true)
            mounted = true
            _ = try images.copyAndVerify(fresh.kind == .folder ? mnt : mnt + "/" + fresh.name, dest)
            if fresh.kind == .folder { try? FileManager.default.removeItem(atPath: dest + "/" + Vault.neverIndexMarker) }
            try images.detach(mnt, false)
            mounted = false
            VaultStore.removeMountDir(mnt)
        } catch {
            if mounted { try? images.detach(mnt, true) }
            VaultStore.removeMountDir(mnt)
            try? FileManager.default.removeItem(atPath: dest)
            throw BarrierError.message("move out failed; \(fresh.name) stays in the vault: \(error)")
        }
        var result = MoveOutResult(restoredPath: dest, watched: false, note: nil)
        if keepBarrierWatch {
            if fresh.kind == .folder, let add = addWatch {
                do { try add(dest); result.watched = true }
                catch { result.note = "restored, but the barrier watch could not be added: \(error)" }
            } else if fresh.kind == .file {
                result.note = "a single file cannot be a watched folder; outside the vault anything running as you can read it"
            }
        }
        try mutate { r in
            r.items.removeAll { $0.id == fresh.id }
            r.secrets[fresh.id] = nil
            record(&r, item: fresh, kind: "vault-moved-out", detail: "vault → \(dest)\(result.watched ? " (barrier watch kept on)" : ""); outside the vault anything running as you can read it")
        }
        try? FileManager.default.removeItem(atPath: fresh.image)
        return result
    }

    // MARK: Open / seal

    /// Mount an item for a session. `key` is required for owner-only items; a time-lock-only item
    /// past its date opens without one. Mode defaults to read-only; `idleMinutes` 0 = until sealed.
    @discardableResult
    public func open(_ item: VaultItem, mode: VaultAccess = .view, idleMinutes: Int = VaultStore.defaultIdleMinutes, key: OwnerKey? = nil) throws -> VaultItem {
        let fresh = try self.item(item.id)
        let at = now()
        if let tl = fresh.policy.timeLock, at < tl.opensAt {
            let reason = "time-locked until \(VaultStore.clock(tl.opensAt)); not even the owner key opens it early"
            try refuse(fresh, reason: reason, kind: "vault-open-refused")
            throw BarrierError.message("\(fresh.name) is \(reason)")
        }
        if fresh.session != nil, images.isMounted(fresh.session!.mountpoint) { throw BarrierError.message("\(fresh.name) is already open (\(fresh.session!.mode.rawValue)); seal it to change the mode") }
        var unlock: OwnerUnlock?
        if let k = key { unlock = try self.unlock(k) }
        if let max = fresh.policy.ownerOnly {
            guard unlock != nil else {
                try refuse(fresh, reason: "owner-only: the owner key is required", kind: "vault-open-refused")
                throw BarrierError.message("\(fresh.name) is owner-only; the owner key is required")
            }
            if max == .view && mode == .edit {
                throw BarrierError.message("\(fresh.name) is owner-only · View; it never opens for editing")
            }
        }
        let running = offenders()
        if !running.isEmpty {
            let reason = "\(running.joined(separator: ", ")) \(running.count == 1 ? "is" : "are") running outside the barrier and would read it the moment it mounts"
            try refuse(fresh, reason: reason, kind: "vault-open-refused")
            throw BarrierError.message("not opening \(fresh.name): \(reason). Quit \(running.count == 1 ? "it" : "them") or restart through the launcher/shim, then try again.")
        }
        var updated = try mutate { r -> VaultItem in
            guard var current = r.items.first(where: { $0.id == fresh.id }) else { throw BarrierError.message("\(fresh.name) vanished from the registry") }
            if let tl = current.policy.timeLock, tl.firedAt == nil, at >= tl.opensAt { fire(&r, &current, at: at) }
            let pw = try password(for: current, in: r, unlock: unlock)
            let mnt = mountpoint(for: current)
            try FileManager.default.createDirectory(atPath: openDir, withIntermediateDirectories: true)
            chmod(openDir, 0o700)
            try images.attach(current.image, mnt, pw, mode == .view)
            current.session = VaultOpenSession(mode: mode, mountpoint: mnt, openedAt: at, idleMinutes: idleMinutes, lastActivityAt: at)
            current.refusal = nil
            current.lastOpenedAt = at
            let until = current.session!.resealsAt.map { "reseals \(VaultStore.clock($0)) if idle (\(idleMinutes) min)" } ?? "until sealed"
            record(&r, item: current, kind: "vault-opened", detail: "opened \(mode == .edit ? "for editing" : "read-only") at \(mnt); \(until)\(key != nil ? " (owner key)" : "")",
                   banner: "\(current.name) is open \(mode == .edit ? "for editing" : "read-only") — plain files exist at \(mnt) until it reseals")
            r.items = r.items.map { $0.id == current.id ? current : $0 }
            return current
        }
        updated.refusal = nil
        return updated
    }

    func mountpoint(for item: VaultItem) -> String {
        let base = openDir + "/" + item.name
        let taken = items().contains { $0.id != item.id && $0.session?.mountpoint == base }
        return taken ? base + " (" + String(item.id.prefix(8)) + ")" : base
    }

    func refuse(_ item: VaultItem, reason: String, kind: String) throws {
        try mutate { r in
            guard let i = r.items.firstIndex(where: { $0.id == item.id }) else { return }
            r.items[i].refusal = VaultRefusal(at: now(), reason: reason)
            record(&r, item: r.items[i], kind: kind, detail: reason)
        }
    }

    /// Detach and drop the session. `force` revokes open files (readers get EIO).
    public func seal(_ item: VaultItem, reason: String = "sealed on request", force: Bool = true, refusal: String? = nil) throws {
        try mutate { r in
            guard let i = r.items.firstIndex(where: { $0.id == item.id }) else { throw BarrierError.message("no vault item \(item.id)") }
            guard let s = r.items[i].session else { return }
            if images.isMounted(s.mountpoint) { try images.detach(s.mountpoint, force) }
            VaultStore.removeMountDir(s.mountpoint)
            r.items[i].session = nil
            if let why = refusal { r.items[i].refusal = VaultRefusal(at: now(), reason: why) }
            let kind = refusal == nil ? "vault-sealed" : "vault-ejected"
            record(&r, item: r.items[i], kind: kind, detail: reason, banner: refusal == nil ? nil : "\(r.items[i].name) was sealed — \(reason)")
        }
    }

    public struct SealAllResult: Equatable {
        /// Items sealed by their registry session.
        public var sealed: [VaultItem] = []
        /// Mount point names under `open/` detached without a session to account for them.
        public var strayMounts: [String] = []
        public var isEmpty: Bool { sealed.isEmpty && strayMounts.isEmpty }
    }

    /// Seal every open item ("Seal everything", and the watcher's reaction to an unsandboxed
    /// tool), then every mount the registry does not account for. Failures are recorded, never
    /// thrown, so one stuck volume does not keep the others open.
    @discardableResult
    public func sealAll(reason: String, refusal: String? = nil) -> SealAllResult {
        var result = SealAllResult()
        for item in items() where item.session != nil {
            do { try seal(item, reason: reason, force: true, refusal: refusal); result.sealed.append(item) }
            catch { try? mutate { r in record(&r, item: item, kind: "error", detail: "sealing \(item.name) failed: \(error)") } }
        }
        result.strayMounts = sealStrayMounts()
        return result
    }

    /// Every mounted entry under `open/` that no registered session accounts for — because the
    /// registry no longer decodes, was edited, or is gone. The mount points are the store's own
    /// directory contract, so sealing never depends on the registry; a volume that stays up
    /// while the record of it is broken is exactly what tampering would want.
    @discardableResult
    public func sealStrayMounts() -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: openDir) else { return [] }
        let sealed: [String] = (try? StateLock.withFileLock(lockPath) {
            let known = Set(registry().items.compactMap { $0.session?.mountpoint })
            var sealed: [String] = []
            for e in entries where e != ".DS_Store" {
                let mnt = openDir + "/" + e
                guard !known.contains(mnt), images.isMounted(mnt) else { continue }
                do {
                    try images.detach(mnt, true)
                    VaultStore.removeMountDir(mnt)
                    sealed.append(e)
                    sink?.emit(Event(kind: "vault-sealed", path: e, detail: "\(mnt) was mounted with no session recorded for it; detached"))
                } catch {
                    sink?.emit(Event(kind: "error", path: e, detail: "detaching the unrecorded mount \(mnt) failed: \(error)"))
                }
            }
            return sealed
        }) ?? []
        return sealed
    }

    /// Push an open session's reseal moment `minutes` later than it is now (the inspector's
    /// "Extend"). A session with no window (0) is left alone.
    public func extend(_ item: VaultItem, minutes: Int) throws {
        guard minutes > 0 else { throw BarrierError.message("extend by at least one minute") }
        try mutate { r in
            guard let i = r.items.firstIndex(where: { $0.id == item.id }) else { throw BarrierError.message("no vault item \(item.id)") }
            guard var s = r.items[i].session else { throw BarrierError.message("\(r.items[i].name) is not open") }
            guard let current = s.resealsAt else { return }
            let target = max(current, now()).addingTimeInterval(TimeInterval(minutes * 60))
            s.lastActivityAt = target.addingTimeInterval(-TimeInterval(s.idleMinutes * 60))
            r.items[i].session = s
            record(&r, item: r.items[i], kind: "vault-extended", detail: "reseal pushed to \(VaultStore.clock(target)) (+\(minutes) min)")
        }
    }

    /// The app records human activity in an open item so the idle window restarts.
    public func touch(_ item: VaultItem) {
        try? mutate { r in
            guard let i = r.items.firstIndex(where: { $0.id == item.id }), r.items[i].session != nil else { return }
            r.items[i].session!.lastActivityAt = max(now(), r.items[i].session!.lastActivityAt)
        }
    }

    // MARK: Time-lock

    /// Set (or extend) the fire date. Strengthening (adding a lock, requiring the key after) needs
    /// nobody; dropping the owner-only half needs the key, because the password must then also be
    /// sealed under the store secret. The date only ever moves later.
    public func timeLock(_ item: VaultItem, until opensAt: Date, requireOwnerKeyAfter: Bool, access: VaultAccess = .edit, key: OwnerKey? = nil) throws {
        let at = now()
        guard opensAt > at else { throw BarrierError.message("the time-lock date must be in the future") }
        let fresh = try self.item(item.id)
        if fresh.session != nil { throw BarrierError.message("\(fresh.name) is open; seal it before time-locking it") }
        if let existing = fresh.policy.timeLock, at < existing.opensAt, opensAt < existing.opensAt {
            throw BarrierError.message("\(fresh.name) is already time-locked until \(VaultStore.clock(existing.opensAt)); a time-lock can be extended, never shortened")
        }
        var unlock: OwnerUnlock?
        if let k = key { unlock = try self.unlock(k) }
        try mutate { r in
            guard let i = r.items.firstIndex(where: { $0.id == fresh.id }) else { return }
            var policy = r.items[i].policy
            if !requireOwnerKeyAfter, policy.ownerOnly != nil {
                guard let u = unlock else { throw BarrierError.message("dropping the owner-key requirement after the lock needs the owner key") }
                let pw = try password(for: r.items[i], in: r, unlock: u)
                r.secrets[fresh.id]?.storeSealed = try VaultKey.seal(Data(pw.utf8), storeSecret: try storeSecret())
                policy.ownerOnly = nil
            } else if requireOwnerKeyAfter, policy.ownerOnly == nil {
                policy.ownerOnly = access
                r.secrets[fresh.id]?.storeSealed = nil
            }
            policy.timeLock = VaultTimeLock(opensAt: opensAt, setAt: at)
            r.items[i].policy = policy
            r.items[i].refusal = nil
            record(&r, item: r.items[i], kind: "vault-timelock-set", detail: "opens \(VaultStore.clock(opensAt)) whether or not anyone is here; until then not even the owner key opens it\(policy.ownerOnly != nil ? "; the owner key is required again after" : "")")
        }
    }

    func fire(_ r: inout VaultRegistry, _ item: inout VaultItem, at: Date) {
        item.policy.timeLock?.firedAt = at
        item.refusal = nil
        record(&r, item: item, kind: "vault-timelock-opened",
               detail: "opened automatically — nobody was asked (due \(VaultStore.clock(item.policy.timeLock!.opensAt)))\(item.policy.ownerOnly != nil ? "; owner-only from here" : "; opens without a key from here")",
               banner: "\(item.name) unlocked itself at the scheduled time — nobody was asked")
    }

    // MARK: Tick (watcher now, daemon in M8.5)

    public struct TickOutcome: Equatable {
        public var fired: [String] = []
        public var resealed: [String] = []
        public var ejected: [String] = []
        public var tampering: [String] = []
        /// Items still open after this pass (the watcher polls fast while any are).
        public var open = 0
        public init() {}
        public var isEmpty: Bool { fired.isEmpty && resealed.isEmpty && ejected.isEmpty && tampering.isEmpty }
    }

    /// Fire due time-locks, reseal idle sessions, notice ejected volumes and missing images, and
    /// — with `offenders` present — seal everything. Safe to call every poll: it reads the
    /// registry and stats mount points; it writes only when something changed.
    @discardableResult
    public func tick(offenders running: [String] = []) -> TickOutcome {
        var out = TickOutcome()
        guard exists else {
            out.resealed += sealStrayMounts()
            if let t = missingRegistryTampering { out.tampering.append(t) }
            return out
        }
        if registryCorrupt {
            out.tampering.append("\(registryPath) does not decode")
            out.resealed += sealStrayMounts()
            return out
        }
        let at = now()
        let current = items()
        if !running.isEmpty {
            let names = running.joined(separator: ", ")
            for item in current where item.session != nil {
                do {
                    try seal(item, reason: "\(names) started outside the barrier", force: true, refusal: "ejected: \(names) started outside the barrier")
                    out.ejected.append(item.name)
                } catch { try? mutate { r in record(&r, item: item, kind: "error", detail: "eject failed: \(error)") } }
            }
        }
        for item in current {
            if let tl = item.policy.timeLock, tl.firedAt == nil, at >= tl.opensAt {
                try? mutate { r in
                    guard let i = r.items.firstIndex(where: { $0.id == item.id }), r.items[i].policy.timeLock?.firedAt == nil else { return }
                    var due = r.items[i]
                    fire(&r, &due, at: at)
                    r.items[i] = due
                }
                out.fired.append(item.name)
            }
            if let s = item.session, !out.ejected.contains(item.name) {
                if !images.isMounted(s.mountpoint) {
                    try? mutate { r in
                        guard let i = r.items.firstIndex(where: { $0.id == item.id }) else { return }
                        r.items[i].session = nil
                        VaultStore.removeMountDir(s.mountpoint)
                        record(&r, item: r.items[i], kind: "vault-sealed", detail: "the volume was ejected outside AI Barrier; session closed")
                    }
                    out.resealed.append(item.name)
                    continue
                }
                var last = s.lastActivityAt
                if let m = images.newestModification(s.mountpoint), m > last, m <= at { last = m }
                if last != s.lastActivityAt {
                    try? mutate { r in
                        guard let i = r.items.firstIndex(where: { $0.id == item.id }) else { return }
                        r.items[i].session?.lastActivityAt = last
                    }
                }
                var live = s; live.lastActivityAt = last
                if live.idle(at: at) {
                    do {
                        try seal(item, reason: "idle for \(s.idleMinutes) min; resealed", force: true)
                        out.resealed.append(item.name)
                    } catch { try? mutate { r in record(&r, item: item, kind: "error", detail: "idle reseal failed: \(error)") } }
                }
            }
            if !Paths.isDirectory(item.image) { out.tampering.append("\(item.name): image missing at \(item.image)") }
        }
        // Listed and compared under the registry lock: an image `moveIn` registers after `current`
        // was read is in the registry by the time it is in `items/`.
        let unregistered: [String] = (try? StateLock.withFileLock(lockPath) {
            let known = Set(registry().items.map { ($0.image as NSString).lastPathComponent })
            return ((try? FileManager.default.contentsOfDirectory(atPath: itemsDir)) ?? []).filter { $0 != ".DS_Store" && !known.contains($0) }.sorted()
        }) ?? []
        for e in unregistered { out.tampering.append("unregistered entry in \(itemsDir): \(e)") }
        for stray in sealStrayMounts() {
            out.resealed.append(stray)
            out.tampering.append("\(openDir)/\(stray) was mounted with no session recorded for it; detached")
        }
        out.open = items().filter { $0.session != nil }.count
        return out
    }

    /// The next moment `tick` has something scheduled to do, for a daemon that sleeps between
    /// deadlines: the earliest unfired time-lock or idle reseal.
    public func nextDeadline() -> Date? {
        var next: Date?
        for item in items() {
            var candidates: [Date] = []
            if let tl = item.policy.timeLock, tl.firedAt == nil { candidates.append(tl.opensAt) }
            if let s = item.session, let r = s.resealsAt { candidates.append(r) }
            for c in candidates where next.map({ c < $0 }) ?? true { next = c }
        }
        return next
    }

    // MARK: M2 folder vaults

    /// Rewrap an M2 (Touch ID) folder vault's image password to the owner key. The v1 wrap can
    /// only be opened by the Secure Enclave after a fingerprint, so the human types the recovery
    /// key printed at creation once; it is verified against the image before the v1 file is
    /// replaced. Any legacy `.vaultkey` beside a configured image is reported by `doctor`.
    public func rewrapLegacy(folder: ProtectedFolder, imagePassword: String) throws {
        guard folder.isVault, let v = folder.vault else { throw BarrierError.message("\(folder.folder) is not a vault folder") }
        guard let rec = ownerKeyRecord else { throw BarrierError.message("no owner key exists yet; `ai-barrier vault key create`") }
        guard Paths.isDirectory(v.imagePath) else { throw BarrierError.message("no image at \(v.imagePath)") }
        let mnt = tempMount("rewrap")
        do {
            try FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)
            try images.attach(v.imagePath, mnt, imagePassword, true)
            try images.detach(mnt, false)
            VaultStore.removeMountDir(mnt)
        } catch {
            try? images.detach(mnt, true)
            VaultStore.removeMountDir(mnt)
            throw BarrierError.message("the recovery key does not open \(v.imagePath): \(error)")
        }
        let wrapped = try VaultKey.wrap(secret: Data(imagePassword.utf8), toOwner: rec.publicKey)
        try VaultKey.save(wrapped, to: v.keyPath)
        try mutate { r in record(&r, item: nil, kind: "vault-rewrapped", detail: "\(folder.folder): image password rewrapped from the M2 Touch ID wrap to the owner key") }
    }

    /// Configured folder vaults whose key file decodes as the M2 Secure Enclave wrap — the ones
    /// `vault rewrap` can fix. A missing or unreadable key file is a different failure and is
    /// not reported here.
    public static func legacyFolderVaults(config: Config) -> [ProtectedFolder] {
        config.folders.filter { f in
            guard f.isVault, let v = f.vault, let w = try? VaultKey.load(v.keyPath) else { return false }
            return w.isLegacy
        }
    }

    // MARK: Helpers

    /// Offender check for the CLI and app: unsandboxed block-mode tools that could read the vault
    /// directory, by tool name, ignoring this process and its ancestors.
    public static func liveOffenders(config: Config, vaultDir: String = Paths.vaultDir) -> [String] {
        var ignore: Set<pid_t> = [getpid()]
        for a in ProcessScanner.ancestors(of: getpid()) { ignore.insert(a) }
        let hits = ToolMatcher.hits(in: ProcessScanner.snapshot(uid: Int(getuid())), tools: config.tools, ignoring: ignore,
                                    isBarrierLauncher: Installers.isBarrierLauncherProcess)
        var names: [String] = []
        for h in hits where h.tool.mode == .block && Sandbox.mayRead(pid: h.process.pid, path: vaultDir) && !names.contains(h.tool.name) {
            names.append(h.tool.name)
        }
        return names.sorted()
    }

    static func size(of path: String) -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        if let n = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int64 { total += n }
        if let e = fm.enumerator(atPath: path) {
            while let rel = e.nextObject() as? String {
                if let n = (try? fm.attributesOfItem(atPath: path + "/" + rel))?[.size] as? Int64 { total += n }
            }
        }
        return total
    }

    /// Remove a file or tree; read-only entries get their bits back first so the removal cannot
    /// half-succeed and leave plaintext behind.
    static func removeTree(_ path: String) throws {
        let fm = FileManager.default
        if Paths.isDirectory(path) {
            chmod(path, 0o700)
            if let e = fm.enumerator(atPath: path) {
                while let rel = e.nextObject() as? String {
                    let p = path + "/" + rel
                    if Paths.isDirectory(p) { chmod(p, 0o700) } else { chmod(p, 0o600) }
                }
            }
        }
        try fm.removeItem(atPath: path)
        if Paths.exists(path) { throw BarrierError.message("\(path) still exists") }
    }

    public static func clock(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "EEE d MMM yyyy HH:mm"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: d)
    }
}
