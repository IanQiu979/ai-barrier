import AppKit
import SwiftUI
import AIBarrierKit

// The four sheets: move in (02), move out (03), open with the owner key (05), time-lock (06).
// Each is one sheet, not a wizard; each ends in one Ice button that names the outcome.

// MARK: - 02 · Move into the vault

struct MoveInSheet<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    var sourcePath: String
    @State private var timeLock = false
    @State private var mode: VaultAccessMode = .edit
    @State private var opensAt: Date = Date().addingTimeInterval(30 * 86_400)
    /// nil while the folder is still being measured off the main actor.
    @State private var sourceInfo: SourceInfo?
    @Environment(\.referenceDate) private var now
    @Environment(\.staticRender) private var staticRender

    struct SourceInfo: Sendable { var itemCount: Int?; var bytes: Int64 }

    private var name: String { (sourcePath as NSString).lastPathComponent }
    private var parent: String { PathDisplay.abbreviate((sourcePath as NSString).deletingLastPathComponent) }
    private var isFolder: Bool {
        var isDir: ObjCBool = false
        return sourceInfo.map { $0.itemCount != nil }
            ?? (FileManager.default.fileExists(atPath: sourcePath, isDirectory: &isDir) ? isDir.boolValue : true)
    }

    var body: some View {
        SheetChrome(title: "Move into the vault",
                    lead: "The \(isFolder ? "folder" : "file") leaves \(parent) and becomes ciphertext on disk. It comes back out only on your terms.") {
            SheetItemCard(symbol: isFolder ? "folder" : "doc", name: name, meta: meta,
                          arrowTitle: "→ Vault", arrowDetail: "encrypted, sealed")
                .padding(.top, 20)
            HStack(alignment: .top, spacing: 10) {
                ChoiceCard(state: .sealed, selected: !timeLock, title: "Owner-only",
                           text: "Only your owner key opens it. AI tools, other apps and the barrier itself get nothing.") {
                    timeLock = false
                } control: {
                    Segmented(options: [(VaultAccessMode.edit, "Edit"), (.view, "View")], selection: $mode)
                }
                ChoiceCard(state: .timed, selected: timeLock, title: "Time-lock",
                           text: "Sealed until a date. Opens then whether or not you are here — not even your key opens it sooner.") {
                    timeLock = true
                } control: {
                    if timeLock, staticRender {
                        Text("\(Formatters.shortDate(opensAt)), \(Formatters.time(opensAt))").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink1)
                    } else if timeLock {
                        DatePicker("Opens", selection: $opensAt, in: now..., displayedComponents: [.date, .hourAndMinute])
                            .datePickerStyle(.compact).labelsHidden().font(Theme.Typography.meta)
                    } else {
                        Button("Add a date…") { timeLock = true }.buttonStyle(.secondary)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 20)
            Statement(state: timeLock ? .timed : .sealed, text: statement, detail: detail)
                .padding(.top, 20)
            SheetFooter(note: sourceInfo.map { "Vault uses AES-256 · needs \(Formatters.bytes($0.bytes)) free" } ?? "Vault uses AES-256 · measuring…",
                        cancel: { model.sheet = nil }) {
                Button(timeLock ? "Seal until \(Formatters.shortDate(opensAt))" : "Move in") { moveIn() }
                    .buttonStyle(.primary).keyboardShortcut(.defaultAction).disabled(model.busy)
            }
        }
        .task(id: sourcePath) {
            // Sample data has no folder on disk; show the mockup's numbers instead of "0 B".
            if store.isSampleData, !FileManager.default.fileExists(atPath: sourcePath) {
                sourceInfo = SourceInfo(itemCount: 38, bytes: 214_000_000)
                return
            }
            // A full tree walk with a size per file; a large folder must never freeze the window.
            let path = sourcePath
            let info = await Task.detached(priority: .userInitiated) { MoveInSheet.inspect(path) }.value
            if !Task.isCancelled { sourceInfo = info }
        }
    }

    private var meta: String {
        var parts = [PathDisplay.abbreviate(sourcePath)]
        guard let sourceInfo else { parts.append("measuring…"); return parts.joined(separator: " · ") }
        if let count = sourceInfo.itemCount { parts.append("\(count) items") }
        parts.append(Formatters.bytes(sourceInfo.bytes))
        return parts.joined(separator: " · ")
    }

    private var statement: Text {
        if timeLock {
            return Text("After this, ") + Text(name).fontWeight(.medium)
                + Text(" is sealed until ") + Text("\(Formatters.fullDate(opensAt)) at \(Formatters.time(opensAt))").fontWeight(.medium)
                + Text(" and opens then whether or not you are here.")
        }
        return Text("After this, ") + Text(name).fontWeight(.medium)
            + Text(" is sealed. Only your owner key opens it, for \(mode == .edit ? "editing" : "reading"), and it reseals after 15 minutes idle.")
    }

    private var detail: String {
        "The copy in \(parent) is removed once the vault copy is verified. Spotlight, Apple Intelligence and browser uploads never see it."
    }

    private func moveIn() {
        let policy = timeLock
            ? VaultEntryPolicy(access: nil, timeLock: VaultEntryTimeLock(opensAt: opensAt, sealedAt: Date()))
            : VaultEntryPolicy.ownerOnly(mode)
        let path = sourcePath
        model.vaultAction("Moving \(name) into the vault…") {
            try await store.moveIn(sourcePath: path, policy: policy)
            model.sheet = nil
        }
    }

    nonisolated static func inspect(_ path: String) -> SourceInfo {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return SourceInfo(itemCount: nil, bytes: 0) }
        if !isDir.boolValue {
            let size = (try? fm.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
            return SourceInfo(itemCount: nil, bytes: size)
        }
        var count = 0
        var bytes: Int64 = 0
        if let e = fm.enumerator(atPath: path) {
            for case let sub as String in e {
                let full = (path as NSString).appendingPathComponent(sub)
                var subDir: ObjCBool = false
                if fm.fileExists(atPath: full, isDirectory: &subDir), !subDir.boolValue {
                    count += 1
                    bytes += (try? fm.attributesOfItem(atPath: full)[.size] as? Int64) ?? 0
                }
            }
        }
        return SourceInfo(itemCount: count, bytes: bytes)
    }
}

