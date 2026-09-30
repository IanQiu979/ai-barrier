import Foundation
import Combine
import AIBarrierKit

// The contract between the vault screens (this target) and the vault model (AIBarrierKit's
// `VaultStore`). Read this file, not the views.
//
// The screens are generic over `VaultPresentable`. Two things conform: `LiveVaultStore`
// (LiveVaultStore.swift), the adapter over the Kit's `VaultStore` that the running app uses, and
// `PreviewVaultStore` below, the mockups' sample data behind every `#Preview`, the headless design
// renders and the app-target tests. The value types here are the *presented* shapes and carry the
// `VaultEntry…` prefix so they never collide with the Kit's `VaultItem`/`VaultPolicy`/
// `VaultTimeLock`/`VaultItemState`, whose names are authoritative. A conformer:
//
//   1. is an `ObservableObject` and publishes `items` (and `ownerKey`) — the views redraw on
//      `objectWillChange`, and the window's 1 s sampler calls `refresh()` to poll;
//   2. maps every vault item to a `VaultEntry` value (a plain struct — no reference to the model
//      leaks into the views), with `state` derived from the mount/timer state and `policy` from
//      the stored policy;
//   3. implements the intents. Each intent is `async throws`: the views show the thrown error's
//      `localizedDescription` and never guess the outcome — the item's next `state` is the truth.
//      `ownerKey` parameters carry the 25 cleaned characters (A–Z without I/O, 2–9), no spaces.
//   4. splits owner-key creation in two: `generateOwnerKey()` returns a candidate and persists
//      nothing (`ownerKey` stays nil, so a quit before the human has written it down leaves the
//      vault without a key rather than with a lost one); `commitOwnerKey()` persists the candidate
//      from the same generate call and sets `ownerKey`. The setup screen calls generate on the
//      "Generate my key" button and commit on Continue, after both acknowledgements.
//
// There is deliberately no "cancel time-lock" intent: nothing opens a time-lock sooner, and
// the view renders "Open now — unavailable" disabled. There is also no biometric intent.

/// One of the four states a light can show for an item.
enum VaultEntryState: Equatable {
    /// Closed, encrypted, nothing readable. The resting state — also the state of an item whose
    /// time-lock has ended (its `policy.timeLock?.openedAt` is then set).
    case sealed
    /// Unsealed for a window; plaintext exists right now at `VaultEntry.mountPath`. `resealsAt`
    /// is nil for a session with no idle window ("until this app quits" / `--idle 0`);
    /// `VaultEntry.sealsWhenAppQuits` tells the two apart.
    case open(mode: VaultAccessMode, resealsAt: Date?)
    /// Sealed by the clock: opens at `opensAt` whether or not anyone is here.
    case timeLocked(opensAt: Date)
    /// Something was refused (an agent, a wrong key) and needs the human; `reason` is shown.
    case refused(reason: String)

    var light: StateLight {
        switch self {
        case .sealed: .sealed
        case .open: .open
        case .timeLocked: .timed
        case .refused: .alert
        }
    }
}

enum VaultAccessMode: String, CaseIterable, Equatable {
    case edit, view

    var label: String { self == .edit ? "Edit" : "View" }
    var openingLabel: String { self == .edit ? "Editing" : "Read-only" }
    var openedLabel: String { self == .edit ? "Open for editing" : "Open read-only" }
}

enum VaultEntryKind: Equatable {
    case folder, file
    /// The barrier's own first sealed thing: unmovable, never openable, always sealed.
    case ownerKey

    var symbol: String {
        switch self {
        case .folder: "folder"
        case .file: "doc"
        case .ownerKey: "key.horizontal"
        }
    }
}

struct VaultEntryTimeLock: Equatable {
    var opensAt: Date
    /// When the lock fired unattended; nil while it is still armed.
    var openedAt: Date? = nil
    /// After it opens, does the item come back as owner-only (true) or plainly, into a watched
    /// folder (false)?
    var requireOwnerKeyAfter = true
    var sealedAt: Date

    var isArmed: Bool { openedAt == nil }
}

/// What the owner decided for an item. Policy and state are different things: policy is a
/// sentence in the Policy column, state is the light.
struct VaultEntryPolicy: Equatable {
    /// Owner-only access, or nil when the item is time-lock only.
    var access: VaultAccessMode?
    var timeLock: VaultEntryTimeLock?
    /// Reseal after this many minutes idle while open.
    var idleMinutes = 15

