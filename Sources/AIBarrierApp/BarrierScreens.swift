import AppKit
import SwiftUI
import AIBarrierKit

// The M1–M7 barrier, demoted beneath the vault: the AI-tools catalog, the watched folders and
// the live feed. Restyled into the instrument, not removed; every action the M5 dashboard had
// is still here.

// MARK: - Activity

/// Three panes: the vault's own trail (what opened, sealed, refused or fired, and who asked),
/// the live feed of catalogued tools with the kernel's verdict, and the event log.
struct ActivityScreen<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store

    var body: some View {
        ContentColumn(title: "Activity") {
            Text(subtitle)
        } actions: {
            BusyIndicator(model: model)
            Button("Show full log") { model.revealFullLog() }.buttonStyle(.secondary)
        } content: {
            ScrollColumn {
                VStack(alignment: .leading, spacing: Theme.Space.x16) {
                    RootOutOfDateNotice(model: model)
                    vaultTrail
                    liveFeed
                    eventLog
                }
            }
        }
    }

    /// Newest first, the day on the left, the same bold-verb line the inspector uses.
    private var vaultTrail: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Vault")
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    if store.activity.isEmpty {
                        Text("Nothing has happened in the vault yet.").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                            .padding(Theme.Space.cardPadding)
                    } else {
                        ForEach(Array(store.activity.prefix(40).enumerated()), id: \.element.id) { index, entry in
                            HStack(alignment: .top, spacing: 10) {
                                Text(Formatters.dayTime(entry.time)).font(Theme.Typography.monoMicro).foregroundStyle(Theme.Ink.ink3)
                                    .frame(width: 92, alignment: .leading).padding(.top, 1)
                                (Text(entry.title).fontWeight(.medium).foregroundColor(entry.isAlert ? Theme.Light.alert : Theme.Ink.ink1)
                                    + Text(" " + entry.detail).foregroundColor(Theme.Ink.ink2))
                                    .font(Theme.Typography.meta)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, Theme.Space.x16).padding(.vertical, Theme.Space.x8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if index < min(store.activity.count, 40) - 1 { Hairline() }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Vault activity")
    }

    private var subtitle: String {
        let running = model.snapshot.activity.filter { !$0.processes.isEmpty }
        let denied = running.filter { $0.verdict == .denied }.count
        if running.isEmpty { return "No catalogued AI tool is running" }
        return "\(running.count) running · \(denied) denied by the kernel"
    }

    private var liveFeed: some View {
        Card {
            VStack(spacing: 0) {
                ListHeader(columns: [("Tool", nil, false), ("Processes", 220, false), ("Verdict", 140, false)])
                Hairline()
                ForEach(Array(model.snapshot.activity.enumerated()), id: \.element.id) { index, row in
                    // Running tools get a full row; idle ones the compact 28 px row.
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 0) {
                            Text(row.tool.name).font(row.processes.isEmpty ? Theme.Typography.label : Theme.Typography.rowTitle)
                                .foregroundStyle(row.processes.isEmpty ? Theme.Ink.ink2 : Theme.Ink.ink1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(row.processes.isEmpty ? "—" : row.processes.map { "pid \($0.pid)" }.joined(separator: ", "))
                                .font(Theme.Typography.monoMeta).foregroundStyle(Theme.Ink.ink3).lineLimit(1)
                                .frame(width: 220, alignment: .leading)
                            StateLabel(state: StateLight(row.verdict), text: row.verdict.rawValue).frame(width: 140, alignment: .leading)
                        }
                        if let note = row.note {
                            Text(note).font(Theme.Typography.monoSmall).foregroundStyle(Theme.Ink.ink2).lineLimit(2)
                        }
                    }
                    .padding(.horizontal, Theme.Space.x16).padding(.vertical, row.processes.isEmpty ? 4 : Theme.Space.x8)
                    .frame(minHeight: row.processes.isEmpty ? 28 : 44)
                    if index < model.snapshot.activity.count - 1 { Hairline() }
                }
            }
        }
    }

    private var eventLog: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Recent")
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    if model.snapshot.events.isEmpty {
                        Text("No activity recorded yet.").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                            .padding(Theme.Space.cardPadding)
                    } else {
                        ForEach(Array(model.snapshot.events.enumerated()), id: \.offset) { index, event in
                            Text(event.line).font(Theme.Typography.monoMicro).foregroundStyle(Theme.Ink.ink2)
                                .textSelection(.enabled).lineLimit(2)
                                .padding(.horizontal, Theme.Space.x16).padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if index < model.snapshot.events.count - 1 { Hairline() }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - AI tools

/// The catalog with each tool's mode, and one-click launches inside the barrier.
struct AIToolsScreen: View {
    @ObservedObject var model: AppModel

    private var tools: [ToolSpec] { model.config?.tools ?? [] }

    var body: some View {
        ContentColumn(title: "AI tools") {
            Text("\(tools.filter { $0.mode == .block }.count) blocked · \(tools.filter { $0.mode == .alert }.count) alert only · \(tools.filter { $0.mode == .off }.count) off")
        } actions: {
            BusyIndicator(model: model)
        } content: {
            ScrollColumn {
                VStack(alignment: .leading, spacing: Theme.Space.x16) {
                    RootOutOfDateNotice(model: model)
                    if !model.configEditable {
                        Text("The hardened daemon owns the active policy. Change the user config in Terminal, then run sudo ai-barrier install --system to apply it.")
                            .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                    }
                    catalog
                    launchPanel
                    Text("The built-in catalog only; custom tools are not available yet.")
                        .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
                }
            }
        }
    }

    private var catalog: some View {
        Card {
            VStack(spacing: 0) {
                ListHeader(columns: [("Tool", nil, false), ("Installed", 120, false), ("Mode", 220, false)])
                Hairline()
                ForEach(Array(tools.enumerated()), id: \.element.id) { index, tool in
                    HStack(spacing: 0) {
                        StateLabel(state: StateLight(tool.mode), text: tool.name).frame(maxWidth: .infinity, alignment: .leading)
                        Text(tool.isInstalled ? "Installed" : "Not installed").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
                            .frame(width: 120, alignment: .leading)
                        Segmented(options: ToolMode.allCases.map { ($0, $0.rawValue.capitalized) },
                                  selection: Binding(get: { tool.mode }, set: { model.setToolMode(id: tool.id, mode: $0) }), fill: true)
                            .frame(width: 220)
                            .disabled(!model.configEditable || model.busy)
                    }
                    .padding(.horizontal, Theme.Space.x16).padding(.vertical, Theme.Space.x8)
                    .frame(minHeight: 44)
                    if index < tools.count - 1 { Hairline() }
                }
            }
        }
    }

    @ViewBuilder private var launchPanel: some View {
        if !model.snapshot.launchTools.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: "Open inside the barrier")
                HStack(spacing: Theme.Space.x8) {
                    ForEach(model.snapshot.launchTools, id: \.id) { tool in
                        Button { model.launch(tool) } label: { Label(tool.name, systemImage: "lock.open") }
                            .buttonStyle(.secondary).disabled(model.busy)
                    }
                }
            }
        }
    }
}

