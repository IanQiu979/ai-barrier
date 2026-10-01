import Foundation

/// Where `ai-barrier install --system` puts things. Every parent directory is root-owned and not
/// admin-writable (`/Library/Application Support` and `/Library/Logs` are group-admin writable,
/// so a same-user process could rename our subdirectory out from under launchd; these cannot):
///
///     /Library/LaunchDaemons/dev.ai-barrier.watch.plist   the daemon (root, 644)
///     /Library/PrivilegedHelperTools/ai-barrier           the binary the daemon and shims run (root, 755)
///     /etc/ai-barrier/config.json                          the config the daemon reads (root, 644)
///     /var/db/ai-barrier/{lock.json,events.log}            lock state and the event log (root; 644 files)
///     /var/log/ai-barrier/watch.log                        launchd stdout/stderr of the daemon
///     ~/Library/LaunchAgents/dev.ai-barrier.notify.plist   per-user helper that posts the daemon's banners
///
/// In debug builds only, `AI_BARRIER_SYSTEM_ROOT` (or `--system-root`) prefixes all of it and
/// suffixes the launchd labels, so the acceptance script can install a throwaway daemon under a
/// scratch directory and remove it without ever touching the real locations. That is a test
/// harness, not a hardened layout: the scratch parents are user-owned. A release binary does not
/// know the variable or the flag (`scripts/check-proof-hooks.sh`, FINDINGS §21.2).
public struct SystemLayout: Equatable {
    public var root: String
    public var labelSuffix: String

    public init(root: String = "", labelSuffix: String = "") {
        self.root = root.hasSuffix("/") ? String(root.dropLast()) : root
        self.labelSuffix = labelSuffix
    }

    #if DEBUG
    public static let harnessSuffix = ".harness"

    /// The real layout, or the harness one when `AI_BARRIER_SYSTEM_ROOT` is set.
    public static var current: SystemLayout {
        if let r = ProcessInfo.processInfo.environment["AI_BARRIER_SYSTEM_ROOT"], !r.isEmpty { return harness(root: r) }
        return SystemLayout()
    }
    public static func harness(root: String) -> SystemLayout { SystemLayout(root: Paths.expand(root), labelSuffix: harnessSuffix) }
    #else
    /// The real layout: a release build has no harness root.
    public static var current: SystemLayout { SystemLayout() }
    #endif
    public var isHarness: Bool { !root.isEmpty }

    public var daemonLabel: String { "dev.ai-barrier.watch" + labelSuffix }
    public var notifyLabel: String { "dev.ai-barrier.notify" + labelSuffix }
    /// M8.5: the per-user vault agent. Same label under a user-only install and a root install
    /// (it is the captain's job either way); the harness suffix keeps a scratch one apart.
    public var vaultAgentLabel: String { "dev.ai-barrier.vault" + labelSuffix }
    public var daemonPlistPath: String { root + "/Library/LaunchDaemons/\(daemonLabel).plist" }
    public var helperDir: String { root + "/Library/PrivilegedHelperTools" }
    public var binaryPath: String { helperDir + "/ai-barrier" }
    public var configDir: String { root + "/etc/ai-barrier" }
    public var configPath: String { configDir + "/config.json" }
    public var stateDir: String { root + "/var/db/ai-barrier" }
    public var lockStatePath: String { stateDir + "/lock.json" }
    public var eventLogPath: String { stateDir + "/events.log" }
    public var logDir: String { root + "/var/log/ai-barrier" }
    public var watchLogPath: String { logDir + "/watch.log" }
    /// The notify agent is per user; under the harness it lives beside the rest of the scratch tree.
    public func notifyPlistPath(home: String) -> String {
        (isHarness ? root + "/LaunchAgents" : home + "/Library/LaunchAgents") + "/\(notifyLabel).plist"
    }
    public func notifyLogPath(home: String) -> String {
        (isHarness ? root + "/Logs" : home + "/Library/Logs/ai-barrier") + "/notify.log"
    }
    public func vaultAgentPlistPath(home: String) -> String {
        (isHarness ? root + "/LaunchAgents" : home + "/Library/LaunchAgents") + "/\(vaultAgentLabel).plist"
    }
    public func vaultAgentLogPath(home: String) -> String {
        (isHarness ? root + "/Logs" : home + "/Library/Logs/ai-barrier") + "/vault-agent.log"
    }
    /// True once the daemon plist exists: the user-side commands then describe the system install.
    public var isInstalled: Bool { Paths.exists(daemonPlistPath) }
}