    static func ownerOnly(_ mode: VaultAccessMode) -> VaultEntryPolicy { VaultEntryPolicy(access: mode) }

    /// The bold first line of the Policy column.
    var title: String {
        switch (access, timeLock) {
        case (.some, .some): "Owner-only + Time-lock"
        case (.some, .none): "Owner-only"
        case (.none, .some): "Time-lock"
        case (.none, .none): "Always sealed"
        }
    }

    /// The dim second line of the Policy column.
    func detail(now: Date = Date()) -> String {
        if let lock = timeLock, lock.isArmed {
            return access == nil ? "Opens \(Formatters.longDate(lock.opensAt))" : "Opens \(Formatters.shortDate(lock.opensAt))"
        }
        if let access { return access.label }
        if timeLock != nil { return "Ended · opens without a key" }
        return "AI can never read it"
    }
}

struct VaultLogEntry: Identifiable, Equatable {
    var id = UUID()
    var time: Date
    /// The bold part ("Opened for editing", "Claude Code denied").
    var title: String
    /// The rest of the sentence ("with the owner key").
    var detail: String
    var isAlert = false
}

/// One row of the vault. A value: the views never hold the model.
struct VaultEntry: Identifiable, Equatable {
    var id: String
    var name: String
    var kind: VaultEntryKind
    var sizeBytes: Int64
    /// Files inside a folder; nil for a single file.
    var itemCount: Int?
    var policy: VaultEntryPolicy
    var state: VaultEntryState
    var lastOpened: Date?
    /// Where plain files appear while it is open, e.g. `~/Vault/Tax 2025`.
    var mountPath: String
    /// Where it came from, and where "Move out" restores it by default.
    var originalPath: String = ""
    /// Most recent first.
    var recent: [VaultLogEntry] = []
    /// This app process opened it "until this app quits" and seals it when it terminates. False
    /// for any other session with no idle window (a CLI `--idle 0`, or one left behind by an app
    /// that crashed): those stay open until someone seals them.
    var sealsWhenAppQuits = false

    var isOwnerKey: Bool { kind == .ownerKey }
    var isTimeLocked: Bool { policy.timeLock != nil }

    /// "38 items · 214 MB" or "14 KB".
    var sizeLine: String {
        if isOwnerKey { return "sealed by the barrier itself" }
        if let itemCount { return "\(itemCount) items · \(Formatters.bytes(sizeBytes))" }
        return Formatters.bytes(sizeBytes)
    }
}

struct OwnerKeyStatus: Equatable {
    var setAt: Date
    var sealed = true
}

/// What the Barrier section beneath the vault reports into the inspector: the M1–M7 facts.
struct BarrierFacts: Equatable {
    var blockedToolCount: Int
    /// The catalogued tool with processes right now, or nil when none is running.
    var runningTool: String? = nil
    /// That tool's effective verdict on the protected folders.
    var runningVerdict: KernelVerdict? = nil
    var browserBlockedFileCount: Int

    /// "Claude Code · denied by kernel" or nil when nothing catalogued is running.
    var runningNow: String? {
        runningTool.map { "\($0) · \(runningVerdict.map(BarrierFacts.sentence) ?? "not running")" }
    }

    /// The menu bar's short form: "Claude Code denied", "Codex allowed", never a verdict it was not given.
    var runningShort: String? {
        runningTool.map { "\($0) \(runningVerdict == .denied ? "denied" : runningVerdict == .allowed ? "allowed" : "not running")" }
    }

    static func sentence(_ verdict: KernelVerdict) -> String {
        switch verdict {
        case .denied: "denied by kernel"
        case .allowed: "allowed"
        case .notRunning: "not running"
        }
    }
}

enum OpenWindow: Int, CaseIterable, Equatable {
    case idle15 = 15, idle30 = 30, idle60 = 60, untilQuit = 0

    var label: String {
        switch self {
        case .idle15: "15 minutes idle"
        case .idle30: "30 minutes idle"
        case .idle60: "1 hour idle"
        case .untilQuit: "Until this app quits"
        }
    }
}

/// The vault as the screens see it. See the file comment for how to conform.
@MainActor
protocol VaultPresentable: ObservableObject {
    var items: [VaultEntry] { get }
    /// nil until the key has been generated: the app then shows the owner-key setup screen.
    var ownerKey: OwnerKeyStatus? { get }
    var barrier: BarrierFacts { get }
    /// True for sample data; the Vault screen says so in its subtitle.
    var isSampleData: Bool { get }

