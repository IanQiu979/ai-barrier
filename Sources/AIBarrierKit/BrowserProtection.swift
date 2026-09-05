import Foundation
import CryptoKit

/// Path-free content inventory exposed to the browser extension. Folder keys are one-way digests
/// used only so a closed vault can retain its last known hashes across refreshes.
public struct BrowserHashManifest: Codable, Equatable {
    public var schemaVersion: Int
    public var updatedAt: Date
    public var folderHashes: [String: [String]]
    public var allowedHashes: [String]

    public init(schemaVersion: Int = 1, updatedAt: Date = Date(),
                folderHashes: [String: [String]] = [:], allowedHashes: [String] = []) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.folderHashes = folderHashes.mapValues { Array(Set($0.map { $0.lowercased() })).sorted() }
        self.allowedHashes = Array(Set(allowedHashes.map { $0.lowercased() })).sorted()
    }

    public var allHashes: Set<String> { Set(folderHashes.values.flatMap { $0 }) }
    public var blockedHashes: Set<String> { allHashes.subtracting(allowedHashes) }

    public static func load(path: String = Paths.browserManifestPath) throws -> BrowserHashManifest {
        guard let data = FileManager.default.contents(atPath: path) else { return BrowserHashManifest() }
        do { return try JSONDecoder().decode(BrowserHashManifest.self, from: data) }
        catch { throw BarrierError.message("invalid browser hash manifest at \(path): \(error)") }
    }

    public func save(path: String = Paths.browserManifestPath) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do { try encoder.encode(self).write(to: URL(fileURLWithPath: path), options: .atomic) }
        catch { throw BarrierError.message("could not save browser hash manifest at \(path): \(error)") }
    }
}

/// Per-file digest cache so the watcher's periodic refresh does not re-read every protected byte
/// on every cadence. Keyed by (device, inode, size, mtime): anything that cannot be stat'd, or
/// whose identity changed while it was being read, is hashed now and not cached, so a cache miss
/// always fails toward "still hashed and still protected" rather than toward a stale digest.
public final class BrowserHashCache {
    private struct Key: Hashable { var device: dev_t; var inode: ino_t }
    private struct Entry { var size: off_t; var seconds: Int; var nanoseconds: Int; var hash: String }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var touched: Set<Key> = []
    /// Digests actually computed (as opposed to served from the cache); tests assert on it.
    public private(set) var computed = 0
    /// Files currently remembered. A long-lived watcher over a churning folder would otherwise grow
    /// this map forever.
    public var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }

    public init() {}

    /// Forget every file the caller did not look at since the last prune. Dropping an entry can
    /// only cost a re-hash, never a missed file, so this stays on the fail-toward-protected side.
    public func pruneUntouched() {
        lock.lock()
        defer { lock.unlock() }
        entries = entries.filter { touched.contains($0.key) }
        touched.removeAll(keepingCapacity: true)
    }

    public func hash(file path: String) throws -> String {
        var before = stat()
        guard stat(path, &before) == 0 else { return try compute(path) }
        let key = Key(device: before.st_dev, inode: before.st_ino)
        lock.lock()
        touched.insert(key)
        let cached = entries[key]
        lock.unlock()
        if let cached, cached.size == before.st_size,
           cached.seconds == before.st_mtimespec.tv_sec, cached.nanoseconds == before.st_mtimespec.tv_nsec {
            return cached.hash
        }
        let digest = try compute(path)
        var after = stat()
        guard stat(path, &after) == 0, after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else { return digest }
        lock.lock()
        entries[key] = Entry(size: after.st_size, seconds: after.st_mtimespec.tv_sec,
                             nanoseconds: after.st_mtimespec.tv_nsec, hash: digest)
        lock.unlock()
        return digest
    }

    private func compute(_ path: String) throws -> String {
        let digest = try BrowserProtection.sha256(file: path)
        lock.lock(); computed += 1; lock.unlock()
        return digest
    }
}

