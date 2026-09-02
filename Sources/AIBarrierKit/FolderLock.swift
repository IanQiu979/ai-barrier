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

    public static func state() -> LockState? {
        guard let data = FileManager.default.contents(atPath: Paths.lockStatePath) else { return nil }
        return try? JSONDecoder().decode(LockState.self, from: data)
    }

    public static func isLocked(_ folder: String) -> Bool {
        guard let s = state(), s.folder == folder else { return false }
        return true
    }

    /// Apply the lock. Idempotent: re-applies chmod (and, as root, chown) if the state file
    /// already exists. `takeOwnership` defaults to "am I root"; tests pass it explicitly.
    @discardableResult
    public static func lock(_ folder: String, takeOwnership: Bool = Paths.isRoot) throws -> LockState {
        guard Paths.isDirectory(folder) else { throw BarrierError.message("not a directory: \(folder)") }
        let st: LockState
        if let existing = state(), existing.folder == folder {
            st = existing
        } else {
            guard let mode = Paths.mode(of: folder) else { throw BarrierError.message("cannot stat \(folder)") }
            let owner = takeOwnership ? Paths.owner(of: folder) : nil
            st = LockState(folder: folder, originalMode: UInt16(mode), lockedAt: ISO8601DateFormatter().string(from: Date()),
                           originalUid: owner?.uid, originalGid: owner?.gid)
            try FileManager.default.createDirectory(atPath: Paths.stateDir, withIntermediateDirectories: true)
            try JSONEncoder().encode(st).write(to: URL(fileURLWithPath: Paths.lockStatePath))
            if Paths.isRoot { chmod(Paths.lockStatePath, 0o644) }
        }
        if st.originalUid != nil, chown(folder, 0, 0) != 0 {
            throw BarrierError.message("chown root failed: \(String(cString: strerror(errno)))")
        }
        guard chmod(folder, lockedMode) == 0 else { throw BarrierError.message("chmod failed: \(String(cString: strerror(errno)))") }
        return st
    }

    /// Restore the recorded mode (and owner) and forget the lock. Safe to call when not locked.
    public static func unlock(_ folder: String? = nil) throws -> Bool {
        guard let st = state() else { return false }
        if let f = folder, f != st.folder { return false }
        if let u = st.originalUid, let g = st.originalGid, chown(st.folder, uid_t(u), gid_t(g)) != 0 {
            throw BarrierError.message("chown restore failed: \(String(cString: strerror(errno)))")
        }
        guard chmod(st.folder, mode_t(st.originalMode)) == 0 else { throw BarrierError.message("chmod restore failed: \(String(cString: strerror(errno)))") }
        try? FileManager.default.removeItem(atPath: Paths.lockStatePath)
        return true
    }

    /// True when the folder is recorded as locked but its mode bits (or, for a root lock, its
    /// owner) no longer say so.
    public static func tampered(_ folder: String) -> Bool {
        guard let st = state(), st.folder == folder, let m = Paths.mode(of: folder) else { return false }
        if m != lockedMode { return true }
        if st.originalUid != nil, let o = Paths.owner(of: folder), o.uid != 0 { return true }
        return false
    }
}