    /// The whole vault's trail, newest first, item names included in the titles.
    var activity: [VaultLogEntry] { get }

    /// Pull fresh state; called from the window's sampler tick, off the main actor where the
    /// conformer needs it (the live store also fires due time-locks and idle reseals here).
    func refresh() async

    /// Generate a candidate owner key. Returns the 25 characters exactly once; nothing stores the
    /// string and nothing is persisted until `commitOwnerKey()`.
    func generateOwnerKey() async throws -> String
    /// Persist the key from the last `generateOwnerKey()` and set `ownerKey`. Throws when nothing
    /// was generated.
    func commitOwnerKey() async throws
    /// Settings → "Show owner key": typing it is the price of seeing it. Returns the key as
    /// shown (`XXXXX-XXXXX-…`) when `key` matches; throws otherwise.
    func revealOwnerKey(_ key: String) async throws -> String

    /// Move a folder or file at `sourcePath` into the vault under `policy`. The original is
    /// removed once the vault copy is verified.
    func moveIn(sourcePath: String, policy: VaultEntryPolicy) async throws
    /// Move an item back out to `destinationPath` as plain files.
    func moveOut(id: VaultEntry.ID, destinationPath: String, keepBarrier: Bool,
                 removeFromBrowserManifest: Bool, ownerKey: String) async throws
    /// Open a sealed item for a window.
    func open(id: VaultEntry.ID, mode: VaultAccessMode, window: OpenWindow, ownerKey: String) async throws
    func seal(id: VaultEntry.ID) async throws
    func sealEverything() async throws
    func extend(id: VaultEntry.ID, minutes: Int) async throws
    /// Seal an item until `opensAt`; `requireOwnerKeyAfter` decides what it comes back as.
    /// Dropping the owner-only half of an owner-only item (`requireOwnerKeyAfter == false`) needs
    /// `ownerKey`, because the password must then be resealed for the unattended opening;
    /// strengthening never does.
    func createTimeLock(id: VaultEntry.ID, opensAt: Date, requireOwnerKeyAfter: Bool, ownerKey: String?) async throws
}

extension VaultPresentable {
    var openItems: [VaultEntry] { items.filter { if case .open = $0.state { true } else { false } } }
    var timeLockedItems: [VaultEntry] { items.filter { $0.isTimeLocked } }
    var sealedCount: Int {
        items.filter { item in
            switch item.state {
            case .sealed, .timeLocked: true
            case .open, .refused: false
            }
        }.count
    }
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.sizeBytes } }
    func item(_ id: VaultEntry.ID?) -> VaultEntry? { id.flatMap { id in items.first { $0.id == id } } }
}

// MARK: - Sample data

/// The mockups' content, so every screen renders and is previewable today. Intents mutate the
/// sample in place; nothing touches disk.
@MainActor
final class PreviewVaultStore: VaultPresentable {
    @Published var items: [VaultEntry]
    @Published var ownerKey: OwnerKeyStatus?
    @Published var barrier: BarrierFacts
    let isSampleData = true

    /// The mockups are drawn as of Fri 19 Sep 2026, 22:53 local time.
    nonisolated static let now: Date = Formatters.date(2026, 9, 18, 22, 53)
    nonisolated static let sampleKey = "7KQ4M2XHNB9RTC6D3VWPL8JZF"

    init(items: [VaultEntry] = PreviewVaultStore.sampleItems(),
         ownerKey: OwnerKeyStatus? = OwnerKeyStatus(setAt: Formatters.date(2026, 9, 4, 9, 0)),
         barrier: BarrierFacts = BarrierFacts(blockedToolCount: 13, runningTool: "Claude Code", runningVerdict: .denied, browserBlockedFileCount: 6)) {
        self.items = items
        self.ownerKey = ownerKey
        self.barrier = barrier
    }

