import Foundation

public struct UserWatcherOperations {
    public var isInstalled: () -> Bool
    public var isRunning: () -> Bool
    public var stop: () throws -> Void
    public var install: (String, String) throws -> Void
    public var start: () throws -> Void
    public var remove: () throws -> Void

    public init(isInstalled: @escaping () -> Bool, isRunning: @escaping () -> Bool,
                stop: @escaping () throws -> Void,
                install: @escaping (String, String) throws -> Void, start: @escaping () throws -> Void,
                remove: @escaping () throws -> Void) {
        self.isInstalled = isInstalled; self.isRunning = isRunning; self.stop = stop; self.install = install
        self.start = start; self.remove = remove
    }

    public static let live = UserWatcherOperations(
        isInstalled: { Paths.exists(Installers.launchAgentPath()) },
        isRunning: { Installers.watchAgentStatus().pid != nil },
        stop: {
            if Installers.watchAgentStatus().loaded, try !Installers.bootoutWatchAgent() {
                throw BarrierError.message("launchd refused to stop the existing AI Barrier watcher")
            }
        },
        install: { config, barrier in _ = try Installers.installWatchAgent(configPath: config, barrier: barrier) },
        start: { try Installers.startWatchAgent() },
        remove: { _ = try Installers.removeWatchAgent() }
    )
}

public final class UserWatcherController {
    public var operations: UserWatcherOperations
    public init(operations: UserWatcherOperations = .live) { self.operations = operations }
    public var isInstalled: Bool { operations.isInstalled() }
    public var isRunning: Bool { operations.isRunning() }

    public func enable(configPath: String, barrier: String) throws {
        try operations.stop()
        try operations.install(configPath, barrier)
        try operations.start()
    }

    public func reloadIfInstalled(configPath: String, barrier: String) throws {
        if isInstalled { try enable(configPath: configPath, barrier: barrier) }
    }

    public func disable() throws {
        try operations.stop()
        try operations.remove()
    }
}

public struct BarrierLaunchPlan: Equatable {
    public var executable: String
    public var arguments: [String]

    public init(executable: String, arguments: [String]) {
        self.executable = executable
        self.arguments = arguments
    }
}

/// Pure launch planning keeps the GUI action testable without starting or registering an app.
public enum BarrierLaunchPlanner {
    public static func eventKind(for mode: ToolMode) -> String? {
        switch mode {
        case .block: return "launch-sandboxed"
        case .alert: return "launch-alert"
        case .off: return nil
        }
    }

    public static func plan(toolID: String, config: Config,
                            processes: [ProcessRecord] = ProcessScanner.snapshot(),
                            mayRead: (pid_t, String) -> Bool = Sandbox.mayRead,
                            extraArguments: [String] = []) throws -> BarrierLaunchPlan {
        guard let tool = config.tool(id: toolID) else { throw BarrierError.message("unknown tool: \(toolID)") }
        guard let real = tool.appExecutable(), Paths.exists(real) else {
            throw BarrierError.message("\(tool.name) is not installed as a GUI app")
        }
        if tool.mode == .block {
            let existing = ToolMatcher.hits(in: processes, tools: [tool])
            if let plain = existing.first(where: { hit in config.folders.contains { mayRead(hit.process.pid, $0.folder) } }) {
                throw BarrierError.message("\(tool.name) is already running outside the barrier (pid \(plain.process.pid)). Quit it, then try again.")
            }
            return BarrierLaunchPlan(executable: Sandbox.sandboxExec,
                                     arguments: ["-p", Sandbox.profile(for: config), real] + tool.launchArgs + extraArguments)
        }
        // Electron's --no-sandbox is only needed when its renderer lives inside our outer
        // Seatbelt profile. Alert/off launches are plain and must keep the app's own sandbox.
        return BarrierLaunchPlan(executable: real, arguments: extraArguments)
    }
}

public enum BarrierAutoclosePlanner {
    public static func plan(executable: String, configPath: String, session: VaultSession) -> BarrierLaunchPlan {
        BarrierLaunchPlan(executable: executable,
                          arguments: ["vault", "autoclose", "--config", configPath,
                                      "--folder", session.folder, "--session", session.id])
    }
}

