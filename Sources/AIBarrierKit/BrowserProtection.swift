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
    /// Digests actually computed (as opposed to served from the cache); tests assert on it.
    public private(set) var computed = 0

    public init() {}

    public func hash(file path: String) throws -> String {
        var before = stat()
        guard stat(path, &before) == 0 else { return try compute(path) }
        let key = Key(device: before.st_dev, inode: before.st_ino)
        lock.lock()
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
                if item.isVault && !isMounted(item.folder) {
                    folders[id] = old.folderHashes[id] ?? []
                    continue
                }
                guard Paths.isDirectory(item.folder) else {
                    folders[id] = old.folderHashes[id] ?? []
                    continue
                }
                do { folders[id] = try hashes(in: item.folder, cache: cache) }
                catch {
                    folders[id] = old.folderHashes[id] ?? []
                    failures.append("\(item.folder): \(error)")
                }
            }
            let next = BrowserHashManifest(updatedAt: Date(), folderHashes: folders,
                                           allowedHashes: old.allowedHashes)
            try next.save(path: path)
            if let owner { adopt(path: path, owner: owner) }
            if !failures.isEmpty {
                throw BarrierError.message("kept the last known protected hashes for \(failures.count) unreadable folder(s); the browser boundary still blocks them — \(failures.joined(separator: "; "))")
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

    /// Throws rather than returning a short list whenever any part of the tree could not be read:
    /// `FileManager.enumerator` skips unreadable directories silently, which would otherwise look
    /// exactly like a folder with no files in it.
    private static func hashes(in folder: String, cache: BrowserHashCache) throws -> [String] {
        guard access(folder, R_OK | X_OK) == 0 else {
            throw BarrierError.message("cannot read protected folder for browser hashes: \(folder) (\(String(cString: strerror(errno))))")
        }
        let root = URL(fileURLWithPath: folder, isDirectory: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        var unreadable: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [],
            errorHandler: { url, error in
                unreadable = BarrierError.message("could not read \(url.path): \(error)")
                return false
            }) else {
            throw BarrierError.message("cannot enumerate protected folder for browser hashes: \(folder)")
        }
        var result = Set<String>()
        for case let url as URL in enumerator {
            if url.lastPathComponent == SpotlightProtection.marker { continue }
            let values = try url.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true || values.isRegularFile != true { continue }
            result.insert(try cache.hash(file: url.path))
        }
        if let unreadable { throw unreadable }
        return result.sorted()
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
