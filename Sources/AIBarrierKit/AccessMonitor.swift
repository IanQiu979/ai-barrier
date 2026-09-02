import Foundation
import CSandbox

/// One line of `fs_usage -w -e -F -f filesys` output, e.g.
///
///     12:00:01.123456  open       F=12   (R_____)  /Users/me/Private/notes.txt   0.000031   Cursor.1234567
///     12:00:01.123470  read       F=12  B=0x1c                                   0.000005   Cursor.1234567
///     12:00:01.123500  open       [  1]  (R_____)  /Users/me/Private/notes.txt   0.000012   claude.99887
///
/// Wide mode appends the kernel **thread id** (not the pid) to the process name, and the name is
/// the kernel's 16-byte comm ("Cursor Helper (P"), so attribution has to go through the watcher's
/// own process table; see `AccessAttributor`.
public struct FSUsageRecord: Equatable {
    public var time: String
    public var call: String
    public var fd: Int?
    public var errno: Int?
    public var flags: String?
    public var path: String?
    public var processName: String
    public var tid: UInt64

    public init(time: String, call: String, fd: Int? = nil, errno: Int? = nil, flags: String? = nil, path: String? = nil, processName: String, tid: UInt64) {
        self.time = time; self.call = call; self.fd = fd; self.errno = errno; self.flags = flags; self.path = path
        self.processName = processName; self.tid = tid
    }

    /// `fs_usage` trims long paths from the left by default (from the right with `-F`); a path
    /// that no longer starts with `/` lost its front and cannot be matched against the folder.
    public var pathIsTruncatedAtFront: Bool { path.map { !$0.hasPrefix("/") } ?? false }

    /// What the syscall did to the file, or nil for metadata-only calls (stat, close, fcntl…)
    /// that are noise for "who read what".
    public var verb: AccessVerb? { AccessVerb.classify(call: call, flags: flags) }
}

public enum AccessVerb: String, Codable {
    case read, listed, wrote

    public static func classify(call: String, flags: String?) -> AccessVerb? {
        let c = call.lowercased()
        if c.hasPrefix("open") || c.hasPrefix("guarded_open") {
            // open flags look like (R_____) / (_WC___) / (RW____)
            if let f = flags, f.contains("W") || f.contains("C") || f.contains("T") { return .wrote }
            return .read
        }
        if c.hasPrefix("getdirentries") || c.hasPrefix("getattrlistbulk") { return .listed }
        for p in ["read", "pread", "readv", "preadv", "mmap", "readlink", "copyfile", "fsgetpath"] where c.hasPrefix(p) { return .read }
        for p in ["write", "pwrite", "writev", "pwritev", "ftruncate", "truncate", "unlink", "rename", "mkdir", "rmdir",
                  "link", "symlink", "chmod", "chown", "fchmod", "fchown", "setattrlist", "utimes", "futimes", "clonefile",
                  "exchangedata", "renameat", "unlinkat", "mkdirat", "removexattr", "setxattr", "fsetxattr", "fremovexattr"]
            where c.hasPrefix(p) { return .wrote }
        return nil
    }
}

public enum FSUsageParser {
    // TIMESTAMP  CALL  <F= B= [errno] (flags) ... path>  ELAPSED[W]  NAME.TID
    private static let tail = try! NSRegularExpression(pattern: #"^(\d{2}:\d{2}:\d{2}(?:\.\d+)?)\s+(\S+)\s+(.*?)\s*(\d+\.\d{6})\s*W?\s+(.+)\.(\d+)\s*$"#)
    private static let leadingTokens: [NSRegularExpression] = [
        #"^F=(-?\d+)"#, #"^B=0x[0-9a-fA-F]+"#, #"^B=\d+"#, #"^\[\s*(\d+)\]"#, #"^\(([A-Z_]+)\)"#,
        #"^O=0x[0-9a-fA-F]+"#, #"^A=0x[0-9a-fA-F]+"#, #"^D=0x[0-9a-fA-F]+"#, #"^S=\d+"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    public static func parse(_ line: String) -> FSUsageRecord? {
        let ns = line as NSString
        guard let m = tail.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let time = ns.substring(with: m.range(at: 1))
        let call = ns.substring(with: m.range(at: 2))
        var middle = ns.substring(with: m.range(at: 3))
        let name = ns.substring(with: m.range(at: 5))
        guard let tid = UInt64(ns.substring(with: m.range(at: 6))) else { return nil }
        var rec = FSUsageRecord(time: time, call: call, processName: name, tid: tid)
        // Peel the fixed-format tokens off the left; whatever remains is the pathname column.
        outer: while true {
            middle = middle.trimmingCharacters(in: .whitespaces)
            let mns = middle as NSString
            for (i, re) in leadingTokens.enumerated() {
                if let t = re.firstMatch(in: middle, range: NSRange(location: 0, length: mns.length)) {
                    switch i {
                    case 0: rec.fd = Int(mns.substring(with: t.range(at: 1)))
                    case 3: rec.errno = Int(mns.substring(with: t.range(at: 1)))
                    case 4: rec.flags = mns.substring(with: t.range(at: 1))
                    default: break
                    }
                    middle = mns.substring(from: t.range.length)
                    continue outer
                }
            }
            break
        }
        if !middle.isEmpty { rec.path = middle }
        return rec
    }
}

/// Something that hands the watcher the file-access records collected since the last tick.
public protocol AccessSource: AnyObject {
    func drain() -> [FSUsageRecord]
    /// pids that belong to the source itself (the `fs_usage` child) so the watcher ignores them.
    var ownPids: Set<pid_t> { get }
    /// Non-nil once the source has died; the watcher reports it once and carries on without attribution.
    var failure: String? { get }
}

/// Runs `fs_usage -w -e -F -f filesys` (root only) and buffers its parsed lines. `-e` keeps
/// fs_usage's own activity out; `-F` keeps the front of long paths; the watcher filters
/// everything else by path, so no process list is passed and the process never has to be
/// restarted when tools come and go.
public final class FSUsageStream: AccessSource {
    public static let fsUsage = "/usr/bin/fs_usage"
    public private(set) var ownPids: Set<pid_t> = []
    public private(set) var failure: String?
    private var pending: [FSUsageRecord] = []
    private var dropped = 0
    private let lock = NSLock()
    private var process: Process?
    private var partial = ""
    /// `-F` keeps the *front* of a long pathname, which is the part the folder match needs.
    public var extraArgs: [String] = ["-F"]
    public var maxPending = 20_000