/// How a folder vault is unlocked since M8: the typed owner key, or the image password itself
/// (the M2 recovery key, kept for `vault rewrap` and scripted acceptance runs).
public enum VaultUnlock {
    case ownerKey(OwnerKey)
    case imagePassword(String)
}

public struct BarrierVaultOperations {
    /// Create the image and wrap its password to the owner key. Returns the owner key's formatted
    /// text when this call had to create the owner key (first vault on this Mac) — shown once —
    /// and nil otherwise.
    public var create: (ProtectedFolder, Int) throws -> String?
    public var open: (ProtectedFolder, Int, VaultUnlock) throws -> VaultSession
    public var close: (ProtectedFolder) throws -> Void

    public init(create: @escaping (ProtectedFolder, Int) throws -> String?,
                open: @escaping (ProtectedFolder, Int, VaultUnlock) throws -> VaultSession,
                close: @escaping (ProtectedFolder) throws -> Void) {
        self.create = create
        self.open = open
        self.close = close
    }

    /// The image password for `unlock`, verified: the owner key must match the store's record.
    public static func password(for vault: VaultConfig, unlock: VaultUnlock, store: VaultStore) throws -> String {
        switch unlock {
        case .imagePassword(let p): return p
        case .ownerKey(let key):
            let wrapped = try VaultKey.load(vault.keyPath)
            return String(decoding: try VaultKey.unwrap(wrapped, with: try store.unlock(key)), as: UTF8.self)
        }
    }

    public static let live = BarrierVaultOperations(
        create: { item, sizeMB in
            guard item.isVault, let vault = item.vault else { throw BarrierError.message("folder is not configured as a vault") }
            guard !Paths.exists(vault.imagePath), !Paths.exists(vault.keyPath) else {
                throw BarrierError.message("vault image or key already exists for \(item.folder)")
            }
            if Paths.isDirectory(item.folder) {
                let contents = (try? FileManager.default.contentsOfDirectory(atPath: item.folder))?.filter { $0 != ".DS_Store" && $0 != Vault.neverIndexMarker } ?? []
                guard contents.isEmpty else { throw BarrierError.message("\(item.folder) is not empty; migrate it with the CLI first") }
            } else if Paths.exists(item.folder) {
                throw BarrierError.message("\(item.folder) exists and is not a directory")
            }
            let store = VaultStore()
            let owner = try store.ensureOwnerKey()
            guard let record = store.ownerKeyRecord else { throw BarrierError.message("owner key record missing after creation") }
            let password = Vault.generatePassword()
            let wrapped = try VaultKey.wrap(secret: Data(password.utf8), toOwner: record.publicKey)
            do {
                try VaultKey.save(wrapped, to: vault.keyPath)
                try Vault.create(image: vault.imagePath, volumeName: item.name, sizeMB: sizeMB, password: password)
                try FileManager.default.createDirectory(atPath: item.folder, withIntermediateDirectories: true)
                Vault.seal(mountpoint: item.folder)
                return owner.created ? owner.key?.formatted : nil
            } catch {
                try? FileManager.default.removeItem(atPath: vault.keyPath)
                try? FileManager.default.removeItem(atPath: vault.imagePath)
                throw error
            }
        },
        open: { item, minutes, unlock in
            guard item.isVault, let vault = item.vault else { throw BarrierError.message("folder is not configured as a vault") }
            if Vault.isMounted(item.folder) {
                return Vault.session(for: item.folder) ?? VaultSession(folder: item.folder, image: vault.imagePath, closesAt: nil)
            }
            let password = try BarrierVaultOperations.password(for: vault, unlock: unlock, store: VaultStore())
            try Vault.attach(image: vault.imagePath, mountpoint: item.folder, password: password)
            let closesAt = minutes > 0 ? Date().addingTimeInterval(TimeInterval(minutes * 60)) : nil
            let session = VaultSession(folder: item.folder, image: vault.imagePath, closesAt: closesAt)
            do {
                try Vault.saveSession(session)
            } catch {
                try? Vault.detach(mountpoint: item.folder, force: true)
                Vault.clearSession(folder: item.folder)
                throw error
            }
            return session
        },
        close: { item in
            if Vault.isMounted(item.folder) { try Vault.detach(mountpoint: item.folder, force: true) }
            if let pid = Vault.session(for: item.folder)?.autoclosePid { kill(pid, SIGTERM) }
            Vault.clearSession(folder: item.folder)
        }
    )
}

