import Foundation
import CryptoKit

/// What the barrier does when a recognised tool is seen.
public enum ToolMode: String, Codable, CaseIterable {
    case block, alert, off
}

/// What the watcher does when a block-mode tool is running *outside* the sandbox
/// (launched from the Dock, Spotlight, another terminal, ...).
public enum BlockAction: String, Codable, CaseIterable {
    /// chmod 000 the protected folder while the tool runs, restore when it exits.
    case lock
    /// SIGTERM the tool's processes as soon as they are seen.
    case kill
}

/// How a protected folder is defended. See docs/FINDINGS.md §15 for the vault's mechanism.
public enum FolderMode: String, Codable, CaseIterable {
    /// M0/M1 behaviour: the folder is a plain directory that stays readable until an unsandboxed
    /// block-mode AI tool appears, when the watcher locks it (or kills the tool).
    case openUntilAI = "open-until-ai"
    /// M2 vault: the folder is the mount point of an encrypted sparse bundle that is unmounted by
    /// default. Only `ai-barrier vault open` (the owner key) mounts it, for a window; the watcher
    /// ejects it when an unsandboxed block-mode tool appears.
    case closedUntilHuman = "closed-until-human"
}

/// How Spotlight is kept out of a protected folder while its plaintext is present.
public enum IndexingPolicy: String, Codable, CaseIterable {
    /// An empty marker inside the directory. This keeps the configured path stable.
    case metadataNeverIndex = "metadata-never-index"
    /// Finder/Spotlight's directory-name convention. The configured path itself ends in `.noindex`.
    case noIndexSuffix = "noindex-suffix"
}

/// Settings of a `closed-until-human` folder (an M2 folder vault: the image mounts at the folder
/// path). Its password is wrapped to the owner key since M8; the M2 `presence` key (Touch ID) is
/// ignored on decode and never written.
public struct VaultConfig: Codable, Equatable {
    /// The encrypted sparse bundle (`~` expanded on use). Keep it outside iCloud-synced folders.
    public var image: String
    /// Minutes an `open` lasts before the watcher/auto-closer ejects it; 0 = until `vault close`.
    public var windowMinutes: Int

    public static let defaultWindowMinutes = 15

