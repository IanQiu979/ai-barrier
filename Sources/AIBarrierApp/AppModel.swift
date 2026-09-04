import AppKit
import Combine
import SwiftUI
import AIBarrierKit

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var config: Config?
    @Published private(set) var snapshot = DashboardSnapshot(folders: [], activity: [], launchTools: [], events: [], accent: .protected)
    @Published var pane: Pane = .dashboard
    @Published var onboarding = OnboardingFlow()
    @Published var errorMessage: String?
    @Published var recoveryKey: String?
    @Published private(set) var autostartEnabled = false
    @Published private(set) var rootInstalled = false
    @Published private(set) var rootRunning = false
    @Published private(set) var userWatcherRunning = false
    @Published private(set) var rootConfigOutOfDate = false
    @Published private(set) var configLoadError: String?

    enum Pane { case dashboard, settings }

    let controller: BarrierController
    let userWatcher: UserWatcherController
    private var timer: AnyCancellable?

    init(controller: BarrierController = BarrierController(), userWatcher: UserWatcherController = UserWatcherController()) {
        self.controller = controller
        self.userWatcher = userWatcher
        refresh()
        timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.refresh() }
    }

    var needsOnboarding: Bool { config == nil && configLoadError == nil }
    var logPath: String { rootInstalled ? SystemLayout.current.eventLogPath : Paths.eventLogPath }
    var configEditable: Bool { !rootInstalled }

    func refresh() {
        let layout = SystemLayout.current
        rootInstalled = layout.isInstalled
        rootRunning = rootInstalled && SystemInstall.daemonStatus(layout: layout).pid != nil
        userWatcherRunning = !rootInstalled && userWatcher.isRunning
        do {
            let loaded = try controller.loadConfig()
            config = loaded
            configLoadError = nil
            var processes = ProcessScanner.snapshot()
            var agentUid: Int?
            if let name = loaded.agentUser?.name, let agent = AgentUser.lookup(name) {
                agentUid = Int(agent.uid)
                processes.append(contentsOf: ProcessScanner.snapshot(uid: Int(agent.uid)))
            }
            let rootLocks = rootInstalled ? Set(FolderLock.states(path: layout.lockStatePath).map(\.folder)) : []
            snapshot = DashboardSnapshot.make(config: loaded, processes: processes,
                                              isLocked: { rootInstalled ? rootLocks.contains($0) : FolderLock.isLocked($0) },
                                              events: EventLog.tail(path: logPath, limit: 12), agentUid: agentUid)
            if (rootInstalled && !rootRunning) || (!rootInstalled && !userWatcherRunning) { snapshot.accent = .alert }
            if rootInstalled {
                if let data = FileManager.default.contents(atPath: layout.configPath),
                   let system = try? Config.decode(data) {
                    rootConfigOutOfDate = loaded.resolvingHome(Paths.home) != system
                } else {
                    rootConfigOutOfDate = true
                }
                if rootConfigOutOfDate { snapshot.accent = .alert }
            } else {
                rootConfigOutOfDate = false
            }
        } catch {
            config = nil
            configLoadError = Paths.exists(controller.configPath) ? "The existing config at \(controller.configPath) could not be loaded: \(error)" : nil
            rootConfigOutOfDate = false
            if configLoadError != nil { snapshot = DashboardSnapshot(folders: [], activity: [], launchTools: [], events: [], accent: .alert) }
        }
        autostartEnabled = rootInstalled ? rootRunning : userWatcher.isInstalled
    }

    func chooseOnboardingFolder(_ path: String, mode: FolderMode) {
        let folder = Paths.expand(path)
        let item = mode == .closedUntilHuman
            ? ProtectedFolder(path: folder, mode: mode, vault: VaultConfig(image: VaultConfig.defaultImagePath(forFolder: folder)))
            : ProtectedFolder(path: folder)
        do { try onboarding.chooseFolder(item) }
        catch { errorMessage = "\(error)" }
    }

    func setOnboardingToolMode(id: String, mode: ToolMode) { onboarding.setToolMode(id: id, mode: mode) }

    func finishOnboarding() {
        do {
            try requireEditableConfig()
            try onboarding.finish()
            guard let pending = onboarding.config, let folder = pending.folders.first else { return }
            if folder.isVault {
                recoveryKey = try controller.createVault(path: folder.folder, image: folder.vault?.imagePath,
                                                         presence: folder.vault?.presence ?? .biometry)
                for tool in pending.tools where tool.mode != .block { try controller.setToolMode(id: tool.id, mode: tool.mode) }
            } else {
                try pending.save(path: controller.configPath)
            }
            try userWatcher.enable(configPath: controller.configPath, barrier: bundledCLIPath())
            refresh()
        } catch { errorMessage = "\(error)" }
    }

    func setToolMode(id: String, mode: ToolMode) {
        do {
            try requireEditableConfig()
            try controller.setToolMode(id: id, mode: mode)
            try userWatcher.reloadIfInstalled(configPath: controller.configPath, barrier: bundledCLIPath())
            refresh()
        }
        catch { errorMessage = "\(error)" }
    }

    func addFolder(_ path: String, as mode: FolderMode) {
        do {
            try requireEditableConfig()
            if mode == .closedUntilHuman {
                recoveryKey = try controller.createVault(path: path)
            } else {
                try controller.addFolder(path: path, mode: mode)
            }
            try userWatcher.reloadIfInstalled(configPath: controller.configPath, barrier: bundledCLIPath())
            refresh()
        } catch { errorMessage = "\(error)" }
    }

    func toggleVault(_ folder: ProtectedFolder) {
        do {
            if Vault.isMounted(folder.folder) { try controller.closeVault(folder: folder.folder) }
            else { _ = try controller.openVault(folder: folder.folder) }
            refresh()
        } catch { errorMessage = "\(error)" }
    }

    func launch(_ tool: ToolSpec) {
        do { _ = try controller.launch(toolID: tool.id); refresh() }
        catch { errorMessage = "\(error)" }
    }

    func setAutostart(_ enabled: Bool) {
        do {
            guard !rootInstalled else { throw BarrierError.message("Startup is managed by the hardened root daemon. Reinstall it from Terminal to change its configuration.") }
            if enabled {
                guard config != nil else { throw BarrierError.message("protect a folder before enabling autostart") }
                try userWatcher.enable(configPath: controller.configPath, barrier: bundledCLIPath())
            } else {
                try userWatcher.disable()
            }
            refresh()
        } catch { errorMessage = "\(error)"; refresh() }
    }

    func revealFullLog() {
        if !Paths.exists(logPath) { errorMessage = "No activity log exists yet at \(logPath)"; return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: logPath)])
    }

    private func bundledCLIPath() -> String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ai-barrier").path
        return Paths.exists(bundled) ? bundled : Installers.selfPath()
    }

    private func requireEditableConfig() throws {
        if rootInstalled {
            throw BarrierError.message("The hardened daemon owns the active policy. Change the user config in Terminal, then run sudo ai-barrier install --system to apply it safely.")
        }
    }
}