/// Mutation and action boundary shared by the SwiftUI app. Enforcement remains in the same kit.
public final class BarrierController {
    public let configPath: String
    public var vaultOperations: BarrierVaultOperations

    public init(configPath: String = Config.defaultPath, vaultOperations: BarrierVaultOperations = .live) {
        self.configPath = configPath
        self.vaultOperations = vaultOperations
    }

    public func loadConfig() throws -> Config { try Config.load(path: configPath) }

    public func addFolder(path: String, mode: FolderMode) throws {
        let folder = Paths.expand(path)
        guard mode == .openUntilAI else { throw BarrierError.message("use createVault to add a closed-until-human folder") }
        guard Paths.isDirectory(folder) else { throw BarrierError.message("not a directory: \(folder)") }
        var config: Config
        if Paths.exists(configPath) {
            config = try loadConfig()
            config.folders.append(ProtectedFolder(path: folder))
        } else {
            config = Config(folders: [ProtectedFolder(path: folder)], tools: Config.defaultTools())
        }
        try config.validate()
        let originalMode = Paths.mode(of: folder)
        do {
            try sealAgainstAgent(folder: folder, config: config)
            _ = try SpotlightProtection.apply(to: folder, policy: .metadataNeverIndex)
            try config.save(path: configPath)
        } catch {
            if let originalMode { chmod(folder, originalMode) }
            throw error
        }
    }

    /// The configured entry for `path`, compared literally and symlink-resolved; nil when it is
    /// not protected. Throws when it is the only protected folder: the config cannot be left
    /// empty, so it cannot be released by `vault move-in`.
    public func releasableFolder(at path: String) throws -> ProtectedFolder? {
        guard Paths.exists(configPath) else { return nil }
        let config = try loadConfig()
        let folder = Paths.expand(path), real = Paths.realpath(folder)
        guard let match = config.folders.first(where: { $0.folder == folder || Paths.realpath($0.folder) == real }) else { return nil }
        if config.folders.count == 1 {
            throw BarrierError.message("\(match.folder) is the only protected folder and the config cannot be empty; protect another folder first (`ai-barrier init --folder <path>`), then move this one in")
        }
        return match
    }

    /// Drop a folder from the config (the mirror of `addFolder`, used when it moves into the
    /// vault). A watcher lock on it is lifted first so no lock record outlives the folder.
    public func removeFolder(path: String) throws {
        guard let match = try releasableFolder(at: path) else { throw BarrierError.message("\(Paths.expand(path)) is not a protected folder") }
        guard !match.isVault else { throw BarrierError.message("\(match.folder) is a folder vault, not a watched folder; it stays in the config") }
        var config = try loadConfig()
        if Paths.isDirectory(match.folder), FolderLock.isLocked(match.folder) { _ = try FolderLock.unlock(match.folder) }
        config.folders.removeAll { $0.folder == match.folder }
        try config.validate()
        try config.save(path: configPath)
    }

    /// Returns the owner key's formatted text if this created it (the first vault on this Mac);
    /// the caller must show it once. Nil when an owner key already existed.
    @discardableResult
    public func createVault(path: String, image: String? = nil,
                            windowMinutes: Int = VaultConfig.defaultWindowMinutes,
                            sizeMB: Int = Vault.defaultSizeMB) throws -> String? {
        let folder = Paths.expand(path)
        let imagePath = image.map { Paths.expand($0) } ?? VaultConfig.defaultImagePath(forFolder: folder)
        let item = ProtectedFolder(path: folder, mode: .closedUntilHuman,
                                   vault: VaultConfig(image: imagePath, windowMinutes: windowMinutes))
        var config = Paths.exists(configPath) ? try loadConfig() : Config(folders: [], tools: Config.defaultTools())
        if let owner = config.folders.first(where: { $0.vault?.imagePath == imagePath && $0.folder != folder }) {
            throw BarrierError.message("\(imagePath) is already the vault of \(owner.folder); \(folder) needs its own image (`vault create --image <path>`)")
        }
        let previousConfig = FileManager.default.contents(atPath: configPath)
        config.folders.append(item)
        try config.validate()
        try config.save(path: configPath)
        do {
            return try vaultOperations.create(item, sizeMB)
        } catch let creationError {
            do {
                if let previousConfig {
                    try previousConfig.write(to: URL(fileURLWithPath: configPath), options: .atomic)
                } else if Paths.exists(configPath) {
                    try FileManager.default.removeItem(atPath: configPath)
                }
            } catch {
                throw BarrierError.message("vault creation failed (\(creationError)); restoring the previous config also failed: \(error)")
            }
            throw creationError
        }
    }

