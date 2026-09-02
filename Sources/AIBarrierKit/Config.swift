import Foundation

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

    /// Whether the real tool is present: its app bundle, or one of its commands on PATH. Our own
    /// shim dir is skipped so an installed shim never counts as the tool being installed.
    public var isInstalled: Bool {
        if let app = appPath, FileManager.default.fileExists(atPath: app) { return true }
        return (executables + shims).contains { Paths.which($0, skipping: [Paths.shimDir]) != nil }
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

public struct Config: Codable, Equatable {
    /// The one protected folder. `~` is expanded on load.
    public var protectedFolder: String
    public var watcher: WatcherConfig
    public var tools: [ToolSpec]

    public init(protectedFolder: String, watcher: WatcherConfig = WatcherConfig(), tools: [ToolSpec]) {
        self.protectedFolder = protectedFolder; self.watcher = watcher; self.tools = tools
    }
    enum CodingKeys: String, CodingKey { case protectedFolder, watcher, tools }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protectedFolder = try c.decode(String.self, forKey: .protectedFolder)
        watcher = try c.decodeIfPresent(WatcherConfig.self, forKey: .watcher) ?? WatcherConfig()
        tools = try c.decodeIfPresent([ToolSpec].self, forKey: .tools) ?? []
    }

    /// Absolute, tilde-expanded protected folder.
    public var folder: String { Paths.expand(protectedFolder) }

    /// The same config with `~` resolved against `home` instead of the current user's: the root
    /// daemon must never expand the captain's `~/Documents/Private` to `/var/root/…`.
    public func resolvingHome(_ home: String) -> Config {
        var c = self
        c.protectedFolder = Paths.expand(protectedFolder, home: home)
        return c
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
        ]
    }

    public static func makeDefault(folder: String) -> Config {
        Config(protectedFolder: folder, watcher: WatcherConfig(), tools: defaultTools())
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

    public func validate() throws {
        if protectedFolder.trimmingCharacters(in: .whitespaces).isEmpty { throw BarrierError.message("protectedFolder is empty") }
        if !folder.hasPrefix("/") { throw BarrierError.message("protectedFolder must be absolute (or start with ~): \(protectedFolder)") }
        if folder == "/" || folder == Paths.home { throw BarrierError.message("Refusing to protect \(folder): whole-disk / whole-home protection is out of scope") }
        var seen = Set<String>()
        for t in tools {
            if !seen.insert(t.id).inserted { throw BarrierError.message("duplicate tool id: \(t.id)") }
        }
        if watcher.pollIntervalMs < 50 { throw BarrierError.message("watcher.pollIntervalMs must be >= 50") }
        if watcher.lockedPollIntervalMs < 20 { throw BarrierError.message("watcher.lockedPollIntervalMs must be >= 20") }
        if watcher.accessCooldownSec < 0 { throw BarrierError.message("watcher.accessCooldownSec must be >= 0") }
    }

    public func encoded() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(self)
    }

    public func save(path: String? = nil) throws {
        let p = path ?? Config.defaultPath
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try encoded().write(to: URL(fileURLWithPath: p))
    }
}

public enum BarrierError: Error, CustomStringConvertible {
    case message(String)
    public var description: String {
        switch self { case .message(let m): return m }
    }
}
