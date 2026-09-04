import AppKit
import SwiftUI
import AIBarrierKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
    }
}

@main
struct AIBarrierMenuBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup("AI Barrier", id: "main") {
            Group {
                if let configError = model.configLoadError {
                    ConfigErrorView(message: configError)
                } else if model.needsOnboarding {
                    OnboardingView(model: model)
                } else if model.pane == .settings {
                    SettingsView(model: model)
                } else {
                    DashboardView(model: model)
                }
            }
            .preferredColorScheme(.dark)
            .frame(minWidth: 760, minHeight: 620)
            .background(VaultTheme.background)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.pane = model.pane == .settings ? .dashboard : .settings
                    } label: {
                        Image(systemName: model.pane == .settings ? "rectangle.grid.1x2" : "gearshape")
                    }
                    .help(model.pane == .settings ? "Dashboard" : "Settings")
                    .accessibilityLabel(model.pane == .settings ? "Show dashboard" : "Show settings")
                }
            }
            .alert("AI Barrier", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.dismissError() } })) {
                Button("OK", role: .cancel) { model.dismissError() }
            } message: { Text(model.errorMessage ?? "") }
            .sheet(isPresented: Binding(get: { model.recoveryKey != nil }, set: { if !$0 { model.acknowledgeRecoveryKey() } })) {
                RecoveryKeyView(key: model.recoveryKey ?? "") { model.acknowledgeRecoveryKey() }
            }
        }
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            Button("Open AI Barrier") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            Divider()
            Text(menuStatus)
            Divider()
            Button("Quit AI Barrier") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "lock.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(VaultTheme.color(for: model.snapshot.accent))
                .accessibilityLabel(menuStatus)
        }
    }

    private var menuStatus: String {
        switch model.snapshot.accent {
        case .protected: "Protected"
        case .open: "Vault open"
        case .alert: "Recent denial or alert"
        }
    }
}

private struct ConfigErrorView: View {
    let message: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(VaultTheme.red)
            Text("Configuration needs attention").font(.title2.weight(.semibold))
            Text(message).foregroundStyle(VaultTheme.secondary).multilineTextAlignment(.center).textSelection(.enabled)
            Text("AI Barrier will not overwrite this file. Repair it in Terminal, then reopen or wait for the app to reload it.")
                .font(.caption).foregroundStyle(VaultTheme.secondary).multilineTextAlignment(.center)
        }
        .padding(40).frame(maxWidth: 620).background(VaultTheme.background).foregroundStyle(VaultTheme.primary)
    }
}

private struct RecoveryKeyView: View {
    let key: String
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "key.fill").font(.system(size: 28)).foregroundStyle(VaultTheme.amber)
            Text("Save this recovery key").font(.title2.weight(.semibold))
            Text("It is shown once and is the only way to recover this vault if Touch ID changes. Store it somewhere off this Mac.")
                .foregroundStyle(VaultTheme.secondary)
            Text(key).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(VaultTheme.background, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Spacer()
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(key, forType: .string) }
                Button("I saved it", action: done).buttonStyle(.borderedProminent).tint(VaultTheme.teal)
            }
        }
        .padding(24).frame(width: 520).background(VaultTheme.panel).foregroundStyle(VaultTheme.primary)
    }
}
