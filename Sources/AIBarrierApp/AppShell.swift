import SwiftUI
import AIBarrierKit

/// The sections of the sidebar, in the drawn order: the vault first, then the M1–M7 barrier
/// demoted beneath it, then the owner key and settings pinned at the bottom.
enum AppSection: Hashable, CaseIterable {
    case vault, timeLocks, activity, aiTools, watchedFolders, ownerKey, settings

    var title: String {
        switch self {
        case .vault: "Vault"
        case .timeLocks: "Time-locks"
        case .activity: "Activity"
        case .aiTools: "AI tools"
        case .watchedFolders: "Watched folders"
        case .ownerKey: "Owner key"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .vault: "lock.square"
        case .timeLocks: "clock"
        case .activity: "waveform.path.ecg"
        case .aiTools: "hammer"
        case .watchedFolders: "folder.badge.gearshape"
        case .ownerKey: "key.horizontal"
        case .settings: "gearshape"
        }
    }
}

/// Which sheet floats over the window. One at a time, never stacked.
enum VaultSheet: Equatable {
    case moveIn(sourcePath: String)
    case moveOut(itemID: VaultEntry.ID)
    case unlock(itemID: VaultEntry.ID)
    case timeLock(itemID: VaultEntry.ID)
}

/// The moment the screens consider "now". Previews and the headless renders pin it to the
/// mockups' timestamp; the live window advances it once a second.
private struct ReferenceDateKey: EnvironmentKey {
    static let defaultValue = Date()
}

/// True while `ImageRenderer` draws a screen: it cannot draw the AppKit-backed `ScrollView`, so
/// scrolling regions lay out as plain stacks.
private struct StaticRenderKey: EnvironmentKey {
    static let defaultValue = false
}

/// Characters a preview pre-types into an owner-key entry, so the mockups' half-typed state
/// renders. Never set in the live app.
private struct SampleKeyEntryKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var referenceDate: Date {
        get { self[ReferenceDateKey.self] }
        set { self[ReferenceDateKey.self] = newValue }
    }

    var staticRender: Bool {
        get { self[StaticRenderKey.self] }
        set { self[StaticRenderKey.self] = newValue }
    }

    var sampleKeyEntry: String? {
        get { self[SampleKeyEntryKey.self] }
        set { self[SampleKeyEntryKey.self] = newValue }
    }
}

/// A vertical scroll region that degrades to a plain stack in headless renders.
struct ScrollColumn<Content: View>: View {
    @Environment(\.staticRender) private var staticRender
    @ViewBuilder var content: Content

    var body: some View {
        if staticRender {
            VStack(spacing: 0) { content }
        } else {
            ScrollView(.vertical, showsIndicators: false) { content }
        }
    }
}

/// Sidebar, content, and (on wide windows) inspector, separated by hairlines with no gap.
struct AppShell<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let showInspector = geometry.size.width >= Theme.Space.inspectorThreshold
            ZStack {
                HStack(spacing: 0) {
                    Sidebar(model: model, store: store)
                        .frame(width: Theme.Space.sidebarWidth)
                    VerticalHairline()
                    content(showInspector: showInspector)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                sheetLayer
            }
        }
        .background(Theme.Surface.canvas)
        .foregroundStyle(Theme.Ink.ink1)
        .animation(Theme.Motion.resolve(Theme.Motion.sheet, reduceMotion: reduceMotion), value: model.sheet)
    }

    @ViewBuilder private func content(showInspector: Bool) -> some View {
        switch model.section {
        case .vault: VaultScreen(model: model, store: store, showInspector: showInspector)
        case .timeLocks: TimeLocksScreen(model: model, store: store, showInspector: showInspector)
        case .activity: ActivityScreen(model: model, store: store)
        case .aiTools: AIToolsScreen(model: model)
        case .watchedFolders: WatchedFoldersScreen(model: model)
        case .ownerKey: OwnerKeyScreen(model: model, store: store)
        case .settings: SettingsView(model: model, store: store)
        }
    }

    @ViewBuilder private var sheetLayer: some View {
        if let sheet = model.sheet {
            Theme.Surface.scrim
                .ignoresSafeArea()
                .onTapGesture { model.sheet = nil }
                .transition(.opacity)
                .accessibilityHidden(true)
            Group {
                switch sheet {
                case .moveIn(let sourcePath):
                    MoveInSheet(model: model, store: store, sourcePath: sourcePath)
                case .moveOut(let itemID):
                    if let item = store.item(itemID) { MoveOutSheet(model: model, store: store, item: item) }
                case .unlock(let itemID):
                    if let item = store.item(itemID) { UnlockSheet(model: model, store: store, item: item) }
                case .timeLock(let itemID):
                    if let item = store.item(itemID) { TimeLockCreateSheet(model: model, store: store, item: item) }
                }
            }
            .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
        }
    }
}

// MARK: - Sidebar