    public init(image: String, windowMinutes: Int = defaultWindowMinutes) {
        self.image = image; self.windowMinutes = windowMinutes
    }
    enum CodingKeys: String, CodingKey { case image, windowMinutes }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        image = try c.decode(String.self, forKey: .image)
        windowMinutes = try c.decodeIfPresent(Int.self, forKey: .windowMinutes) ?? VaultConfig.defaultWindowMinutes
    }

    /// Absolute, tilde-expanded image path.
    public var imagePath: String { Paths.expand(image) }
    /// The owner-key-wrapped password lives next to the image (`Name.sparsebundle` → `Name.vaultkey`).
    public var keyPath: String { VaultConfig.keyPath(forImage: imagePath) }
    public static func keyPath(forImage image: String) -> String {
        ((image as NSString).deletingPathExtension as NSString).appendingPathExtension("vaultkey") ?? image + ".vaultkey"
    }
    /// Default image location for a folder: under ~/Library/Application Support, which iCloud Drive's
    /// Desktop & Documents sync never touches (docs/FINDINGS.md §15).
    ///
    /// The basename alone is not unique — `~/Projects/Private` and `~/Work/Private` are two
    /// different folders — so the file name carries a short digest of the whole normalized folder
    /// path. It is a SHA-256 prefix, not `Hasher`, because the same folder must resolve to the same
    /// image after a restart, a reinstall or a config rewrite; `Hasher` is seeded per process.
    public static func defaultImagePath(forFolder folder: String, home: String = Paths.home) -> String {
        let normalized = normalizedFolder(folder)
        let name = (normalized as NSString).lastPathComponent
        return home + "/Library/Application Support/ai-barrier/vaults/\(name)-\(folderDigest(normalized)).sparsebundle"
    }

    static func normalizedFolder(_ folder: String) -> String {
        var path = Paths.expand(folder)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    static func folderDigest(_ normalizedFolder: String) -> String {
        SHA256.hash(data: Data(normalizedFolder.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}

public struct ToolSpec: Codable, Equatable {
    public var id: String
    public var name: String
    public var mode: ToolMode
    /// LaunchServices bundle identifiers (GUI apps and their helpers).
    public var bundleIds: [String]
    /// Path of the .app bundle; every process whose executable lives under it belongs to the tool.
    public var appPath: String?
    /// Process names / CLI executable basenames that belong to the tool.
    public var executables: [String]
    /// Substrings of an executable path that identify the tool (e.g. Claude Code's versioned binary).
    public var pathPatterns: [String]
    /// Extra argv appended when the GUI app is launched inside the barrier.
    public var launchArgs: [String]
    /// CLI names to shim onto PATH so they always start inside the barrier.
    public var shims: [String]
    /// Per-tool override of `watcher.blockAction`. Lets the watcher `kill` a tool nobody ever
    /// runs outside the barrier on purpose (a GUI app with a Dock launcher) while it only `lock`s
    /// for tools that other automation legitimately runs; the folder is then locked for the
    /// captain only while a lock-action tool is the offender.
    public var blockAction: BlockAction?

    public init(id: String, name: String, mode: ToolMode, bundleIds: [String] = [], appPath: String? = nil,
                executables: [String] = [], pathPatterns: [String] = [], launchArgs: [String] = [], shims: [String] = [],
                blockAction: BlockAction? = nil) {
        self.id = id; self.name = name; self.mode = mode; self.bundleIds = bundleIds; self.appPath = appPath
        self.executables = executables; self.pathPatterns = pathPatterns; self.launchArgs = launchArgs; self.shims = shims
        self.blockAction = blockAction
    }

    enum CodingKeys: String, CodingKey { case id, name, mode, bundleIds, appPath, executables, pathPatterns, launchArgs, shims, blockAction }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        mode = try c.decodeIfPresent(ToolMode.self, forKey: .mode) ?? .alert
        bundleIds = try c.decodeIfPresent([String].self, forKey: .bundleIds) ?? []
        appPath = try c.decodeIfPresent(String.self, forKey: .appPath)
        executables = try c.decodeIfPresent([String].self, forKey: .executables) ?? []
        pathPatterns = try c.decodeIfPresent([String].self, forKey: .pathPatterns) ?? []
        launchArgs = try c.decodeIfPresent([String].self, forKey: .launchArgs) ?? []
        shims = try c.decodeIfPresent([String].self, forKey: .shims) ?? []
        blockAction = try c.decodeIfPresent(BlockAction.self, forKey: .blockAction)
    }

    /// The main executable inside `appPath`, read from Info.plist (falls back to the bundle name).
    public func appExecutable() -> String? {
        guard let app = appPath else { return nil }
        let plist = app + "/Contents/Info.plist"
        var exe = (app as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
        if let data = FileManager.default.contents(atPath: plist),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let e = dict["CFBundleExecutable"] as? String {
            exe = e
        }
        return app + "/Contents/MacOS/" + exe
    }

    /// Where a bundle-path pattern is looked for when a tool has no other evidence of presence.
    public static var applicationDomains: [String] { ["/Applications", Paths.home + "/Applications", "/System/Applications"] }

    /// Whether the real tool is present: its app bundle, or one of its commands on PATH. Our own
    /// shim dir is skipped so an installed shim never counts as the tool being installed.
    public var isInstalled: Bool { isInstalled(applicationDomains: ToolSpec.applicationDomains) }

    /// A configured plugin host inside somebody else's editor has no `appPath` of its own — giving
    /// it one would make `ToolMatcher` classify every renderer of that editor — and no command on
    /// PATH. Its bundle-path pattern resolving inside an application domain is then the only honest
    /// evidence that it is installed. The shipped catalog has no such entry (see the VS Code
    /// Copilot note in `defaultTools()`); this serves a hand-written one.
    ///
    /// Only such a tool may use that fallback. A tool that declares an `appPath`, an executable or
    /// a shim is present exactly when *that* is present: `~/Applications` also holds the barrier's
    /// own same-name takeover wrappers, so a looser pattern match would report an uninstalled app
    /// as installed on the evidence of our own wrapper, and then shim and wrap a missing bundle.
    public func isInstalled(applicationDomains: [String]) -> Bool {
        if let app = appPath, FileManager.default.fileExists(atPath: app) { return true }
        if (executables + shims).contains(where: { Paths.which($0, skipping: [Paths.shimDir]) != nil }) { return true }
        guard appPath == nil, executables.isEmpty, shims.isEmpty else { return false }
        return pathPatterns.contains { pattern in
            guard pattern.hasPrefix("/") else { return false }
            return applicationDomains.contains { domain in
                guard Paths.isDirectory(domain + pattern) else { return false }
                let root = pattern.split(separator: "/").first.map { domain + "/" + $0 } ?? domain
                return !ToolSpec.isBarrierWrapper(root)
            }
        }
    }

    /// A bundle AI Barrier built to take a display name over is never evidence that the real tool
    /// is installed.
    static func isBarrierWrapper(_ bundle: String) -> Bool {
        Installers.appInfo(bundle)?[Installers.takeoverMarkerKey] as? Bool == true
    }
}

public struct WatcherConfig: Codable, Equatable {
    public var pollIntervalMs: Int
    public var blockAction: BlockAction
    public var notify: Bool
    /// Poll cadence used only while the folder is locked (or a kill-mode offender is present), so
    /// the captain's own lockout ends as soon as possible after the offending tool exits. Kept
    /// separate from `pollIntervalMs` (the idle cadence) so a quiet system does not busy-poll.
    /// See docs/FINDINGS.md "watcher lock blast radius" — the lock itself cannot be scoped any
    /// narrower than the whole folder without root, so shortening its duration is what's left.
    public var lockedPollIntervalMs: Int
    /// Root mode only: one `access` event per (tool, file, verb) within this many seconds, so an
    /// editor re-reading a file in a loop, or an indexer walking the folder, is one line per file
    /// rather than one per syscall.
    public var accessCooldownSec: Int

    public init(pollIntervalMs: Int = 500, blockAction: BlockAction = .lock, notify: Bool = true, lockedPollIntervalMs: Int = 100, accessCooldownSec: Int = 10) {
        self.pollIntervalMs = pollIntervalMs; self.blockAction = blockAction; self.notify = notify
        self.lockedPollIntervalMs = lockedPollIntervalMs; self.accessCooldownSec = accessCooldownSec
    }
    enum CodingKeys: String, CodingKey { case pollIntervalMs, blockAction, notify, lockedPollIntervalMs, accessCooldownSec }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pollIntervalMs = try c.decodeIfPresent(Int.self, forKey: .pollIntervalMs) ?? 500
        blockAction = try c.decodeIfPresent(BlockAction.self, forKey: .blockAction) ?? .lock
        notify = try c.decodeIfPresent(Bool.self, forKey: .notify) ?? true
        lockedPollIntervalMs = try c.decodeIfPresent(Int.self, forKey: .lockedPollIntervalMs) ?? 100
        accessCooldownSec = try c.decodeIfPresent(Int.self, forKey: .accessCooldownSec) ?? 10
    }
}

/// Best-effort observation of catalogued tools talking to known AI services. It never blocks.
public struct NetworkNoticeConfig: Codable, Equatable {
    public var enabled: Bool
    public var pollIntervalSec: Int
    public var endpoints: [String]

    public static let defaultEndpoints = [
        "api.anthropic.com", "claude.ai", "api.openai.com", "chatgpt.com",
        "generativelanguage.googleapis.com", "cloudcode-pa.googleapis.com",
        "api.githubcopilot.com", "copilot.microsoft.com", "api.perplexity.ai",
        "api.moonshot.ai", "dashscope.aliyuncs.com"
    ]

    public init(enabled: Bool = true, pollIntervalSec: Int = 5,
                endpoints: [String] = NetworkNoticeConfig.defaultEndpoints) {
        self.enabled = enabled
        self.pollIntervalSec = pollIntervalSec
        self.endpoints = endpoints
    }

    enum CodingKeys: String, CodingKey { case enabled, pollIntervalSec, endpoints }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        pollIntervalSec = try c.decodeIfPresent(Int.self, forKey: .pollIntervalSec) ?? 5
        endpoints = try c.decodeIfPresent([String].self, forKey: .endpoints) ?? Self.defaultEndpoints
    }
}

/// One protected folder and its independent protection mode. Tool policy remains global.
public struct ProtectedFolder: Codable, Equatable, Identifiable {
    /// Configured path. `~` is preserved on disk and expanded by `folder`.
    public var path: String
    /// `open-until-ai` (Watch) or `closed-until-human` (Vault).
    public var mode: FolderMode
    public var vault: VaultConfig?
    /// Spotlight opt-out. Missing in M0-M5 configs, which migrate to the marker policy.
    public var indexing: IndexingPolicy

    public init(path: String, mode: FolderMode = .openUntilAI, vault: VaultConfig? = nil,
                indexing: IndexingPolicy = .metadataNeverIndex) {
        self.path = path
        self.mode = mode
        self.vault = vault
        self.indexing = indexing
    }

    enum CodingKeys: String, CodingKey { case path, mode, vault, indexing }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        mode = try c.decodeIfPresent(FolderMode.self, forKey: .mode) ?? .openUntilAI
        vault = try c.decodeIfPresent(VaultConfig.self, forKey: .vault)
        indexing = try c.decodeIfPresent(IndexingPolicy.self, forKey: .indexing) ?? .metadataNeverIndex
    }

    public var folder: String { Paths.expand(path) }
    public var isVault: Bool { mode == .closedUntilHuman }
    public var id: String { folder }
    public var name: String { (folder as NSString).lastPathComponent }

    public func resolvingHome(_ home: String) -> ProtectedFolder {
        var f = self
        f.path = Paths.expand(path, home: home)
        if let v = vault { f.vault?.image = Paths.expand(v.image, home: home) }
        return f
    }
}