/// A policy choice as a card: its light, a title, the consequence, and its own control.
struct ChoiceCard<Control: View>: View {
    var state: StateLight
    var selected: Bool
    var title: String
    var text: String
    var choose: () -> Void
    @ViewBuilder var control: Control

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Space.x8) {
                StatusLight(state: selected ? state : .off)
                Text(title).font(Theme.Typography.rowTitle).foregroundStyle(Theme.Ink.ink1)
            }
            Text(text).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2).lineSpacing(2)
                .padding(.top, 6).fixedSize(horizontal: false, vertical: true)
            if Control.self != EmptyView.self { control.padding(.top, 12) }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.Surface.s2, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .stroke(selected ? Theme.Light.choiceEdge(state) : Theme.Line.l2))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .stroke(selected ? Theme.Light.choiceInset(state) : Theme.Surface.clear).padding(1))
        .contentShape(Rectangle())
        .onTapGesture(perform: choose)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - 03 · Move out of the vault

struct MoveOutSheet<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    var item: VaultEntry
    @State private var keepBarrier = true
    @State private var removeFromManifest = false
    @State private var key = ""
    /// The folder it goes back into: where it came from unless the human chooses another.
    @State private var destinationDir: String?
    @Environment(\.referenceDate) private var now

    private var defaultDir: String {
        let original = item.originalPath.isEmpty ? NSHomeDirectory() + "/Documents/" + item.name : item.originalPath
        return (original as NSString).deletingLastPathComponent
    }
    private var destination: String { PathDisplay.abbreviate(destinationDir ?? defaultDir) }
    private var isOpen: Bool { if case .open = item.state { true } else { false } }

    var body: some View {
        SheetChrome(title: "Move out of the vault",
                    lead: "It goes back to the filesystem as plain files. Outside the vault, anything running as you can read it.") {
            SheetItemCard(symbol: item.kind.symbol, name: item.name, meta: meta,
                          arrowTitle: "→ \(destination)", arrowDetail: "plain files")
                .padding(.top, 20)
            HStack {
                Text(destinationDir == nil ? "Back where it came from." : "Into the folder you chose.")
                    .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
                Spacer()
                Button("Choose a folder…") { chooseDestination() }.buttonStyle(.secondary)
            }
            .padding(.top, 10)
            ToggleRow(title: "Keep the barrier on the folder after it leaves",
                      detail: "Watched folder: locked while any unsandboxed AI tool runs, and excluded from Spotlight and browser uploads.",
                      isOn: $keepBarrier)
                .padding(.top, 14)
                .disabled(item.kind != .folder)
            ToggleRow(title: "Also refresh the browser manifest now",
                      detail: "The manifest hashes what the watched folders hold. On, it is recomputed now; off, the hashes it already has stay refused in the browser until the watcher's next refresh.",
                      isOn: $removeFromManifest)
            VStack(alignment: .leading, spacing: 6) {
                Text("Owner key").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink2)
                OwnerKeyEntry(text: $key)
            }
            .padding(.top, 16)
            SheetFooter(note: isOpen ? "It is open — seal it first" : "Nothing moves until the key is accepted", cancel: { model.sheet = nil }) {
                Button("Move out") { moveOut() }
                    .buttonStyle(.primary).keyboardShortcut(.defaultAction)
                    .disabled(!OwnerKeyFormat.isComplete(key) || model.busy || isOpen)
            }
        }
    }

    private var meta: String {
        var parts: [String] = []
        if let count = item.itemCount { parts.append("\(count) items") }
        parts.append(Formatters.bytes(item.sizeBytes))
        if let lock = item.policy.timeLock { parts.append("sealed since \(Formatters.shortDay(lock.sealedAt))") }
        else if let last = item.lastOpened { parts.append("sealed since \(Formatters.shortDay(last))") }
        return parts.joined(separator: " · ")
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.title = "Choose the folder \(item.name) goes back into"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: defaultDir)
        if panel.runModal() == .OK, let path = panel.url?.path { destinationDir = path }
    }

    private func moveOut() {
        let id = item.id, keep = keepBarrier, remove = removeFromManifest, typed = OwnerKeyFormat.clean(key)
        let dir = destinationDir ?? defaultDir
        model.vaultAction("Moving \(item.name) out…") {
            try await store.moveOut(id: id, destinationPath: dir, keepBarrier: keep,
                                    removeFromBrowserManifest: remove, ownerKey: typed)
            model.sheet = nil
        }
    }
}

