import Foundation

/// An `open` window of the vault, recorded so `vault status`, the auto-closer and the watcher
/// agree on when it ends. Lives in the user's state dir; the root daemon never needs it (it
/// ejects on evidence from the kernel, not from this file).
public struct VaultSession: Codable, Equatable {
    public var id: String
    public var folder: String
    public var image: String
    public var openedAt: Date
    /// nil = until `vault close`.
    public var closesAt: Date?
    public var autoclosePid: Int32?

    public init(id: String = UUID().uuidString, folder: String, image: String, openedAt: Date = Date(), closesAt: Date?, autoclosePid: Int32? = nil) {
        self.id = id; self.folder = folder; self.image = image; self.openedAt = openedAt; self.closesAt = closesAt; self.autoclosePid = autoclosePid
    }
    public func expired(at now: Date = Date()) -> Bool { closesAt.map { now >= $0 } ?? false }
}

/// The encrypted sparse bundle behind a `closed-until-human` folder: create, attach at the folder
/// path, detach, and the facts the watcher needs (is it mounted, which device). All through
/// `hdiutil`, with the password on stdin (`-stdinpass`), never in argv.
public enum Vault {
    public static let hdiutil = "/usr/bin/hdiutil"
    public static let neverIndexMarker = ".metadata_never_index"
    public static let defaultSizeMB = 64 * 1024   // sparse: the ceiling, not what is allocated

    public static var sessionPath: String { Paths.stateDir + "/vault.json" }
    private static var sessionLockPath: String { Paths.stateDir + "/vault.lock" }