    nonisolated static func sampleItems(now: Date = PreviewVaultStore.now) -> [VaultEntry] {
        let d = Formatters.date
        let runeRecent = [
            VaultLogEntry(time: d(2026, 9, 18, 22, 31), title: "Opened for editing", detail: "with the owner key"),
            VaultLogEntry(time: d(2026, 9, 18, 22, 33), title: "Claude Code denied", detail: "read of pitch-v3.md", isAlert: true),
            VaultLogEntry(time: d(2026, 9, 17, 21, 14), title: "Resealed", detail: "after 15 min idle"),
        ]
        return [
            VaultEntry(id: "owner-key", name: "Owner key", kind: .ownerKey, sizeBytes: 0, itemCount: nil,
                      policy: VaultEntryPolicy(access: nil, timeLock: nil), state: .sealed, lastOpened: nil, mountPath: ""),
            VaultEntry(id: "tax-2025", name: "Tax 2025", kind: .folder, sizeBytes: 214_000_000, itemCount: 38,
                      policy: .ownerOnly(.edit), state: .sealed, lastOpened: d(2026, 9, 17, 21, 14), mountPath: "~/Vault/Tax 2025"),
            VaultEntry(id: "rune", name: "Rune — investor notes", kind: .folder, sizeBytes: 1_200_000, itemCount: 6,
                      policy: .ownerOnly(.edit), state: .open(mode: .edit, resealsAt: now.addingTimeInterval(11 * 60 + 42)),
                      lastOpened: now, mountPath: "~/Vault/Rune — investor notes", recent: runeRecent),
            VaultEntry(id: "passport", name: "Passport & ID scans", kind: .folder, sizeBytes: 48_000_000, itemCount: 4,
                      policy: .ownerOnly(.view), state: .sealed, lastOpened: d(2026, 9, 12, 10, 0), mountPath: "~/Vault/Passport & ID scans"),
            VaultEntry(id: "athletes", name: "Athlete records", kind: .folder, sizeBytes: 640_000_000, itemCount: 112,
                      policy: .ownerOnly(.view), state: .sealed, lastOpened: d(2026, 9, 9, 10, 0), mountPath: "~/Vault/Athlete records"),
            VaultEntry(id: "journal", name: "Journal 2026", kind: .folder, sizeBytes: 96_000_000, itemCount: 260,
                      policy: VaultEntryPolicy(access: .edit, timeLock: VaultEntryTimeLock(opensAt: d(2027, 1, 1, 9, 0), sealedAt: d(2026, 9, 18, 22, 51))),
                      state: .timeLocked(opensAt: d(2027, 1, 1, 9, 0)), lastOpened: d(2026, 9, 18, 10, 0), mountPath: "~/Vault/Journal 2026"),
            VaultEntry(id: "letter", name: "Letter to future me.md", kind: .file, sizeBytes: 14_000, itemCount: nil,
                      policy: VaultEntryPolicy(access: nil, timeLock: VaultEntryTimeLock(opensAt: d(2026, 10, 24, 9, 0), sealedAt: d(2026, 9, 18, 22, 51))),
                      state: .timeLocked(opensAt: d(2026, 10, 24, 9, 0)), lastOpened: nil, mountPath: "~/Vault/Letter to future me.md"),
            VaultEntry(id: "recovery", name: "Recovery codes.txt", kind: .file, sizeBytes: 2_000, itemCount: nil,
                      policy: .ownerOnly(.view), state: .sealed, lastOpened: d(2026, 9, 2, 10, 0), mountPath: "~/Vault/Recovery codes.txt"),
            VaultEntry(id: "contracts", name: "Client contracts", kind: .folder, sizeBytes: 380_000_000, itemCount: 21,
                      policy: .ownerOnly(.edit), state: .sealed, lastOpened: d(2026, 9, 6, 10, 0), mountPath: "~/Vault/Client contracts"),
            VaultEntry(id: "q3-goals", name: "Q3 goals review.md", kind: .file, sizeBytes: 31_000, itemCount: nil,
                      policy: VaultEntryPolicy(access: .view, timeLock: VaultEntryTimeLock(opensAt: d(2026, 9, 12, 9, 0), openedAt: d(2026, 9, 12, 9, 0), sealedAt: d(2026, 6, 12, 9, 0))),
                      state: .sealed, lastOpened: d(2026, 9, 12, 9, 0), mountPath: "~/Vault/Q3 goals review.md"),
        ]
    }

    var activity: [VaultLogEntry] {
        items.flatMap { item in item.recent.map { VaultLogEntry(id: $0.id, time: $0.time, title: "\(item.name) · \($0.title)", detail: $0.detail, isAlert: $0.isAlert) } }
            .sorted { $0.time > $1.time }
    }

    func refresh() async {}