// MARK: - 05 · Open with the owner key

struct UnlockSheet<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    var item: VaultEntry
    @State private var key = ""
    /// Read-only by default: the captain's call.
    @State private var mode: VaultAccessMode = .view
    @State private var window: OpenWindow = .idle15

    /// A time-lock-only item whose date has passed opens without a key: nobody is asked.
    private var needsKey: Bool { item.policy.access != nil }

    var body: some View {
        SheetChrome(title: "Open \(item.name)",
                    lead: needsKey ? "Enter your owner key. The vault opens for a window and reseals on its own."
                                   : "Its time-lock has ended and it carries no owner-only half: it opens without a key, for a window, and reseals on its own.",
                    width: 520) {
            if needsKey { OwnerKeyEntry(text: $key).padding(.top, 22) }
            HStack(alignment: .top, spacing: Theme.Space.x12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Open as").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink2)
                    Segmented(options: [(VaultAccessMode.edit, "Editing"), (.view, "Read-only")], selection: $mode, fill: true)
                        .disabled(item.policy.access == .view)
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 6) {
                    Text("For").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink2)
                    DropdownWell(options: OpenWindow.allCases.map { ($0, $0.label) }, selection: $window)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.top, 20)
            Statement(state: .open,
                      text: Text("While it is open, plain files exist at ") + Text(item.mountPath).fontWeight(.medium) + Text("."),
                      detail: "The barrier keeps \(store.barrier.blockedToolCount) AI tool\(store.barrier.blockedToolCount == 1 ? "" : "s") out of that path; a tool that appears anyway ejects the vault. The window closes on idle, on quit, or when you press Seal.")
                .padding(.top, 20)
            SheetFooter(note: needsKey ? "Paste a key with ⌘V" : "No key required · time-lock ended", cancel: { model.sheet = nil }) {
                Button(mode == .edit ? "Open for editing" : "Open read-only") { open() }
                    .buttonStyle(.primary).keyboardShortcut(.defaultAction)
                    .disabled((needsKey && !OwnerKeyFormat.isComplete(key)) || model.busy)
            }
        }
        .onAppear { if item.policy.access == .view { mode = .view } }
    }

    private func open() {
        let id = item.id, chosen = mode, chosenWindow = window, typed = OwnerKeyFormat.clean(key)
        model.vaultAction("Opening \(item.name)…") {
            try await store.open(id: id, mode: chosen, window: chosenWindow, ownerKey: typed)
            model.sheet = nil
            model.selectedItemID = id
        }
    }
}