    public init() {}

    public func start() throws {
        guard Paths.exists(FSUsageStream.fsUsage) else { throw BarrierError.message("\(FSUsageStream.fsUsage) not found") }
        guard Paths.isRoot else { throw BarrierError.message("fs_usage needs root; run the watcher with `--system` under launchd (`ai-barrier install --system`)") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: FSUsageStream.fsUsage)
        p.arguments = ["-w", "-e"] + extraArgs + ["-f", "filesys"]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        p.terminationHandler = { [weak self] proc in
            guard let self = self else { return }
            let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            self.lock.lock()
            self.failure = "fs_usage exited (\(proc.terminationStatus))\(e.isEmpty ? "" : ": " + e)"
            self.lock.unlock()
        }
        try p.run()
        process = p
        ownPids = [p.processIdentifier]
        let fh = out.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                let data = fh.availableData
                if data.isEmpty { break }
                self?.ingest(String(decoding: data, as: UTF8.self))
            }
        }
    }

    func ingest(_ chunk: String) {
        var text = partial + chunk
        var lines = text.components(separatedBy: "\n")
        partial = lines.removeLast()
        text = ""
        let recs = lines.compactMap(FSUsageParser.parse)
        lock.lock()
        pending.append(contentsOf: recs)
        if pending.count > maxPending { dropped += pending.count - maxPending; pending.removeFirst(pending.count - maxPending) }
        lock.unlock()
    }

    public func drain() -> [FSUsageRecord] {
        lock.lock(); defer { lock.unlock() }
        let out = pending; pending.removeAll(keepingCapacity: true)
        return out
    }

    public func stop() {
        process?.terminate()
        process = nil
    }
}

/// Maps an `fs_usage` record (comm name + thread id) to a configured tool and, when it can be
/// pinned down, a pid. Candidates are the tool processes the watcher already knows plus their
/// descendants (a `cat` spawned by Claude Code is Claude Code reading), matched by name, then
/// disambiguated by asking the kernel which candidate owns the thread.
public enum AccessAttributor {
    public struct Candidate: Equatable {
        public var pid: pid_t
        public var name: String
        public var basename: String
        public var tool: ToolSpec
        public init(pid: pid_t, name: String, basename: String, tool: ToolSpec) { self.pid = pid; self.name = name; self.basename = basename; self.tool = tool }
    }

    public struct Attribution: Equatable {
        public var tool: ToolSpec
        public var pid: pid_t?
    }

    /// Kernel comm names are 16 bytes; a record name that long may be a prefix of the real name.
    static func nameMatches(record: String, process: String) -> Bool {
        if record == process { return true }
        return record.utf8.count >= 16 && process.hasPrefix(record)
    }

    /// Every process the watcher can attribute: tool hits themselves, then any process whose
    /// ancestor chain (within this snapshot) reaches a hit.
    public static func candidates(procs: [ProcessRecord], hits: [ToolMatcher.Hit], ignoring: Set<pid_t> = []) -> [Candidate] {
        var toolOf: [pid_t: ToolSpec] = [:]
        for h in hits { toolOf[h.process.pid] = h.tool }
        let byPid = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Candidate] = []
        for p in procs where !ignoring.contains(p.pid) {
            var tool = toolOf[p.pid]
            if tool == nil {
                var cur = p.ppid, depth = 0
                while cur > 1, depth < 32, let parent = byPid[cur] {
                    if let t = toolOf[cur] { tool = t; break }
                    cur = parent.ppid; depth += 1
                }
            }
            if let t = tool { out.append(Candidate(pid: p.pid, name: p.name, basename: p.basename, tool: t)) }
        }
        return out
    }

    public static func attribute(_ rec: FSUsageRecord, candidates: [Candidate],
                                 hasThread: (pid_t, UInt64) -> Bool = { csb_pid_has_thread($0, $1) != 0 }) -> Attribution? {
        let byName = candidates.filter { nameMatches(record: rec.processName, process: $0.name) || nameMatches(record: rec.processName, process: $0.basename) }
        guard !byName.isEmpty else { return nil }
        if byName.count == 1 { return Attribution(tool: byName[0].tool, pid: byName[0].pid) }
        if let owner = byName.first(where: { hasThread($0.pid, rec.tid) }) { return Attribution(tool: owner.tool, pid: owner.pid) }
        // Several same-named processes, none admits to the thread (it may already be gone): the
        // tool is still certain when they all belong to one tool.
        let tools = Set(byName.map { $0.tool.id })
        return tools.count == 1 ? Attribution(tool: byName[0].tool, pid: nil) : nil
    }
}