/// The captain: the login user the daemon protects a folder for and whose session gets banners.
public struct Account: Equatable {
    public var name: String
    public var uid: uid_t
    public var gid: gid_t
    public var home: String

    public init(name: String, uid: uid_t, gid: gid_t, home: String) { self.name = name; self.uid = uid; self.gid = gid; self.home = home }

    public static func lookup(name: String) -> Account? {
        guard let pw = getpwnam(name) else { return nil }
        return Account(name: name, uid: pw.pointee.pw_uid, gid: pw.pointee.pw_gid, home: String(cString: pw.pointee.pw_dir))
    }
    public static func lookup(uid: uid_t) -> Account? {
        guard let pw = getpwuid(uid) else { return nil }
        return Account(name: String(cString: pw.pointee.pw_name), uid: pw.pointee.pw_uid, gid: pw.pointee.pw_gid, home: String(cString: pw.pointee.pw_dir))
    }
    /// Under `sudo`, the user who typed it; otherwise the current user.
    public static func invoking() -> Account? {
        let env = ProcessInfo.processInfo.environment
        if let u = env["SUDO_USER"], let a = lookup(name: u), a.uid != 0 { return a }
        return lookup(uid: getuid())
    }
}

public enum SystemInstall {
    // MARK: plists

    /// LaunchDaemon: same job shape as the user LaunchAgent (RunAtLoad, StartOnMount, KeepAlive only
    /// on a crash) but in the system domain, running the root-owned binary as root with
    /// `--system`. The state dir is passed through `AI_BARRIER_HOME`, exactly like a scratch
    /// install, because root's `~/.ai-barrier` would be `/var/root/.ai-barrier`.
    /// `captain` is the login user the daemon protects. It is passed through as `--user` so the
    /// root watcher can resolve login-user-owned artefacts (the browser hash manifest Chrome's
    /// native messaging host reads) instead of writing them under its own `AI_BARRIER_HOME`.
    public static func daemonPlist(layout: SystemLayout, captain: String? = nil) -> String {
        let captainArguments = captain.map { "\n            <string>--user</string>\n            <string>\(Installers.xmlEscape($0))</string>" } ?? ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(layout.daemonLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(Installers.xmlEscape(layout.binaryPath))</string>
                <string>watch</string>
                <string>--launchd</string>
                <string>--system</string>
                <string>--config</string>
                <string>\(Installers.xmlEscape(layout.configPath))</string>\(captainArguments)
            </array>
            <key>EnvironmentVariables</key>
            <dict><key>AI_BARRIER_HOME</key><string>\(Installers.xmlEscape(layout.stateDir))</string></dict>
            <key>UserName</key><string>root</string>
            <key>RunAtLoad</key><true/>
            <key>StartOnMount</key><true/>
            <key>KeepAlive</key>
            <dict><key>SuccessfulExit</key><false/></dict>
            <key>ProcessType</key><string>Background</string>
            <key>StandardOutPath</key><string>\(Installers.xmlEscape(layout.watchLogPath))</string>
            <key>StandardErrorPath</key><string>\(Installers.xmlEscape(layout.watchLogPath))</string>
        </dict>
        </plist>

        """
    }

    /// Per-user LaunchAgent that tails the daemon's event log and posts the banners it records.
    public static func notifyPlist(layout: SystemLayout, home: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(layout.notifyLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(Installers.xmlEscape(layout.binaryPath))</string>
                <string>notify-agent</string>
                <string>--log</string>
                <string>\(Installers.xmlEscape(layout.eventLogPath))</string>
            </array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key>
            <dict><key>SuccessfulExit</key><false/></dict>
            <key>ProcessType</key><string>Background</string>
            <key>StandardOutPath</key><string>\(Installers.xmlEscape(layout.notifyLogPath(home: home)))</string>
            <key>StandardErrorPath</key><string>\(Installers.xmlEscape(layout.notifyLogPath(home: home)))</string>
        </dict>
        </plist>

        """
    }

    // MARK: file steps (root)

    public struct Report {
        public var lines: [String] = []
        /// Things the caller must act on. Recorded instead of thrown when they surface in the
        /// middle of a teardown that must run to completion.
        public var problems: [String] = []
        public init() {}
        public mutating func note(_ s: String) { lines.append(s) }
        public mutating func problem(_ s: String) { problems.append(s); lines.append(s) }
    }

    /// Create `p` (and parents) with the given owner/mode. A directory that already exists is left
    /// exactly as it is: `/Library/PrivilegedHelperTools` and friends are Apple's, with their own
    /// bits (sticky, xattrs), and we only ever add files inside them.
    static func ensureDir(_ p: String, owner: (uid_t, gid_t)? = (0, 0), mode: mode_t = 0o755) throws {
        if Paths.isDirectory(p) { return }
        let parent = (p as NSString).deletingLastPathComponent
        if !parent.isEmpty, parent != "/", !Paths.isDirectory(parent) { try ensureDir(parent, owner: owner, mode: mode) }
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: false)
        if let (u, g) = owner, chown(p, u, g) != 0 { throw BarrierError.message("chown \(p): \(String(cString: strerror(errno)))") }
        chmod(p, mode)
    }