// MARK: - Watched folders

/// The M1–M7 protected folders: watched (locked while an unsandboxed tool runs) and the legacy
/// Touch-ID-era vaults, with their effective state and the open/close action.
struct WatchedFoldersScreen: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ContentColumn(title: "Watched folders") {
            Text(subtitle)
        } actions: {
            BusyIndicator(model: model)
            Button("Closed folder…") { chooseFolder(mode: .closedUntilHuman) }
                .buttonStyle(.secondary).disabled(!model.configEditable || model.busy)
            Button { chooseFolder(mode: .openUntilAI) } label: { Label("Watch a folder…", systemImage: "plus") }
                .buttonStyle(.primary).disabled(!model.configEditable || model.busy)
        } content: {
            VStack(alignment: .leading, spacing: Theme.Space.x16) {
                RootOutOfDateNotice(model: model)
                LegacyVaultNotice(model: model)
                list
                Text("A watched folder locks while any unsandboxed AI tool runs and is excluded from Spotlight and browser uploads. Items in the vault above are encrypted instead.")
                    .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
            }
        }
    }

    private var subtitle: String {
        let rows = model.snapshot.folders
        let locked = rows.filter { $0.state == .closed }.count
        if rows.isEmpty { return "Nothing watched yet" }
        return "\(rows.count) protected · \(locked) closed right now"
    }

    private var list: some View {
        Card {
            VStack(spacing: 0) {
                ListHeader(columns: [("Folder", nil, false), ("Mode", 120, false), ("State", 152, false), ("", 90, true)])
                Hairline()
                if model.snapshot.folders.isEmpty {
                    Text("Protect a folder to start.").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                        .padding(Theme.Space.cardPadding).frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(Array(model.snapshot.folders.enumerated()), id: \.element.id) { index, row in
                    HStack(spacing: 0) {
                        HStack(spacing: Theme.Space.x12) {
                            ItemIcon(symbol: "folder")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.folder.name).font(Theme.Typography.rowTitle).foregroundStyle(Theme.Ink.ink1).lineLimit(1)
                                Text(PathDisplay.abbreviate(row.folder.folder)).font(Theme.Typography.monoMeta).foregroundStyle(Theme.Ink.ink3)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .padding(.trailing, Theme.Space.x8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(row.folder.isVault ? "Closed until you" : "Watched").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                            .frame(width: 120, alignment: .leading)
                        stateLabel(row).frame(width: 152, alignment: .leading)
                        Group {
                            if row.folder.isVault {
                                Button(row.state == .open ? "Close" : "Open") { model.toggleVault(row.folder) }
                                    .buttonStyle(.secondary).disabled(model.busy)
                            }
                        }
                        .frame(width: 90, alignment: .trailing)
                    }
                    .padding(.horizontal, Theme.Space.x16).padding(.vertical, Theme.Space.x8)
                    .frame(minHeight: Theme.Space.rowMinHeight)
                    if index < model.snapshot.folders.count - 1 { Hairline() }
                }
            }
        }
    }

    private func stateLabel(_ row: FolderActivity) -> StateLabel {
        if row.folder.isVault {
            return row.state == .open ? StateLabel(state: .open, text: "Open now") : StateLabel(state: .sealed, text: "Closed")
        }
        return row.state == .closed ? StateLabel(state: .sealed, text: "Locked", note: "AI tool running")
                                    : StateLabel(state: .off, text: "Open", note: "no AI tool running")
    }

    private func chooseFolder(mode: FolderMode) {
        let panel = NSOpenPanel()
        panel.title = mode == .closedUntilHuman ? "Choose an empty folder to keep closed" : "Choose a folder to protect"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let path = panel.url?.path { model.addFolder(path, as: mode) }
    }
}

// MARK: - Shared notices

/// "Working…" beside the title while a privileged or long action runs.
struct BusyIndicator: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let working = model.busyMessage {
            HStack(spacing: Theme.Space.x8) {
                ProgressView().controlSize(.small)
                Text(working).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
            }
        }
    }
}

