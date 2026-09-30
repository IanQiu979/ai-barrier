import AppKit
import SwiftUI

/// Mockup 01: the list of what is protected, one light per row, and the inspector for the
/// selected item.
struct VaultScreen<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    var showInspector: Bool
    @Environment(\.referenceDate) private var now

    private var selected: VaultEntry? { store.item(model.selectedItemID) ?? store.openItems.first ?? store.items.dropFirst().first }

    var body: some View {
        HStack(spacing: 0) {
            ContentColumn(title: "Vault") {
                subtitle
            } actions: {
                Button { moveOut() } label: { Label("Move out…", systemImage: "rectangle.portrait.and.arrow.right") }
                    .buttonStyle(.secondary).disabled(selected == nil || selected?.isOwnerKey == true)
                Button { chooseSource() } label: { Label("Move in…", systemImage: "arrow.right.to.line") }
                    .buttonStyle(.primary)
            } content: {
                list
            }
            if showInspector, let item = selected {
                VaultInspector(model: model, store: store, item: item)
            }
        }
    }

    private var subtitle: some View {
        let open = store.openItems.count
        let sealed = store.sealedCount
        return HStack(spacing: 0) {
            Text("\(store.items.count) items · \(Formatters.bytes(store.totalBytes)) · ")
            + Text(open == 0 ? "everything sealed" : "\(open) open").fontWeight(open == 0 ? .regular : .medium).foregroundColor(open == 0 ? Theme.Ink.ink2 : Theme.Ink.ink1)
            + Text(open == 0 ? "" : (sealed == store.items.count - open ? " · everything else sealed" : " · \(sealed) sealed"))
            if store.isSampleData {
                Text(" · sample data").foregroundStyle(Theme.Ink.ink3)
            }
        }
        .lineLimit(1)
    }

    private var list: some View {
        Card {
            VStack(spacing: 0) {
                ListHeader(columns: [("Item", nil, false), ("Policy", 150, false), ("State", 152, false), ("Last opened", 104, true)])
                Hairline()
                ScrollColumn {
                    VStack(spacing: 0) {
                        ForEach(Array(store.items.enumerated()), id: \.element.id) { index, item in
                            VaultRow(item: item, selected: item.id == selected?.id, now: now) {
                                model.selectedItemID = item.id
                            } open: {
                                openOrSeal(item)
                            }
                            if index < store.items.count - 1 { Hairline() }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Vault items")
    }

    private func openOrSeal(_ item: VaultEntry) {
        guard !item.isOwnerKey else { return }
        switch item.state {
        case .open: model.vaultAction("Sealing…") { try await store.seal(id: item.id) }
        case .sealed: model.sheet = .unlock(itemID: item.id)
        case .timeLocked, .refused: model.selectedItemID = item.id
        }
    }

    private func moveOut() {
        guard let item = selected, !item.isOwnerKey else { return }
        model.sheet = .moveOut(itemID: item.id)
    }

    private func chooseSource() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder or file to move into the vault"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let path = panel.url?.path { model.sheet = .moveIn(sourcePath: path) }
    }
}

/// One row: icon tile, name and mono size, policy sentence, the light, last opened.
struct VaultRow: View {
    var item: VaultEntry
    var selected: Bool
    var now: Date
    var select: () -> Void
    var open: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 0) {
                HStack(spacing: Theme.Space.x12) {
                    ItemIcon(symbol: item.kind.symbol)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(Theme.Typography.rowTitle).foregroundStyle(Theme.Ink.ink1).lineLimit(1)
                        Text(item.sizeLine).font(Theme.Typography.monoMeta).foregroundStyle(Theme.Ink.ink3).lineLimit(1)
                    }
                }
                .padding(.trailing, Theme.Space.x8)
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 0) {
                    Text(item.policy.title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink1)
                    Text(item.policy.detail(now: now)).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                }
                .lineLimit(2)
                .frame(width: 150, alignment: .leading)
                stateLabel.fixedSize().frame(width: 152, alignment: .leading)
                Text(item.isOwnerKey ? "—" : Formatters.lastOpened(item.lastOpened, now: now))
                    .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).monospacedDigit()
                    .frame(width: 104, alignment: .trailing)
            }
            .padding(.horizontal, Theme.Space.x16).padding(.vertical, Theme.Space.x8)
            .frame(minHeight: Theme.Space.rowMinHeight)
            .background(selected ? Theme.Surface.s3 : Theme.Surface.clear)
            .overlay(alignment: .leading) {
                if selected { Rectangle().fill(Theme.Light.ice).frame(width: 3) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { open() })
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(item.isOwnerKey ? "" : "Double-click to open or seal")
    }

    private var stateLabel: StateLabel {
        switch item.state {
        case .sealed:
            if let lock = item.policy.timeLock, !lock.isArmed {
                return StateLabel(state: .sealed, text: "Sealed again", note: lock.requireOwnerKeyAfter ? "owner-only" : "no key needed")
            }
            return StateLabel(state: .sealed, text: "Sealed")
        case .open(let mode, let resealsAt):
            return StateLabel(state: .open, text: mode.openedLabel, note: resealsAt.map { "\(Formatters.remaining($0, now: now)) left" } ?? (item.sealsWhenAppQuits ? "until quit" : "until sealed"))
        case .timeLocked(let opensAt):
            return StateLabel(state: .timed, text: "Sealed until \(Formatters.shortDay(opensAt))", note: Formatters.remaining(opensAt, now: now))
        case .refused(let reason):
            return StateLabel(state: .alert, text: "Refused", note: reason)
        }
    }
}

