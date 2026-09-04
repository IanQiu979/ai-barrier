import SwiftUI
import AIBarrierKit

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Settings").font(.system(size: 26, weight: .bold))
                    Text("Startup, hardened install, and the built-in catalog").foregroundStyle(VaultTheme.secondary)
                }
                VaultCard(title: "Startup") {
                    Toggle("Start the watcher when I log in", isOn: Binding(get: { model.autostartEnabled }, set: model.setAutostart))
                        .disabled(model.busy)
                        .disabled(model.rootInstalled)
                    Text(startupDetail)
                        .font(.caption).foregroundStyle(VaultTheme.secondary)
                }
                VaultCard(title: "Root install") {
                    HStack {
                        Image(systemName: model.rootRunning ? "checkmark.shield.fill" : (model.rootInstalled ? "exclamationmark.shield.fill" : "shield"))
                            .foregroundStyle(model.rootRunning ? VaultTheme.teal : (model.rootInstalled ? VaultTheme.red : VaultTheme.secondary))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.rootRunning ? "Hardened watcher running" : (model.rootInstalled ? "Hardened watcher needs attention" : "Running without root hardening"))
                            Text(rootDetail)
                                .font(.caption).foregroundStyle(VaultTheme.secondary)
                        }
                    }
                }
                VaultCard(title: "Catalog") {
                    VStack(spacing: 0) {
                        ForEach(model.config?.tools ?? [], id: \.id) { tool in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(tool.name)
                                    Text(tool.isInstalled ? "Installed" : "Not installed")
                                        .font(.caption).foregroundStyle(VaultTheme.secondary)
                                }
                                Spacer()
                                Picker("Mode for \(tool.name)", selection: Binding(get: { tool.mode }, set: { model.setToolMode(id: tool.id, mode: $0) })) {
                                    ForEach(ToolMode.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                                }
                                .labelsHidden().pickerStyle(.segmented).frame(width: 220).disabled(!model.configEditable || model.busy)
                            }
                            .padding(.vertical, 9)
                            if tool.id != model.config?.tools.last?.id { Divider().overlay(VaultTheme.border) }
                        }
                    }
                    Text("M5 uses the built-in catalog only; custom tools are not available yet.")
                        .font(.caption).foregroundStyle(VaultTheme.secondary).padding(.top, 10)
                }
            }
            .padding(22)
        }
        .background(VaultTheme.background).foregroundStyle(VaultTheme.primary)
    }

    private var rootDetail: String {
        if model.rootConfigOutOfDate {
            return "Your app settings differ from the root daemon. Run sudo ai-barrier install --system in Terminal to apply them."
        }
        if model.rootInstalled && !model.rootRunning {
            return "The root files exist, but no daemon process is running. Run ai-barrier doctor in Terminal."
        }
        return model.rootInstalled ? "The daemon and lock state are root-owned." : "Install from Terminal with sudo ai-barrier install --system when you want tamper-resistant locks and read attribution."
    }

    private var startupDetail: String {
        if model.rootInstalled { return model.rootRunning ? "Startup is managed by the hardened root daemon." : "The root daemon is installed but is not running." }
        if model.autostartEnabled && !model.userWatcherRunning { return "The watcher is installed for login but is not running; check the activity log." }
        return model.autostartEnabled ? "The watcher covers tools opened outside AI Barrier." : "Outside launches are not watched while this is off."
    }
}
