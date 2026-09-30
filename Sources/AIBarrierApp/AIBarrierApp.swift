import AppKit
import SwiftUI
import AIBarrierKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
    }
}

/// `AIBarrierApp --render-design <dir> [--render-scale 1|2] [--render-width <px>]` writes the
/// design screens as PNGs headlessly and exits without opening a window; `--prove-vault …` drives
/// the live vault from a script (VaultProof.swift); anything else runs the app.
@main
enum Entry {
    static func main() {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--prove-vault") {
            VaultProof.main(Array(args[(index + 1)...]))
        }
        if let index = args.firstIndex(of: "--render-design"), index + 1 < args.count {
            let scale = args.firstIndex(of: "--render-scale").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 2
            let width = args.firstIndex(of: "--render-width").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil }
            exit(DesignRenderer.renderAll(to: args[index + 1], scale: scale, width: width.map { CGFloat($0) }) ? 0 : 1)
        }
        AIBarrierMenuBarApp.main()
    }
}

struct AIBarrierMenuBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @State private var now = Date()
    @Environment(\.openWindow) private var openWindow

    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some Scene {
        WindowGroup(Brand.name, id: Brand.windowID) {
            Group {
                if let configError = model.configLoadError {
                    ConfigErrorView(message: configError)
                } else if let problem = model.vaultStoreProblem {
                    VaultStoreProblemView(model: model, message: problem)
                } else if model.needsOwnerKeySetup {
                    // Before anything else, including the folder onboarding: the key comes first.
                    OwnerKeySetupView(model: model, store: model.vault) { model.select(.vault) }
                } else if model.needsOnboarding {
                    OnboardingView(model: model)
                } else {
                    AppShell(model: model, store: model.vault)
                }
            }
            .environment(\.referenceDate, now)
            .onReceive(clock) { now = $0 }
            .preferredColorScheme(.dark)
            .frame(minWidth: 900, minHeight: 620)
            .background(Theme.Surface.canvas)
            .alert(Brand.name, isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.dismissError() } })) {
                Button("OK", role: .cancel) { model.dismissError() }
            } message: { Text(model.errorMessage ?? "") }
            .sheet(isPresented: Binding(get: { model.recoveryKey != nil }, set: { if !$0 { model.acknowledgeRecoveryKey() } })) {
                RecoveryKeyView(key: model.recoveryKey ?? "") { model.acknowledgeRecoveryKey() }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1200, height: 800)
        .commands {
            CommandGroup(after: .windowArrangement) {
                Button(Brand.openCommand) { openMainWindow() }.keyboardShortcut("b", modifiers: [.option, .command])
            }
        }

        MenuBarExtra {
            MenuBarPopover(model: model, store: model.vault, openApp: openMainWindow)
                .environment(\.referenceDate, now)
        } label: {
            // A template glyph: white while sealed (macOS tints it), amber while something is
            // open, red after a refusal. The seam itself changes: stepped sealed, straight open.
            Image(nsImage: BarrierMark.menuBarImage(state: menuTint == .open ? .open : .sealed))
                .renderingMode(.template)
                .foregroundStyle(menuTint.map(Theme.Light.color) ?? Theme.Ink.ink1)
                .accessibilityLabel(menuStatus)
        }
        .menuBarExtraStyle(.window)
    }

    /// White (a template glyph) while everything is sealed, amber while something is open, red
    /// after a refusal: the mark and the status light are the same object. A refusal wins over an
    /// open item because it is the one that needs the human.
    private var menuTint: StateLight? {
        if model.vault.items.contains(where: { if case .refused = $0.state { true } else { false } }) { return .alert }
        if !model.vault.openItems.isEmpty { return .open }
        switch model.snapshot.accent {
        case .protected: return nil
        case .open: return .open
        case .alert: return .alert
        }
    }

    private var menuStatus: String {
        if let tint = menuTint { return tint == .alert ? "Recent denial or alert" : "Something is open" }
        return "Everything sealed"
    }

    private func openMainWindow() {
        openWindow(id: Brand.windowID)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - 08 · The menu-bar popover

/// One light per line, "Seal everything" as the only Ice button.
struct MenuBarPopover<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    var openApp: () -> Void
    @Environment(\.referenceDate) private var now

    var body: some View {
        VStack(spacing: 0) {
            header
            ForEach(store.openItems) { item in
                row(item)
            }
            ForEach(store.timeLockedItems.filter { $0.policy.timeLock?.isArmed == true }
                        .sorted { ($0.policy.timeLock?.opensAt ?? .distantFuture) < ($1.policy.timeLock?.opensAt ?? .distantFuture) }) { item in
                row(item)
            }
            everythingElse
            HStack(spacing: Theme.Space.x8) {
                Button("Seal everything") { model.vaultAction("Sealing everything…") { try await store.sealEverything() } }
                    .buttonStyle(.primaryFill).disabled(store.openItems.isEmpty || model.busy)
                Button(Brand.openCommand, action: openApp).buttonStyle(.secondaryFill)
            }
            .padding(.top, Theme.Space.x12)
            HStack {
                Text(barrierLine).font(Theme.Typography.microRegular).foregroundStyle(Theme.Ink.ink3)
                Spacer()
                Kbd(text: "⌥⌘B")
            }
            .padding(.horizontal, 6).padding(.top, Theme.Space.x12).padding(.bottom, 2)
        }
        .padding(14)
        .frame(width: 336)
        .background(Theme.Surface.sheet)
        .foregroundStyle(Theme.Ink.ink1)
    }

    private var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                MarkView(sealed: store.openItems.isEmpty, size: 18)
                Text("Vault").font(Theme.Typography.brand).foregroundStyle(Theme.Ink.ink1)
                Spacer()
                HStack(spacing: 6) {
                    StatusLight(state: store.openItems.isEmpty ? .sealed : .open)
                    Text(store.openItems.isEmpty ? "\(store.sealedCount) sealed" : "\(store.openItems.count) open · \(store.sealedCount) sealed")
                        .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2).monospacedDigit()
                }
            }
            .padding(.horizontal, 6).padding(.top, 4).padding(.bottom, 12)
            Hairline()
        }
    }

    private func row(_ item: VaultEntry) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                StatusLight(state: item.state.light)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name).font(Theme.Typography.label).foregroundStyle(Theme.Ink.ink1).lineLimit(1)
                    Text(detail(item)).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).monospacedDigit().lineLimit(1)
                }
                Spacer(minLength: Theme.Space.x8)
                if case .open = item.state {
                    Button("Seal") { model.vaultAction("Sealing…") { try await store.seal(id: item.id) } }
                        .buttonStyle(.compact).disabled(model.busy)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 10)
            Hairline()
        }
    }

    private func detail(_ item: VaultEntry) -> String {
        switch item.state {
        case .open(let mode, let resealsAt):
            return resealsAt.map { "\(mode.openedLabel) · reseals in \(Formatters.countdown($0, now: now))" } ?? "\(mode.openedLabel) · \(item.sealsWhenAppQuits ? "until this app quits" : "until sealed by hand")"
        case .timeLocked(let opensAt):
            let regardless = item.policy.access == nil ? " · regardless" : ""
            return "Opens \(Formatters.dayTime(opensAt)) · \(Formatters.remaining(opensAt, now: now))\(regardless)"
        case .sealed:
            return "Sealed"
        case .refused(let reason):
            return reason
        }
    }

    private var everythingElse: some View {
        let others = store.items.filter { $0.state == .sealed && !$0.isOwnerKey }.count
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                StatusLight(state: .sealed)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Everything else").font(Theme.Typography.label).foregroundStyle(Theme.Ink.ink1)
                    Text("\(others) items sealed · owner key required").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 10)
            Hairline()
        }
    }

    private var barrierLine: String {
        var line = "\(store.barrier.blockedToolCount) AI tool\(store.barrier.blockedToolCount == 1 ? "" : "s") blocked"
        if let running = store.barrier.runningShort {
            line += " · \(running)"
        }
        return line
    }
}