// MARK: - 06 · Create a time-lock

struct TimeLockCreateSheet<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    var item: VaultEntry
    @State private var preset: Preset = .month
    @State private var opensAt: Date
    @State private var requireKeyAfter = true
    /// Typed only when the item is owner-only now and the lock drops that half (the password is
    /// then resealed for the unattended opening, which the key alone permits).
    @State private var key = ""
    @Environment(\.referenceDate) private var now
    @Environment(\.staticRender) private var staticRender

    /// The captain's audit line (2026-09-19): a time-lock alone is not owner-only.
    static var clockNotKey: String { "Sealed by the clock, not by your key — add Owner-only if this must be unreadable until then." }

    private var needsKey: Bool { !requireKeyAfter && item.policy.access != nil }

    enum Preset: CaseIterable, Hashable {
        case week, month, quarter, year, date
        var label: String {
            switch self {
            case .week: "1 week"
            case .month: "1 month"
            case .quarter: "3 months"
            case .year: "1 year"
            case .date: "A date…"
            }
        }
        func date(from now: Date) -> Date? {
            let cal = Formatters.calendar
            let atNine: (Date) -> Date = { cal.date(bySettingHour: 9, minute: 0, second: 0, of: $0) ?? $0 }
            switch self {
            case .week: return cal.date(byAdding: .day, value: 7, to: now).map(atNine)
            case .month: return cal.date(byAdding: .month, value: 1, to: now).map(atNine)
            case .quarter: return cal.date(byAdding: .month, value: 3, to: now).map(atNine)
            case .year: return cal.date(byAdding: .year, value: 1, to: now).map(atNine)
            case .date: return nil
            }
        }
    }

    init(model: AppModel, store: Store, item: VaultEntry, initialDate: Date? = nil) {
        self.model = model
        self.store = store
        self.item = item
        // An item that already carries an armed lock shows that date (it can only move later);
        // an ended lock, or none, starts a month from now.
        if let initialDate = initialDate ?? item.policy.timeLock.flatMap({ $0.isArmed ? $0.opensAt : nil }) {
            _opensAt = State(initialValue: initialDate)
            _preset = State(initialValue: .date)
        } else {
            _opensAt = State(initialValue: Preset.month.date(from: Date()) ?? Date())
        }
    }

    var body: some View {
        SheetChrome(title: "Time-lock \(item.name)",
                    lead: "Seal it until a date. It opens then, on the clock, whether or not you are here — the app does not need to be running.",
                    width: 580) {
            SheetItemCard(symbol: item.kind.symbol, name: item.name, meta: meta,
                          arrowTitle: "sealed now", arrowDetail: requireKeyAfter ? "then owner-only" : "then plain")
                .padding(.top, 20)
            VStack(alignment: .leading, spacing: 10) {
                Text("Sealed until").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink2)
                HStack(spacing: 6) {
                    ForEach(Preset.allCases, id: \.self) { option in
                        PresetChip(label: option.label, selected: preset == option) {
                            preset = option
                            if let date = option.date(from: now) { opensAt = date }
                        }
                    }
                }
                HStack(spacing: 10) {
                    InputWell(focused: preset == .date) {
                        HStack {
                            if staticRender {
                                Text(Formatters.fullDate(opensAt)).font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink1)
                            } else {
                                DatePicker("Opens on", selection: $opensAt, in: now..., displayedComponents: .date)
                                    .datePickerStyle(.field).labelsHidden().font(Theme.Typography.labelRegular)
                            }
                            Spacer()
                            Image(systemName: "calendar").font(.system(size: 12)).foregroundStyle(Theme.Ink.ink3)
                        }
                    }
                    InputWell {
                        HStack {
                            if staticRender {
                                Text(Formatters.time(opensAt)).font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink1)
                            } else {
                                DatePicker("Opens at", selection: $opensAt, displayedComponents: .hourAndMinute)
                                    .datePickerStyle(.field).labelsHidden().font(Theme.Typography.labelRegular)
                            }
                            Spacer()
                            Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.Ink.ink3)
                        }
                    }
                    .frame(width: 160)
                }
                .onChange(of: opensAt) { _ in if preset != .date, preset.date(from: now) != opensAt { preset = .date } }
            }
            .padding(.top, 16)
            Statement(state: .timed,
                      text: Text("Opens ") + Text("\(Formatters.fullDate(opensAt)) at \(Formatters.time(opensAt))").fontWeight(.medium) + Text(" whether or not you are here."),
                      detail: "Not even your owner key opens it sooner. Until then it is ciphertext on disk; the background agent holds the timer and opens it on time even when this app is closed.")
                .padding(.top, 20)
            ToggleRow(title: "Owner-only: require the owner key again after it opens",
                      detail: requireKeyAfter
                        ? "Until the date nothing opens it, not even your key; then it is owner-only · \((item.policy.access ?? .view).label.lowercased())."
                        : "It opens plainly, into a watched folder.\(item.policy.access == nil ? "" : " Dropping owner-only needs the key now.")",
                      isOn: $requireKeyAfter)
                .padding(.top, 14)
            HStack(alignment: .top, spacing: Theme.Space.x8) {
                StatusLight(state: requireKeyAfter ? .sealed : .timed).padding(.top, 4)
                Text(TimeLockCreateSheet.clockNotKey).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
            if needsKey {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Owner key").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink2)
                    OwnerKeyEntry(text: $key, autofocus: false)
                }
                .padding(.top, 14)
            }
            SheetFooter(note: "\(Formatters.daysUntil(opensAt, now: now)) days · timer held by the agent", cancel: { model.sheet = nil }) {
                Button("Seal until \(Formatters.shortDate(opensAt))") { create() }
                    .buttonStyle(.primary).keyboardShortcut(.defaultAction)
                    .disabled(opensAt <= now || model.busy || (needsKey && !OwnerKeyFormat.isComplete(key)))
            }
        }
    }

    private var meta: String {
        var parts: [String] = []
        if let count = item.itemCount { parts.append("\(count) items") }
        parts.append(Formatters.bytes(item.sizeBytes))
        if let access = item.policy.access { parts.append("currently owner-only · \(access.label.lowercased())") }
        return parts.joined(separator: " · ")
    }

    private func create() {
        let id = item.id, date = opensAt, require = requireKeyAfter
        let typed: String? = needsKey ? OwnerKeyFormat.clean(key) : nil
        model.vaultAction("Sealing \(item.name) until \(Formatters.shortDate(date))…") {
            try await store.createTimeLock(id: id, opensAt: date, requireOwnerKeyAfter: require, ownerKey: typed)
            model.sheet = nil
            model.section = .timeLocks
            model.selectedTimeLockID = id
        }
    }
}

#Preview("02 · Move in") { PreviewHost(section: .vault, sheet: .moveIn(sourcePath: PreviewHost.sampleSourcePath)) }
#Preview("03 · Move out") { PreviewHost(section: .vault, sheet: .moveOut(itemID: "contracts"), selected: "contracts") }
#Preview("05 · Owner key unlock") { PreviewHost(section: .vault, sheet: .unlock(itemID: "tax-2025"), selected: "tax-2025") }
#Preview("06 · Time-lock create") { PreviewHost(section: .timeLocks, sheet: .timeLock(itemID: "journal")) }