    static func writeRootFile(_ path: String, _ content: String, mode: mode_t) throws {
        try content.write(toFile: path, atomically: true, encoding: .utf8)
        guard chown(path, 0, 0) == 0 else { throw BarrierError.message("chown \(path): \(String(cString: strerror(errno)))") }
        chmod(path, mode)
    }

    /// Lay the files down: binary, config, state/log dirs, daemon plist. Root only. Does not talk
    /// to launchd — `activate` does — so the pieces are testable in a scratch root without sudo
    /// only for their *shape*; ownership needs the real thing (scripts/acceptance-m1.sh).
    @discardableResult
    public static func installFiles(config: Config, layout: SystemLayout, sourceBinary: String = Installers.selfPath(),
                                    captain: String? = nil) throws -> Report {
        guard Paths.isRoot else { throw BarrierError.message("install --system must run as root: sudo ai-barrier install --system") }
        var r = Report()
        try config.validate()
        for item in config.folders where !Paths.isDirectory(item.folder) {
            throw BarrierError.message("protected folder missing: \(item.folder)")
        }
        try ensureDir(layout.helperDir)
        try ensureDir(layout.configDir)
        try ensureDir(layout.stateDir)
        try ensureDir(layout.logDir)
        try ensureDir((layout.daemonPlistPath as NSString).deletingLastPathComponent)
        if Paths.realpath(sourceBinary) != Paths.realpath(layout.binaryPath) {
            let tmp = layout.binaryPath + ".new"
            try? FileManager.default.removeItem(atPath: tmp)
            try FileManager.default.copyItem(atPath: sourceBinary, toPath: tmp)
            guard chown(tmp, 0, 0) == 0 else { throw BarrierError.message("chown \(tmp): \(String(cString: strerror(errno)))") }
            chmod(tmp, 0o755)
            _ = try? FileManager.default.removeItem(atPath: layout.binaryPath)
            try FileManager.default.moveItem(atPath: tmp, toPath: layout.binaryPath)
            r.note("binary   \(layout.binaryPath) (root:wheel 755, copied from \(sourceBinary))")
        } else {
            chown(layout.binaryPath, 0, 0); chmod(layout.binaryPath, 0o755)
            r.note("binary   \(layout.binaryPath) (already in place)")
        }
        try writeRootFile(layout.configPath, String(decoding: try config.encoded(), as: UTF8.self) + "\n", mode: 0o644)
        r.note("config   \(layout.configPath) (root:wheel 644) protecting \(config.folders.map(\.folder).joined(separator: ", "))")
        try writeRootFile(layout.daemonPlistPath, daemonPlist(layout: layout, captain: captain), mode: 0o644)
        r.note("daemon   \(layout.daemonPlistPath) (root:wheel 644, label \(layout.daemonLabel))")
        r.note("state    \(layout.stateDir) (root:wheel 755); events at \(layout.eventLogPath)")
        r.note("log      \(layout.watchLogPath)")
        return r
    }

