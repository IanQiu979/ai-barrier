import AppKit
import Combine
import SwiftUI
import AIBarrierKit

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var config: Config?
    @Published private(set) var snapshot = DashboardSnapshot(folders: [], activity: [], launchTools: [], events: [], accent: .protected)
    /// Which sidebar section the content column shows.
    @Published var section: AppSection = .vault
    /// The floating sheet, if any. Set to nil to dismiss.
    @Published var sheet: VaultSheet?
    /// The vault row the inspector describes; defaults to the open item, then the first.
    @Published var selectedItemID: VaultItem.ID?
    /// The time-lock row the inspector describes.
    @Published var selectedTimeLockID: VaultItem.ID?
    /// The vault as the screens see it. Sample data until Lane B's store conforms to
    /// `VaultStore`; see VaultPresentable.swift.
    let vault = PreviewVaultStore()
    @Published var onboarding = OnboardingFlow()
    @Published private(set) var presentation = ActionPresentation()
    @Published private(set) var autostartEnabled = false
    @Published private(set) var rootInstalled = false
    @Published private(set) var rootRunning = false
    @Published private(set) var userWatcherRunning = false
    @Published private(set) var rootConfigOutOfDate = false
    @Published private(set) var configLoadError: String?
    /// A privileged or long-running action (vault creation, vault open, launchctl) is in flight.
    @Published private(set) var busy = false
    @Published private(set) var busyMessage: String?

    let controller: BarrierController
    let userWatcher: UserWatcherController
    private let sampler: AppSampler
    private var timer: AnyCancellable?
    private var sampling = false
    private var currentLogPath: String = Paths.eventLogPath

    /// A canned sample for previews and headless design renders: nothing is probed, nothing ticks.
    private let frozenSample: AppSample?

    init(controller: BarrierController = BarrierController(), userWatcher: UserWatcherController = UserWatcherController(),
         frozenSample: AppSample? = nil) {
        self.controller = controller
        self.userWatcher = userWatcher
        self.frozenSample = frozenSample
        var probes = AppSampler.Probes(loadConfig: { try controller.loadConfig() },
                                       configPath: { controller.configPath })
        probes.userWatcherRunning = { userWatcher.isRunning }
        probes.userWatcherInstalled = { userWatcher.isInstalled }
        self.sampler = AppSampler(probes: probes)
        if let frozenSample {
            apply(frozenSample)
            return
        }
        // One synchronous sample so the first frame shows real state instead of an empty window.
        apply(sampler.sample())
        timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.refresh() }
    }

    var needsOnboarding: Bool { config == nil && configLoadError == nil }
    var needsOwnerKeySetup: Bool { vault.ownerKey == nil }

    func select(_ section: AppSection) {
        self.section = section
        sheet = nil
    }

    /// Ask the vault for an intent and surface its error; the item's next state is the truth.
    func vaultAction(_ message: String, _ work: @escaping () async throws -> Void) {
        guard !busy else {
            showError("\(busyMessage ?? "Another action") is still running; wait for it to finish and try again.")
            return
        }
        busy = true
        busyMessage = message
        Task { [weak self] in
            do { try await work() } catch { self?.showError(error.localizedDescription) }
            self?.busy = false
            self?.busyMessage = nil
        }
    }
    var errorMessage: String? { presentation.error }
    var recoveryKey: String? { presentation.recoveryKey }

    func showError(_ message: String) { presentation.present(recoveryKey: nil, error: message) }
    func dismissError() { presentation.dismissError() }
    func acknowledgeRecoveryKey() { presentation.acknowledgeRecoveryKey() }
    var logPath: String { currentLogPath }
    var configEditable: Bool { !rootInstalled }

    /// Sample on a background executor: `launchctl print` and a full process-table walk must never
    /// run on the main actor, which draws the window and the menu-bar icon.
    func refresh() {
        Task { await refreshNow() }
    }

    func refreshNow() async {
        guard !sampling, frozenSample == nil else { return }
        sampling = true
        defer { sampling = false }
        let sampler = self.sampler
        let sample = await Task.detached(priority: .utility) { sampler.sample() }.value
        apply(sample)
    }

    private func apply(_ sample: AppSample) {
        config = sample.config
        configLoadError = sample.configLoadError
        snapshot = sample.snapshot
        rootInstalled = sample.rootInstalled
        rootRunning = sample.rootRunning
        userWatcherRunning = sample.userWatcherRunning
        rootConfigOutOfDate = sample.rootConfigOutOfDate
        autostartEnabled = sample.autostartEnabled
        currentLogPath = sample.logPath
        vault.refresh()
    }

    /// Run blocking work (hdiutil, launchctl) off the main actor and report its outcome — a
    /// freshly created owner key, or the error — back on it.
    private func perform(_ message: String, _ work: @escaping (_ publish: @escaping (String) -> Void) throws -> Void) {
        guard !busy else {
            showError("\(busyMessage ?? "Another action") is still running; wait for it to finish and try again.")
            return
        }
        busy = true
        busyMessage = message
        presentation.beginAction()
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { BarrierAction.run(work) }.value
            guard let self else { return }
            // The key first, always: a vault that exists must never lose its only way back, even
            // when a later step (enabling the watcher, applying tool modes) failed. The error waits
            // for the sheet so the two modals cannot race.
            self.presentation.present(recoveryKey: outcome.recoveryKey, error: outcome.error.map { "\($0)" })
            self.sampler.invalidateLaunchdState()
            self.busy = false
            self.busyMessage = nil
            await self.refreshNow()
        }
    }

    func chooseOnboardingFolder(_ path: String, mode: FolderMode) {
        let folder = Paths.expand(path)
        let item = mode == .closedUntilHuman
            ? ProtectedFolder(path: folder, mode: mode,
                              // M8: the owner key opens the vault; there is no presence check to configure.
                              vault: VaultConfig(image: VaultConfig.defaultImagePath(forFolder: folder)))
            : ProtectedFolder(path: folder)
        do { try onboarding.chooseFolder(item) }
        catch { showError("\(error)") }
    }

    func setOnboardingToolMode(id: String, mode: ToolMode) { onboarding.setToolMode(id: id, mode: mode) }

    func finishOnboarding() {
        do {
            try requireEditableConfig()
            try onboarding.finish()
            guard let pending = onboarding.config, let folder = pending.folders.first else { return }
            let controller = self.controller, userWatcher = self.userWatcher
            let cli = bundledCLIPath()
            perform(folder.isVault ? "Creating the vault…" : "Protecting the folder…") { publish in
                if folder.isVault {
                    // The owner key, shown once, only when this vault had to create it.
                    if let ownerKey = try controller.createVault(path: folder.folder, image: folder.vault?.imagePath) { publish(ownerKey) }
                    for tool in pending.tools where tool.mode != .block { try controller.setToolMode(id: tool.id, mode: tool.mode) }
                } else {
                    try pending.save(path: controller.configPath)
                }
                try userWatcher.enable(configPath: controller.configPath, barrier: cli)
            }
        } catch { showError("\(error)") }
    }

    func setToolMode(id: String, mode: ToolMode) {
        do {
            try requireEditableConfig()
            let controller = self.controller, userWatcher = self.userWatcher
            let cli = bundledCLIPath()
            perform("Updating the watcher…") { _ in
                try controller.setToolMode(id: id, mode: mode)
                try userWatcher.reloadIfInstalled(configPath: controller.configPath, barrier: cli)
            }
        }
        catch { showError("\(error)") }
    }

    func addFolder(_ path: String, as mode: FolderMode) {
        do {
            try requireEditableConfig()
            let controller = self.controller, userWatcher = self.userWatcher
            let cli = bundledCLIPath()
            perform(mode == .closedUntilHuman ? "Creating the vault…" : "Protecting the folder…") { publish in
                if mode == .closedUntilHuman {
                    if let ownerKey = try controller.createVault(path: path) { publish(ownerKey) }
                } else {
                    try controller.addFolder(path: path, mode: mode)
                }
                try userWatcher.reloadIfInstalled(configPath: controller.configPath, barrier: cli)
            }
        } catch { showError("\(error)") }
    }

    /// Close a folder vault, or open it with the owner key the human typed (M8: the key replaced
    /// Touch ID, so opening without one is refused with the reason).
    func toggleVault(_ folder: ProtectedFolder, ownerKey typed: String? = nil) {
        let controller = self.controller
        let path = folder.folder
        let closing = Vault.isMounted(path)
        if !closing {
            guard let typed, let key = OwnerKey(typed) else {
                showError("Opening \(folder.name) needs the owner key (25 characters in five groups). Type it in the vault screen, or run `ai-barrier vault open --folder \(folder.name)` in Terminal.")
                return
            }
            perform("Opening the vault…") { _ in _ = try controller.openVault(folder: path, unlock: .ownerKey(key)) }
            return
        }
        perform("Closing the vault…") { _ in try controller.closeVault(folder: path) }
    }

    func launch(_ tool: ToolSpec) {
        let controller = self.controller
        let id = tool.id
        perform("Starting \(tool.name) inside the barrier…") { _ in
            _ = try controller.launch(toolID: id)
        }
    }

    func setAutostart(_ enabled: Bool) {
        do {
            guard !rootInstalled else { throw BarrierError.message("Startup is managed by the hardened root daemon. Reinstall it from Terminal to change its configuration.") }
            if enabled, config == nil { throw BarrierError.message("protect a folder before enabling autostart") }
            let userWatcher = self.userWatcher
            let configPath = controller.configPath
            let cli = bundledCLIPath()
            perform(enabled ? "Enabling autostart…" : "Disabling autostart…") { _ in
                if enabled { try userWatcher.enable(configPath: configPath, barrier: cli) }
                else { try userWatcher.disable() }
            }
        } catch { showError("\(error)"); refresh() }
    }

    func revealFullLog() {
        if !Paths.exists(logPath) { showError("No activity log exists yet at \(logPath)"); return }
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
