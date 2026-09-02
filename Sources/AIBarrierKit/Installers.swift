import Foundation

/// PATH shims (`claude`, `cursor`, ...) that re-enter the barrier, and wrapper .app bundles that
/// give Dock/Spotlight a way to start a GUI tool inside the sandbox.
public enum Installers {
    public static func selfPath() -> String {
        let p = CommandLine.arguments[0]
        if p.contains("/") { return Paths.realpath((p as NSString).standardizingPath.hasPrefix("/") ? p : FileManager.default.currentDirectoryPath + "/" + p) }
        return Paths.which(p).map(Paths.realpath) ?? p
    }

    /// True when the binary lives in a build output dir (`.build/…`): every shim, launcher and the
    /// LaunchAgent embed this absolute path, so they all break the moment the build dir moves or
    /// is cleaned. Callers print a warning; the README's `cp .build/release/ai-barrier ~/.local/bin`
    /// is the fix.
    public static func isEphemeralBinary(_ path: String) -> Bool {
        path.split(separator: "/").contains(".build") || path.contains("/DerivedData/")
    }

    // MARK: shims

    /// Which (tool, command) pairs `installShims` writes, and which tool ids it skips because the
    /// tool itself is not on this Mac (a shim for an absent tool is just a broken command on PATH).
    public static func shimTargets(config: Config, installed: (ToolSpec) -> Bool = { $0.isInstalled }) -> (make: [(ToolSpec, String)], skipped: [String]) {
        var make: [(ToolSpec, String)] = [], skipped: [String] = []
        for t in config.tools where t.mode != .off && !t.shims.isEmpty {
            if installed(t) { for cmd in t.shims { make.append((t, cmd)) } } else { skipped.append(t.id) }
        }
        return (make, skipped)
    }

    public static func shimScript(tool: ToolSpec, command: String, barrier: String) -> String {
        """
        #!/bin/sh
        # AI Barrier shim: starts \(command) inside the barrier for tool "\(tool.id)".
        exec "\(barrier)" run --tool \(tool.id) -- \(command) "$@"

        """
    }

    @discardableResult
    public static func installShims(config: Config, barrier: String = selfPath()) throws -> [String] {
        let dir = Paths.shimDir
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var made: [String] = []
        for (t, cmd) in shimTargets(config: config).make {
            let path = dir + "/" + cmd
            try shimScript(tool: t, command: cmd, barrier: barrier).write(toFile: path, atomically: true, encoding: .utf8)
            chmod(path, 0o755)
            made.append(path)
        }
        return made
    }

    public static func removeShims() throws -> [String] {
        let dir = Paths.shimDir
        guard Paths.isDirectory(dir) else { return [] }
        var removed: [String] = []
        for f in try FileManager.default.contentsOfDirectory(atPath: dir) {
            try FileManager.default.removeItem(atPath: dir + "/" + f)
            removed.append(f)
        }
        return removed
    }

    public static var shimsOnPath: Bool {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return path.split(separator: ":").map(String.init).contains { Paths.realpath($0) == Paths.realpath(Paths.shimDir) }
    }

    // MARK: wrapper .app bundles

    public static func launchersDir() -> String { Paths.home + "/Applications" }
    public static func launcherPath(for tool: ToolSpec, dir: String = launchersDir()) -> String {
        dir + "/\(tool.name) (AI Barrier).app"
    }

