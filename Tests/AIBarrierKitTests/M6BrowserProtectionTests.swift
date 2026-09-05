import XCTest
@testable import AIBarrierKit

final class M6BrowserProtectionTests: XCTestCase {
    private func scratch(_ name: String) throws -> String {
        let root = NSTemporaryDirectory() + "ai-barrier-m6-browser-\(getpid())-\(name)"
        try? FileManager.default.removeItem(atPath: root)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: root) }
        return root
    }

    func testRenamedMovedCopyHasSameHashAndUnrelatedFileDoesNot() throws {
        let root = try scratch("content")
        let original = root + "/budget.txt"
        let renamed = root + "/innocent-name.dat"
        let unrelated = root + "/public.txt"
        try Data("protected facts\n".utf8).write(to: URL(fileURLWithPath: original))
        try FileManager.default.copyItem(atPath: original, toPath: renamed)
        try Data("ordinary upload\n".utf8).write(to: URL(fileURLWithPath: unrelated))

        let protectedHash = try BrowserProtection.sha256(file: original)

        XCTAssertEqual(try BrowserProtection.sha256(file: renamed), protectedHash)
        XCTAssertNotEqual(try BrowserProtection.sha256(file: unrelated), protectedHash)
    }

    func testRefreshStoresHashesWithoutLeakingProtectedPaths() throws {
        let root = try scratch("manifest")
        let folder = root + "/Private"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let file = folder + "/strategy.txt"
        try Data("launch plan\n".utf8).write(to: URL(fileURLWithPath: file))
        _ = try SpotlightProtection.apply(to: folder, policy: .metadataNeverIndex)
        let config = Config(folders: [ProtectedFolder(path: folder)], tools: [])

        let manifest = try BrowserProtection.refresh(config: config, path: manifestPath)
        let hash = try BrowserProtection.sha256(file: file)
        let encoded = try XCTUnwrap(String(data: FileManager.default.contents(atPath: manifestPath)!, encoding: .utf8))

        XCTAssertEqual(manifest.allHashes, Set([hash]))
        XCTAssertFalse(encoded.contains(folder))
        XCTAssertFalse(encoded.contains("strategy.txt"))
    }

    func testRefreshIncludesFilesInsideDocumentPackages() throws {
        let root = try scratch("package")
        let folder = root + "/Private"
        let package = folder + "/Plan.pages"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: package, withIntermediateDirectories: true)
        let file = package + "/Index.zip"
        try Data("packaged protected content\n".utf8).write(to: URL(fileURLWithPath: file))

        let manifest = try BrowserProtection.refresh(
            config: Config(folders: [ProtectedFolder(path: folder)], tools: []),
            path: manifestPath
        )

        XCTAssertTrue(manifest.blockedHashes.contains(try BrowserProtection.sha256(file: file)))
    }

    func testExplicitGrantSubtractsOnlyThatContentHash() throws {
        let root = try scratch("grant")
        let folder = root + "/Private"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let granted = folder + "/share.txt"
        let blocked = folder + "/keep.txt"
        try Data("share this\n".utf8).write(to: URL(fileURLWithPath: granted))
        try Data("keep this\n".utf8).write(to: URL(fileURLWithPath: blocked))
        let config = Config(folders: [ProtectedFolder(path: folder)], tools: [])
        _ = try BrowserProtection.refresh(config: config, path: manifestPath)

        let grantedHash = try BrowserProtection.grant(file: granted, manifestPath: manifestPath)
        let afterGrant = try BrowserHashManifest.load(path: manifestPath)

        XCTAssertFalse(afterGrant.blockedHashes.contains(grantedHash))
        XCTAssertTrue(afterGrant.blockedHashes.contains(try BrowserProtection.sha256(file: blocked)))

        try BrowserProtection.revoke(file: granted, manifestPath: manifestPath)
        XCTAssertTrue(try BrowserHashManifest.load(path: manifestPath).blockedHashes.contains(grantedHash))
    }

    func testRefreshRetainsClosedVaultHashes() throws {
        let root = try scratch("closed-vault")
        let folder = root + "/Vault"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let item = ProtectedFolder(path: folder, mode: .closedUntilHuman,
                                   vault: VaultConfig(image: root + "/Vault.sparsebundle"))
        let id = BrowserProtection.folderID(for: folder)
        let known = String(repeating: "a", count: 64)
        try BrowserHashManifest(folderHashes: [id: [known]]).save(path: manifestPath)

        let refreshed = try BrowserProtection.refresh(
            config: Config(folders: [item], tools: []), path: manifestPath,
            isMounted: { _ in false }
        )

        XCTAssertEqual(refreshed.allHashes, Set([known]))
    }

    func testNativeMessageFrameUsesChromesLittleEndianLengthPrefix() throws {
        let payload = Data(#"{"request":"manifest"}"#.utf8)
        let framed = NativeMessage.frame(payload)

        XCTAssertEqual(Array(framed.prefix(4)), [22, 0, 0, 0])
        XCTAssertEqual(try NativeMessage.unframe(framed), payload)
        XCTAssertThrowsError(try NativeMessage.unframe(Data([8, 0, 0, 0, 1, 2])))
    }

    func testWatcherRefreshesManifestOnACadenceRatherThanEveryPoll() {
        let config = Config(folders: [ProtectedFolder(path: "/tmp/missing-m6-folder")], tools: [])
        let sink = EventSink(notify: false)
        sink.quiet = true
        let watcher = Watcher(config: config, sink: sink)
        watcher.snapshot = { _ in [] }
        watcher.folderExists = { _ in false }
        var instant = Date(timeIntervalSince1970: 100)
        watcher.now = { instant }
        var refreshes = 0
        watcher.browserManifestRefresh = { refreshes += 1 }
        watcher.browserManifestInterval = 10

        watcher.tick()
        watcher.tick()
        instant = Date(timeIntervalSince1970: 111)
        watcher.tick()

        XCTAssertEqual(refreshes, 2)
    }

    func testNativeHostManifestAllowsOnlyTheStableUnpackedExtension() throws {
        let data = try BrowserNativeHost.manifestData(hostPath: "/Users/test/.ai-barrier/browser-native-host")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(BrowserNativeHost.extensionID, "cpimhhlnleepplpojgbdedlmccbbmbmk")
        XCTAssertEqual(object["name"] as? String, "dev.ai_barrier.browser")
        XCTAssertEqual(object["path"] as? String, "/Users/test/.ai-barrier/browser-native-host")
        XCTAssertEqual(object["allowed_origins"] as? [String],
                       ["chrome-extension://cpimhhlnleepplpojgbdedlmccbbmbmk/"])
    }
}
