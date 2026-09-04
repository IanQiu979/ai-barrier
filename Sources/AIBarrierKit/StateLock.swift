import Foundation

/// Cross-process serialization for the JSON state files that several AI Barrier processes
/// read-modify-write at once: the watcher, the CLI, the app and the vault auto-close helpers all
/// mutate arrays of per-folder records, so a plain read-mutate-write loses whichever record the
/// other writer had just added.
enum StateLock {
    private static let registry = NSLock()
    private static var locks: [String: NSRecursiveLock] = [:]
    private static var depth: [String: Int] = [:]

    private static func inProcessLock(for path: String) -> NSRecursiveLock {
        registry.lock()
        defer { registry.unlock() }
        if let existing = locks[path] { return existing }
        let made = NSRecursiveLock()
        locks[path] = made
        return made
    }

    private static func enter(_ path: String) -> Bool {
        registry.lock()
        defer { registry.unlock() }
        let next = (depth[path] ?? 0) + 1
        depth[path] = next
        return next == 1
    }

    private static func leave(_ path: String) {
        registry.lock()
        defer { registry.unlock() }
        let next = (depth[path] ?? 1) - 1
        depth[path] = next <= 0 ? nil : next
    }

    /// Run `body` with an exclusive advisory lock on `path` held. Re-entrant on the same thread:
    /// the file lock is taken once, so a helper that already holds it can call another guarded
    /// operation without deadlocking against itself.
    static func withFileLock<T>(_ path: String, _ body: () throws -> T) throws -> T {
        let gate = inProcessLock(for: path)
        gate.lock()
        defer { gate.unlock() }
        let outermost = enter(path)
        defer { leave(path) }
        guard outermost else { return try body() }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw BarrierError.message("cannot open \(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        if Paths.isRoot { chmod(path, 0o644) }
        guard flock(fd, LOCK_EX) == 0 else { throw BarrierError.message("cannot lock \(path): \(String(cString: strerror(errno)))") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}
