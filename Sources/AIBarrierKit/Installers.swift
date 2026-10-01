import CryptoKit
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

    public static func launchersDir(home: String = Paths.home) -> String { home + "/Applications" }
    public static func launcherPath(for tool: ToolSpec, dir: String = launchersDir()) -> String {
        dir + "/\(tool.name) (AI Barrier).app"
    }
    public static func takeoverLauncherPath(for tool: ToolSpec, dir: String = launchersDir()) -> String {
        dir + "/\(tool.name).app"
    }

    /// Written into every wrapper bundle this installer creates. A takeover wrapper lives at
    /// ~/Applications/<Tool>.app, so its helper's executable path contains the tool's own
    /// `pathPatterns`; the marker is how the matcher tells the barrier's wrapper apart from the
    /// tool itself instead of treating a barrier'd launch as the tool escaping the barrier.
    public static let launcherMarkerKey = "AIBarrierLauncher"
    public static let takeoverMarkerKey = "AIBarrierTakeover"
    public static let takeoverOriginalPathKey = "AIBarrierOriginalAppPath"
    public static let takeoverOriginalVersionKey = "AIBarrierOriginalBundleVersion"
    public static let launcherBarrierPathKey = "AIBarrierExecutablePath"
    public static let launcherToolIDKey = "AIBarrierToolID"
    public static let launcherConfigPathKey = "AIBarrierConfigPath"
    public static let launcherHomeKey = "AIBarrierHome"

    public static func launcherBundleIdentifier(toolId: String) -> String { "dev.ai-barrier.launcher.\(toolId)" }

    public static func launcherHelperPath(barrier: String) -> String {
        (barrier as NSString).deletingLastPathComponent + "/ai-barrier-launcher"
    }

    /// Creates a wrapper .app whose executable is the compiled launcher helper. Built locally so it
    /// carries no quarantine flag; Gatekeeper lets it run, and either way the wrapper copies the
    /// real app's icon so its tile looks the same before the app is up.
    ///
    /// The helper has two jobs, and it picks between them by reading `takeoverMarkerKey` out of the
    /// bundle it was started from:
    /// - `~/Applications/<Tool> (AI Barrier).app` (`takeover: false`) is the Dock launcher. It
    ///   claims no URL scheme and no document type, so it never needs to stay alive for an Apple
    ///   Event: the helper `execve`s `ai-barrier launch <id>` straight away and the exec chain keeps
    ///   one pid (wrapper → ai-barrier → sandbox-exec → the app). LaunchServices identifies that pid
    ///   by its executable, so a Dock tile pinned to this bundle resolves to the real running app.
    /// - `~/Applications/<Tool>.app` (`takeover: true`) owns the real app's name, document types and
    ///   URL schemes. Only a live NSApplication receives the GetURL Apple Event that a URL launch
    ///   delivers separately from argv, so here the helper runs an NSApplication, spawns
    ///   `ai-barrier launch <id>` as a child and exits. The app therefore comes up under a new pid;
    ///   that is the cost of servicing the roles this wrapper claims.
    @discardableResult
    public static func installLauncher(tool: ToolSpec, barrier: String = selfPath(), launcherHelper: String? = nil,
                                       dir: String = launchersDir(),
                                       configPath: String? = nil, homeOverride: String? = nil,
                                       takeover: Bool = false,
                                       recordIn stateDir: String? = Paths.stateDir) throws -> String {
        guard let app = tool.appPath else { throw BarrierError.message("\(tool.id) has no appPath; nothing to wrap") }
        let bundle = takeover ? takeoverLauncherPath(for: tool, dir: dir) : launcherPath(for: tool, dir: dir)
        let originalInfo = appInfo(app)
        let takeoverVersion: String?
        if takeover {
            guard let version = originalInfo?["CFBundleVersion"] as? String else {
                throw BarrierError.message("cannot read CFBundleVersion from \(app)")
            }
            takeoverVersion = version
        } else {
            takeoverVersion = nil
        }
        let macos = bundle + "/Contents/MacOS"
        let res = bundle + "/Contents/Resources"
        try FileManager.default.createDirectory(atPath: macos, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: res, withIntermediateDirectories: true)
        let exe = macos + "/launch"
        let helper = launcherHelper ?? launcherHelperPath(barrier: barrier)
        guard FileManager.default.isExecutableFile(atPath: helper) else {
            throw BarrierError.message("compiled launcher helper not found beside ai-barrier at \(helper)")
        }
        try? FileManager.default.removeItem(atPath: exe)
        try FileManager.default.copyItem(atPath: helper, toPath: exe)
        chmod(exe, 0o755)
        var iconName: String?
        if let iconFile = originalInfo?["CFBundleIconFile"] as? String {
            let name = iconFile.hasSuffix(".icns") ? iconFile : iconFile + ".icns"
            let src = app + "/Contents/Resources/" + name
            if Paths.exists(src) {
                try? FileManager.default.removeItem(atPath: res + "/" + name)
                try? FileManager.default.copyItem(atPath: src, toPath: res + "/" + name)
                iconName = name
            }
        }
        let displayName = takeover ? tool.name : "\(tool.name) (AI Barrier)"
        var info: [String: Any] = [
            "CFBundleName": displayName,
            "CFBundleDisplayName": displayName,
            "CFBundleIdentifier": launcherBundleIdentifier(toolId: tool.id),
            "CFBundleExecutable": "launch",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "0.1",
            "LSMinimumSystemVersion": "13.0",
            launcherMarkerKey: true,
            launcherBarrierPathKey: barrier,
            launcherToolIDKey: tool.id,
        ]
        if let configPath, !configPath.isEmpty { info[launcherConfigPathKey] = configPath }
        if let homeOverride, !homeOverride.isEmpty { info[launcherHomeKey] = homeOverride }
        if let iconName { info["CFBundleIconFile"] = iconName }
        if let takeoverVersion {
            info[takeoverMarkerKey] = true
            // Only the takeover wrapper stays alive as an application (it has to, to receive
            // GetURL), so only it needs to be kept out of the Dock and away from focus. The Dock
            // launcher execs immediately and is the tile the captain pins, so it stays an ordinary
            // app bundle whose pid LaunchServices re-identifies as the real app.
            info["LSUIElement"] = true
            info[takeoverOriginalPathKey] = app
            info[takeoverOriginalVersionKey] = takeoverVersion
            // Open With and URL launches are LaunchServices registrations too. Keeping only the
            // display name would capture Spotlight/open -a but remove the original's document and
            // URL roles from Finder. The ordinary "(AI Barrier)" Dock launcher intentionally does
            // not copy these declarations, so it does not create duplicate Open With entries.
            // The compiled helper handles argv/open-file delivery and GetURL Apple Events, so the
            // wrapper may safely own every role it copies.
            for key in ["CFBundleDocumentTypes", "CFBundleURLTypes", "UTExportedTypeDeclarations", "UTImportedTypeDeclarations"] {
                if let value = originalInfo?[key] { info[key] = value }
            }
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: URL(fileURLWithPath: bundle + "/Contents/Info.plist"), options: .atomic)
        if let stateDir { try recordLauncher(toolId: tool.id, bundlePath: bundle, stateDir: stateDir) }
        return bundle
    }

    /// Which wrapper bundles this barrier installed for a tool. A wrapper we created is a wrapper we
    /// wrote down, and that is what keeps it recognisable after an `ai-barrier` upgrade replaces the
    /// helper its executable was copied from — for the Dock launcher as much as for the takeover
    /// wrapper, since both are copies of the same helper made once at install time.
    public struct LauncherRecord: Codable, Equatable {
        public var toolId: String
        public var bundlePaths: [String]
        /// realpath(bundlePath) -> sha256 of the executable this barrier copied in at that path,
        /// refreshed every time `recordLauncher` runs. This is the proof half of wrapper identity:
        /// a claimed bundle path is only ours if its bytes still match what we last put there.
        public var digests: [String: String]

        public init(toolId: String, bundlePaths: [String], digests: [String: String] = [:]) {
            self.toolId = toolId
            self.bundlePaths = bundlePaths
            self.digests = digests
        }
    }

    static func sha256Hex(ofFile path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func launcherRecordDir(stateDir: String = Paths.stateDir) -> String { stateDir + "/launchers" }
    public static func launcherRecordPath(toolId: String, stateDir: String = Paths.stateDir) -> String {
        launcherRecordDir(stateDir: stateDir) + "/\(toolId).json"
    }

    public static func launcherRecord(toolId: String, stateDir: String = Paths.stateDir) -> LauncherRecord? {
        guard let data = FileManager.default.contents(atPath: launcherRecordPath(toolId: toolId, stateDir: stateDir)) else { return nil }
        return try? JSONDecoder().decode(LauncherRecord.self, from: data)
    }

    /// Independent processes install and remove launchers, so the per-tool record is read-modify
    /// written under the same file lock the rest of the shared state uses.
    ///
    /// The digest is refreshed on every call, even for a bundle path already on record: a reinstall
    /// copies a new executable into the same path, and identity verification must trust the bytes
    /// actually installed there now, not whatever was there the first time this path was recorded.
    public static func recordLauncher(toolId: String, bundlePath: String, stateDir: String = Paths.stateDir) throws {
        let path = launcherRecordPath(toolId: toolId, stateDir: stateDir)
        try FileManager.default.createDirectory(atPath: launcherRecordDir(stateDir: stateDir), withIntermediateDirectories: true)
        try StateLock.withFileLock(path) {
            var record = launcherRecord(toolId: toolId, stateDir: stateDir) ?? LauncherRecord(toolId: toolId, bundlePaths: [])
            let real = Paths.realpath(bundlePath)
            if !record.bundlePaths.contains(where: { Paths.realpath($0) == real }) {
                record.bundlePaths.append(bundlePath)
            }
            if let digest = sha256Hex(ofFile: bundlePath + "/Contents/MacOS/launch") {
                record.digests[real] = digest
            }
            let data = try JSONEncoder().encode(record)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    public static func forgetLauncher(toolId: String, bundlePath: String, stateDir: String = Paths.stateDir) {
        let path = launcherRecordPath(toolId: toolId, stateDir: stateDir)
        guard Paths.exists(path) else { return }
        try? StateLock.withFileLock(path) {
            guard var record = launcherRecord(toolId: toolId, stateDir: stateDir) else { return }
            let real = Paths.realpath(bundlePath)
            record.bundlePaths.removeAll { Paths.realpath($0) == real }
            record.digests.removeValue(forKey: real)
            if record.bundlePaths.isEmpty {
                try? FileManager.default.removeItem(atPath: path)
                return
            }
            let data = try JSONEncoder().encode(record)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    /// Takeover is two-sided: a wrapper on disk *and* the original unregistered. The wrapper alone
    /// cannot record the second half, because losing the wrapper is exactly the case that needs
    /// repair, so each installed takeover also leaves a record in the state dir. Without a record
    /// there is no evidence a takeover ever happened and `restore` must not touch registrations.
    public struct TakeoverRecord: Codable, Equatable {
        public var toolId: String
        public var name: String
        public var originalPath: String
        public var wrapperPath: String

        public init(toolId: String, name: String, originalPath: String, wrapperPath: String) {
            self.toolId = toolId
            self.name = name
            self.originalPath = originalPath
            self.wrapperPath = wrapperPath
        }
    }

    public static func takeoverRecordDir(stateDir: String = Paths.stateDir) -> String { stateDir + "/takeovers" }
    public static func takeoverRecordPath(toolId: String, stateDir: String = Paths.stateDir) -> String {
        takeoverRecordDir(stateDir: stateDir) + "/\(toolId).json"
    }

    public static func takeoverRecord(toolId: String, stateDir: String = Paths.stateDir) -> TakeoverRecord? {
        guard let data = FileManager.default.contents(atPath: takeoverRecordPath(toolId: toolId, stateDir: stateDir)) else { return nil }
        return try? JSONDecoder().decode(TakeoverRecord.self, from: data)
    }

    static func writeTakeoverRecord(_ record: TakeoverRecord, stateDir: String) throws {
        try FileManager.default.createDirectory(atPath: takeoverRecordDir(stateDir: stateDir), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(record)
        try data.write(to: URL(fileURLWithPath: takeoverRecordPath(toolId: record.toolId, stateDir: stateDir)), options: .atomic)
    }

    static func removeTakeoverRecord(toolId: String, stateDir: String) {
        try? FileManager.default.removeItem(atPath: takeoverRecordPath(toolId: toolId, stateDir: stateDir))
    }

    /// Replace name-based LaunchServices resolution with an AI Barrier wrapper while leaving the
    /// original bundle at `tool.appPath`, which is what the wrapper eventually launches.
    @discardableResult
    public static func installTakeover(tool: ToolSpec, barrier: String = selfPath(), launcherHelper: String? = nil,
                                       dir: String = launchersDir(),
                                       configPath: String? = nil, homeOverride: String? = nil,
                                       stateDir: String = Paths.stateDir,
                                       runner: LaunchServices.Runner = LaunchServices.run) throws -> String {
        guard let original = tool.appPath, Paths.isDirectory(original) else {
            throw BarrierError.message("\(tool.name) has no app at \(tool.appPath ?? "?")")
        }
        let wrapper = takeoverLauncherPath(for: tool, dir: dir)
        guard Paths.realpath(wrapper) != Paths.realpath(original) else {
            throw BarrierError.message("refusing takeover: wrapper path would overwrite the original app at \(original)")
        }
        if Paths.exists(wrapper), !isTakeover(tool: tool, dir: dir) {
            throw BarrierError.message("refusing to overwrite unrelated app at \(wrapper)")
        }
        let hadEarlierTakeover = isTakeover(tool: tool, dir: dir)
        let stageDir = dir + "/.ai-barrier-takeover-stage-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: stageDir) }
        // The staged bundle is not where it will live, so it is recorded only once it is in place.
        let staged = try installLauncher(tool: tool, barrier: barrier, launcherHelper: launcherHelper,
                                         dir: stageDir, configPath: configPath,
                                         homeOverride: homeOverride, takeover: true, recordIn: nil)
        let record = TakeoverRecord(toolId: tool.id, name: tool.name, originalPath: original, wrapperPath: wrapper)
        // Did *this* call unregister the original? Only then is there anything to recover, and only
        // then may a record be written: `restore` treats a record as proof that a live app's
        // registration is ours to touch, so inventing one would let it mutate an untouched app.
        var originalUnregistered = false
        let backup = dir + "/.\(tool.id)-ai-barrier-reinstall-\(UUID().uuidString).app"
        var previousMoved = false
        var stagedInstalled = false
        do {
            try LaunchServices.require(["-u", original], runner: runner)
            originalUnregistered = true
            if hadEarlierTakeover {
                try FileManager.default.moveItem(atPath: wrapper, toPath: backup)
                previousMoved = true
            }
            try FileManager.default.moveItem(atPath: staged, toPath: wrapper)
            stagedInstalled = true
            try LaunchServices.require(["-f", wrapper], runner: runner)
            try writeTakeoverRecord(record, stateDir: stateDir)
            try recordLauncher(toolId: tool.id, bundlePath: wrapper, stateDir: stateDir)
            if previousMoved { try FileManager.default.removeItem(atPath: backup) }
        } catch {
            if hadEarlierTakeover {
                if stagedInstalled {
                    _ = runner(["-u", wrapper])
                    try? FileManager.default.removeItem(atPath: wrapper)
                }
                if previousMoved { try? FileManager.default.moveItem(atPath: backup, toPath: wrapper) }
                guard previousMoved else { throw error }
                let rollback = runner(["-f", wrapper])
                guard rollback.status == 0 else {
                    let detail = rollback.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw BarrierError.message("\(error); reinstall rollback also failed: the previous takeover remains at \(wrapper) "
                        + "with its record intact, but lsregister -f exited \(rollback.status)\(detail.isEmpty ? "" : ": \(detail)")")
                }
                throw error
            }
            // Same ordering restore relies on: unregister and remove the same-name wrapper *before*
            // re-registering the original, so the deletion cannot race LaunchServices' filesystem
            // observation and invalidate the name lookup we just handed back.
            _ = runner(["-u", wrapper])
            try? FileManager.default.removeItem(atPath: wrapper)
            guard originalUnregistered else { throw error }
            let rollback = runner(["-f", original])
            guard rollback.status == 0 else {
                // The name is now unresolvable. A record is the only thing `restore` can recover
                // from, so leave one behind and say what has to happen next.
                var recorded = true
                do { try writeTakeoverRecord(record, stateDir: stateDir) } catch { recorded = false }
                let detail = rollback.output.trimmingCharacters(in: .whitespacesAndNewlines)
                let next = recorded
                    ? "\(tool.name) will not open by name until `ai-barrier launcher restore \(tool.id)` succeeds"
                    : "no recovery record could be written under \(stateDir) either, so re-register it by hand: "
                        + "lsregister -f '\(original)'"
                throw BarrierError.message("\(error); rolling back also failed: \(original) is still unregistered "
                    + "(lsregister -f exited \(rollback.status)\(detail.isEmpty ? "" : ": \(detail)")). " + next)
            }
            removeTakeoverRecord(toolId: tool.id, stateDir: stateDir)
            throw error
        }
        return wrapper
    }

    public enum RestoreOutcome: Equatable {
        /// The wrapper was removed and the original re-registered.
        case restored
        /// The wrapper was gone but a takeover record proves we unregistered the original, so the
        /// original was force-registered to bring the display name back.
        case recovered
        /// No takeover was ever installed for this tool; no registration was touched.
        case none
    }

    /// Undo a takeover. The wrapper remains installed and is re-registered if restoring the
    /// original fails, so a transient LaunchServices error never leaves the display name dead.
    @discardableResult
    public static func restoreTakeover(tool: ToolSpec, dir: String = launchersDir(),
                                       stateDir: String = Paths.stateDir,
                                       runner: LaunchServices.Runner = LaunchServices.run) throws -> RestoreOutcome {
        guard let original = tool.appPath else { throw BarrierError.message("\(tool.id) has no appPath") }
        let wrapper = takeoverLauncherPath(for: tool, dir: dir)
        guard Paths.exists(wrapper) else {
            // Only a record proves this tool's original was ever unregistered. A bare `launcher
            // restore` on a Mac that never ran `--takeover` must not touch any registration.
            guard let record = takeoverRecord(toolId: tool.id, stateDir: stateDir),
                  Paths.realpath(record.originalPath) == Paths.realpath(original),
                  Paths.isDirectory(original) else { return .none }
            try LaunchServices.require(["-f", original], runner: runner)
            removeTakeoverRecord(toolId: tool.id, stateDir: stateDir)
            return .recovered
        }
        guard isTakeover(tool: tool, dir: dir) else { throw BarrierError.message("refusing to remove unrelated app at \(wrapper)") }
        try LaunchServices.require(["-u", wrapper], runner: runner)
        let backup = dir + "/.\(tool.id)-ai-barrier-restore-\(UUID().uuidString).app"
        do {
            // Remove the same-name path before registering the original. Deleting it afterwards
            // can race LaunchServices' filesystem observation and invalidate the new name lookup.
            try FileManager.default.moveItem(atPath: wrapper, toPath: backup)
            try LaunchServices.require(["-f", original], runner: runner)
        } catch {
            if Paths.exists(backup) { try? FileManager.default.moveItem(atPath: backup, toPath: wrapper) }
            _ = runner(["-f", wrapper])
            throw error
        }
        try FileManager.default.removeItem(atPath: backup)
        removeTakeoverRecord(toolId: tool.id, stateDir: stateDir)
        forgetLauncher(toolId: tool.id, bundlePath: wrapper, stateDir: stateDir)
        return .restored
    }

    /// Restore a batch of tools. One tool that refuses (an unrelated app parked at its wrapper
    /// path) or whose registration call fails must not stop the tools after it: `restore` is the
    /// documented undo, and a half-applied undo leaves the rest of the catalog still hijacking
    /// Spotlight. Every tool is attempted and every failure comes back to the caller.
    public static func restoreTakeovers(tools: [ToolSpec], dir: String = launchersDir(),
                                        stateDir: String = Paths.stateDir,
                                        runner: LaunchServices.Runner = LaunchServices.run)
        -> (outcomes: [(tool: ToolSpec, outcome: RestoreOutcome)], failures: [TakeoverFailure]) {
        var outcomes: [(tool: ToolSpec, outcome: RestoreOutcome)] = []
        var failures: [TakeoverFailure] = []
        for tool in tools {
            do {
                outcomes.append((tool, try restoreTakeover(tool: tool, dir: dir, stateDir: stateDir, runner: runner)))
            } catch {
                failures.append(TakeoverFailure(toolId: tool.id, name: tool.name, message: "\(error)"))
            }
        }
        return (outcomes, failures)
    }

    public static func isTakeover(tool: ToolSpec, dir: String = launchersDir()) -> Bool {
        let wrapper = takeoverLauncherPath(for: tool, dir: dir)
        guard let info = appInfo(wrapper), info[takeoverMarkerKey] as? Bool == true,
              let original = info[takeoverOriginalPathKey] as? String,
              let expected = tool.appPath else { return false }
        return Paths.realpath(original) == Paths.realpath(expected)
    }

    /// The `.app` bundle an executable at `<bundle>.app/Contents/MacOS/<name>` belongs to.
    public static func enclosingAppBundle(ofExecutable executable: String) -> String? {
        let marker = "/Contents/MacOS/"
        guard let range = executable.range(of: marker, options: .backwards) else { return nil }
        let bundle = String(executable[executable.startIndex..<range.lowerBound])
        return bundle.hasSuffix(".app") ? bundle : nil
    }

    /// What a bundle claiming to be one of ours actually is.
    public enum LauncherIdentity: Equatable {
        /// Not a wrapper bundle at all — an ordinary app (`~/Applications` is a normal place to
        /// install Zed or Windsurf, and those bundles sit at exactly the takeover wrapper's path).
        case foreign
        /// A wrapper this barrier created, proven so.
        case verified
        /// Carries our plist keys but cannot be proven ours. Never trusted, always reported.
        case unverified
    }

    /// Whether the executable at `path` belongs to a wrapper bundle *this* barrier created.
    ///
    /// Claiming to be ours is only the plist half: the marker keys, the `AIBarrierToolID` and the
    /// matching `dev.ai-barrier.launcher.<tool>` bundle identifier, all of which anyone can copy.
    /// Proof requires BOTH halves, never either alone:
    ///
    /// - one of our own install records in the state dir names this exact bundle path. We wrote
    ///   every wrapper down when we installed it — the Dock launcher as well as the takeover
    ///   wrapper; and
    /// - the executable's bytes match what that record proves we put there: either the helper this
    ///   `ai-barrier` would install right now (the common case — nothing has changed since
    ///   install), or the digest the record captured when it was installed (the upgrade case —
    ///   `ai-barrier` moved on and Homebrew may even have moved the old helper out from under it,
    ///   but this wrapper's bytes have not changed).
    ///
    /// A record naming this path is not proof by itself: an attacker needs no forgery, only write
    /// access to a path our own record advertises, and could overwrite the executable in place to
    /// escape monitoring while leaving the record untouched. Matching bytes with no record is
    /// equally insufficient — a bare copy of the real helper parked at an unrecorded path must not
    /// verify either. Only both together are proof.
    ///
    /// Neither half may be a path relative to `Paths.home`: the root daemon's home is `/var/root`
    /// while it scans the captain's processes, so `stateDir` is passed in for that case.
    public static func launcherIdentity(ofExecutable path: String,
                                        helper: String? = nil,
                                        stateDir: String = Paths.stateDir) -> LauncherIdentity {
        guard let bundle = enclosingAppBundle(ofExecutable: path), let info = appInfo(bundle) else { return .foreign }
        guard info[launcherMarkerKey] as? Bool == true || info[takeoverMarkerKey] as? Bool == true,
              let toolId = info[launcherToolIDKey] as? String,
              info["CFBundleIdentifier"] as? String == launcherBundleIdentifier(toolId: toolId),
              info[launcherBarrierPathKey] is String else { return .foreign }
        let real = Paths.realpath(bundle)
        guard let record = launcherRecord(toolId: toolId, stateDir: stateDir),
              record.bundlePaths.contains(where: { Paths.realpath($0) == real }) else { return .unverified }
        if filesHaveIdenticalContents(path, helper ?? launcherHelperPath(barrier: selfPath())) { return .verified }
        if let recordedDigest = record.digests[real], let currentDigest = sha256Hex(ofFile: path),
           recordedDigest == currentDigest { return .verified }
        return .unverified
    }

    /// A marker every build of `ai-barrier-launcher` carries, printed by `ai-barrier-launcher
    /// --identity`. Diagnostics only: a string in a file proves nothing about what that file is, so
    /// nothing in the matcher or doctor decides anything from it.
    public static let launcherHelperMarker = "ai-barrier-launcher-helper:dev.ai-barrier.launcher:1"

    public static let launcherIdentityFlag = "--identity"

    public static func filesHaveIdenticalContents(_ a: String, _ b: String) -> Bool {
        let fm = FileManager.default
        guard let sizeA = (try? fm.attributesOfItem(atPath: a))?[.size] as? NSNumber,
              let sizeB = (try? fm.attributesOfItem(atPath: b))?[.size] as? NSNumber,
              sizeA == sizeB,
              let dataA = try? Data(contentsOf: URL(fileURLWithPath: a), options: .mappedIfSafe),
              let dataB = try? Data(contentsOf: URL(fileURLWithPath: b), options: .mappedIfSafe) else { return false }
        return dataA == dataB
    }

    /// An unverifiable bundle is *not* excluded from matching. Only a proven wrapper is, so a copy
    /// of the tool wearing our plist keys stays monitored; `Doctor` reports the unverified case.
    public static func isBarrierLauncherExecutable(_ path: String, helper: String? = nil,
                                                   stateDir: String = Paths.stateDir) -> Bool {
        launcherIdentity(ofExecutable: path, helper: helper, stateDir: stateDir) == .verified
    }

    public static func isBarrierLauncherProcess(_ p: ProcessRecord) -> Bool {
        isBarrierLauncherExecutable(p.path)
    }

    public static func appBundleVersion(_ app: String) -> String? {
        appInfo(app)?["CFBundleVersion"] as? String
    }

    public struct TakeoverRepair: Equatable {
        public var toolId: String
        public var name: String
        public var oldVersion: String
        public var newVersion: String

        public init(toolId: String, name: String, oldVersion: String, newVersion: String) {
            self.toolId = toolId
            self.name = name
            self.oldVersion = oldVersion
            self.newVersion = newVersion
        }
    }

    public struct TakeoverFailure: Equatable {
        public var toolId: String
        public var name: String
        public var message: String

        public init(toolId: String, name: String, message: String) {
            self.toolId = toolId
            self.name = name
            self.message = message
        }
    }

    public struct TakeoverReconciliation: Equatable {
        public var repairs: [TakeoverRepair]
        public var failures: [TakeoverFailure]
        /// Set when this process cannot repair the captain's registrations at all; nothing was
        /// attempted and nothing was recorded as repaired.
        public var unsupported: String?

        public init(repairs: [TakeoverRepair] = [], failures: [TakeoverFailure] = [], unsupported: String? = nil) {
            self.repairs = repairs
            self.failures = failures
            self.unsupported = unsupported
        }

        public var isEmpty: Bool { repairs.isEmpty && failures.isEmpty && unsupported == nil }
    }

    /// The LaunchServices registration database is per user. `lsregister` run by the root daemon
    /// changes root's database, not the captain's, so `watch --system` cannot reassert a takeover
    /// after an app update: it would leave Spotlight and `open -a` exactly as they were while
    /// recording the repair as done. Root mode therefore skips reconciliation and says so.
    public static let systemModeReconcileLimitation =
        "LaunchServices registrations are per user, so the root watcher cannot reassert the captain's takeovers; run `ai-barrier launcher install --takeover` as the captain after an app update"

    /// Reassert installed takeovers after the original app bundle changes version. App updaters
    /// and later LaunchServices discovery can make the original a candidate again; the recorded
    /// version makes this repair event-driven without churning the registration database per tick.
    ///
    /// Failures are per tool, never thrown: one tool whose registration keeps failing must not
    /// starve the tools after it in the catalog. A failed tool keeps its recorded version, so the
    /// next tick retries it.
    public static func reconcileTakeovers(config: Config, dir: String = launchersDir(),
                                          isRoot: Bool = Paths.isRoot,
                                          runner: LaunchServices.Runner = LaunchServices.run) -> TakeoverReconciliation {
        guard !isRoot else { return TakeoverReconciliation(unsupported: systemModeReconcileLimitation) }
        var result = TakeoverReconciliation()
        for tool in config.tools where tool.appPath != nil && isTakeover(tool: tool, dir: dir) {
            let wrapper = takeoverLauncherPath(for: tool, dir: dir)
            guard let original = tool.appPath,
                  let current = appBundleVersion(original),
                  var info = appInfo(wrapper),
                  let recorded = info[takeoverOriginalVersionKey] as? String,
                  current != recorded else { continue }
            do {
                do {
                    try LaunchServices.require(["-u", original], runner: runner)
                    try LaunchServices.require(["-f", wrapper], runner: runner)
                } catch {
                    _ = runner(["-f", original])
                    throw error
                }
                // Persist only after the wrapper is registered. If this write fails, the next watcher
                // tick safely repeats the idempotent repair rather than forgetting unfinished work.
                info[takeoverOriginalVersionKey] = current
                let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                try data.write(to: URL(fileURLWithPath: wrapper + "/Contents/Info.plist"), options: .atomic)
                result.repairs.append(TakeoverRepair(toolId: tool.id, name: tool.name, oldVersion: recorded, newVersion: current))
            } catch {
                result.failures.append(TakeoverFailure(toolId: tool.id, name: tool.name, message: "\(error)"))
            }
        }
        return result
    }

    static func appInfo(_ app: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: app + "/Contents/Info.plist") else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    public static func removeLauncher(tool: ToolSpec, dir: String = launchersDir(),
                                      stateDir: String = Paths.stateDir) throws -> Bool {
        let bundle = launcherPath(for: tool, dir: dir)
        guard Paths.exists(bundle) else { return false }
        try FileManager.default.removeItem(atPath: bundle)
        forgetLauncher(toolId: tool.id, bundlePath: bundle, stateDir: stateDir)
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

    // MARK: launchd vault agent (M8.5)

    /// The plist for the per-user vault agent: `ai-barrier vault agent run --launchd`. Same
    /// launchd shape as the watcher (RunAtLoad, KeepAlive only on a crash, Background) but no
    /// StartOnMount and no `--config`: the agent needs only the state dir, which it is told about
    /// through `AI_BARRIER_HOME` exactly when the installing shell had one (a scratch install),
    /// together with the config and file-keychain overrides the same shell had — never otherwise.
    public static func vaultAgentPlist(layout: SystemLayout, barrier: String, home: String,
                                       environment: [String: String] = Installers.vaultAgentEnvironment()) -> String {
        var env = ""
        if !environment.isEmpty {
            env = "    <key>EnvironmentVariables</key>\n    <dict>" + environment.keys.sorted().map { "<key>\($0)</key><string>\(xmlEscape(environment[$0]!))</string>" }.joined() + "</dict>\n"
        }
        let log = xmlEscape(layout.vaultAgentLogPath(home: home))
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(layout.vaultAgentLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(xmlEscape(barrier))</string>
                <string>vault</string>
                <string>agent</string>
                <string>run</string>
                <string>--launchd</string>
            </array>
        \(env)    <key>RunAtLoad</key><true/>
            <key>KeepAlive</key>
            <dict><key>SuccessfulExit</key><false/></dict>
            <key>ProcessType</key><string>Background</string>
            <key>StandardOutPath</key><string>\(log)</string>
            <key>StandardErrorPath</key><string>\(log)</string>
        </dict>
        </plist>

        """
    }

    /// The overrides worth carrying into the agent's environment, when set: the state dir and
    /// the file keychain of a scratch run, and the config whose catalog names the offenders the
    /// agent seals open items against (the watcher bakes the same path in as `--config`). The
    /// file keychain exists only in debug builds, so a release binary neither knows nor carries it.
    public static func vaultAgentEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var out: [String: String] = [:]
        #if DEBUG
        let keys = ["AI_BARRIER_HOME", "AI_BARRIER_CONFIG", "AI_BARRIER_VAULT_KEYCHAIN_FILE"]
        #else
        let keys = ["AI_BARRIER_HOME", "AI_BARRIER_CONFIG"]
        #endif
        for key in keys {
            if let v = env[key], !v.isEmpty { out[key] = v }
        }
        return out
    }

    /// Write the plist (idempotent: an existing one is rewritten). Loading is `startVaultAgent`.
    @discardableResult
    public static func installVaultAgent(layout: SystemLayout = .current, home: String = Paths.home, barrier: String = selfPath()) throws -> String {
        let path = layout.vaultAgentPlistPath(home: home)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: (layout.vaultAgentLogPath(home: home) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try vaultAgentPlist(layout: layout, barrier: barrier, home: home).write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// Unload (best-effort) and delete. False when nothing was installed — the second `remove` is
    /// not an error.
    @discardableResult
    public static func removeVaultAgent(layout: SystemLayout = .current, home: String = Paths.home, uid: uid_t = getuid()) throws -> Bool {
        let path = layout.vaultAgentPlistPath(home: home)
        guard Paths.exists(path) else { return false }
        if vaultAgentStatus(layout: layout, uid: uid).loaded { _ = launchctl(["bootout", "gui/\(uid)/\(layout.vaultAgentLabel)"]) }
        try FileManager.default.removeItem(atPath: path)
        return true
    }

    public static func vaultAgentStatus(layout: SystemLayout = .current, uid: uid_t = getuid()) -> AgentStatus {
        let r = launchctl(["print", "gui/\(uid)/\(layout.vaultAgentLabel)"])
        return parseAgentStatus(exitStatus: r.status, output: r.output)
    }

    /// Bootstrap the plist, or make launchd re-read it when it is already loaded (a changed
    /// binary path or environment takes effect only after a bootout).
    public static func reloadVaultAgent(layout: SystemLayout, uid: uid_t, plist: String) -> (status: Int32, output: String) {
        if vaultAgentStatus(layout: layout, uid: uid).loaded { _ = launchctl(["bootout", "gui/\(uid)/\(layout.vaultAgentLabel)"]) }
        return launchctl(["bootstrap", "gui/\(uid)", plist])
    }

    /// Load the plist into the user's GUI domain; already loaded means reload so a rewritten
    /// plist takes effect.
    public static func startVaultAgent(layout: SystemLayout = .current, home: String = Paths.home, uid: uid_t = getuid()) throws {
        let path = layout.vaultAgentPlistPath(home: home)
        guard Paths.exists(path) else { throw BarrierError.message("no vault agent at \(path); run `ai-barrier vault agent install` first") }
        let r = reloadVaultAgent(layout: layout, uid: uid, plist: path)
        if r.status != 0 { throw BarrierError.message("launchctl failed (\(r.status)): \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
    }

    @discardableResult
    public static func bootoutVaultAgent(layout: SystemLayout = .current, uid: uid_t = getuid()) -> Bool {
        launchctl(["bootout", "gui/\(uid)/\(layout.vaultAgentLabel)"]).status == 0
    }
}