    /// Write the per-user notify agent plist, owned by the captain.
    @discardableResult
    public static func installNotifyAgent(layout: SystemLayout, account: Account) throws -> String {
        let path = layout.notifyPlistPath(home: account.home)
        let dir = (path as NSString).deletingLastPathComponent
        try ensureDir(dir, owner: (account.uid, account.gid), mode: 0o755)
        try ensureDir((layout.notifyLogPath(home: account.home) as NSString).deletingLastPathComponent, owner: (account.uid, account.gid), mode: 0o755)
        try notifyPlist(layout: layout, home: account.home).write(toFile: path, atomically: true, encoding: .utf8)
        guard chown(path, account.uid, account.gid) == 0 else { throw BarrierError.message("chown \(path): \(String(cString: strerror(errno)))") }
        chmod(path, 0o644)
        return path
    }

    /// Write the per-user vault agent plist for the captain, pointing at the root-owned binary
    /// like the notify agent. It is written whether or not a store exists yet: the agent waits
    /// for one, and a `move-in` made later must not depend on anyone re-running the install.
    @discardableResult
    public static func installVaultAgent(layout: SystemLayout, account: Account) throws -> String {
        let path = layout.vaultAgentPlistPath(home: account.home)
        try ensureDir((path as NSString).deletingLastPathComponent, owner: (account.uid, account.gid), mode: 0o755)
        try ensureDir((layout.vaultAgentLogPath(home: account.home) as NSString).deletingLastPathComponent, owner: (account.uid, account.gid), mode: 0o755)
        // Root's environment is not the captain's: no `AI_BARRIER_HOME` here, or the agent would
        // tick the daemon's (empty) state dir instead of the captain's store. The harness keeps
        // its scratch agent away from the real store the same way.
        let env: [String: String] = layout.isHarness ? ["AI_BARRIER_HOME": layout.root + "/captain-state"] : [:]
        try Installers.vaultAgentPlist(layout: layout, barrier: layout.binaryPath, home: account.home, environment: env)
            .write(toFile: path, atomically: true, encoding: .utf8)
        guard chown(path, account.uid, account.gid) == 0 else { throw BarrierError.message("chown \(path): \(String(cString: strerror(errno)))") }
        chmod(path, 0o644)
        return path
    }

    // MARK: launchd

    public static func daemonStatus(layout: SystemLayout) -> Installers.AgentStatus {
        let r = Installers.launchctl(["print", "system/\(layout.daemonLabel)"])
        return Installers.parseAgentStatus(exitStatus: r.status, output: r.output)
    }

    public static func notifyStatus(layout: SystemLayout, uid: uid_t) -> Installers.AgentStatus {
        let r = Installers.launchctl(["print", "gui/\(uid)/\(layout.notifyLabel)"])
        return Installers.parseAgentStatus(exitStatus: r.status, output: r.output)
    }