public enum BrowserProtection {
    public static func sha256(file path: String) throws -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            throw BarrierError.message("cannot read file for browser hash: \(path)")
        }
        defer { try? handle.close() }
        var digest = SHA256()
        do {
            while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
                digest.update(data: data)
            }
        } catch { throw BarrierError.message("could not hash \(path): \(error)") }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func folderID(for folder: String) -> String {
        SHA256.hash(data: Data(Paths.realpath(folder).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Rebuild the manifest. A folder AI Barrier cannot *look at* keeps its last known hashes and
    /// is reported as a failure: "unreadable" must never be recorded as "nothing to protect", or a
    /// folder locked mode 000 during an incident would silently stop being blocked in the browser.
    /// `owner` chowns the result, so the root daemon can write the captain's manifest.
    @discardableResult
    public static func refresh(config: Config, path: String = Paths.browserManifestPath,
                               isMounted: (String) -> Bool = Vault.isMounted,
                               cache: BrowserHashCache = BrowserHashCache(),
                               owner: (uid: uid_t, gid: gid_t)? = nil) throws -> BrowserHashManifest {
        try StateLock.withFileLock(path + ".lock") {
            let old = try BrowserHashManifest.load(path: path)
            var folders: [String: [String]] = [:]
            var failures: [String] = []
            for item in config.folders {
                let id = folderID(for: item.folder)
                // A source AI Barrier cannot look at right now keeps whatever it is already known
                // to hold, and a source it has never looked at stays *absent*: an empty array is
                // the "nothing to protect" answer and would report full coverage to `doctor`.
                if item.isVault && !isMounted(item.folder) {
                    if let known = old.folderHashes[id] { folders[id] = known }
                    continue
                }
                guard Paths.isDirectory(item.folder) else {
                    if let known = old.folderHashes[id] { folders[id] = known }
                    continue
                }
                let scan = scan(folder: item.folder, cache: cache)
                // A file nobody could read must not blank out the rest of the folder, and it must
                // not freeze the folder either: keep everything just hashed *and* everything known
                // before, so content added after the bad file appeared is still blocked.
                if scan.failures.isEmpty {
                    folders[id] = scan.hashes.sorted()
                } else if let known = old.folderHashes[id] {
                    folders[id] = scan.hashes.union(known).sorted()
                } else if !scan.hashes.isEmpty {
                    folders[id] = scan.hashes.sorted()
                }
                // Otherwise the folder has never been scanned successfully and nothing was readable
                // now: leaving it out of the map keeps "we could not look" distinguishable from
                // "there is nothing here", which an empty array would not be.
                for failure in scan.failures { failures.append("\(item.folder): \(failure)") }
            }
            cache.pruneUntouched()
            let next = BrowserHashManifest(updatedAt: Date(), folderHashes: folders,
                                           allowedHashes: old.allowedHashes)
            try next.save(path: path)
            if let owner { adopt(path: path, owner: owner) }
            if !failures.isEmpty {
                throw BarrierError.message("\(failures.count) protected path(s) could not be read; every hash already known is still blocked, but content behind them is not covered — \(failures.joined(separator: "; "))")
            }
            return next
        }
    }

    /// Hand the manifest, its lock file and their directory to `owner`. The root daemon writes the
    /// login user's manifest; leaving it root-owned would break `browser grant` and, if the state
    /// directory did not exist yet, the native host's read.
    private static func adopt(path: String, owner: (uid: uid_t, gid: gid_t)) {
        for target in [(path as NSString).deletingLastPathComponent, path, path + ".lock"]
        where Paths.exists(target) {
            chown(target, owner.uid, owner.gid)
        }
    }

    public static func grant(file: String, manifestPath: String = Paths.browserManifestPath) throws -> String {
        try mutateGrant(file: file, manifestPath: manifestPath, allow: true)
    }

    public static func revoke(file: String, manifestPath: String = Paths.browserManifestPath) throws {
        _ = try mutateGrant(file: file, manifestPath: manifestPath, allow: false)
    }

    private static func mutateGrant(file: String, manifestPath: String, allow: Bool) throws -> String {
        let hash = try sha256(file: file)
        return try StateLock.withFileLock(manifestPath + ".lock") {
            var manifest = try BrowserHashManifest.load(path: manifestPath)
            guard manifest.allHashes.contains(hash) else {
                throw BarrierError.message("\(file) is not in the protected hash manifest; run `ai-barrier browser refresh` while its protected folder or vault is available")
            }
            var grants = Set(manifest.allowedHashes)
            if allow { grants.insert(hash) } else { grants.remove(hash) }
            manifest.allowedHashes = grants.sorted()
            manifest.updatedAt = Date()
            try manifest.save(path: manifestPath)
            return hash
        }
    }

    /// Everything that could be hashed, plus every path that could not. `FileManager.enumerator`
    /// skips unreadable directories silently, which would otherwise look exactly like a folder with
    /// no files in it, so failures are collected rather than swallowed — and collected rather than
    /// thrown, so one root-owned file cannot blank out (or freeze) the whole folder.
    static func scan(folder: String, cache: BrowserHashCache) -> (hashes: Set<String>, failures: [String]) {
        guard access(folder, R_OK | X_OK) == 0 else {
            return ([], ["cannot read protected folder \(folder) (\(String(cString: strerror(errno))))"])
        }
        let root = URL(fileURLWithPath: folder, isDirectory: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        var failures: [String] = []
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [],
            errorHandler: { url, error in
                failures.append("could not read \(url.path): \(error)")
                return true
            }) else {
            return ([], ["cannot enumerate protected folder \(folder)"])
        }
        var result = Set<String>()
        for case let url as URL in enumerator {
            if url.lastPathComponent == SpotlightProtection.marker { continue }
            do {
                let values = try url.resourceValues(forKeys: Set(keys))
                if values.isSymbolicLink == true || values.isRegularFile != true { continue }
                result.insert(try cache.hash(file: url.path))
            } catch {
                failures.append("could not hash \(url.path): \(error)")
            }
        }
        return (result, failures)
    }
}

/// Two-phase teardown for the browser boundary. The extension refuses uploads once it has seen the
/// barrier work (a lost native-host registration is a silent regression, not an uninstall), so the
/// only safe order is: announce the retirement while the host is still reachable, let the extension
/// acknowledge it and clear its durable state, and deregister the host only afterwards.
public struct BrowserRetirement: Codable, Equatable {
    public var retiredAt: Date
    public var acknowledgedAt: Date?

    public init(retiredAt: Date = Date(), acknowledgedAt: Date? = nil) {
        self.retiredAt = retiredAt
        self.acknowledgedAt = acknowledgedAt
    }

    public static func load(path: String = Paths.browserRetirementPath) -> BrowserRetirement? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(BrowserRetirement.self, from: data)
    }

    public func save(path: String = Paths.browserRetirementPath) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    public static func clear(path: String = Paths.browserRetirementPath) {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Called by the native host *after* the retirement has actually reached a Chrome profile.
    /// Stamping before the framed write succeeds would let a failed delivery look like a
    /// completed one, and the record is what gates deregistering the host.
    @discardableResult
    public static func recordAcknowledgement(path: String = Paths.browserRetirementPath,
                                             at instant: Date = Date()) -> BrowserRetirement? {
        guard var record = load(path: path) else { return nil }
        guard record.acknowledgedAt == nil else { return record }
        record.acknowledgedAt = instant
        try? record.save(path: path)
        return record
    }
}

/// Chrome native messaging frames one JSON object with a 32-bit little-endian byte count.
public enum NativeMessage {
    public static let maximumBytes = 1024 * 1024

    public static func frame(_ payload: Data) -> Data {
        var length = UInt32(payload.count).littleEndian
        var data = withUnsafeBytes(of: &length) { Data($0) }
        data.append(payload)
        return data
    }

    public static func unframe(_ data: Data) throws -> Data {
        guard data.count >= 4 else { throw BarrierError.message("native message is missing its length prefix") }
        let length = data.prefix(4).enumerated().reduce(UInt32(0)) { partial, pair in
            partial | (UInt32(pair.element) << UInt32(pair.offset * 8))
        }
        guard length <= maximumBytes else { throw BarrierError.message("native message exceeds \(maximumBytes) bytes") }
        guard data.count == Int(length) + 4 else { throw BarrierError.message("native message length does not match its payload") }
        return data.dropFirst(4)
    }

    public static func read(from handle: FileHandle) throws -> Data {
        let header = try readExactly(4, from: handle)
        let length = header.enumerated().reduce(UInt32(0)) { partial, pair in
            partial | (UInt32(pair.element) << UInt32(pair.offset * 8))
        }
        guard length <= maximumBytes else { throw BarrierError.message("native message exceeds \(maximumBytes) bytes") }
        return try readExactly(Int(length), from: handle)
    }

    public static func write(_ payload: Data, to handle: FileHandle) throws {
        try handle.write(contentsOf: frame(payload))
    }

    private static func readExactly(_ count: Int, from handle: FileHandle) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let part = try handle.read(upToCount: count - data.count), !part.isEmpty else {
                throw BarrierError.message("native message ended after \(data.count) of \(count) bytes")
            }
            data.append(part)
        }
        return data
    }
}