// MARK: - Legacy modals kept from M5

private struct ConfigErrorView: View {
    let message: String

    var body: some View {
        VStack(spacing: Theme.Space.x16) {
            StatusLight(state: .alert, size: 14)
            Text("Configuration needs attention").font(Theme.Typography.heading).tracking(Theme.Typography.headingTracking)
            Text(message).font(Theme.Typography.body).foregroundStyle(Theme.Ink.ink2).multilineTextAlignment(.center).textSelection(.enabled)
            Text("\(Brand.name) will not overwrite this file. Repair it in Terminal, then reopen or wait for the app to reload it.")
                .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).multilineTextAlignment(.center)
        }
        .padding(40).frame(maxWidth: 620)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Surface.canvas).foregroundStyle(Theme.Ink.ink1)
    }
}

/// The vault store cannot be read as it was left: never an invitation to create a new owner key,
/// which would start over on top of the images the registry should account for.
private struct VaultStoreProblemView: View {
    @ObservedObject var model: AppModel
    let message: String

    var body: some View {
        VStack(spacing: Theme.Space.x16) {
            StatusLight(state: .alert, size: 14)
            Text("The vault needs attention").font(Theme.Typography.heading).tracking(Theme.Typography.headingTracking)
            Text(message).font(Theme.Typography.body).foregroundStyle(Theme.Ink.ink2).multilineTextAlignment(.center).textSelection(.enabled)
            Text("\(Brand.name) will not create a new owner key over it. Anything still mounted can be sealed now; `ai-barrier doctor` reports the same problem.")
                .font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).multilineTextAlignment(.center)
            Button("Seal everything") { model.vaultAction("Sealing everything…") { try await model.vault.sealEverything() } }
                .buttonStyle(.primaryFill).disabled(model.busy)
        }
        .padding(40).frame(maxWidth: 620)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Surface.canvas).foregroundStyle(Theme.Ink.ink1)
    }
}

/// The M2 vault's recovery key, shown once. The M8 owner key replaces it; this stays only for
/// the legacy closed folders the Kit still creates.
private struct RecoveryKeyView: View {
    let key: String
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.x16) {
            HStack(spacing: 10) {
                StatusLight(state: .sealed)
                Text("Shown once · write it down now").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
            }
            Text("Save this recovery key").font(Theme.Typography.heading).tracking(Theme.Typography.headingTracking)
            Text("It is shown once and is the only way back into this folder. Store it somewhere that is not this Mac.")
                .font(Theme.Typography.sheetBody).foregroundStyle(Theme.Ink.ink2)
            Text(key).font(Theme.Typography.mono).foregroundStyle(Theme.Ink.ink1).textSelection(.enabled)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.Surface.s3, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.Line.l2))
            HStack {
                Spacer()
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(key, forType: .string) }
                    .buttonStyle(.secondary)
                Button("I saved it", action: done).buttonStyle(.primary)
            }
        }
        .padding(Theme.Space.sheetPadding).frame(width: 520)
        .background(Theme.Surface.sheet).foregroundStyle(Theme.Ink.ink1)
    }
}

#Preview("08 · Menu-bar popover") {
    PreviewHost.menuBar
}