    static func check(_ r: (status: Int32, output: String), _ what: String) throws {
        if r.status != 0 { throw BarrierError.message("\(what) failed (\(r.status)): \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
    }

    /// (Re)load the daemon into the system domain and the notify agent into the captain's GUI
    /// domain. A bootout first makes launchd re-read a changed plist.
    public static func activate(layout: SystemLayout, account: Account, report: inout Report) throws {
        if daemonStatus(layout: layout).loaded { _ = Installers.launchctl(["bootout", "system/\(layout.daemonLabel)"]) }
        try check(Installers.launchctl(["bootstrap", "system", layout.daemonPlistPath]), "launchctl bootstrap system")
        usleep(500_000)
        let st = daemonStatus(layout: layout)
        report.note("daemon   " + (st.pid.map { "running (pid \($0), root, via launchd system domain)" } ?? "loaded, not running (last exit \(st.lastExit.map(String.init) ?? "?")); see \(layout.watchLogPath)"))
        if notifyStatus(layout: layout, uid: account.uid).loaded { _ = Installers.launchctl(["bootout", "gui/\(account.uid)/\(layout.notifyLabel)"]) }
        let n = Installers.launchctl(["bootstrap", "gui/\(account.uid)", layout.notifyPlistPath(home: account.home)])
        if n.status == 0 {
            usleep(300_000)
            let ns = notifyStatus(layout: layout, uid: account.uid)
            report.note("notify   " + (ns.pid.map { "running (pid \($0), as \(account.name))" } ?? "loaded, not running; see \(layout.notifyLogPath(home: account.home))"))
        } else {
            report.note("notify   not started (\(n.output.trimmingCharacters(in: .whitespacesAndNewlines))); it starts at \(account.name)'s next login")
        }
        let vaultPlist = layout.vaultAgentPlistPath(home: account.home)
        if Paths.exists(vaultPlist) {
            let v = Installers.reloadVaultAgent(layout: layout, uid: account.uid, plist: vaultPlist)
            if v.status == 0 {
                usleep(300_000)
                let vs = Installers.vaultAgentStatus(layout: layout, uid: account.uid)
                report.note("vault    " + (vs.pid.map { "agent running (pid \($0), as \(account.name), \(layout.vaultAgentLabel))" } ?? "agent loaded, not running; see \(layout.vaultAgentLogPath(home: account.home))"))
            } else {
                report.note("vault    agent not started (\(v.output.trimmingCharacters(in: .whitespacesAndNewlines))); it starts at \(account.name)'s next login")
            }
        }
    }

    /// Retire the per-user watcher LaunchAgent if it is loaded or installed: two watchers would
    /// fight over the lock, and the daemon supersedes it.
    public static func retireUserAgent(account: Account, report: inout Report) {
        let path = account.home + "/Library/LaunchAgents/\(Installers.watchAgentLabel).plist"
        let loaded = Installers.watchAgentStatus(uid: account.uid).loaded
        if loaded { _ = Installers.launchctl(["bootout", "gui/\(account.uid)/\(Installers.watchAgentLabel)"]) }
        if Paths.exists(path) {
            try? FileManager.default.removeItem(atPath: path)
            report.note("retired  \(path)\(loaded ? " (was running; stopped)" : "") — the root daemon replaces the per-user watcher")
        }
    }

    /// Stop and delete everything `install --system` created, restoring the folder if it was locked.
    public static func uninstall(layout: SystemLayout, account: Account?) throws -> Report {
        guard Paths.isRoot else { throw BarrierError.message("uninstall --system must run as root: sudo ai-barrier uninstall --system") }
        var r = Report()
        if daemonStatus(layout: layout).loaded {
            _ = Installers.launchctl(["bootout", "system/\(layout.daemonLabel)"])
            // The daemon unlocks on SIGTERM; give it a moment before checking the state file.
            for _ in 0..<20 where Paths.exists(layout.lockStatePath) { usleep(100_000) }
            r.note("daemon   stopped (system/\(layout.daemonLabel))")
        }
        if Paths.exists(layout.lockStatePath) {
            setenv("AI_BARRIER_HOME", layout.stateDir, 1)
            let unlocked = try FolderLock.unlockAllReporting()
            for state in unlocked.restored { r.note("unlocked \(state.folder) (owner and mode restored)") }
            // A folder that cannot be restored (unmounted volume, deleted directory) must not
            // leave the daemon stopped and its files in place: finish the teardown, then say
            // exactly how to undo that one lock by hand, because the state file is about to go.
            for failure in unlocked.failures {
                r.problem("FAILED   could not restore \(failure.message) — undo it by hand: \(failure.recovery)")
            }
        }
        if let a = account {
            if notifyStatus(layout: layout, uid: a.uid).loaded { _ = Installers.launchctl(["bootout", "gui/\(a.uid)/\(layout.notifyLabel)"]) }
            let np = layout.notifyPlistPath(home: a.home)
            if Paths.exists(np) { try? FileManager.default.removeItem(atPath: np); r.note("removed  \(np)") }
            // The vault agent plist names the root-owned binary this teardown deletes; left in
            // place it would respawn into "no such file" every ten seconds.
            let vp = layout.vaultAgentPlistPath(home: a.home)
            if Paths.exists(vp) {
                if Installers.vaultAgentStatus(layout: layout, uid: a.uid).loaded { _ = Installers.launchctl(["bootout", "gui/\(a.uid)/\(layout.vaultAgentLabel)"]) }
                try? FileManager.default.removeItem(atPath: vp)
                r.note("removed  \(vp) — `ai-barrier vault agent install` (as \(a.name)) puts the vault agent back on your own binary")
            }
        }
        for p in [layout.daemonPlistPath, layout.binaryPath, layout.configPath] where Paths.exists(p) {
            try FileManager.default.removeItem(atPath: p); r.note("removed  \(p)")
        }
        for d in [layout.configDir, layout.stateDir, layout.logDir] where Paths.isDirectory(d) {
            try FileManager.default.removeItem(atPath: d); r.note("removed  \(d)")
        }
        return r
    }
}