/// Installs Chrome's per-user native messaging declaration plus a tiny executable wrapper. Chrome
/// host manifests cannot carry command-line arguments, so the wrapper adds `browser native-host`.
public enum BrowserNativeHost {
    public static let name = "dev.ai_barrier.browser"
    public static let extensionID = "cpimhhlnleepplpojgbdedlmccbbmbmk"
    public static let extensionPublicKey = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAvoGsjImh8bfMN47WJ+xxGUaBO3glb/LKA6hONwy0Dv0YH/neQ3KMjgLAh86KON1PXPFKJejZDjzOyeNm030dlMtqNtgw2dX8v+Y5/YR51f4yYwhS+UQylvzDTGy1MTl2SoRY0d56E6SWYo8N6fCQGRh09lkxtzi75A2eqVoXivZRTh6EyenGvgyyQ5PyGeNIH2pCxCMpy7L4b/Zr98nk+MvBXtBP3T9qEViwNSaYplnMM7gsMRpfhBtHznVdczZqrgIaeWPPd3nqVKRLLuznEN1JCt7b7fGy0WLbYEf0uGSECjwkgcDWwLNoO/G73ZdgUxxZT8HzQSX7Hn3bDY0rtwIDAQAB"

    public static func hostPath(stateDir: String = Paths.stateDir) -> String {
        stateDir + "/browser-native-host"
    }