/// The inspector for a vault item: the hero light, the one Ice action, policy, what the barrier
/// is doing while it is open, and the recent log.
struct VaultInspector<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    var item: VaultEntry
    @Environment(\.referenceDate) private var now

    var body: some View {
        InspectorColumn {
            InspectorHeader(title: item.name, path: item.isOwnerKey ? "sealed by the barrier itself" : item.mountPath)
            hero
            actions
            InspectorSection(title: "Policy") {
                VStack(alignment: .leading, spacing: 10) {
                    if item.isOwnerKey {
                        KeyValueRow(key: "Access", value: "Always sealed")
                        KeyValueRow(key: "Readable by", value: "Nobody, including AI")
                        KeyValueRow(key: "On disk", value: "Public half only", mono: true)
                    } else {
                        KeyValueRow(key: "Access", value: item.policy.access.map { "Owner-only · \($0.label)" } ?? "Time-lock only")
                        KeyValueRow(key: "Reseal", value: "\(item.policy.idleMinutes) min idle or on close")
                        KeyValueRow(key: "Time-lock", value: item.policy.timeLock.map { ($0.isArmed ? "" : "Ended ") + Formatters.longDate($0.opensAt) } ?? "None")
                        KeyValueRow(key: "Size", value: item.itemCount.map { "\(Formatters.bytes(item.sizeBytes)) · \($0) items" } ?? Formatters.bytes(item.sizeBytes), mono: true)
                        KeyValueRow(key: "Encrypted", value: "AES-256 image", mono: true)
                    }
                }
            }
            if case .open = item.state {
                InspectorSection(title: "While it is open") {
                    VStack(alignment: .leading, spacing: 10) {
                        KeyValueRow(key: "AI tools", value: "\(store.barrier.blockedToolCount) blocked by the barrier")
                        if let running = store.barrier.runningNow {
                            let parts = running.components(separatedBy: " · ")
                            KeyValueRow(key: "Running now", value: parts.first ?? running, detail: parts.dropFirst().first)
                        } else {
                            KeyValueRow(key: "Running now", value: "No catalogued tool")
                        }
                        KeyValueRow(key: "Browser", value: "Uploads blocked (\(store.barrier.browserBlockedFileCount) files)")
                    }
                }
            }
            if !item.recent.isEmpty {
                InspectorSection(title: "Recent") { RecentLog(entries: item.recent) }
            }
        }
    }

    @ViewBuilder private var hero: some View {
        switch item.state {
        case .open(let mode, let resealsAt):
            HeroLight(state: .open, title: mode.openedLabel, subtitle: resealsAt.map { "Reseals in \(Formatters.countdown($0, now: now)), or when you close it" } ?? (item.sealsWhenAppQuits ? "Reseals when this app quits, or when you close it" : "Stays open until you seal it"))
        case .sealed:
            HeroLight(state: .sealed, title: "Sealed", subtitle: item.isOwnerKey ? "AI can never read it" : "No plain copy exists")
        case .timeLocked(let opensAt):
            HeroLight(state: .timed, title: "Opens regardless", subtitle: "\(Formatters.fullDate(opensAt)), \(Formatters.time(opensAt)) · in \(Formatters.daysUntil(opensAt, now: now)) days")
        case .refused(let reason):
            HeroLight(state: .alert, title: "Refused", subtitle: reason)
        }
    }

    @ViewBuilder private var actions: some View {
        VStack(spacing: 10) {
            switch item.state {
            case .open:
                Button("Seal now") { model.vaultAction("Sealing…") { try await store.seal(id: item.id) } }
                    .buttonStyle(.primaryFill).disabled(model.busy)
                Button("Extend by 15 minutes") { model.vaultAction("Extending…") { try await store.extend(id: item.id, minutes: 15) } }
                    .buttonStyle(.secondaryFill).disabled(model.busy)
            case .sealed where !item.isOwnerKey:
                Button(item.policy.access == nil ? "Open…" : "Open with the owner key…") { model.sheet = .unlock(itemID: item.id) }
                    .buttonStyle(.primaryFill)
                Button("Time-lock…") { model.sheet = .timeLock(itemID: item.id) }
                    .buttonStyle(.secondaryFill)
            case .timeLocked:
                Button("Open now — unavailable") {}.buttonStyle(.secondaryFill).disabled(true)
            default:
                EmptyView()
            }
        }
    }
}

#Preview("01 · Vault") {
    PreviewHost(section: .vault)
}
