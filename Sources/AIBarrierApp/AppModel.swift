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
    @Published var selectedItemID: VaultEntry.ID?
    /// The time-lock row the inspector describes.
    @Published var selectedTimeLockID: VaultEntry.ID?
    /// The vault as the screens see it: the Kit's store behind `VaultPresentable`
    /// (LiveVaultStore.swift). Previews render `PreviewVaultStore` instead.
    let vault: LiveVaultStore
    /// M2 folder vaults whose key file is still the Touch-ID-era wrap: only `ai-barrier vault
    /// rewrap` (typing the recovery key printed at creation) brings them under the owner key.
    @Published private(set) var legacyFolderVaults: [ProtectedFolder] = []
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
    private var vaultChanges: AnyCancellable?
    private var sampling = false
    private var currentLogPath: String = Paths.eventLogPath

    /// A canned sample for previews and headless design renders: nothing is probed, nothing ticks.
    private let frozenSample: AppSample?

    init(controller: BarrierController = BarrierController(), userWatcher: UserWatcherController = UserWatcherController(),
         frozenSample: AppSample? = nil, vault: LiveVaultStore? = nil) {
        self.controller = controller
        self.userWatcher = userWatcher
        self.frozenSample = frozenSample
        // A frozen sample never reads the account's vault: its store points at a directory that
        // does not exist, so `ownerKey` is nil and `items` empty until the preview supplies its own.
        self.vault = vault ?? (frozenSample == nil
            ? LiveVaultStore(controller: controller)
            : LiveVaultStore(dir: NSTemporaryDirectory() + "ai-barrier-preview-\(getpid())/vault", controller: nil))
        var probes = AppSampler.Probes(loadConfig: { try controller.loadConfig() },
                                       configPath: { controller.configPath })
        probes.userWatcherRunning = { userWatcher.isRunning }
        probes.userWatcherInstalled = { userWatcher.isInstalled }
        self.sampler = AppSampler(probes: probes)
        self.vault.foldersChanged = { [weak self] in self?.watcherFoldersChanged() }
        // The scene and the menu bar observe the model; the vault's own changes (the first key,
        // an item opening) must reach them without waiting for the next sampler tick.
        vaultChanges = self.vault.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        self.vault.refreshBrowserManifest = { [controller] in _ = try BrowserProtection.refresh(config: try controller.loadConfig()) }
        if let frozenSample {
            apply(frozenSample)
            return
        }
        // One synchronous sample so the first frame shows real state instead of an empty window.
        apply(sampler.sample())
        timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.refresh() }
    }

    var needsOnboarding: Bool { config == nil && configLoadError == nil }
    /// The first launch goes straight into owner-key setup: the key is the first thing the
    /// barrier seals and everything in the vault is wrapped to it.
    var needsOwnerKeySetup: Bool { vault.ownerKey == nil && vault.storeProblem == nil }
    /// A registry that does not decode, or one that is gone while images or mount points remain:
    /// the window shows it lit red instead of offering to start over with a new owner key.
    var vaultStoreProblem: String? { vault.storeProblem }

    /// The menu-bar light. White (a template glyph, nil) while everything is sealed, amber while
    /// something is open, red after a refusal or while the store itself cannot be trusted: with
    /// no readable registry nothing proves that no image is still mounted under `open/`. A
    /// refusal wins over an open item because it is the one that needs the human.
    var menuLight: StateLight? {
        if vault.storeProblem != nil { return .alert }
        if vault.items.contains(where: { if case .refused = $0.state { true } else { false } }) { return .alert }
        if !vault.openItems.isEmpty { return .open }
        switch snapshot.accent {
        case .protected: return nil
        case .open: return .open
        case .alert: return .alert
        }
    }

    /// Seal everything also sweeps mounts no recorded session accounts for, so it stays
    /// available whenever the store has a problem, not only when an item reads as open.
    var canSealEverything: Bool { !busy && (!vault.openItems.isEmpty || vault.storeProblem != nil) }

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
        let (sample, browserFiles) = await Task.detached(priority: .utility) { (sampler.sample(), AppModel.browserBlockedFileCount()) }.value
        apply(sample)
        vault.configure(config: sample.config)
        vault.barrier = AppModel.barrierFacts(sample, browserBlockedFileCount: browserFiles)
        await vault.refresh()
        if let config = sample.config {
            let legacy = await Task.detached(priority: .utility) { VaultStore.legacyFolderVaults(config: config) }.value
            if legacy != legacyFolderVaults { legacyFolderVaults = legacy }
        } else if !legacyFolderVaults.isEmpty {
            legacyFolderVaults = []
        }
    }

    /// The M1–M7 facts the inspector and the menu bar show. A running tool the kernel is
    /// denying is named first; otherwise the first catalogued tool with processes, with its own
    /// verdict, so an allowed tool is never reported as denied.
    nonisolated static func barrierFacts(_ sample: AppSample, browserBlockedFileCount: Int) -> BarrierFacts {
        let blocked = sample.config?.tools.filter { $0.mode == .block }.count ?? 0
        let active = sample.snapshot.activity.filter { !$0.processes.isEmpty }
        let running = active.first { $0.verdict == .denied } ?? active.first
        return BarrierFacts(blockedToolCount: blocked, runningTool: running?.tool.name, runningVerdict: running?.verdict,
                            browserBlockedFileCount: browserBlockedFileCount)
    }

    /// Decodes the whole browser manifest, which grows with every hashed file: never on the main actor.
    nonisolated static func browserBlockedFileCount() -> Int {
        (try? BrowserHashManifest.load())?.blockedHashes.count ?? 0
    }

    /// A move in or out changed the watched-folder list; a running user watcher keeps the list
    /// it started with, so restart it on the same LaunchAgent.
    private func watcherFoldersChanged() {
        let controller = self.controller, userWatcher = self.userWatcher
        let cli = bundledCLIPath()
        Task.detached(priority: .utility) { try? userWatcher.reloadIfInstalled(configPath: controller.configPath, barrier: cli) }
        sampler.invalidateLaunchdState()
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
