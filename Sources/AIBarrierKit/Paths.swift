import Foundation
import CSandbox

public enum Paths {
    public static var home: String { NSHomeDirectory() }

    /// Per-user runtime state: shims, launchers, lock state, event log.
    public static var stateDir: String {
        if let env = ProcessInfo.processInfo.environment["AI_BARRIER_HOME"], !env.isEmpty { return expand(env) }
        return home + "/.ai-barrier"
    }
    /// The state dir of a given account (under sudo `stateDir` would be root's), honouring `AI_BARRIER_HOME`.
    public static func stateDir(home: String) -> String {
        if let env = ProcessInfo.processInfo.environment["AI_BARRIER_HOME"], !env.isEmpty { return expand(env, home: home) }
        return home + "/.ai-barrier"
    }
    public static var shimDir: String { stateDir + "/bin" }
    public static var lockStatePath: String { stateDir + "/lock.json" }
    public static var eventLogPath: String { stateDir + "/events.log" }
    public static var browserManifestPath: String { stateDir + "/browser-manifest.json" }
    /// M8: the vault store — item registry, one encrypted image per item, and the mount points of
    /// open items. The barrier's own first protected thing: always denied to sandboxed tools and
    /// guarded by the watcher (`VaultStore`).
    public static var vaultDir: String { stateDir + "/vault" }
    public static func vaultDir(home: String) -> String { stateDir(home: home) + "/vault" }
    /// M8.5: the vault agent's last-run record, beside the store (never inside it, so the agent's
    /// own write does not wake its directory watch).
    public static func vaultAgentStatusPath(stateDir: String = Paths.stateDir) -> String { stateDir + "/vault-agent.json" }
    /// The manifest Chrome's native messaging host reads. Chrome launches that host as the login
    /// user with no `AI_BARRIER_HOME`, so a root daemon must write *this* path for the captain
    /// rather than its own `--system` state dir, which the host never looks at.
    public static func browserManifestPath(home: String) -> String {
        hostStateDir(home: home) + "/browser-manifest.json"
    }
    /// The state dir Chrome's native messaging host sees for an account. It is launched with no
    /// environment at all, so this one never consults `AI_BARRIER_HOME`.
    public static func hostStateDir(home: String) -> String { home + "/.ai-barrier" }
    /// Retirement handshake state. `browser uninstall` writes it *before* deregistering the native
    /// host, so the extension can still be told to drop its fail-closed state.
    public static var browserRetirementPath: String { stateDir + "/browser-retired.json" }
    /// The retirement record for a given account, resolved exactly like the manifest the same host
    /// reads. Deriving it any other way diverges under a custom `AI_BARRIER_HOME`.
    public static func browserRetirementPath(home: String) -> String {
        (browserManifestPath(home: home) as NSString).deletingLastPathComponent + "/browser-retired.json"
    }

    public static func expand(_ p: String, home: String = Paths.home) -> String {
        var s = p
        if s == "~" { s = home } else if s.hasPrefix("~/") { s = home + String(s.dropFirst(1)) }
        return (s as NSString).standardizingPath
    }

    /// Canonical path with every symlink resolved (e.g. /tmp -> /private/tmp). If the path does not
    /// exist yet, the longest existing ancestor is resolved and the rest appended unchanged.
    public static func realpath(_ p: String) -> String {
        if let r = Darwin.realpath(p, nil) {
            defer { free(r) }
            return String(cString: r)
        }
        let ns = p as NSString
        let parent = ns.deletingLastPathComponent
        if parent.isEmpty || parent == p { return p }
        return (realpath(parent) as NSString).appendingPathComponent(ns.lastPathComponent)
    }

    /// True if `path` is `folder` or inside it (after tilde expansion, no symlink resolution).
    public static func isInside(_ path: String, folder: String) -> Bool {
        let f = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        return path == f || path.hasPrefix(f + "/")
    }

    /// Look an executable up on PATH, optionally skipping directories (used to bypass our own shims).
    public static func which(_ name: String, skipping skip: [String] = []) -> String? {
        if name.contains("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        for dir in path.split(separator: ":").map(String.init) {
            if skip.contains(where: { realpath($0) == realpath(dir) }) { continue }
            let candidate = dir + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    public static func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }

    public static func isDirectory(_ p: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: p, isDirectory: &isDir) && isDir.boolValue
    }

    /// Owner (uid, gid) of a path, or nil if it cannot be stat'ed.
    public static func owner(of p: String) -> (uid: Int, gid: Int)? {
        var u: Int32 = -1, g: Int32 = -1
        guard csb_path_owner(p, &u, &g) == 0 else { return nil }
        return (Int(u), Int(g))
    }

    /// Effective root: the `--system` daemon and `install --system` run this way.
    public static var isRoot: Bool { geteuid() == 0 }

    /// POSIX permission bits of a path, or nil if it cannot be stat'ed.
    public static func mode(of p: String) -> mode_t? {
        var st = stat()
        guard stat(p, &st) == 0 else { return nil }
        return st.st_mode & 0o7777
    }
}