    public static func manifestDir(home: String = Paths.home) -> String {
        home + "/Library/Application Support/Google/Chrome/NativeMessagingHosts"
    }

    public static func manifestPath(home: String = Paths.home) -> String {
        manifestDir(home: home) + "/\(name).json"
    }

    /// Which manifest the *installed* host really reads. Chrome gives it no environment, so
    /// `install` bakes `AI_BARRIER_HOME` into the wrapper; anything diagnosing the boundary has to
    /// resolve the path the same way rather than assuming the stock one.
    /// The binary the installed wrapper `exec`s. Nothing can be announced to the extension once
    /// this is gone, however healthy the rest of the registration looks.
    public static func installedBinary(home: String = Paths.home,
                                       contents: (String) -> Data? = { FileManager.default.contents(atPath: $0) }) -> String? {
        guard let wrapper = wrapperScript(home: home, contents: contents) else { return nil }
        for line in wrapper.split(whereSeparator: \.isNewline) where line.hasPrefix("exec ") {
            let rest = line.dropFirst("exec ".count)
            guard let open = rest.firstIndex(of: "'"),
                  let close = rest[rest.index(after: open)...].firstIndex(of: "'") else { return nil }
            return String(rest[rest.index(after: open)..<close])
        }
        return nil
    }

    private static func wrapperScript(home: String, directory: String? = nil,
                                      contents: (String) -> Data?) -> String? {
        let declarationPath = (directory.map { $0 + "/\(name).json" }) ?? manifestPath(home: home)
        guard let declaration = contents(declarationPath),
              let object = try? JSONSerialization.jsonObject(with: declaration) as? [String: Any],
              let wrapperPath = object["path"] as? String else { return nil }
        return contents(wrapperPath).map { String(decoding: $0, as: UTF8.self) }
    }

    public static func installedManifestPath(home: String = Paths.home, directory: String? = nil,
                                             contents: (String) -> Data? = { FileManager.default.contents(atPath: $0) }) -> String? {
        guard let wrapper = wrapperScript(home: home, directory: directory, contents: contents) else { return nil }
        for line in wrapper.split(whereSeparator: \.isNewline) where line.hasPrefix("export AI_BARRIER_HOME=") {
            let value = line.dropFirst("export AI_BARRIER_HOME=".count).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if !value.isEmpty { return Paths.expand(value, home: home) + "/browser-manifest.json" }
        }
        return Paths.browserManifestPath(home: home)
    }

