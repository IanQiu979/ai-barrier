import Foundation

/// Filesystem mechanisms understood by Spotlight. They are indexing controls, not access controls.
public enum SpotlightProtection {
    public static let marker = ".metadata_never_index"

    /// Apply `policy`, returning the effective directory path. The suffix policy renames exactly
    /// one directory and refuses to merge with or overwrite an existing destination.
    @discardableResult
    public static func apply(to folder: String, policy: IndexingPolicy, home: String = Paths.home) throws -> String {
        guard Paths.isDirectory(folder) else { throw BarrierError.message("not a directory: \(folder)") }
        let canonical = Paths.realpath(folder)
        let realHome = Paths.realpath(home)
        guard canonical != "/" && canonical != realHome && !Paths.isInside(realHome, folder: canonical) else {
            throw BarrierError.message("Refusing to apply an indexing policy to \(folder): whole-disk / whole-home protection is out of scope")
        }
        switch policy {
        case .metadataNeverIndex:
            let path = folder + "/" + marker
            if !FileManager.default.fileExists(atPath: path),
               !FileManager.default.createFile(atPath: path, contents: Data()) {
                throw BarrierError.message("could not create Spotlight marker: \(path)")
            }
            return folder
        case .noIndexSuffix:
            if folder.lowercased().hasSuffix(".noindex") { return folder }
            let destination = folder + ".noindex"
            guard !Paths.exists(destination) else {
                throw BarrierError.message("cannot rename \(folder): \(destination) already exists")
            }
            do { try FileManager.default.moveItem(atPath: folder, toPath: destination) }
            catch { throw BarrierError.message("could not rename \(folder) to \(destination): \(error)") }
            return destination
        }
    }

    public struct MarkerRepair {
        public var applied: [String] = []
        public var failures: [(folder: String, message: String)] = []
    }

    /// Create the `.metadata_never_index` marker for every present, non-vault folder that a policy
    /// says should carry one. A config written before Spotlight protection existed carries no
    /// marker, and nothing else on the install/watch path creates one, so `doctor` would fail until
    /// the user ran `spotlight apply` per folder. A vault is skipped on purpose: `apply` refuses a
    /// mounted one and a closed one is a sealed mount point. `owner` chowns what it creates, so the
    /// root daemon does not leave a root-owned marker inside the captain's folder.
    @discardableResult
    public static func ensureApplied(config: Config, owner: (uid: uid_t, gid: gid_t)? = nil) -> MarkerRepair {
        var repair = MarkerRepair()
        for item in config.folders where !item.isVault && item.indexing == .metadataNeverIndex {
            guard Paths.isDirectory(item.folder), !isApplied(to: item) else { continue }
            do {
                _ = try apply(to: item.folder, policy: .metadataNeverIndex)
                let path = item.folder + "/" + marker
                if let owner { chown(path, owner.uid, owner.gid) }
                repair.applied.append(path)
            } catch {
                repair.failures.append((item.folder, "\(error)"))
            }
        }
        return repair
    }

    public static func isApplied(to item: ProtectedFolder) -> Bool {
        switch item.indexing {
        case .metadataNeverIndex:
            return Paths.exists(item.folder + "/" + marker)
        case .noIndexSuffix:
            return item.folder.lowercased().hasSuffix(".noindex")
        }
    }
}