struct Sidebar<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                // The brand mark is the status light: its seam steps when everything is sealed
                // and straightens while something is open, in sync with the menu bar.
                MarkView(sealed: store.openItems.isEmpty, size: 20)
                Text(Brand.name).font(Theme.Typography.brand).tracking(Theme.Typography.brandTracking).foregroundStyle(Theme.Ink.ink1)
            }
            .padding(.leading, 8).padding(.top, 4).padding(.bottom, 18)

            item(.vault, count: "\(store.items.count)")
            item(.timeLocks, count: "\(store.timeLockedItems.count)")
            item(.activity, count: nil)

            Text("Barrier").font(Theme.Typography.micro).tracking(Theme.Typography.microTracking).foregroundStyle(Theme.Ink.ink3)
                .padding(.leading, 10).padding(.top, 18).padding(.bottom, 6)
            item(.aiTools, count: blockedCount)
            item(.watchedFolders, count: "\(model.snapshot.folders.count)")

            Spacer(minLength: Theme.Space.x12)
            Hairline()
            footer(.ownerKey, title: "Owner key", detail: ownerKeyDetail)
            footer(.settings, title: "Settings", detail: nil)
        }
        .padding(.top, Theme.Space.titleBarInset)
        .padding([.horizontal, .bottom], Theme.Space.sidebarInset)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.Surface.s1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
    }

    private var blockedCount: String {
        let blocked = model.config?.tools.filter { $0.mode == .block }.count ?? 0
        return "\(blocked) blocked"
    }

    private var ownerKeyDetail: String? {
        guard let key = store.ownerKey else { return "Not set" }
        return "Set \(Formatters.shortDate(key.setAt)) · \(key.sealed ? "sealed" : "open")"
    }

    private func item(_ section: AppSection, count: String?) -> some View {
        let selected = model.section == section
        return Button {
            model.select(section)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: section.symbol).font(.system(size: 13, weight: .regular)).frame(width: 15)
                    .foregroundStyle(selected ? Theme.Ink.ink1 : Theme.Ink.ink2)
                Text(section.title).font(Theme.Typography.label).foregroundStyle(selected ? Theme.Ink.ink1 : Theme.Ink.ink2)
                    .lineLimit(1).layoutPriority(1)
                Spacer(minLength: Theme.Space.x4)
                if let count {
                    Text(count).font(Theme.Typography.labelRegular).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
                        .foregroundStyle(selected ? Theme.Ink.ink2 : Theme.Ink.ink3)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: Theme.Space.sidebarRowHeight)
            .frame(maxWidth: .infinity)
            .background(selected ? Theme.Light.iceSelection : Theme.Surface.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func footer(_ section: AppSection, title: String, detail: String?) -> some View {
        let selected = model.section == section
        return Button {
            model.select(section)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: section.symbol).font(.system(size: 13, weight: .regular)).frame(width: 15)
                    .foregroundStyle(selected ? Theme.Ink.ink1 : Theme.Ink.ink2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink1)
                    if let detail { Text(detail).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).lineLimit(1).minimumScaleFactor(0.85) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .padding(.top, detail == nil ? 0 : 4)
            .frame(maxWidth: .infinity)
            .background(selected ? Theme.Light.iceSelection : Theme.Surface.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, section == .ownerKey ? 10 : 0)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Content column chrome

/// The content column: a title row (title, subtitle, actions) above the screen's body, inset
/// 24 and clearing the title bar.
struct ContentColumn<Subtitle: View, Actions: View, Body: View>: View {
    var title: String
    @ViewBuilder var subtitle: Subtitle
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Body

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: Theme.Space.x4) {
                    Text(title).font(Theme.Typography.title).tracking(Theme.Typography.titleTracking).foregroundStyle(Theme.Ink.ink1)
                    subtitle.font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink2)
                }
                Spacer(minLength: Theme.Space.x16)
                HStack(spacing: Theme.Space.x8) { actions }
            }
            .padding(.bottom, 20)
            content
        }
        .padding(.top, Theme.Space.titleBarInset)
        .padding([.horizontal, .bottom], Theme.Space.contentInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.Surface.canvas)
    }
}

/// The right column: `surface-1`, a hairline on its left, 18 px inset, sections 18 apart.
struct InspectorColumn<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) {
            VerticalHairline()
            ScrollColumn {
                VStack(alignment: .leading, spacing: 18) { content }
                    .padding(.top, Theme.Space.titleBarInset)
                    .padding([.horizontal, .bottom], 18)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: Theme.Space.inspectorWidth)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Theme.Surface.s1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inspector")
    }
}

/// Title and mono path at the top of an inspector.
struct InspectorHeader: View {
    var title: String
    var path: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.x4) {
            Text(title).font(Theme.Typography.subhead).foregroundStyle(Theme.Ink.ink1).lineLimit(2)
            Text(path).font(Theme.Typography.monoMeta).foregroundStyle(Theme.Ink.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A labelled group inside an inspector.
struct InspectorSection<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: title)
            content
        }
    }
}

/// The inspector's "Recent" log: mono times, a bold verb, an alert verb in red.
struct RecentLog: View {
    var entries: [VaultLogEntry]

    var body: some View {
        VStack(spacing: 0) {
            Hairline()
            ForEach(entries) { entry in
                HStack(alignment: .top, spacing: 10) {
                    Text(Formatters.time(entry.time)).font(Theme.Typography.monoMicro).foregroundStyle(Theme.Ink.ink3)
                        .frame(width: 52, alignment: .leading).padding(.top, 1)
                    (Text(entry.title).fontWeight(.medium).foregroundColor(entry.isAlert ? Theme.Light.alert : Theme.Ink.ink1)
                        + Text(" " + entry.detail).foregroundColor(Theme.Ink.ink2))
                        .font(Theme.Typography.meta)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, Theme.Space.x8)
                .frame(maxWidth: .infinity, alignment: .leading)
                Hairline()
            }
        }
    }
}

/// The column-header strip above a list card.
struct ListHeader: View {
    var columns: [(String, CGFloat?, Bool)]   // title, fixed width (nil = flexible), trailing

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                Text(column.0).font(Theme.Typography.micro).tracking(Theme.Typography.microTracking).foregroundStyle(Theme.Ink.ink3)
                    .frame(width: column.1, alignment: column.2 ? .trailing : .leading)
                    .frame(maxWidth: column.1 == nil ? .infinity : nil, alignment: column.2 ? .trailing : .leading)
            }
        }
        .padding(.horizontal, Theme.Space.x16).padding(.vertical, Theme.Space.x8)
        .background(Theme.Surface.s2)
        .accessibilityHidden(true)
    }
}