    public func setToolMode(id: String, mode: ToolMode) throws {
        var config = try loadConfig()
        guard let index = config.tools.firstIndex(where: { $0.id == id }) else { throw BarrierError.message("unknown tool: \(id)") }
        config.tools[index].mode = mode
        try config.save(path: configPath)
    }

    public func openVault(folder selector: String, minutes: Int? = nil, unlock: VaultUnlock) throws -> VaultSession {
        let config = try loadConfig()
        let item = try config.folder(matching: selector)
        let hits = ToolMatcher.hits(in: ProcessScanner.snapshot(), tools: config.tools)
        if let offender = hits.first(where: { $0.tool.mode == .block && Sandbox.mayRead(pid: $0.process.pid, path: item.folder) }) {
            throw BarrierError.message("\(offender.tool.name) is running outside the barrier (pid \(offender.process.pid)); quit it before opening \(item.name)")
        }
        var session = try vaultOperations.open(item, minutes ?? item.vault?.windowMinutes ?? VaultConfig.defaultWindowMinutes, unlock)
        do {
            try sealAgainstAgent(folder: item.folder, config: config)
        } catch {
            try? vaultOperations.close(item)
            throw BarrierError.message("opened, but the vault is not sealed against the configured AI user: \(error)")
        }
        if session.closesAt != nil, session.autoclosePid == nil {
            do {
                guard let helper = autocloseHelper() else {
                    throw BarrierError.message("the bundled ai-barrier helper is missing")
                }
                let plan = BarrierAutoclosePlanner.plan(executable: helper, configPath: configPath, session: session)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: plan.executable)
                process.arguments = plan.arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                session.autoclosePid = process.processIdentifier
                try Vault.saveSession(session)
            } catch {
                try? vaultOperations.close(item)
                throw BarrierError.message("could not schedule \(item.name) to close: \(error)")
            }
        }
        return session
    }

    public func closeVault(folder selector: String) throws {
        let item = try loadConfig().folder(matching: selector)
        try vaultOperations.close(item)
    }

    @discardableResult
    public func launch(toolID: String, extraArguments: [String] = []) throws -> Process {
        let config = try loadConfig()
        let plan = try BarrierLaunchPlanner.plan(toolID: toolID, config: config, extraArguments: extraArguments)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: plan.executable)
        process.arguments = plan.arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private func autocloseHelper() -> String? {
        let current = Installers.selfPath()
        if (current as NSString).lastPathComponent == "ai-barrier", Paths.exists(current) { return current }
        let sibling = ((current as NSString).deletingLastPathComponent as NSString).appendingPathComponent("ai-barrier")
        return Paths.exists(sibling) ? sibling : nil
    }

    private func sealAgainstAgent(folder: String, config: Config) throws {
        guard let name = config.agentUser?.name else { return }
        guard let agent = AgentUser.lookup(name) else {
            throw BarrierError.message("configured AI user \(name) does not exist")
        }
        guard chmod(folder, 0o700) == 0 else {
            throw BarrierError.message("could not chmod 700 \(folder): \(String(cString: strerror(errno)))")
        }
        let groups = ACL.groups(of: agent)
        if ACL.canRead(folder, account: agent, groups: groups) || ACL.canTraverse(folder, account: agent, groups: groups) {
            throw BarrierError.message("\(name) still has an allow ACL on \(folder); revoke the enclosing grant before protecting it")
        }
    }
}