    /// The one state directory every browser command acts on, in precedence order: an explicitly
    /// set `AI_BARRIER_HOME` (or, with `directory`, the host registered *there*) always wins, so a
    /// scratch run can never read or write the captain's live state; otherwise the directory baked
    /// into the installed host's wrapper, so the writer and the extension's reader stay on one
    /// file; otherwise the account's default. Every command resolves through this, or the CLI
    /// reports a file the extension never reads.
    public static func resolvedStateDir(home: String = Paths.home, directory: String? = nil,
                                        environment: [String: String] = ProcessInfo.processInfo.environment,
                                        contents: (String) -> Data? = { FileManager.default.contents(atPath: $0) }) -> String {
        if let explicit = environment["AI_BARRIER_HOME"], !explicit.isEmpty {
            return Paths.expand(explicit, home: home)
        }
        if let installed = installedManifestPath(home: home, directory: directory, contents: contents) {
            return (installed as NSString).deletingLastPathComponent
        }
        return Paths.hostStateDir(home: home)
    }

    /// Where the *installed* host looks for a retirement record. The wrapper bakes in the
    /// `AI_BARRIER_HOME` it was installed with, so a later CLI run with a different (or no)
    /// environment must still write the record the host actually reads, or the retirement is
    /// announced to a file nothing consults and the handshake can never complete. With no host
    /// registered there is nothing to announce to, so the caller's own state dir is the answer.
    public static func installedRetirementPath(home: String = Paths.home, directory: String? = nil,
                                               fallbackStateDir: String = Paths.stateDir,
                                               contents: (String) -> Data? = { FileManager.default.contents(atPath: $0) }) -> String {
        guard let installed = installedManifestPath(home: home, directory: directory, contents: contents) else {
            return fallbackStateDir + "/browser-retired.json"
        }
        return (installed as NSString).deletingLastPathComponent + "/browser-retired.json"
    }

    public static func manifestData(hostPath: String) throws -> Data {
        let object: [String: Any] = [
            "name": name,
            "description": "AI Barrier protected-file hash manifest",
            "path": hostPath,
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(extensionID)/"]
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    /// `directory` overrides where Chrome's host declaration lands: Chrome also reads
    /// `<user-data-dir>/NativeMessagingHosts`, which is how a scratch profile (the M6 acceptance
    /// run) registers the real host without touching the login user's Chrome.
    /// Remove Chrome's declaration and the wrapper it points at. Only ever called once the
    /// extension has acknowledged the retirement, or on an explicit `--purge`.
    @discardableResult
    public static func deregister(stateDir: String = Paths.stateDir, home: String = Paths.home,
                                  directory: String? = nil) -> [String] {
        var removed: [String] = []
        let declaration = (directory.map { $0 + "/\(name).json" }) ?? manifestPath(home: home)
        for path in [declaration, hostPath(stateDir: stateDir)] where Paths.exists(path) {
            if (try? FileManager.default.removeItem(atPath: path)) != nil { removed.append(path) }
        }
        return removed
    }

    @discardableResult
    public static func install(binary: String, stateDir: String = Paths.stateDir,
                               home: String = Paths.home, directory: String? = nil) throws -> String {
        let quote = { (value: String) in "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // Chrome launches this with no shell environment, so a non-default state dir / config has
        // to be baked in exactly as the launcher scripts and the LaunchAgent do.
        var lines = ["#!/bin/sh", "# AI Barrier Chrome native messaging host."]
        let environment = ProcessInfo.processInfo.environment
        for key in ["AI_BARRIER_HOME", "AI_BARRIER_CONFIG"] {
            if let value = environment[key], !value.isEmpty { lines.append("export \(key)=\(quote(value))") }
        }
        lines.append("exec \(quote(binary)) browser native-host")
        let host = hostPath(stateDir: stateDir)
        let wrapper = lines.joined(separator: "\n") + "\n"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try Data(wrapper.utf8).write(to: URL(fileURLWithPath: host), options: .atomic)
        guard chmod(host, 0o755) == 0 else {
            throw BarrierError.message("could not make native host executable: \(String(cString: strerror(errno)))")
        }
        let manifest = (directory.map { $0 + "/\(name).json" }) ?? manifestPath(home: home)
        try FileManager.default.createDirectory(atPath: (manifest as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try manifestData(hostPath: host).write(to: URL(fileURLWithPath: manifest), options: .atomic)
        return manifest
    }
}
