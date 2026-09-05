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
        guard canonical != "/" && canonical != Paths.realpath(home) else {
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

    public static func isApplied(to item: ProtectedFolder) -> Bool {
        switch item.indexing {
        case .metadataNeverIndex:
            return Paths.exists(item.folder + "/" + marker)
        case .noIndexSuffix:
            return item.folder.lowercased().hasSuffix(".noindex")
        }
    }
}