public struct Config: Codable, Equatable {
    /// Ordered protected folders. Folder policy is independent; tool policy below is global.
    public var folders: [ProtectedFolder]
    public var watcher: WatcherConfig
    public var tools: [ToolSpec]
    public var network: NetworkNoticeConfig
    /// M3: when set, `run` starts CLI tools as this separate user instead of sandboxing them, and
    /// the watcher treats processes of that user as contained. Written by `ai-barrier user create`.
    public var agentUser: AgentUserConfig?

    public init(folders: [ProtectedFolder], watcher: WatcherConfig = WatcherConfig(), tools: [ToolSpec],
                agentUser: AgentUserConfig? = nil, network: NetworkNoticeConfig = NetworkNoticeConfig()) {
        self.folders = folders
        self.watcher = watcher
        self.tools = tools
        self.agentUser = agentUser
        self.network = network
    }

    /// Source compatibility for M0-M3 callers. New encodings always use `folders`.
    public init(protectedFolder: String, mode: FolderMode = .openUntilAI, vault: VaultConfig? = nil,
                watcher: WatcherConfig = WatcherConfig(), tools: [ToolSpec], agentUser: AgentUserConfig? = nil,
                network: NetworkNoticeConfig = NetworkNoticeConfig()) {
        self.init(folders: [ProtectedFolder(path: protectedFolder, mode: mode, vault: vault)],
                  watcher: watcher, tools: tools, agentUser: agentUser, network: network)
    }

