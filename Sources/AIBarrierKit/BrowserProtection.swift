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

    public static func refresh(config: Config, path: String = Paths.browserManifestPath,
                               isMounted: (String) -> Bool = Vault.isMounted) throws -> BrowserHashManifest {
        try StateLock.withFileLock(path + ".lock") {
            let old = try BrowserHashManifest.load(path: path)
            var folders: [String: [String]] = [:]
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
                folders[id] = try hashes(in: item.folder)
            }
            let next = BrowserHashManifest(updatedAt: Date(), folderHashes: folders,
                                           allowedHashes: old.allowedHashes)
            try next.save(path: path)
            return next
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

    private static func hashes(in folder: String) throws -> [String] {
        let root = URL(fileURLWithPath: folder, isDirectory: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                              options: []) else {
            throw BarrierError.message("cannot enumerate protected folder for browser hashes: \(folder)")
        }
        var result = Set<String>()
        for case let url as URL in enumerator {
            if url.lastPathComponent == SpotlightProtection.marker { continue }
            let values = try url.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true || values.isRegularFile != true { continue }
            result.insert(try sha256(file: url.path))
        }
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

    public static func manifestPath(home: String = Paths.home) -> String {
        home + "/Library/Application Support/Google/Chrome/NativeMessagingHosts/\(name).json"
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

    @discardableResult
    public static func install(binary: String, stateDir: String = Paths.stateDir,
                               home: String = Paths.home) throws -> String {
        let host = hostPath(stateDir: stateDir)
        let escaped = binary.replacingOccurrences(of: "'", with: "'\\''")
        let wrapper = "#!/bin/sh\nexec '\(escaped)' browser native-host\n"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try Data(wrapper.utf8).write(to: URL(fileURLWithPath: host), options: .atomic)
        guard chmod(host, 0o755) == 0 else {
            throw BarrierError.message("could not make native host executable: \(String(cString: strerror(errno)))")
        }
        let manifest = manifestPath(home: home)
        try FileManager.default.createDirectory(atPath: (manifest as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try manifestData(hostPath: host).write(to: URL(fileURLWithPath: manifest), options: .atomic)
        return manifest
    }
}
