import Foundation
import CSandbox

public struct ProcessRecord: Equatable, Hashable {
    public let pid: pid_t
    public let ppid: pid_t
    public let uid: Int
    public let name: String
    public let path: String
    /// argv, filled only for interpreter processes (node, bun, deno, python): a pure-JS agent such
    /// as `qwen` or `kimi` is just `node …/bin/qwen` to the kernel, so its executable path says
    /// nothing and the script it runs is the only thing that identifies it.
    public let args: [String]

    public init(pid: pid_t, ppid: pid_t, uid: Int, name: String, path: String, args: [String] = []) {
        self.pid = pid; self.ppid = ppid; self.uid = uid; self.name = name; self.path = path; self.args = args
    }
    public var basename: String { (path as NSString).lastPathComponent }

    /// The script an interpreter process is running: the first argument after argv[0] that is an
    /// absolute path (interpreter flags such as `--enable-source-maps` are skipped). Nil for
    /// non-interpreters, so a stray `vim …/bin/qwen` is never attributed to a tool.
    public var scriptPath: String? {
        guard ProcessScanner.isInterpreter(basename) || ProcessScanner.isInterpreter(name) else { return nil }
        for a in args.dropFirst() {
            if a.hasPrefix("-") { continue }
            return a.hasPrefix("/") ? a : nil
        }
        return nil
    }
}

public enum ProcessScanner {
    /// Executables whose argv[1] (the script) identifies the tool rather than the binary itself.
    public static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3", "iojs"]
    public static func isInterpreter(_ basename: String) -> Bool {
        interpreters.contains(basename) || basename.hasPrefix("python3.")
    }

    /// Snapshot of every process owned by `uid` (default: the current user; nil = every user,
    /// which only root can inspect fully — the `--system` daemon's case).
    public static func snapshot(uid: Int? = Int(getuid())) -> [ProcessRecord] {
        var pids = [Int32](repeating: 0, count: 8192)
        let n = Int(csb_list_pids(&pids, Int32(pids.count)))
        var out: [ProcessRecord] = []
        for i in 0..<n {
            let pid = pids[i]
            if pid <= 0 { continue }
            let u = Int(csb_pid_uid(pid))
            if u < 0 { continue }
            if let want = uid, u != want { continue }
            if let r = record(pid: pid, uid: u) { out.append(r) }
        }
        return out
    }

    /// One process, or nil once it is gone. A process of another user still answers (uid, ppid
    /// and name come from the kernel's proc table) but its path stays empty for a non-root
    /// caller, so it matches no tool by path — only by name.
    public static func record(pid: pid_t, uid known: Int? = nil) -> ProcessRecord? {
        let u = known ?? Int(csb_pid_uid(pid))
        if u < 0 { return nil }
        var buf = [CChar](repeating: 0, count: 4096)
        _ = csb_pid_path(pid, &buf, Int32(buf.count))
        let path = String(cString: buf)
        _ = csb_pid_name(pid, &buf, Int32(buf.count))
        let name = String(cString: buf)
        var args: [String] = []
        let base = (path as NSString).lastPathComponent
        if isInterpreter(base) || isInterpreter(name) {
            _ = csb_pid_args(pid, &buf, Int32(buf.count), 8)
            args = String(cString: buf).split(separator: "\n").map(String.init)
        }
        return ProcessRecord(pid: pid, ppid: csb_pid_ppid(pid), uid: u, name: name, path: path, args: args)
    }

    /// Current working directory and open vnode paths of a process (same user only).
    public static func openPaths(pid: pid_t) -> (cwd: String, open: [String]) {
        var buf = [CChar](repeating: 0, count: 256 * 1024)
        _ = csb_pid_open_paths(pid, &buf, Int32(buf.count))
        let lines = String(cString: buf).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let cwd = lines.first ?? ""
        return (cwd, Array(lines.dropFirst()).filter { !$0.isEmpty })
    }

    /// pids of every ancestor of `pid`, nearest first.
    public static func ancestors(of pid: pid_t) -> [pid_t] {
        var out: [pid_t] = []
        var cur = csb_pid_ppid(pid)
        while cur > 1 && out.count < 64 {
            out.append(cur)
            cur = csb_pid_ppid(cur)
        }
        return out
    }
}

public enum ToolMatcher {
    /// Which configured tool (if any) a process belongs to.
    ///
    /// A takeover wrapper lives at `~/Applications/<Tool>.app`, so its helper's executable path
    /// contains the tool's own `pathPatterns` and would otherwise be reported as the tool running
    /// outside the barrier — on the very launch the wrapper exists to route *through* the barrier.
    /// `isBarrierLauncher` recognises the barrier's own bundles by the marker `installLauncher`
    /// writes, so the exclusion holds however long the helper lives.
    public static func match(_ p: ProcessRecord, tools: [ToolSpec],
                             isBarrierLauncher: (ProcessRecord) -> Bool = Installers.isBarrierLauncherProcess) -> ToolSpec? {
        guard let tool = matchIgnoringLaunchers(p, tools: tools) else { return nil }
        return isBarrierLauncher(p) ? nil : tool
    }

    private static func matchIgnoringLaunchers(_ p: ProcessRecord, tools: [ToolSpec]) -> ToolSpec? {
        // For an interpreter the script stands in for the executable: `node ~/.npm-global/bin/qwen`
        // matches executables by the script's basename and pathPatterns by the script's path in
        // both its literal and symlink-resolved forms (the npm bin symlink points into the package).
        let script = p.scriptPath
        let scriptPaths = script.map { [$0, Paths.realpath($0)] } ?? []
        let scriptBase = script.map { ($0 as NSString).lastPathComponent }
        for t in tools {
            if let app = t.appPath, Paths.isInside(p.path, folder: app) { return t }
            if t.executables.contains(p.basename) || t.executables.contains(p.name) { return t }
            if t.pathPatterns.contains(where: { p.path.contains($0) }) { return t }
            if let b = scriptBase, t.executables.contains(b) { return t }
            if t.pathPatterns.contains(where: { pat in scriptPaths.contains { $0.contains(pat) } }) { return t }
        }
        return nil
    }

    public struct Hit: Equatable {
        public let process: ProcessRecord
        public let tool: ToolSpec
        public init(process: ProcessRecord, tool: ToolSpec) { self.process = process; self.tool = tool }
    }

    public static func hits(in procs: [ProcessRecord], tools: [ToolSpec], ignoring: Set<pid_t> = [],
                            isBarrierLauncher: (ProcessRecord) -> Bool = Installers.isBarrierLauncherProcess) -> [Hit] {
        procs.compactMap { p in
            if ignoring.contains(p.pid) { return nil }
            guard let t = match(p, tools: tools, isBarrierLauncher: isBarrierLauncher), t.mode != .off else { return nil }
            return Hit(process: p, tool: t)
        }
    }
}