    enum CodingKeys: String, CodingKey {
        case folders, watcher, tools, agentUser, network
        // M0-M3 migration keys. Decoded but never emitted.
        case protectedFolder, mode, vault
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let decoded = try c.decodeIfPresent([ProtectedFolder].self, forKey: .folders) {
            folders = decoded
        } else {
            let path = try c.decode(String.self, forKey: .protectedFolder)
            let mode = try c.decodeIfPresent(FolderMode.self, forKey: .mode) ?? .openUntilAI
            let vault = try c.decodeIfPresent(VaultConfig.self, forKey: .vault)
            folders = [ProtectedFolder(path: path, mode: mode, vault: vault)]
        }
        watcher = try c.decodeIfPresent(WatcherConfig.self, forKey: .watcher) ?? WatcherConfig()
        tools = try c.decodeIfPresent([ToolSpec].self, forKey: .tools) ?? []
        agentUser = try c.decodeIfPresent(AgentUserConfig.self, forKey: .agentUser)
        network = try c.decodeIfPresent(NetworkNoticeConfig.self, forKey: .network) ?? NetworkNoticeConfig()
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(folders, forKey: .folders)
        try c.encode(watcher, forKey: .watcher)
        try c.encode(tools, forKey: .tools)
        try c.encodeIfPresent(agentUser, forKey: .agentUser)
        try c.encode(network, forKey: .network)
    }