    /// 32 random bytes, base64: the image password (what M2 printed once as the recovery key; since
    /// M8 it is wrapped to the owner key and never shown).
    public static func generatePassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }

    // MARK: hdiutil

    @discardableResult
    static func run(_ argv: [String], stdin: String? = nil) throws -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        let inPipe = Pipe(); p.standardInput = inPipe
        try p.run()
        if let s = stdin { inPipe.fileHandleForWriting.write(s.data(using: .utf8)!) }
        try? inPipe.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Create the encrypted sparse bundle, mark its root `.metadata_never_index`, and exclude it
    /// from Time Machine. The volume name is what Finder shows.
    public static func create(image: String, volumeName: String, sizeMB: Int = defaultSizeMB, password: String) throws {
        guard !Paths.exists(image) else { throw BarrierError.message("already exists: \(image)") }
        try FileManager.default.createDirectory(atPath: (image as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let (st, out) = try run([hdiutil, "create", "-size", "\(sizeMB)m", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-volname", volumeName,
                                 "-encryption", "AES-256", "-stdinpass", "-quiet", image], stdin: password)
        guard st == 0 else { throw BarrierError.message("hdiutil create failed (\(st)): \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
        chmod(image, 0o700)
        let tmp = NSTemporaryDirectory() + "ai-barrier-vault-\(getpid())-\(UUID().uuidString.prefix(8))"
        var attached = false
        do {
            try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
            try attach(image: image, mountpoint: tmp, password: password)
            attached = true
            FileManager.default.createFile(atPath: tmp + "/" + neverIndexMarker, contents: nil)
            try detach(mountpoint: tmp, force: false)
            attached = false
            chmod(tmp, 0o700)   // detach sealed it
            try? FileManager.default.removeItem(atPath: tmp)
            try? excludeFromTimeMachine(image)
        } catch {
            if attached { try? detach(mountpoint: tmp, force: true) }
            chmod(tmp, 0o700)
            try? FileManager.default.removeItem(atPath: tmp)
            try? FileManager.default.removeItem(atPath: image)
            throw error
        }
    }

    /// While closed, the mount point is an ordinary empty directory; anything saved into it by
    /// mistake would be plaintext outside the vault, hidden under the mount the next time it opens.
    /// So the closed mount point is kept mode 000 ("sealed"): `cat`, `ls` and writes fail with
    /// EACCES instead of ENOENT, and the mount goes over it regardless (diskarbitrationd mounts as
    /// root). Same-user processes can chmod it back — that is not a security boundary, only a
    /// guard against accidents; `doctor` and `vault open` report a non-empty mount point.
    public static let sealedMode: mode_t = 0
    public static func seal(mountpoint: String) {
        guard !isMounted(mountpoint), Paths.isDirectory(mountpoint) else { return }
        chmod(mountpoint, sealedMode)
    }
    /// Entries in a closed mount point other than Finder's own .DS_Store (readable through the seal
    /// because the owner may always chmod; restored afterwards).
    public static func strayEntries(in mountpoint: String) -> [String] {
        guard !isMounted(mountpoint), let m = Paths.mode(of: mountpoint) else { return [] }
        if m == sealedMode { chmod(mountpoint, 0o700) }
        defer { if m == sealedMode { chmod(mountpoint, sealedMode) } }
        return ((try? FileManager.default.contentsOfDirectory(atPath: mountpoint)) ?? []).filter { $0 != ".DS_Store" && $0 != neverIndexMarker }
    }

    /// `readOnly` attaches the volume read-only (`hdiutil attach -readonly`): the M8 "View" mode,
    /// where even the human cannot change or exfiltrate-by-edit what is open.
    public static func attach(image: String, mountpoint: String, password: String, readOnly: Bool = false) throws {
        guard Paths.isDirectory(image) else { throw BarrierError.message("no vault image at \(image)") }
        try FileManager.default.createDirectory(atPath: mountpoint, withIntermediateDirectories: true)
        if isMounted(mountpoint) { throw BarrierError.message("already mounted at \(mountpoint)") }
        let stray = strayEntries(in: mountpoint)
        if !stray.isEmpty { throw BarrierError.message("\(mountpoint) is not empty (\(stray.prefix(3).joined(separator: ", "))\(stray.count > 3 ? ", …" : "")); those files would be hidden under the mount. Move them out (or `vault migrate` them) first.") }
        var argv = [hdiutil, "attach", "-stdinpass", "-mountpoint", mountpoint, "-nobrowse", "-noautoopen"]
        if readOnly { argv.append("-readonly") }
        argv.append(image)
        let (st, out) = try run(argv, stdin: password)
        guard st == 0 else {
            let msg = out.trimmingCharacters(in: .whitespacesAndNewlines)
            throw BarrierError.message(msg.lowercased().contains("authentication") ? "wrong password for \(image)" : "hdiutil attach failed (\(st)): \(msg)")
        }
    }

    /// Eject. `force` revokes open files (readers get EIO, cwd/open get ENOENT; measured in
    /// docs/FINDINGS.md §15) and is what the watcher uses. A plain detach that fails because the
    /// volume is busy is retried with force.
    public static func detach(mountpoint: String, force: Bool) throws {
        guard isMounted(mountpoint) else { return }
        var argv = [hdiutil, "detach", "-quiet"]
        if force { argv.append("-force") }
        argv.append(mountpoint)
        var (st, out) = try run(argv)
        if st != 0 && !force {
            (st, out) = try run([hdiutil, "detach", "-quiet", "-force", mountpoint])
        }
        if st != 0 || isMounted(mountpoint) {
            // hdiutil sometimes cannot map the mount point back to its image once the volume is
            // half gone; unmount by path and detach by device instead.
            if let dev = device(of: mountpoint) {
                _ = try run(["/usr/sbin/diskutil", "unmount", "force", mountpoint])
                _ = try run([hdiutil, "detach", "-quiet", "-force", dev])
            }
            if isMounted(mountpoint) { throw BarrierError.message("detach failed (\(st)): \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
        }
        seal(mountpoint: mountpoint)
    }

    // MARK: Mount facts (statfs, no subprocess; the watcher asks every poll)

    /// True when `mountpoint` is itself the root of a mounted file system (rather than a plain
    /// directory on its parent's volume).
    public static func isMounted(_ mountpoint: String) -> Bool {
        var st = statfs()
        guard statfs(mountpoint, &st) == 0 else { return false }
        let on = withUnsafePointer(to: &st.f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
        return on == Paths.realpath(mountpoint)
    }

    /// The device node the mounted volume comes from (`/dev/diskNsM`), if mounted.
    public static func device(of mountpoint: String) -> String? {
        guard isMounted(mountpoint) else { return nil }
        var st = statfs()
        guard statfs(mountpoint, &st) == 0 else { return nil }
        return withUnsafePointer(to: &st.f_mntfromname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
    }

    /// The kernel's own "removable" flag on the mounted volume (MNT_REMOVABLE). Disk images carry
    /// it, yet TCC does not treat them as removable volumes (docs/FINDINGS.md §15).
    public static func isRemovable(_ mountpoint: String) -> Bool {
        var st = statfs()
        guard statfs(mountpoint, &st) == 0 else { return false }
        return st.f_flags & 0x200 != 0
    }

    // MARK: Time Machine

    /// Sticky exclusion (an xattr on the bundle; no sudo). Time Machine then never backs the
    /// vault up — a copy of the bundle plus its `.vaultkey` elsewhere, and the owner key, are the
    /// backup.
    public static func excludeFromTimeMachine(_ path: String) throws {
        let (st, out) = try run(["/usr/bin/tmutil", "addexclusion", path])
        guard st == 0 else { throw BarrierError.message("tmutil addexclusion failed: \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
    }
    public static func isExcludedFromTimeMachine(_ path: String) -> Bool {
        guard let (st, out) = try? run(["/usr/bin/tmutil", "isexcluded", path]) else { return false }
        return st == 0 && out.contains("[Excluded]")
    }

    // MARK: Migration helpers

    /// Copy a folder's contents (or one file) into the mounted vault with `ditto` (keeps xattrs,
    /// resource forks, permissions) and prove the copy with `diff -r` before the caller removes
    /// the original. `dest` is the destination *path* of the copy: the folder itself, or the
    /// file's new path. Returns the number of entries under `source` (1 for a file).
    public static func copyAndVerify(from source: String, to dest: String) throws -> Int {
        let (st, out) = try run(["/usr/bin/ditto", source, dest])
        guard st == 0 else { throw BarrierError.message("ditto failed: \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
        let (dst, dout) = try run(["/usr/bin/diff", "-rq", "--exclude=" + neverIndexMarker, "--exclude=.DS_Store", "--exclude=.fseventsd", "--exclude=.Spotlight-V100", "--exclude=.Trashes", source, dest])
        guard dst == 0 else { throw BarrierError.message("copy verification failed:\n" + dout.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard Paths.isDirectory(source) else { return 1 }
        var n = 0
        if let e = FileManager.default.enumerator(atPath: source) { while e.nextObject() != nil { n += 1 } }
        return n
    }

    /// The newest modification time under `root` (the root itself included): the M8 idle clock's
    /// evidence that someone is still working in an open item. Reads are invisible to it, so an
    /// open *View* session idles out on the timer alone unless the app records activity.
    public static func newestModification(under root: String) -> Date? {
        var newest: Date?
        let fm = FileManager.default
        let consider = { (path: String) in
            if let m = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date, newest.map({ m > $0 }) ?? true { newest = m }
        }
        consider(root)
        if let e = fm.enumerator(atPath: root) {
            while let rel = e.nextObject() as? String {
                if rel.hasPrefix(".fseventsd") || rel.hasPrefix(".Spotlight-V100") || rel.hasPrefix(".Trashes") { e.skipDescendants(); continue }
                consider(root + "/" + rel)
            }
        }
        return newest
    }

    // MARK: Session

    public static func sessions() -> [VaultSession] {
        guard let data = FileManager.default.contents(atPath: sessionPath) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let list = try? dec.decode([VaultSession].self, from: data) { return list }
        if let legacy = try? dec.decode(VaultSession.self, from: data) { return [legacy] }
        return []
    }

    public static func session(for folder: String) -> VaultSession? { sessions().first { $0.folder == folder } }

    public static func saveSession(_ s: VaultSession) throws {
        try withSessionMutationLock {
            var all = sessions()
            all.removeAll { $0.folder == s.folder }
            all.append(s)
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try enc.encode(all).write(to: URL(fileURLWithPath: sessionPath), options: .atomic)
            chmod(sessionPath, 0o600)
        }
    }
    public static func clearSession(folder: String) {
        try? withSessionMutationLock {
            let remaining = sessions().filter { $0.folder != folder }
            guard !remaining.isEmpty else {
                try? FileManager.default.removeItem(atPath: sessionPath)
                return
            }
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try enc.encode(remaining).write(to: URL(fileURLWithPath: sessionPath), options: .atomic)
            chmod(sessionPath, 0o600)
        }
    }

    /// Session helpers are separate processes. Serialize their read-modify-write cycles so one
    /// vault closing cannot erase another vault's concurrently-created session.
    private static func withSessionMutationLock<T>(_ body: () throws -> T) throws -> T {
        try StateLock.withFileLock(sessionLockPath, body)
    }
}
