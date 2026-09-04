import Foundation

/// The detect-and-react fallback: make the folder unreadable to *everyone* (chmod 000) while an
/// unsandboxed block-mode tool is alive. Same-user processes can undo this, which is why the
/// watcher re-applies it every poll and reports tampering. Original mode is persisted so a crash
/// never leaves the folder locked without a way back (`ai-barrier unlock`).
///
/// Run as root (the `--system` daemon) the lock also hands the folder to root: the owner is what
/// lets a same-user process `chmod` the lock away, and once the folder is root's, only root can.
/// The original owner is recorded next to the mode and restored on unlock.
public struct LockState: Codable, Equatable {
    public var folder: String
    public var originalMode: UInt16
    public var lockedAt: String
    /// Set when the lock changed ownership (root mode); nil for a plain chmod lock.
    public var originalUid: Int?
    public var originalGid: Int?

    public init(folder: String, originalMode: UInt16, lockedAt: String, originalUid: Int? = nil, originalGid: Int? = nil) {
        self.folder = folder; self.originalMode = originalMode; self.lockedAt = lockedAt
        self.originalUid = originalUid; self.originalGid = originalGid
    }
}

public enum FolderLock {
    public static let lockedMode: mode_t = 0

    /// Every active lock. M0-M3 stored one `LockState` object; decode it as a one-element list so
    /// upgrades can always recover an existing lock.
    public static func states(path: String = Paths.lockStatePath) -> [LockState] {
        guard let data = FileManager.default.contents(atPath: path) else { return [] }
        let decoder = JSONDecoder()
        if let list = try? decoder.decode([LockState].self, from: data) { return list }
        if let legacy = try? decoder.decode(LockState.self, from: data) { return [legacy] }
        return []
    }

    public static func state(for folder: String) -> LockState? {
        states().first { $0.folder == folder }
    }

    /// Compatibility for single-folder callers.
    public static func state() -> LockState? {
        states().first
    }

    public static func isLocked(_ folder: String) -> Bool {
        state(for: folder) != nil
    }

    /// Apply the lock. Idempotent: re-applies chmod (and, as root, chown) if the state file
    /// already exists. `takeOwnership` defaults to "am I root"; tests pass it explicitly.
    @discardableResult
    public static func lock(_ folder: String, takeOwnership: Bool = Paths.isRoot) throws -> LockState {
        guard Paths.isDirectory(folder) else { throw BarrierError.message("not a directory: \(folder)") }
        return try StateLock.withFileLock(mutationLockPath) {
            let st: LockState
            var all = states()
            if let existing = all.first(where: { $0.folder == folder }) {
                st = existing
            } else {
                guard let mode = Paths.mode(of: folder) else { throw BarrierError.message("cannot stat \(folder)") }
                let owner = takeOwnership ? Paths.owner(of: folder) : nil
                st = LockState(folder: folder, originalMode: UInt16(mode), lockedAt: ISO8601DateFormatter().string(from: Date()),
                               originalUid: owner?.uid, originalGid: owner?.gid)
                all.append(st)
                try save(all)
            }
            if st.originalUid != nil, chown(folder, 0, 0) != 0 {
                throw BarrierError.message("chown root failed: \(String(cString: strerror(errno)))")
            }
            guard chmod(folder, lockedMode) == 0 else { throw BarrierError.message("chmod failed: \(String(cString: strerror(errno)))") }
            return st
        }
    }

    /// Restore the recorded mode (and owner) and forget the lock. Safe to call when not locked.
    public static func unlock(_ folder: String? = nil) throws -> Bool {
        try StateLock.withFileLock(mutationLockPath) { try unlockRecorded(folder) }
    }

    /// The read-modify-write itself; callers hold the state lock.
    private static func unlockRecorded(_ folder: String?) throws -> Bool {
        var all = states()
        guard let st = folder.flatMap({ requested in all.first { $0.folder == requested } }) ?? (folder == nil ? all.first : nil) else { return false }
        if let u = st.originalUid, let g = st.originalGid, chown(st.folder, uid_t(u), gid_t(g)) != 0 {
            throw BarrierError.message("chown restore failed: \(String(cString: strerror(errno)))")
        }
        guard chmod(st.folder, mode_t(st.originalMode)) == 0 else { throw BarrierError.message("chmod restore failed: \(String(cString: strerror(errno)))") }
        all.removeAll { $0.folder == st.folder }
        try save(all)
        return true
    }

    /// Restore every recorded folder. Returns the number restored; failures are surfaced so root
    /// uninstall cannot silently leave one folder owned by root or mode 000.
    @discardableResult
    public static func unlockAll() throws -> Int {
        try StateLock.withFileLock(mutationLockPath) {
            var count = 0
            for state in states() {
                if try unlockRecorded(state.folder) { count += 1 }
            }
            return count
        }
    }

    /// True when the folder is recorded as locked but its mode bits (or, for a root lock, its
    /// owner) no longer say so.
    public static func tampered(_ folder: String) -> Bool {
        guard let st = state(for: folder), let m = Paths.mode(of: folder) else { return false }
        if m != lockedMode { return true }
        if st.originalUid != nil, let o = Paths.owner(of: folder), o.uid != 0 { return true }
        return false
    }

    /// Guards the read-modify-write of the shared lock-state array against the other processes
    /// that mutate it (the watcher locking one folder while the CLI unlocks another).
    static var mutationLockPath: String { Paths.stateDir + "/lock.lock" }

    private static func save(_ states: [LockState]) throws {
        if states.isEmpty {
            try? FileManager.default.removeItem(atPath: Paths.lockStatePath)
            return
        }
        try FileManager.default.createDirectory(atPath: Paths.stateDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(states).write(to: URL(fileURLWithPath: Paths.lockStatePath), options: .atomic)
        if Paths.isRoot { chmod(Paths.lockStatePath, 0o644) }
    }
}