    // Compatibility accessors for older single-folder call sites. Multi-folder code must iterate
    // `folders` or select explicitly with `folder(matching:)`.
    public var protectedFolder: String {
        get { folders.first?.path ?? "" }
        set {
            if folders.isEmpty { folders = [ProtectedFolder(path: newValue)] }
            else { folders[0].path = newValue }
        }
    }
    public var mode: FolderMode {
        get { folders.first?.mode ?? .openUntilAI }
        set {
            if folders.isEmpty { folders = [ProtectedFolder(path: "", mode: newValue)] }
            else { folders[0].mode = newValue }
        }
    }
    public var vault: VaultConfig? {
        get { folders.first?.vault }
        set {
            if folders.isEmpty { folders = [ProtectedFolder(path: "", vault: newValue)] }
            else { folders[0].vault = newValue }
        }
    }
    public var isVault: Bool { folders.first?.isVault ?? false }
    public var folder: String { folders.first?.folder ?? "" }

    /// The same config with `~` resolved against `home` instead of the current user's: the root
    /// daemon must never expand the captain's `~/Documents/Private` to `/var/root/…`.
    public func resolvingHome(_ home: String) -> Config {
        var c = self
        c.folders = folders.map { $0.resolvingHome(home) }
        return c
    }

    /// Select a folder by its absolute/tilde path or by a unique final path component. When only
    /// one folder exists the selector is optional; targeting one of several is deliberately explicit.
    public func folder(matching selector: String?) throws -> ProtectedFolder {
        if selector == nil || selector?.isEmpty == true {
            guard folders.count == 1, let only = folders.first else {
                throw BarrierError.message(folders.isEmpty ? "no protected folders configured" : "multiple folders are protected; pass --folder <path-or-name>")
            }
            return only
        }
        let wanted = selector!
        let expanded = Paths.expand(wanted)
        let matches = folders.filter { $0.folder == expanded || Paths.realpath($0.folder) == Paths.realpath(expanded) || $0.name == wanted }
        guard matches.count == 1, let match = matches.first else {
            if matches.isEmpty { throw BarrierError.message("no protected folder matches \(wanted)") }
            throw BarrierError.message("folder name \(wanted) is ambiguous; pass its full path")
        }
        return match
    }

    public mutating func updateFolder(_ updated: ProtectedFolder) throws {
        guard let i = folders.firstIndex(where: { $0.folder == updated.folder }) else {
            throw BarrierError.message("no protected folder matches \(updated.path)")
        }
        folders[i] = updated
        try validate()
    }

    public func tool(id: String) -> ToolSpec? { tools.first { $0.id == id } }

    // MARK: Built-in catalog