    private var pendingOwnerKey: String?

    func generateOwnerKey() async throws -> String {
        pendingOwnerKey = PreviewVaultStore.sampleKey
        return PreviewVaultStore.sampleKey
    }

    func commitOwnerKey() async throws {
        guard pendingOwnerKey != nil else { throw VaultUIError.noKeyGenerated }
        pendingOwnerKey = nil
        ownerKey = OwnerKeyStatus(setAt: Date())
    }

    func revealOwnerKey(_ key: String) async throws -> String {
        try requireKey(key)
        return OwnerKeyFormat.formatted(PreviewVaultStore.sampleKey)
    }

    func moveIn(sourcePath: String, policy: VaultEntryPolicy) async throws {
        let name = (sourcePath as NSString).lastPathComponent
        let state: VaultEntryState = policy.timeLock.map { .timeLocked(opensAt: $0.opensAt) } ?? .sealed
        items.append(VaultEntry(id: UUID().uuidString, name: name, kind: .folder, sizeBytes: 0, itemCount: 0,
                               policy: policy, state: state, lastOpened: nil, mountPath: "~/Vault/\(name)"))
    }

    func moveOut(id: VaultEntry.ID, destinationPath: String, keepBarrier: Bool,
                 removeFromBrowserManifest: Bool, ownerKey: String) async throws {
        try requireKey(ownerKey)
        items.removeAll { $0.id == id }
    }

    func open(id: VaultEntry.ID, mode: VaultAccessMode, window: OpenWindow, ownerKey: String) async throws {
        try requireKey(ownerKey)
        update(id) { item in
            item.state = .open(mode: mode, resealsAt: window == .untilQuit ? nil : Date().addingTimeInterval(TimeInterval(window.rawValue * 60)))
            item.sealsWhenAppQuits = window == .untilQuit
            item.lastOpened = Date()
            item.recent.insert(VaultLogEntry(time: Date(), title: mode.openedLabel, detail: "with the owner key"), at: 0)
        }
    }

    func seal(id: VaultEntry.ID) async throws {
        update(id) { item in
            item.state = item.policy.timeLock.flatMap { $0.isArmed ? .timeLocked(opensAt: $0.opensAt) : nil } ?? .sealed
            item.sealsWhenAppQuits = false
            item.recent.insert(VaultLogEntry(time: Date(), title: "Sealed", detail: "by you"), at: 0)
        }
    }

    func sealEverything() async throws {
        for item in openItems { try await seal(id: item.id) }
    }

    func extend(id: VaultEntry.ID, minutes: Int) async throws {
        update(id) { item in
            if case .open(let mode, let resealsAt?) = item.state {
                item.state = .open(mode: mode, resealsAt: resealsAt.addingTimeInterval(TimeInterval(minutes * 60)))
            }
        }
    }

    func createTimeLock(id: VaultEntry.ID, opensAt: Date, requireOwnerKeyAfter: Bool, ownerKey: String?) async throws {
        if !requireOwnerKeyAfter, item(id)?.policy.access != nil { try requireKey(ownerKey ?? "") }
        update(id) { item in
            item.policy.timeLock = VaultEntryTimeLock(opensAt: opensAt, requireOwnerKeyAfter: requireOwnerKeyAfter, sealedAt: Date())
            if !requireOwnerKeyAfter { item.policy.access = nil }
            item.state = .timeLocked(opensAt: opensAt)
        }
    }

    private func requireKey(_ key: String) throws {
        guard OwnerKeyFormat.clean(key) == PreviewVaultStore.sampleKey else {
            throw VaultUIError.wrongKey(attemptsLeft: 2)
        }
    }

    private func update(_ id: VaultEntry.ID, _ change: (inout VaultEntry) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }
}

enum VaultUIError: LocalizedError, Equatable {
    case wrongKey(attemptsLeft: Int)
    case paused(seconds: Int)
    case noKeyGenerated
    case ownerKeyIsNotAnItem
    /// The Kit's `BarrierError` text, which is a plain sentence already.
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): message
        case .wrongKey(let left): "Wrong owner key. \(left) attempt\(left == 1 ? "" : "s") left before a 30 s pause."
        case .paused(let seconds): "Wrong owner key three times. Nothing is checked for \(seconds) s."
        case .noKeyGenerated: "No owner key has been generated yet."
        case .ownerKeyIsNotAnItem: "The owner key is not an item: it cannot be opened or moved."
        }
    }
}