/// A closed folder whose image password is still under the Touch-ID-era wrap: the owner key
/// cannot open it until its recovery key is typed once in Terminal. There is no silent path — the
/// old wrap opens only after a fingerprint, and the app has none (docs/FINDINGS.md §21).
struct LegacyVaultNotice: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if !model.legacyFolderVaults.isEmpty {
            Statement(state: .alert,
                      text: Text("\(model.legacyFolderVaults.count == 1 ? "One closed folder is" : "\(model.legacyFolderVaults.count) closed folders are") still wrapped the old way: ")
                        + Text(model.legacyFolderVaults.map(\.name).joined(separator: ", ")).fontWeight(.medium) + Text("."),
                      detail: "Run ai-barrier vault rewrap --folder <name> in Terminal and type the recovery key printed when it was created. Until then the owner key does not open it.",
                      font: Theme.Typography.label)
        }
    }
}

/// The app config differs from the running root daemon: a red-lit statement, not a red fill.
struct RootOutOfDateNotice: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.rootConfigOutOfDate {
            Statement(state: .alert,
                      text: Text("The app config differs from the active root daemon."),
                      detail: "Run sudo ai-barrier install --system in Terminal to apply it.",
                      font: Theme.Typography.label)
        }
    }
}

#Preview("Activity") { PreviewHost(section: .activity) }
#Preview("AI tools") { PreviewHost(section: .aiTools) }
#Preview("Watched folders") { PreviewHost(section: .watchedFolders) }
