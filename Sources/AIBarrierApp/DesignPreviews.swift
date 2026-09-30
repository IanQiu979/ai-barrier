import AppKit
import SwiftUI
import AIBarrierKit

// Every design screen, rendered from the mockups' sample data with time pinned to the mockups'
// timestamp: the `#Preview`s in each file, and `--render-design`, which writes them as PNGs
// without opening a window (docs/design/round-1/).

/// The window as drawn: 1200 × 800 with the traffic lights over the sidebar.
@MainActor
struct PreviewHost: View {
    nonisolated static let width: CGFloat = 1200
    nonisolated static let height: CGFloat = 800
    nonisolated static let sampleSourcePath = NSHomeDirectory() + "/Documents/Tax 2025"

    let model: AppModel
    let store: PreviewVaultStore

    /// Window width; below `Theme.Space.inspectorThreshold` the inspector hides, as in the app.
    var width: CGFloat = PreviewHost.width

    init(section: AppSection, sheet: VaultSheet? = nil, selected: VaultEntry.ID? = nil, selectedTimeLock: VaultEntry.ID? = nil,
         store: PreviewVaultStore? = nil, width: CGFloat = PreviewHost.width) {
        self.store = store ?? PreviewVaultStore()
        self.width = width
        model = PreviewHost.model()
        model.section = section
        model.sheet = sheet
        model.selectedItemID = selected ?? (sheet == nil ? "rune" : nil)
        model.selectedTimeLockID = selectedTimeLock
    }

    var body: some View {
        AppShell(model: model, store: store)
            .overlay(alignment: .topLeading) { TrafficLights() }
            .frame(width: width, height: PreviewHost.height)
            .environment(\.referenceDate, PreviewVaultStore.now)
            .environment(\.sampleKeyEntry, String(PreviewVaultStore.sampleKey.prefix(15)))
            .preferredColorScheme(.dark)
    }

    /// Mockup 04, the setup screen with the sample key.
    static var setup: some View {
        OwnerKeySetupView(model: model(), store: PreviewVaultStore(ownerKey: nil), key: PreviewVaultStore.sampleKey)
            .overlay(alignment: .topLeading) { TrafficLights() }
            .frame(width: width, height: height)
            .environment(\.referenceDate, PreviewVaultStore.now)
            .preferredColorScheme(.dark)
    }

    /// Mockup 08: the popover under a menu bar carrying the amber mark.
    static var menuBar: some View {
        ZStack(alignment: .topTrailing) {
            Theme.Surface.canvas
            VStack(spacing: 0) {
                HStack(spacing: 22) {
                    Text("Finder").font(Theme.Typography.label).foregroundStyle(Theme.Ink.ink1)
                    ForEach(["File", "Edit", "View", "Go", "Window", "Help"], id: \.self) {
                        Text($0).font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink2)
                    }
                    Spacer()
                    Image(nsImage: BarrierMark.menuBarImage(state: .open)).renderingMode(.template).foregroundStyle(Theme.Light.open)
                        .padding(.horizontal, 6).frame(height: 26)
                        .background(Theme.Line.l2, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    Text("Wi-Fi").font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink2)
                    Text("100%").font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink2)
                    Text("Thu 18 Sep 22:53").font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink2)
                }
                .padding(.horizontal, 16).frame(height: 37)
                .background(Theme.Surface.s2)
                Hairline()
                Spacer()
            }
            MenuBarPopover(model: model(), store: PreviewVaultStore(), openApp: {})
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous).stroke(Theme.Line.l3))
                .padding(.top, 44).padding(.trailing, 246)
        }
        .frame(width: width, height: 480)
        .environment(\.referenceDate, PreviewVaultStore.now)
        .preferredColorScheme(.dark)
    }

    static var onboarding: some View {
        OnboardingView(model: model(config: nil))
            .overlay(alignment: .topLeading) { TrafficLights() }
            .frame(width: width, height: height)
            .preferredColorScheme(.dark)
    }

    /// A model over a frozen sample: two watched folders, the 13-tool catalog all on Block, one
    /// catalogued tool running and denied by the kernel.
    @MainActor static func model(config: Config? = PreviewHost.sampleConfig()) -> AppModel {
        let snapshot: DashboardSnapshot
        if let config {
            let claude = ProcessRecord(pid: 48_211, ppid: 1, uid: 501, name: "claude", path: "/opt/homebrew/bin/claude")
            snapshot = DashboardSnapshot.make(config: config, processes: [claude],
                                              mayRead: { _, _ in false }, isLocked: { _ in true }, isMounted: { _ in false },
                                              folderOwner: { _ in 501 }, events: sampleEvents(), appExists: { _ in false },
                                              now: PreviewVaultStore.now)
        } else {
            snapshot = DashboardSnapshot(folders: [], activity: [], launchTools: [], events: [], accent: .protected)
        }
        let sample = AppSample(config: config, configLoadError: nil, snapshot: snapshot, rootInstalled: false, rootRunning: false,
                               userWatcherRunning: true, rootConfigOutOfDate: false, autostartEnabled: true, logPath: "~/.ai-barrier/events.log")
        return AppModel(frozenSample: sample)
    }

    nonisolated static func sampleConfig() -> Config {
        let home = NSHomeDirectory()
        return Config(folders: [ProtectedFolder(path: home + "/Documents/Clients"),
                                ProtectedFolder(path: home + "/Notes")],
                      tools: Config.defaultTools())
    }

    nonisolated static func sampleEvents() -> [Event] {
        [Event(kind: "denied", tool: "claude-code", path: "~/Vault/Rune — investor notes/pitch-v3.md", pid: 48_211, detail: "read refused by the kernel"),
         Event(kind: "tool-started", tool: "claude-code", pid: 48_211, detail: "sandboxed launch inside the barrier"),
         Event(kind: "lock", detail: "Clients locked while claude runs")]
    }
}