// MARK: - Formatting

enum Formatters {
    /// Gregorian on purpose: the sample dates and the formatter must agree whatever the Mac's
    /// calendar setting, and the mockups are drawn in Gregorian.
    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.locale = Locale(identifier: "en_GB")
        return c
    }()

    static func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min)) ?? Date()
    }

    /// "214 MB", "1.2 MB", "14 KB", "2.4 GB".
    static func bytes(_ n: Int64) -> String {
        let kb = 1_000.0, mb = kb * 1_000, gb = mb * 1_000
        let v = Double(n)
        if v >= gb { return trim(v / gb) + " GB" }
        if v >= mb { return trim(v / mb) + " MB" }
        if v >= kb { return trim(v / kb) + " KB" }
        return "\(n) B"
    }

    private static func trim(_ v: Double) -> String {
        v >= 10 || v == v.rounded() ? String(Int(v.rounded())) : String(format: "%.1f", v)
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.calendar = calendar
        f.dateFormat = format
        return f
    }

    static let shortDateFormatter = formatter("d MMM")            // 12 Sep
    static let shortDateYearFormatter = formatter("d MMM yyyy")   // 1 Jan 2027
    static let longDateFormatter = formatter("d MMM yyyy, HH:mm") // 24 Oct 2026, 09:00
    static let fullDateFormatter = formatter("EEEE d MMMM yyyy")  // Friday 1 January 2027
    static let rowDateFormatter = formatter("EEE d MMM yyyy, HH:mm") // Fri 24 Oct 2026, 09:00
    static let timeFormatter = formatter("HH:mm")
    static let dayTimeFormatter = formatter("d MMM HH:mm")
    static let monoDateFormatter = formatter("d MMM yyyy, HH:mm")
    static let menuDateFormatter = formatter("d MMM HH:mm")

    static func shortDate(_ d: Date) -> String { shortDateYearFormatter.string(from: d) }
    static func shortDay(_ d: Date) -> String { shortDateFormatter.string(from: d) }
    static func longDate(_ d: Date) -> String { longDateFormatter.string(from: d) }
    static func fullDate(_ d: Date) -> String { fullDateFormatter.string(from: d) }
    static func rowDate(_ d: Date) -> String { rowDateFormatter.string(from: d) }
    static func time(_ d: Date) -> String { timeFormatter.string(from: d) }
    static func dayTime(_ d: Date) -> String { dayTimeFormatter.string(from: d) }

    /// "Yesterday 21:14", "Now", "12 Sep", "Never".
    static func lastOpened(_ d: Date?, now: Date) -> String {
        guard let d else { return "Never" }
        if now.timeIntervalSince(d) < 90 { return "Now" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: yesterday) {
            return "Yesterday " + time(d)
        }
        return shortDay(d)
    }

    /// "104 d", "35 d 10 h", "11 min" — exact, rounded down, everywhere.
    static func remaining(_ until: Date, now: Date, hours: Bool = false) -> String {
        let seconds = max(0, until.timeIntervalSince(now))
        let days = Int(seconds / 86_400)
        let hrs = Int(seconds.truncatingRemainder(dividingBy: 86_400) / 3_600)
        if days > 0 { return hours && hrs > 0 ? "\(days) d \(hrs) h" : "\(days) d" }
        if hrs > 0 { return "\(hrs) h" }
        return "\(max(1, Int(seconds / 60))) min"
    }

    static func daysUntil(_ until: Date, now: Date) -> Int {
        max(0, Int((until.timeIntervalSince(now) / 86_400).rounded(.down)))
    }

    /// "11:42" — minutes and seconds until a reseal.
    static func countdown(_ until: Date, now: Date) -> String {
        let seconds = max(0, Int(until.timeIntervalSince(now)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// Fraction of a time-lock still to run, for the ring.
    static func ringProgress(sealedAt: Date, opensAt: Date, now: Date) -> Double {
        let total = opensAt.timeIntervalSince(sealedAt)
        guard total > 0 else { return 0 }
        return max(0, min(1, opensAt.timeIntervalSince(now) / total))
    }
}

enum PathDisplay {
    /// `/Users/me/Documents/Tax` → `~/Documents/Tax`.
    static func abbreviate(_ path: String, home: String = NSHomeDirectory()) -> String {
        path == home ? "~" : (path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)
    }
}