    public static func defaultTools() -> [ToolSpec] {
        [
            ToolSpec(id: "claude-code", name: "Claude Code", mode: .block,
                     bundleIds: ["com.anthropic.claudefordesktop"],
                     appPath: "/Applications/Claude.app",
                     executables: ["claude"],
                     pathPatterns: ["/.local/share/claude/versions/", "/.claude/local/"],
                     // Claude.app is Electron (Claude Helper (GPU/Renderer).app), so `launch` needs
                     // the same --no-sandbox as Cursor; the CLI (`run`) never sees launchArgs.
                     launchArgs: ["--no-sandbox"],
                     shims: ["claude"]),
            ToolSpec(id: "cursor", name: "Cursor", mode: .block,
                     bundleIds: ["com.todesktop.230313mzl4w4u92"],
                     appPath: "/Applications/Cursor.app",
                     executables: ["Cursor", "cursor", "cursor-agent"],
                     pathPatterns: ["/.cursor/", "/Cursor.app/"],
                     // Chromium refuses to start its own renderer sandbox inside ours (the kernel
                     // forbids nested Seatbelt profiles), so the app must skip it. See docs/FINDINGS.md.
                     launchArgs: ["--no-sandbox"],
                     shims: ["cursor", "cursor-agent"]),
            ToolSpec(id: "chatgpt", name: "ChatGPT", mode: .block,
                     bundleIds: ["com.openai.chat", "com.openai.codex"],
                     appPath: "/Applications/ChatGPT.app",
                     executables: ["ChatGPT"],
                     pathPatterns: ["/ChatGPT.app/"],
                     launchArgs: ["--no-sandbox"],
                     shims: []),
            // Standalone OpenAI Codex CLI (npm @openai/codex). Listed after chatgpt so the copy
            // bundled inside ChatGPT.app is attributed to the app, not to this entry.
            ToolSpec(id: "codex", name: "Codex CLI", mode: .block,
                     executables: ["codex"],
                     pathPatterns: ["/@openai/codex/"],
                     shims: ["codex"]),
            // Opencode (npm `opencode-ai`): a real Mach-O binary behind the `opencode` PATH shim,
            // not a JS entrypoint, so match by pathPattern (its basename varies, e.g.
            // "opencode.exe" per the package's per-platform build layout) as well as by name.
            ToolSpec(id: "opencode", name: "Opencode", mode: .block,
                     executables: ["opencode"],
                     pathPatterns: ["/opencode-ai/"],
                     shims: ["opencode"]),
            // Pure-JS agents: to the kernel each is `node <bin symlink>`, so they are matched via
            // the interpreter's script (basename from `executables`, package dir from
            // `pathPatterns`), see ProcessRecord.scriptPath.
            ToolSpec(id: "qwen", name: "Qwen Code", mode: .block,
                     executables: ["qwen"],
                     pathPatterns: ["/@qwen-code/qwen-code/"],
                     shims: ["qwen"]),
            ToolSpec(id: "kimi", name: "Kimi Code", mode: .block,
                     executables: ["kimi"],
                     pathPatterns: ["/@moonshot-ai/kimi-code/"],
                     shims: ["kimi"]),
            // `pi` is too generic a basename to trust on its own (any binary called pi would
            // match), so only the package path identifies it; the shim name is still `pi`.
            ToolSpec(id: "pi", name: "Pi coding agent", mode: .block,
                     pathPatterns: ["/@earendil-works/pi-coding-agent/"],
                     shims: ["pi"]),
            ToolSpec(id: "gemini", name: "Gemini CLI", mode: .block,
                     executables: ["gemini"],
                     pathPatterns: ["/@google/gemini-cli/"],
                     shims: ["gemini"]),
            // GitHub's current CLI is available both as a native `copilot` executable and as the
            // Node package @github/copilot. The package form is matched through scriptPath only.
            ToolSpec(id: "github-copilot", name: "GitHub Copilot CLI", mode: .block,
                     executables: ["copilot"],
                     pathPatterns: ["/@github/copilot/"],
                     shims: ["copilot"]),
            // Windsurf is an Electron editor, so every helper lives below the app bundle and the
            // barrier launch must suppress its nested Chromium sandbox like Cursor.
            ToolSpec(id: "windsurf", name: "Windsurf", mode: .block,
                     bundleIds: ["com.exafunction.windsurf", "com.exafunction.windsurfNext"],
                     appPath: "/Applications/Windsurf.app",
                     executables: ["Windsurf", "windsurf"],
                     pathPatterns: ["/Windsurf.app/"],
                     launchArgs: ["--no-sandbox"],
                     shims: ["windsurf"]),
            // Zed's native agent runs in Zed itself rather than a separately identifiable helper.
            ToolSpec(id: "zed", name: "Zed", mode: .block,
                     bundleIds: ["dev.zed.Zed"],
                     appPath: "/Applications/Zed.app",
                     executables: ["zed"],
                     pathPatterns: ["/Zed.app/"],
                     shims: ["zed"]),
            // VS Code Copilot is deliberately absent: Copilot and every other VS Code extension
            // share one `Code Helper (Plugin).app` extension host, so matching that host would
            // classify a workspace running only Python or ESLint as an agent and block-lock the
            // folder. No per-extension signal was found; docs/FINDINGS.md §18.6 records the gap.
            // Warp's agent CLI is `oz` (`warp-cli` was its deprecated predecessor). Deliberately
            // do not match Warp.app: that would classify every ordinary terminal as an agent.
            ToolSpec(id: "warp-agent", name: "Warp Agent", mode: .block,
                     executables: ["oz"],
                     shims: ["oz"]),
        ]
    }

    public static func makeDefault(folder: String) -> Config {
        Config(folders: [ProtectedFolder(path: folder)], watcher: WatcherConfig(), tools: defaultTools())
    }

    // MARK: Load / save

    public static var defaultPath: String {
        if let env = ProcessInfo.processInfo.environment["AI_BARRIER_CONFIG"], !env.isEmpty { return Paths.expand(env) }
        return Paths.home + "/.config/ai-barrier/config.json"
    }

    public static func load(path: String? = nil) throws -> Config {
        let p = path ?? defaultPath
        guard let data = FileManager.default.contents(atPath: p) else {
            throw BarrierError.message("No config at \(p). Run `ai-barrier init --folder <path>` first.")
        }
        return try decode(data)
    }

    public static func decode(_ data: Data) throws -> Config {
        let cfg = try JSONDecoder().decode(Config.self, from: data)
        try cfg.validate()
        return cfg
    }

