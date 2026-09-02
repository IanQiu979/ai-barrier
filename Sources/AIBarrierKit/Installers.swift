import Foundation

/// PATH shims (`claude`, `cursor`, ...) that re-enter the barrier, and wrapper .app bundles that
/// give Dock/Spotlight a way to start a GUI tool inside the sandbox.
public enum Installers {
    public static func selfPath() -> String {
        let p = CommandLine.arguments[0]
        if p.contains("/") { return Paths.realpath((p as NSString).standardizingPath.hasPrefix("/") ? p : FileManager.default.currentDirectoryPath + "/" + p) }
        return Paths.which(p).map(Paths.realpath) ?? p
    }

    // MARK: shims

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
        for t in config.tools where t.mode != .off {
            for cmd in t.shims {
                let path = dir + "/" + cmd
                try shimScript(tool: t, command: cmd, barrier: barrier).write(toFile: path, atomically: true, encoding: .utf8)
                chmod(path, 0o755)
                made.append(path)
            }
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

    public static func launcherPath(for tool: ToolSpec) -> String {
        Paths.home + "/Applications/\(tool.name) (AI Barrier).app"
    }

    /// Creates ~/Applications/<Tool> (AI Barrier).app whose executable just execs `ai-barrier launch <id>`.
    /// Built locally so it carries no quarantine flag; Gatekeeper lets it run.
    @discardableResult
    public static func installLauncher(tool: ToolSpec, barrier: String = selfPath()) throws -> String {
        guard let app = tool.appPath else { throw BarrierError.message("\(tool.id) has no appPath; nothing to wrap") }
        let bundle = launcherPath(for: tool)
        let macos = bundle + "/Contents/MacOS"
        let res = bundle + "/Contents/Resources"
        try FileManager.default.createDirectory(atPath: macos, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: res, withIntermediateDirectories: true)
        let exe = macos + "/launch"
        let script = """
        #!/bin/sh
        exec "\(barrier)" launch \(tool.id)

        """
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

    public static func removeLauncher(tool: ToolSpec) throws -> Bool {
        let bundle = launcherPath(for: tool)
        guard Paths.exists(bundle) else { return false }
        try FileManager.default.removeItem(atPath: bundle)
        return true
    }
}
