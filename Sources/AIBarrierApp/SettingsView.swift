import SwiftUI
import AIBarrierKit

/// Startup, the hardened install, the owner key, and the catalog — as rows in the instrument.
struct SettingsView<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store

    var body: some View {
        ContentColumn(title: "Settings") {
            Text("Startup, hardened install, the owner key and the built-in catalog")
        } actions: {
            BusyIndicator(model: model)
        } content: {
            ScrollColumn {
                VStack(alignment: .leading, spacing: Theme.Space.x24) {
                    group("Startup") {
                        ToggleRow(title: "Start the watcher when I log in", detail: startupDetail,
                                  isOn: Binding(get: { model.autostartEnabled }, set: model.setAutostart), hairline: false)
                            .disabled(model.busy || model.rootInstalled)
                    }
                    group("Owner key") {
                        HStack(alignment: .center, spacing: Theme.Space.x16) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Show owner key").font(Theme.Typography.label).foregroundStyle(Theme.Ink.ink1)
                                Text("Requires typing it. The app cannot show the key on its own, and no fingerprint stands in for it.")
                                    .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
                            }
                            Spacer(minLength: 0)
                            Button("Show…") { model.select(.ownerKey) }.buttonStyle(.secondary)
                                .disabled(store.ownerKey == nil)
                        }
                        .padding(.vertical, Theme.Space.x12)
                        Hairline()
                        HStack(spacing: Theme.Space.x12) {
                            StatusLight(state: .sealed)
                            Text(store.ownerKey.map { "Set \(Formatters.shortDate($0.setAt)) · sealed" } ?? "Not set yet")
                                .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                        }
                        .padding(.vertical, Theme.Space.x12)
                    }
                    group("Root install") {
                        HStack(alignment: .top, spacing: Theme.Space.x12) {
                            StatusLight(state: model.rootRunning ? .sealed : (model.rootInstalled ? .alert : .off)).padding(.top, 6)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.rootRunning ? "Hardened watcher running" : (model.rootInstalled ? "Hardened watcher needs attention" : "Running without root hardening"))
                                    .font(Theme.Typography.label).foregroundStyle(Theme.Ink.ink1)
                                Text(rootDetail).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, Theme.Space.x12)
                    }
                    group("Catalog") {
                        VStack(spacing: 0) {
                            ForEach(Array((model.config?.tools ?? []).enumerated()), id: \.element.id) { index, tool in
                                HStack(spacing: Theme.Space.x16) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(tool.name).font(Theme.Typography.label).foregroundStyle(Theme.Ink.ink1)
                                        Text(tool.isInstalled ? "Installed" : "Not installed").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
                                    }
                                    Spacer(minLength: 0)
                                    Segmented(options: ToolMode.allCases.map { ($0, $0.rawValue.capitalized) },
                                              selection: Binding(get: { tool.mode }, set: { model.setToolMode(id: tool.id, mode: $0) }), fill: true)
                                        .frame(width: 220)
                                        .disabled(!model.configEditable || model.busy)
                                }
                                .padding(.vertical, 9)
                                if index < (model.config?.tools.count ?? 0) - 1 { Hairline() }
                            }
                        }
                        Text("The built-in catalog only; custom tools are not available yet.")
                            .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).padding(.top, 10)
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
            }
        }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: title)
            Card {
                VStack(alignment: .leading, spacing: 0) { content() }
                    .padding(.horizontal, Theme.Space.cardPadding).padding(.vertical, Theme.Space.x4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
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
        return model.autostartEnabled ? "The watcher covers tools opened outside \(Brand.name)." : "Outside launches are not watched while this is off."
    }
}

#Preview("Settings") { PreviewHost(section: .settings) }
