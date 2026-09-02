import Foundation

/// The detect-and-react fallback: make the folder unreadable to *everyone* (chmod 000) while an
/// unsandboxed block-mode tool is alive. Same-user processes can undo this, which is why the
/// watcher re-applies it every poll and reports tampering. Original mode is persisted so a crash
/// never leaves the folder locked without a way back (`ai-barrier unlock`).
public struct LockState: Codable, Equatable {
    public var folder: String
    public var originalMode: UInt16
    public var lockedAt: String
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

    /// Apply the lock. Idempotent: re-applies chmod if the state file already exists.
    @discardableResult
    public static func lock(_ folder: String) throws -> LockState {
        guard Paths.isDirectory(folder) else { throw BarrierError.message("not a directory: \(folder)") }
        let st: LockState
        if let existing = state(), existing.folder == folder {
            st = existing
        } else {
            guard let mode = Paths.mode(of: folder) else { throw BarrierError.message("cannot stat \(folder)") }
            st = LockState(folder: folder, originalMode: UInt16(mode), lockedAt: ISO8601DateFormatter().string(from: Date()))
            try FileManager.default.createDirectory(atPath: Paths.stateDir, withIntermediateDirectories: true)
            try JSONEncoder().encode(st).write(to: URL(fileURLWithPath: Paths.lockStatePath))
        }
        guard chmod(folder, lockedMode) == 0 else { throw BarrierError.message("chmod failed: \(String(cString: strerror(errno)))") }
        return st
    }

    /// Restore the recorded mode and forget the lock. Safe to call when not locked.
    public static func unlock(_ folder: String? = nil) throws -> Bool {
        guard let st = state() else { return false }
        if let f = folder, f != st.folder { return false }
        guard chmod(st.folder, mode_t(st.originalMode)) == 0 else { throw BarrierError.message("chmod restore failed: \(String(cString: strerror(errno)))") }
        try? FileManager.default.removeItem(atPath: Paths.lockStatePath)
        return true
    }

    /// True when the folder is recorded as locked but its mode bits no longer say so.
    public static func tampered(_ folder: String) -> Bool {
        guard isLocked(folder), let m = Paths.mode(of: folder) else { return false }
        return m != lockedMode
    }
}