/// The three window controls, drawn only in headless renders and previews.
struct TrafficLights: View {
    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { _ in
                Circle().fill(Theme.Surface.trafficLight).overlay(Circle().stroke(Theme.Line.l2)).frame(width: 12, height: 12)
            }
        }
        .padding(.top, 18).padding(.leading, 18)
        .accessibilityHidden(true)
    }
}

/// Writes the eight screens (plus onboarding and the Barrier screens) as PNGs.
enum DesignRenderer {
    @MainActor
    static func renderAll(to directory: String, scale: Double = 2, width: CGFloat? = nil) -> Bool {
        let fm = FileManager.default
        do { try fm.createDirectory(atPath: directory, withIntermediateDirectories: true) } catch {
            FileHandle.standardError.write(Data("cannot create \(directory): \(error)\n".utf8))
            return false
        }
        let screens: [(String, AnyView)] = [
            ("01-vault", AnyView(PreviewHost(section: .vault))),
            ("02-move-in", AnyView(PreviewHost(section: .vault, sheet: .moveIn(sourcePath: PreviewHost.sampleSourcePath)))),
            ("03-move-out", AnyView(PreviewHost(section: .vault, sheet: .moveOut(itemID: "contracts"), selected: "contracts"))),
            ("04-owner-key-setup", AnyView(PreviewHost.setup)),
            ("05-owner-key-unlock", AnyView(PreviewHost(section: .vault, sheet: .unlock(itemID: "tax-2025"), selected: "tax-2025"))),
            ("06-timelock-create", AnyView(PreviewHost(section: .timeLocks, sheet: .timeLock(itemID: "journal")))),
            ("07-timelock-view", AnyView(PreviewHost(section: .timeLocks, selectedTimeLock: "letter"))),
            ("08-menubar", AnyView(PreviewHost.menuBar)),
            ("09-activity", AnyView(PreviewHost(section: .activity))),
            ("10-ai-tools", AnyView(PreviewHost(section: .aiTools))),
            ("11-watched-folders", AnyView(PreviewHost(section: .watchedFolders))),
            ("12-owner-key", AnyView(PreviewHost(section: .ownerKey))),
            ("13-settings", AnyView(PreviewHost(section: .settings))),
            ("14-onboarding", AnyView(PreviewHost.onboarding)),
            // The narrow window: the inspector hides below 1100 and the list keeps its columns.
            ("15-vault-900w", AnyView(PreviewHost(section: .vault, width: width ?? 900))),
        ]
        var ok = true
        for (name, view) in screens {
            let renderer = ImageRenderer(content: view.environment(\.staticRender, true))
            renderer.scale = scale
            renderer.isOpaque = true
            guard let image = renderer.cgImage else {
                FileHandle.standardError.write(Data("render failed: \(name)\n".utf8))
                ok = false
                continue
            }
            let rep = NSBitmapImageRep(cgImage: image)
            guard let png = rep.representation(using: .png, properties: [:]) else { ok = false; continue }
            let path = (directory as NSString).appendingPathComponent(name + ".png")
            do { try png.write(to: URL(fileURLWithPath: path)) } catch {
                FileHandle.standardError.write(Data("cannot write \(path): \(error)\n".utf8))
                ok = false
            }
            print(path)
        }
        return ok
    }
}
