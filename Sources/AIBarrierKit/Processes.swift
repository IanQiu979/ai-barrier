import Foundation
import CSandbox

public struct ProcessRecord: Equatable, Hashable {
    public let pid: pid_t
    public let ppid: pid_t
    public let uid: Int
    public let name: String
    public let path: String

    public init(pid: pid_t, ppid: pid_t, uid: Int, name: String, path: String) {
        self.pid = pid; self.ppid = ppid; self.uid = uid; self.name = name; self.path = path
    }
    public var basename: String { (path as NSString).lastPathComponent }
}

public enum ProcessScanner {
    /// Snapshot of every process owned by `uid` (default: the current user).
    public static func snapshot(uid: Int = Int(getuid())) -> [ProcessRecord] {
        var pids = [Int32](repeating: 0, count: 8192)
        let n = Int(csb_list_pids(&pids, Int32(pids.count)))
        var out: [ProcessRecord] = []
        var buf = [CChar](repeating: 0, count: 4096)
        for i in 0..<n {
            let pid = pids[i]
            if pid <= 0 { continue }
            let u = Int(csb_pid_uid(pid))
            if u != uid { continue }
            _ = csb_pid_path(pid, &buf, Int32(buf.count))
            let path = String(cString: buf)
            _ = csb_pid_name(pid, &buf, Int32(buf.count))
            let name = String(cString: buf)
            out.append(ProcessRecord(pid: pid, ppid: csb_pid_ppid(pid), uid: u, name: name, path: path))
        }
        return out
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
    /// Which configured tool (if any) a process belongs to. Pure function; testable.
    public static func match(_ p: ProcessRecord, tools: [ToolSpec]) -> ToolSpec? {
        for t in tools {
            if let app = t.appPath, Paths.isInside(p.path, folder: app) { return t }
            if t.executables.contains(p.basename) || t.executables.contains(p.name) { return t }
            if t.pathPatterns.contains(where: { p.path.contains($0) }) { return t }
        }
        return nil
    }

    public struct Hit: Equatable {
        public let process: ProcessRecord
        public let tool: ToolSpec
    }

    public static func hits(in procs: [ProcessRecord], tools: [ToolSpec], ignoring: Set<pid_t> = []) -> [Hit] {
        procs.compactMap { p in
            if ignoring.contains(p.pid) { return nil }
            guard let t = match(p, tools: tools), t.mode != .off else { return nil }
            return Hit(process: p, tool: t)
        }
    }
}