    /// Whether the M8 vault store exists for the account whose config this is: an empty
    /// `folders` list is valid only then (the store is the barrier's own protected thing, so the
    /// watcher still has something to guard). Under sudo the invoking user's store counts too.
    /// Injectable so tests decide the answer without a state dir.
    public static var vaultStoreExists: () -> Bool = {
        if Paths.exists(Paths.vaultDir + "/registry.json") { return true }
        if Paths.isRoot, let captain = Account.invoking(), captain.uid != 0 { return Paths.exists(Paths.vaultDir(home: captain.home) + "/registry.json") }
        return false
    }

    public func validate() throws {
        if folders.isEmpty && !Config.vaultStoreExists() { throw BarrierError.message("folders is empty (and there is no vault store to guard); `ai-barrier init --folder <path>`") }
        var roots: [String] = []
        for item in folders {
            if item.path.trimmingCharacters(in: .whitespaces).isEmpty { throw BarrierError.message("folder path is empty") }
            if !item.folder.hasPrefix("/") { throw BarrierError.message("folder path must be absolute (or start with ~): \(item.path)") }
            let canonical = Paths.realpath(item.folder)
            let realHome = Paths.realpath(Paths.home)
            if canonical == "/" || canonical == realHome || Paths.isInside(realHome, folder: canonical) {
                throw BarrierError.message("Refusing to protect \(item.folder): whole-disk / whole-home protection is out of scope")
            }
            for prior in roots where Paths.isInside(canonical, folder: prior) || Paths.isInside(prior, folder: canonical) {
                throw BarrierError.message("protected folders must not duplicate or contain one another: \(prior), \(canonical)")
            }
            roots.append(canonical)
            if item.indexing == .noIndexSuffix && !item.folder.lowercased().hasSuffix(".noindex") {
                throw BarrierError.message("folder \(item.path) uses noindex-suffix but its path does not end in .noindex")
            }
        }
        var vaultImages = Set<String>()
        for item in folders {
            if item.isVault {
                guard let v = item.vault else { throw BarrierError.message("mode closed-until-human needs a `vault` section (run `ai-barrier vault create`)") }
                if !v.imagePath.hasPrefix("/") { throw BarrierError.message("vault.image must be absolute (or start with ~): \(v.image)") }
                if v.windowMinutes < 0 { throw BarrierError.message("vault.windowMinutes must be >= 0 (0 = until closed)") }
                let image = Paths.realpath(v.imagePath)
                if !vaultImages.insert(image).inserted {
                    throw BarrierError.message("each vault folder needs its own image; duplicate: \(v.imagePath)")
                }
                if let root = roots.first(where: { Paths.isInside(image, folder: $0) || Paths.isInside($0, folder: image) }) {
                    throw BarrierError.message("vault.image \(v.imagePath) must not contain or be inside a protected folder (\(root))")
                }
            } else if item.vault != nil {
                throw BarrierError.message("folder \(item.path) has a vault section but mode is \(item.mode.rawValue)")
            }
        }
        var seen = Set<String>()
        for t in tools {
            if !seen.insert(t.id).inserted { throw BarrierError.message("duplicate tool id: \(t.id)") }
        }
        if watcher.pollIntervalMs < 50 { throw BarrierError.message("watcher.pollIntervalMs must be >= 50") }
        if watcher.lockedPollIntervalMs < 20 { throw BarrierError.message("watcher.lockedPollIntervalMs must be >= 20") }
        if watcher.accessCooldownSec < 0 { throw BarrierError.message("watcher.accessCooldownSec must be >= 0") }
        if network.pollIntervalSec < 0 { throw BarrierError.message("network.pollIntervalSec must be >= 0") }
        if network.endpoints.contains(where: { $0.isEmpty || $0.contains("/") || $0.contains(":") }) {
            throw BarrierError.message("network endpoints must be DNS hostnames without scheme, path, or port")
        }
        try agentUser?.validate()
    }

    public func encoded() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(self)
    }

    public func save(path: String? = nil) throws {
        let p = path ?? Config.defaultPath
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try encoded().write(to: URL(fileURLWithPath: p), options: .atomic)
    }
}

public enum BarrierError: Error, CustomStringConvertible {
    case message(String)
    public var description: String {
        switch self { case .message(let m): return m }
    }
}
