import AppKit
import SwiftUI
import AIBarrierKit

struct DashboardView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if model.rootConfigOutOfDate {
                    Label("The app config differs from the active root daemon. Run sudo ai-barrier install --system in Terminal to apply it.",
                          systemImage: "exclamationmark.shield.fill")
                        .font(.callout.weight(.medium)).foregroundStyle(VaultTheme.red)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(VaultTheme.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }
                HStack(alignment: .top, spacing: 16) {
                    toolSummary
                    folderSummary
                }
                activityFeed
                launchPanel
                eventPanel
            }
            .padding(22)
        }
        .background(VaultTheme.background)
        .foregroundStyle(VaultTheme.primary)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("AI Barrier").font(.system(size: 26, weight: .bold))
                Text("Kernel-backed protection for local AI tools").foregroundStyle(VaultTheme.secondary)
            }
            Spacer()
            if let working = model.busyMessage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(working).font(.callout).foregroundStyle(VaultTheme.secondary)
                }
            }
            StatePill(text: overallState, color: VaultTheme.color(for: model.snapshot.accent))
        }
    }

    private var overallState: String {
        switch model.snapshot.accent {
        case .protected: "Protected"
        case .open: "Vault open"
        case .alert: "Attention"
        }
    }

    private var toolSummary: some View {
        VaultCard(title: "Tools") {
            VStack(spacing: 0) {
                ForEach(model.config?.tools ?? [], id: \.id) { tool in
                    HStack(spacing: 10) {
                        Circle().fill(VaultTheme.color(for: tool.mode)).frame(width: 7, height: 7)
                        Text(tool.name).lineLimit(1)
                        Spacer(minLength: 8)
                        Picker("Mode for \(tool.name)", selection: Binding(get: { tool.mode }, set: { model.setToolMode(id: tool.id, mode: $0) })) {
                            ForEach(ToolMode.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.menu).frame(width: 92).disabled(!model.configEditable || model.busy)
                    }
                    .padding(.vertical, 7)
                    if tool.id != model.config?.tools.last?.id { Divider().overlay(VaultTheme.border) }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var folderSummary: some View {
        VaultCard(title: "Protected folders") {
            VStack(spacing: 0) {
                ForEach(model.snapshot.folders) { row in
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill").foregroundStyle(folderColor(row))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.folder.name).lineLimit(1)
                            Text(row.folder.folder).font(.caption).foregroundStyle(VaultTheme.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        StatePill(text: row.folder.isVault ? "Vault" : "Watch", color: VaultTheme.secondary)
                        StatePill(text: row.state.rawValue, color: folderColor(row))
                        if row.folder.isVault {
                            Button(row.state == .open ? "Close" : "Open") { model.toggleVault(row.folder) }
                                .buttonStyle(.bordered).tint(row.state == .open ? VaultTheme.amber : VaultTheme.teal)
                                .disabled(model.busy)
                        }
                    }
                    .padding(.vertical, 8)
                    if row.id != model.snapshot.folders.last?.id { Divider().overlay(VaultTheme.border) }
                }
                Menu {
                    Button("Watch a folder…") { chooseFolder(mode: .openUntilAI) }
                    Button("Create a Touch ID vault…") { chooseFolder(mode: .closedUntilHuman) }
                } label: {
                    Label("Protect a folder", systemImage: "plus")
                }
                .menuStyle(.borderlessButton).padding(.top, 12).disabled(!model.configEditable || model.busy)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var activityFeed: some View {
        VaultCard(title: "Live AI activity") {
            VStack(spacing: 0) {
                ForEach(model.snapshot.activity) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(row.tool.name).frame(width: 160, alignment: .leading)
                            Text(row.processes.isEmpty ? "—" : row.processes.map { "pid \($0.pid)" }.joined(separator: ", "))
                                .foregroundStyle(VaultTheme.secondary).lineLimit(1)
                            Spacer()
                            StatePill(text: row.verdict.rawValue, color: VaultTheme.color(for: row.verdict))
                        }
                        if let note = row.note {
                            Text(note).font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(VaultTheme.secondary).lineLimit(2)
                        }
                    }
                    .font(.system(size: 12, design: .monospaced)).padding(.vertical, 7)
                    if row.id != model.snapshot.activity.last?.id { Divider().overlay(VaultTheme.border) }
                }
            }
        }
    }

    @ViewBuilder private var launchPanel: some View {
        if !model.snapshot.launchTools.isEmpty {
            VaultCard(title: "Open inside the barrier") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10)], alignment: .leading, spacing: 10) {
                    ForEach(model.snapshot.launchTools, id: \.id) { tool in
                        Button { model.launch(tool) } label: {
                            Label(tool.name, systemImage: "lock.open.fill").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.bordered).tint(VaultTheme.teal)
                        .disabled(model.busy)
                    }
                }
            }
        }
    }

    private var eventPanel: some View {
        VaultCard(title: "Recent activity") {
            VStack(alignment: .leading, spacing: 8) {
                if model.snapshot.events.isEmpty {
                    Text("No activity recorded yet.").foregroundStyle(VaultTheme.secondary)
                } else {
                    ForEach(Array(model.snapshot.events.enumerated()), id: \.offset) { _, event in
                        Text(event.line).font(.system(size: 11, design: .monospaced)).foregroundStyle(VaultTheme.secondary)
                            .textSelection(.enabled).lineLimit(2)
                    }
                }
                Button("Show full log") { model.revealFullLog() }.buttonStyle(.link)
            }
        }
    }

    private func chooseFolder(mode: FolderMode) {
        let panel = NSOpenPanel()
        panel.title = mode == .closedUntilHuman ? "Choose an empty folder for the vault" : "Choose a folder to protect"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let path = panel.url?.path { model.addFolder(path, as: mode) }
    }

    private func folderColor(_ row: FolderActivity) -> Color {
        row.folder.isVault && row.state == .open ? VaultTheme.amber : VaultTheme.teal
    }
}