    /// The wrapper's executable. A Dock launch carries no shell environment, so a non-default
    /// config path / state dir must be baked in here (mirrors the LaunchAgent).
    public static func launcherScript(tool: ToolSpec, barrier: String, configPath: String? = nil, homeOverride: String? = nil) -> String {
        let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var lines = ["#!/bin/sh", "# AI Barrier launcher: starts \(tool.name) inside the barrier."]
        if let h = homeOverride, !h.isEmpty { lines.append("export AI_BARRIER_HOME=\(q(h))") }
        var cmd = "exec \(q(barrier)) launch \(tool.id)"
        if let c = configPath, !c.isEmpty { cmd += " --config \(q(c))" }
        lines.append(cmd)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Creates ~/Applications/<Tool> (AI Barrier).app whose executable just execs `ai-barrier launch <id>`.
    /// Built locally so it carries no quarantine flag; Gatekeeper lets it run. The exec chain keeps
    /// one pid (wrapper → ai-barrier → sandbox-exec → the app) and LaunchServices then identifies
    /// that pid by its executable, so the Dock shows the real app's name and icon once it is up;
    /// the wrapper copies the icon so the pinned tile looks the same before that.
    @discardableResult
    public static func installLauncher(tool: ToolSpec, barrier: String = selfPath(), dir: String = launchersDir(),
                                       configPath: String? = nil, homeOverride: String? = nil) throws -> String {
        guard let app = tool.appPath else { throw BarrierError.message("\(tool.id) has no appPath; nothing to wrap") }
        let bundle = launcherPath(for: tool, dir: dir)
        let macos = bundle + "/Contents/MacOS"
        let res = bundle + "/Contents/Resources"
        try FileManager.default.createDirectory(atPath: macos, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: res, withIntermediateDirectories: true)
        let exe = macos + "/launch"
        let script = launcherScript(tool: tool, barrier: barrier, configPath: configPath, homeOverride: homeOverride)
        try script.write(toFile: exe, atomically: true, encoding: .utf8)
        chmod(exe, 0o755)
        var icon = ""
        if let data = FileManager.default.contents(atPath: app + "/Contents/Info.plist"),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let iconFile = dict["CFBundleIconFile"] as? String {
            let name = iconFile.hasSuffix(".icns") ? iconFile : iconFile + ".icns"
            let src = app + "/Contents/Resources/" + name
            if Paths.exists(src) {
                try? FileManager.default.removeItem(atPath: res + "/" + name)
                try? FileManager.default.copyItem(atPath: src, toPath: res + "/" + name)
                icon = "<key>CFBundleIconFile</key><string>\(name)</string>"
            }
        }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleName</key><string>\(tool.name) (AI Barrier)</string>
        <key>CFBundleDisplayName</key><string>\(tool.name) (AI Barrier)</string>
        <key>CFBundleIdentifier</key><string>dev.ai-barrier.launcher.\(tool.id)</string>
        <key>CFBundleExecutable</key><string>launch</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleShortVersionString</key><string>0.1</string>
        <key>LSMinimumSystemVersion</key><string>13.0</string>
        \(icon)
        </dict></plist>

        """
        try plist.write(toFile: bundle + "/Contents/Info.plist", atomically: true, encoding: .utf8)
        return bundle
    }

    public static func removeLauncher(tool: ToolSpec, dir: String = launchersDir()) throws -> Bool {
        let bundle = launcherPath(for: tool, dir: dir)
        guard Paths.exists(bundle) else { return false }
        try FileManager.default.removeItem(atPath: bundle)
        return true
    }

    // MARK: launchd autostart for `ai-barrier watch`

    public static let watchAgentLabel = "dev.ai-barrier.watch"

    public static func launchAgentsDir() -> String { Paths.home + "/Library/LaunchAgents" }
    public static func launchAgentPath(dir: String = launchAgentsDir()) -> String { dir + "/\(watchAgentLabel).plist" }
    public static func watchLogPath() -> String { Paths.home + "/Library/Logs/ai-barrier/watch.log" }

    public static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// The plist for a LaunchAgent that runs `ai-barrier watch --launchd --config <configPath>`.
    ///
    /// Same shape as the captain's other login items (~/Library/LaunchAgents/com.agent1.server.plist):
    /// * RunAtLoad starts it at login; StartOnMount fires it again on every volume mount, which is
    ///   the only launchd trigger for a protected folder that lives on an external drive.
    /// * KeepAlive is a dict (`SuccessfulExit=false`), not `<true/>`: `--launchd` makes "nothing to
    ///   do" (config or folder missing, e.g. the drive is unplugged) exit 0 so the job parks until
    ///   the next login/mount, and our signal handler makes `launchctl bootout`/logout exit 0 too.
    ///   A real crash (non-zero exit) is still respawned. Plain `<true/>` would turn either case into
    ///   an endless spawn loop.
    public static func watchAgentPlist(barrier: String, configPath: String, homeOverride: String? = nil, logPath: String = watchLogPath()) -> String {
        var env = ""
        if let h = homeOverride, !h.isEmpty {
            env = "    <key>EnvironmentVariables</key>\n    <dict><key>AI_BARRIER_HOME</key><string>\(xmlEscape(h))</string></dict>\n"
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(watchAgentLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(xmlEscape(barrier))</string>
                <string>watch</string>
                <string>--launchd</string>
                <string>--config</string>
                <string>\(xmlEscape(configPath))</string>
            </array>
        \(env)    <key>RunAtLoad</key><true/>
            <key>StartOnMount</key><true/>
            <key>KeepAlive</key>
            <dict><key>SuccessfulExit</key><false/></dict>
            <key>ProcessType</key><string>Background</string>
            <key>StandardOutPath</key><string>\(xmlEscape(logPath))</string>
            <key>StandardErrorPath</key><string>\(xmlEscape(logPath))</string>
        </dict>
        </plist>

        """
    }

    /// Writes the plist. Does **not** load it — loading starts the watcher (and, in lock mode, can
    /// start chmod-ing the folder) immediately, which should be an explicit, visible step the
    /// captain takes with `launchctl`, not a side effect of installing the file.
    @discardableResult
    public static func installWatchAgent(configPath: String, barrier: String = selfPath(), dir: String = launchAgentsDir()) throws -> String {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let logPath = watchLogPath()
        try FileManager.default.createDirectory(atPath: (logPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let homeOverride = ProcessInfo.processInfo.environment["AI_BARRIER_HOME"]
        let plist = watchAgentPlist(barrier: barrier, configPath: configPath, homeOverride: homeOverride, logPath: logPath)
        let path = launchAgentPath(dir: dir)
        try plist.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// Unloads (best-effort) and deletes the plist. Returns false if nothing was installed.
    @discardableResult
    public static func removeWatchAgent(dir: String = launchAgentsDir()) throws -> Bool {
        let path = launchAgentPath(dir: dir)
        guard Paths.exists(path) else { return false }
        if isWatchAgentLoaded() { _ = try? bootoutWatchAgent() }
        try FileManager.default.removeItem(atPath: path)
        return true
    }

    @discardableResult
    public static func launchctl(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (127, "\(error)") }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, out)
    }

    /// Whether launchd knows the job (bootstrapped), and if so whether the watcher process is alive.
    /// Loaded-but-not-running means it parked (exit 0, e.g. folder missing) or was never kicked.
    public struct AgentStatus: Equatable {
        public var loaded: Bool
        public var pid: pid_t?
        public var lastExit: Int32?
    }

    /// Parses `launchctl print` output; exposed for tests.
    public static func parseAgentStatus(exitStatus: Int32, output: String) -> AgentStatus {
        guard exitStatus == 0 else { return AgentStatus(loaded: false, pid: nil, lastExit: nil) }
        var st = AgentStatus(loaded: true, pid: nil, lastExit: nil)
        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("pid = "), let v = pid_t(line.dropFirst(6).trimmingCharacters(in: .whitespaces)) { st.pid = v }
            if line.hasPrefix("last exit code = "), let v = Int32(line.dropFirst(17).trimmingCharacters(in: .whitespaces)) { st.lastExit = v }
        }
        return st
    }

    public static func watchAgentStatus(uid: uid_t = getuid()) -> AgentStatus {
        let r = launchctl(["print", "gui/\(uid)/\(watchAgentLabel)"])
        return parseAgentStatus(exitStatus: r.status, output: r.output)
    }

    public static func isWatchAgentLoaded(uid: uid_t = getuid()) -> Bool { watchAgentStatus(uid: uid).loaded }

    /// Load the plist into the user's GUI domain (starts the watcher because RunAtLoad); if it is
    /// already loaded but parked, kick it instead.
    public static func startWatchAgent(uid: uid_t = getuid(), dir: String = launchAgentsDir()) throws {
        let path = launchAgentPath(dir: dir)
        guard Paths.exists(path) else { throw BarrierError.message("no LaunchAgent at \(path); run `ai-barrier autostart install` first") }
        let r = isWatchAgentLoaded(uid: uid)
            ? launchctl(["kickstart", "gui/\(uid)/\(watchAgentLabel)"])
            : launchctl(["bootstrap", "gui/\(uid)", path])
        if r.status != 0 { throw BarrierError.message("launchctl failed (\(r.status)): \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
    }

    @discardableResult
    public static func bootoutWatchAgent(uid: uid_t = getuid()) throws -> Bool {
        launchctl(["bootout", "gui/\(uid)/\(watchAgentLabel)"]).status == 0
    }

    /// Last `n` lines of the watcher's launchd log, for `autostart status/start` to show why a job
    /// parked without making the captain open the file.
    public static func watchLogTail(_ n: Int = 5, path: String = watchLogPath()) -> [String] {
        guard let d = FileManager.default.contents(atPath: path) else { return [] }
        let lines = String(decoding: d, as: UTF8.self).split(separator: "\n").map(String.init)
        return Array(lines.suffix(n))
    }
}
