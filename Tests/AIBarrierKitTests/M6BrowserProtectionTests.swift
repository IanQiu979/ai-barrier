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
        watcher.waitForPendingBrowserRefresh()
        watcher.tick()
        watcher.waitForPendingBrowserRefresh()
        instant = Date(timeIntervalSince1970: 111)
        watcher.tick()
        watcher.waitForPendingBrowserRefresh()

        XCTAssertEqual(refreshes, 2)
    }

    /// review-2: an unreadable folder must never be recorded as "nothing to protect".
    func testUnreadableFolderKeepsItsHashesInsteadOfSilentlyUnprotectingThem() throws {
        let root = try scratch("unreadable")
        let folder = root + "/Private"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let file = folder + "/secret.txt"
        try Data("do not upload\n".utf8).write(to: URL(fileURLWithPath: file))
        let config = Config(folders: [ProtectedFolder(path: folder)], tools: [])
        let hash = try BrowserProtection.sha256(file: file)
        _ = try BrowserProtection.refresh(config: config, path: manifestPath)

        // Exactly what `FolderLock` does to a folder when the watcher catches an offender.
        XCTAssertEqual(chmod(folder, 0), 0)
        addTeardownBlock { chmod(folder, 0o755) }

        XCTAssertThrowsError(try BrowserProtection.refresh(config: config, path: manifestPath))
        XCTAssertEqual(try BrowserHashManifest.load(path: manifestPath).blockedHashes, Set([hash]))
    }

    func testUnreadableSubdirectoryDoesNotShortenTheManifest() throws {
        let root = try scratch("unreadable-child")
        let folder = root + "/Private"
        let child = folder + "/Deeper"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: child, withIntermediateDirectories: true)
        try Data("top level\n".utf8).write(to: URL(fileURLWithPath: folder + "/a.txt"))
        try Data("nested\n".utf8).write(to: URL(fileURLWithPath: child + "/b.txt"))
        let config = Config(folders: [ProtectedFolder(path: folder)], tools: [])
        _ = try BrowserProtection.refresh(config: config, path: manifestPath)
        let before = try BrowserHashManifest.load(path: manifestPath).blockedHashes
        XCTAssertEqual(before.count, 2)

        XCTAssertEqual(chmod(child, 0), 0)
        addTeardownBlock { chmod(child, 0o755) }

        XCTAssertThrowsError(try BrowserProtection.refresh(config: config, path: manifestPath))
        XCTAssertEqual(try BrowserHashManifest.load(path: manifestPath).blockedHashes, before)
    }

    /// review2-2: an absent manifest is "the barrier never ran here", not "nothing to protect".
    func testNativeHostRefusesToAnswerWhenNoManifestHasEverBeenWritten() throws {
        let root = try scratch("native-host-absent")
        let binary = productsDirectory.appendingPathComponent("ai-barrier").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "CLI not built")

        let absent = try nativeHostReply(binary: binary, stateDir: root + "/empty")
        XCTAssertNotNil(absent["error"], "a missing manifest must be an error, not an ok empty list")
        XCTAssertEqual(absent["blockedHashes"] as? [String], [])

        let folder = root + "/Private"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("protected\n".utf8).write(to: URL(fileURLWithPath: folder + "/a.txt"))
        try BrowserProtection.refresh(config: Config(folders: [ProtectedFolder(path: folder)], tools: []),
                                      path: root + "/written/browser-manifest.json")

        let present = try nativeHostReply(binary: binary, stateDir: root + "/written")
        XCTAssertNil(present["error"])
        XCTAssertEqual(present["blockedHashes"] as? [String],
                       [try BrowserProtection.sha256(file: folder + "/a.txt")])
    }

    /// review4-2: the fail-closed state must have a supported exit, and the host may only be
    /// deregistered after the extension has been told to stop blocking.
    func testRetirementIsAnnouncedThroughTheHostBeforeItCanBeDeregistered() throws {
        let root = try scratch("retirement")
        let binary = productsDirectory.appendingPathComponent("ai-barrier").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "CLI not built")
        let stateDir = root + "/state"
        let folder = root + "/Private"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("protected\n".utf8).write(to: URL(fileURLWithPath: folder + "/a.txt"))
        try BrowserProtection.refresh(config: Config(folders: [ProtectedFolder(path: folder)], tools: []),
                                      path: stateDir + "/browser-manifest.json")
        let retirementPath = stateDir + "/browser-retired.json"

        let serving = try nativeHostReply(binary: binary, stateDir: stateDir)
        XCTAssertNil(serving["retired"])
        XCTAssertEqual(serving["blockedHashes"] as? [String],
                       [try BrowserProtection.sha256(file: folder + "/a.txt")])
        XCTAssertNil(BrowserRetirement.load(path: retirementPath), "nothing is retired yet")

        try BrowserRetirement(retiredAt: Date()).save(path: retirementPath)
        let announced = try nativeHostReply(binary: binary, stateDir: stateDir)

        XCTAssertEqual(announced["retired"] as? Bool, true)
        XCTAssertEqual(announced["blockedHashes"] as? [String], [])
        XCTAssertNotNil(BrowserRetirement.load(path: retirementPath)?.acknowledgedAt,
                        "the host records that the extension was actually told")
    }

    /// review5-1: a retirement record makes the host answer "retired" forever, so it can never be
    /// left in place while everything else reports healthy. review6-4: while the documented
    /// two-step teardown is in progress that is a warning, not a failing exit code.
    func testDoctorReportsAPendingRetirementWithTheHostStillRegistered() throws {
        let root = try scratch("retirement-doctor")
        let layout = SystemLayout.harness(root: root)
        let account = Account(name: "captain", uid: getuid(), gid: getgid(), home: root + "/Users/captain")
        let stateDir = account.home + "/.ai-barrier"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try BrowserHashManifest().save(path: stateDir + "/browser-manifest.json")
        _ = try BrowserNativeHost.install(binary: root + "/ai-barrier", stateDir: stateDir, home: account.home)
        XCTAssertFalse(Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account })
            .contains { $0.name == "browser retirement" }, "nothing is retired yet")

        try BrowserRetirement(retiredAt: Date()).save(path: Paths.browserRetirementPath(home: account.home))
        let pending = Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account })
        XCTAssertTrue(pending.contains { $0.verdict == .warn && $0.name == "browser retirement" },
                      "an announced-but-unfinished retirement must not read as healthy: \(pending.map(\.line))")

        // Finishing the teardown is a legitimate end state, not a failure.
        _ = BrowserNativeHost.deregister(stateDir: stateDir, home: account.home)
        let finished = Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account })
        XCTAssertTrue(finished.contains { $0.verdict == .info && $0.name == "browser retirement" })
    }

    func testClearingARetirementDeletesTheRecordSoTheHostStopsAnsweringRetired() throws {
        let root = try scratch("retirement-clear")
        let binary = productsDirectory.appendingPathComponent("ai-barrier").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "CLI not built")
        let stateDir = root + "/state"
        let folder = root + "/Private"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("protected\n".utf8).write(to: URL(fileURLWithPath: folder + "/a.txt"))
        try BrowserProtection.refresh(config: Config(folders: [ProtectedFolder(path: folder)], tools: []),
                                      path: stateDir + "/browser-manifest.json")
        let record = stateDir + "/browser-retired.json"
        try BrowserRetirement(retiredAt: Date()).save(path: record)
        XCTAssertEqual(try nativeHostReply(binary: binary, stateDir: stateDir)["retired"] as? Bool, true)

        BrowserRetirement.clear(path: record)

        XCTAssertFalse(Paths.exists(record), "clearing must delete the record, not just ignore it")
        let reply = try nativeHostReply(binary: binary, stateDir: stateDir)
        XCTAssertNil(reply["retired"])
        XCTAssertEqual(reply["blockedHashes"] as? [String], [try BrowserProtection.sha256(file: folder + "/a.txt")])
    }

    /// review5-2: the record the daemon writes and the one the host reads must be the same file.
    func testRetirementPathFollowsTheSameStateDirAsTheManifestUnderACustomHome() throws {
        let root = try scratch("retirement-path")
        let home = root + "/Users/captain"
        let custom = root + "/scratch-state"
        XCTAssertEqual(Paths.browserRetirementPath(home: home), home + "/.ai-barrier/browser-retired.json")
        XCTAssertEqual((Paths.browserRetirementPath(home: home) as NSString).deletingLastPathComponent,
                       (Paths.browserManifestPath(home: home) as NSString).deletingLastPathComponent)

        setenv("AI_BARRIER_HOME", custom, 1)
        addTeardownBlock { unsetenv("AI_BARRIER_HOME") }

        XCTAssertEqual(Paths.browserRetirementPath, custom + "/browser-retired.json")
        XCTAssertEqual((Paths.browserRetirementPath as NSString).deletingLastPathComponent,
                       (Paths.browserManifestPath as NSString).deletingLastPathComponent,
                       "the host reads both out of one state dir; the writer must not diverge")
    }

    /// review6-1: a delivery that never reached Chrome must not read as acknowledged, because the
    /// acknowledgement is what unlocks deregistering the host.
    func testRetirementIsOnlyAcknowledgedAfterTheHostActuallyAnswers() throws {
        let root = try scratch("retirement-ack")
        let binary = productsDirectory.appendingPathComponent("ai-barrier").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "CLI not built")
        let stateDir = root + "/state"
        let record = stateDir + "/browser-retired.json"
        try BrowserRetirement(retiredAt: Date()).save(path: record)
        XCTAssertNil(BrowserRetirement.load(path: record)?.acknowledgedAt)

        // Merely loading the record (what the host does before writing) must not stamp it.
        XCTAssertNil(BrowserRetirement.load(path: record)?.acknowledgedAt)

        let reply = try nativeHostReply(binary: binary, stateDir: stateDir)
        XCTAssertEqual(reply["retired"] as? Bool, true)
        let acknowledged = try XCTUnwrap(BrowserRetirement.load(path: record)?.acknowledgedAt)

        // A second profile connecting later must not move the stamp: it records the first delivery.
        _ = try nativeHostReply(binary: binary, stateDir: stateDir)
        XCTAssertEqual(BrowserRetirement.load(path: record)?.acknowledgedAt, acknowledged)
    }

    /// review6-2: a folder that has never been hashed must stay absent, not be recorded as empty.
    func testNeverScannedFolderIsAbsentFromTheManifestRatherThanEmpty() throws {
        let root = try scratch("never-scanned")
        let folder = root + "/Private"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("secret\n".utf8).write(to: URL(fileURLWithPath: folder + "/a.txt"))
        XCTAssertEqual(chmod(folder, 0), 0)
        addTeardownBlock { chmod(folder, 0o755) }
        let config = Config(folders: [ProtectedFolder(path: folder)], tools: [])
        let id = BrowserProtection.folderID(for: folder)

        XCTAssertThrowsError(try BrowserProtection.refresh(config: config, path: manifestPath))

        let manifest = try BrowserHashManifest.load(path: manifestPath)
        XCTAssertNil(manifest.folderHashes[id],
                     "unreadable-on-first-scan must not be recorded as a folder with nothing to protect")

        // Doctor names it rather than reporting a healthy, fully covered install.
        let account = Account(name: "captain", uid: getuid(), gid: getgid(), home: root + "/Users/captain")
        let stateDir = account.home + "/.ai-barrier"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: manifestPath, toPath: stateDir + "/browser-manifest.json")
        setenv("AI_BARRIER_HOME", stateDir, 1)
        addTeardownBlock { unsetenv("AI_BARRIER_HOME") }
        _ = try BrowserNativeHost.install(binary: root + "/ai-barrier", stateDir: stateDir, home: account.home)
        let checks = Doctor.browserChecks(layout: SystemLayout.harness(root: root), account: account,
                                          lookup: { _ in account }, config: config)
        XCTAssertFalse(checks.contains { $0.verdict == .fail }, checks.map(\.line).joined(separator: "\n"))

        XCTAssertTrue(checks.contains { $0.verdict == .warn && $0.name == "browser coverage" },
                      "a never-scanned folder must be reported: \(checks.map(\.line))")

        XCTAssertEqual(chmod(folder, 0o755), 0)
        _ = try BrowserProtection.refresh(config: config, path: manifestPath)
        XCTAssertEqual(try BrowserHashManifest.load(path: manifestPath).folderHashes[id],
                       [try BrowserProtection.sha256(file: folder + "/a.txt")])
    }

    /// review6-4: the documented two-step teardown window is a transition, not a failure.
    func testAnInProgressRetirementWarnsButAnAbandonedOneFails() throws {
        let root = try scratch("retirement-age")
        let layout = SystemLayout.harness(root: root)
        let account = Account(name: "captain", uid: getuid(), gid: getgid(), home: root + "/Users/captain")
        let stateDir = account.home + "/.ai-barrier"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try BrowserHashManifest().save(path: stateDir + "/browser-manifest.json")
        _ = try BrowserNativeHost.install(binary: root + "/ai-barrier", stateDir: stateDir, home: account.home)
        let announced = Date(timeIntervalSince1970: 1_000_000)
        try BrowserRetirement(retiredAt: announced).save(path: Paths.browserRetirementPath(home: account.home))

        let inProgress = Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account },
                                              now: { announced.addingTimeInterval(60) })
        let warning = try XCTUnwrap(inProgress.first { $0.name == "browser retirement" })
        XCTAssertEqual(warning.verdict, .warn, "a teardown in progress must not exit doctor non-zero")

        let abandoned = Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account },
                                             now: { announced.addingTimeInterval(Doctor.abandonedRetirementAfter + 60) })
        XCTAssertEqual(try XCTUnwrap(abandoned.first { $0.name == "browser retirement" }).verdict, .fail)
    }

    /// review6-3: nothing can announce a retirement once the wrapper's exec target is gone.
    func testInstalledBinaryIsReadableFromTheWrapperSoAMissingHostCanBeDetected() throws {
        let root = try scratch("wrapper-binary")
        let stateDir = root + "/state"
        let binary = root + "/bin/ai-barrier"
        try FileManager.default.createDirectory(atPath: root + "/bin", withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: binary))
        _ = try BrowserNativeHost.install(binary: binary, stateDir: stateDir, home: root)

        XCTAssertEqual(BrowserNativeHost.installedBinary(home: root), binary)
        XCTAssertTrue(Paths.exists(try XCTUnwrap(BrowserNativeHost.installedBinary(home: root))))

        try FileManager.default.removeItem(atPath: binary)
        XCTAssertEqual(BrowserNativeHost.installedBinary(home: root), binary)
        XCTAssertFalse(Paths.exists(try XCTUnwrap(BrowserNativeHost.installedBinary(home: root))),
                       "uninstall must be able to see that the announcement could not be served")
    }

    func testDeregisterRemovesBothTheDeclarationAndTheWrapperItPointsAt() throws {
        let root = try scratch("deregister")
        let stateDir = root + "/state"
        let hostDir = root + "/hosts"
        let declaration = try BrowserNativeHost.install(binary: root + "/ai-barrier", stateDir: stateDir,
                                                        home: root, directory: hostDir)
        let wrapper = BrowserNativeHost.hostPath(stateDir: stateDir)
        XCTAssertTrue(Paths.exists(declaration) && Paths.exists(wrapper))

        let removed = BrowserNativeHost.deregister(stateDir: stateDir, home: root, directory: hostDir)

        XCTAssertEqual(Set(removed), Set([declaration, wrapper]))
        XCTAssertFalse(Paths.exists(declaration))
        XCTAssertFalse(Paths.exists(wrapper))
        XCTAssertTrue(BrowserNativeHost.deregister(stateDir: stateDir, home: root, directory: hostDir).isEmpty)
    }

    /// review4-4: a long-lived watcher over a churning folder must not grow the cache forever.
    func testHashCacheForgetsFilesThatNoLongerExist() throws {
        let root = try scratch("cache-prune")
        let folder = root + "/Private"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let keeper = folder + "/keeper.txt"
        try Data("keeper\n".utf8).write(to: URL(fileURLWithPath: keeper))
        for index in 0..<5 {
            try Data("churn \(index)\n".utf8).write(to: URL(fileURLWithPath: folder + "/churn-\(index).txt"))
        }
        let config = Config(folders: [ProtectedFolder(path: folder)], tools: [])
        let cache = BrowserHashCache()
        _ = try BrowserProtection.refresh(config: config, path: manifestPath, cache: cache)
        XCTAssertEqual(cache.count, 6)

        for index in 0..<5 { try FileManager.default.removeItem(atPath: folder + "/churn-\(index).txt") }
        let manifest = try BrowserProtection.refresh(config: config, path: manifestPath, cache: cache)

        XCTAssertEqual(cache.count, 1, "entries for vanished files must not accumulate")
        XCTAssertEqual(manifest.blockedHashes, Set([try BrowserProtection.sha256(file: keeper)]))
    }

    private var productsDirectory: URL {
        Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
    }

    /// Speaks Chrome's stdio framing to the real `browser native-host` command and decodes its reply.
    /// review7-1: a source that has never been scanned because it was unavailable must stay absent
    /// from the manifest — an empty array is the "nothing to protect" answer and reports full
    /// coverage — and it must not become sticky once the source is back but unreadable.
    func testUnavailableNeverScannedSourcesAreAbsentRatherThanEmpty() throws {
        let root = try scratch("unavailable-never-scanned")
        let vaultFolder = root + "/Vault"
        let unmountedVolume = root + "/Volumes/Archive"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: vaultFolder, withIntermediateDirectories: true)
        let vault = ProtectedFolder(path: vaultFolder, mode: .closedUntilHuman,
                                    vault: VaultConfig(image: root + "/Vault.sparsebundle"))
        let volume = ProtectedFolder(path: unmountedVolume)
        let config = Config(folders: [vault, volume], tools: [])

        _ = try BrowserProtection.refresh(config: config, path: manifestPath, isMounted: { _ in false })

        var manifest = try BrowserHashManifest.load(path: manifestPath)
        XCTAssertNil(manifest.folderHashes[BrowserProtection.folderID(for: vaultFolder)],
                     "a closed vault nobody ever hashed must not be recorded as holding nothing")
        XCTAssertNil(manifest.folderHashes[BrowserProtection.folderID(for: unmountedVolume)],
                     "an absent folder nobody ever hashed must not be recorded as holding nothing")

        // Sticky check: the vault is back but unreadable. A remembered empty array would have been
        // treated as "known hashes" and frozen the folder as covered-but-empty forever.
        try Data("protected\n".utf8).write(to: URL(fileURLWithPath: vaultFolder + "/a.txt"))
        XCTAssertEqual(chmod(vaultFolder, 0), 0)
        addTeardownBlock { chmod(vaultFolder, 0o755) }
        XCTAssertThrowsError(try BrowserProtection.refresh(config: config, path: manifestPath,
                                                           isMounted: { _ in true }))
        manifest = try BrowserHashManifest.load(path: manifestPath)
        XCTAssertNil(manifest.folderHashes[BrowserProtection.folderID(for: vaultFolder)])

        // Doctor must name both rather than reporting a fully covered install.
        let account = Account(name: "captain", uid: getuid(), gid: getgid(), home: root + "/Users/captain")
        let stateDir = account.home + "/.ai-barrier"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: manifestPath, toPath: stateDir + "/browser-manifest.json")
        setenv("AI_BARRIER_HOME", stateDir, 1)
        addTeardownBlock { unsetenv("AI_BARRIER_HOME") }
        _ = try BrowserNativeHost.install(binary: root + "/ai-barrier", stateDir: stateDir, home: account.home)
        let checks = Doctor.browserChecks(layout: SystemLayout.harness(root: root), account: account,
                                          lookup: { _ in account }, config: config)
        let coverage = try XCTUnwrap(checks.first { $0.name == "browser coverage" },
                                     checks.map(\.line).joined(separator: "\n"))
        XCTAssertEqual(coverage.verdict, .warn)
        XCTAssertTrue(coverage.detail.contains(vault.name) && coverage.detail.contains(volume.name),
                      "both never-scanned sources must be named: \(coverage.line)")
    }

    /// review7-2: hashing the protected tree must not run on the enforcement tick thread; a slow
    /// scan would stall offender detection (and the lock/kill reaction) for its whole duration.
    func testTickDoesNotWaitForTheBrowserManifestRefresh() throws {
        let config = Config(folders: [ProtectedFolder(path: "/tmp/missing-m6-folder")], tools: [])
        let sink = EventSink(notify: false)
        sink.quiet = true
        let watcher = Watcher(config: config, sink: sink)
        watcher.snapshot = { _ in [] }
        watcher.folderExists = { _ in false }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        watcher.browserManifestRefresh = { started.signal(); release.wait() }

        let ticked = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { watcher.tick(); ticked.signal() }

        XCTAssertEqual(started.wait(timeout: .now() + 5), .success, "the refresh never started")
        XCTAssertEqual(ticked.wait(timeout: .now() + 5), .success,
                       "tick must return while the manifest refresh is still hashing")
        release.signal()
        watcher.waitForPendingBrowserRefresh()
    }

    func testABackgroundRefreshFailureIsStillReportedOnceOnALaterTick() {
        let config = Config(folders: [ProtectedFolder(path: "/tmp/missing-m6-folder")], tools: [])
        let sink = EventSink(notify: false)
        sink.quiet = true
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let watcher = Watcher(config: config, sink: sink)
        watcher.snapshot = { _ in [] }
        watcher.folderExists = { _ in false }
        var instant = Date(timeIntervalSince1970: 100)
        watcher.now = { instant }
        watcher.browserManifestInterval = 10
        watcher.browserManifestRefresh = { throw BarrierError.message("folder is locked") }

        watcher.tick()
        watcher.waitForPendingBrowserRefresh()
        instant = instant.addingTimeInterval(11)
        watcher.tick()
        watcher.waitForPendingBrowserRefresh()
        instant = instant.addingTimeInterval(11)
        watcher.tick()
        watcher.waitForPendingBrowserRefresh()

        XCTAssertEqual(events.filter { $0.kind == "browser-manifest-error" }.count, 1,
                       "one failing refresh must be reported once, not every cadence")
    }

    /// review7-3: with nothing set explicitly, `browser uninstall` must announce the retirement
    /// where the *installed* native host reads it. The host wrapper bakes in the AI_BARRIER_HOME it
    /// was installed with; a CLI run that writes its own default state dir instead announces a
    /// retirement nothing ever serves, and the handshake can then never complete.
    func testUninstallAnnouncesRetirementWhereTheInstalledHostReadsIt() throws {
        let root = try scratch("retirement-installed-home")
        let binary = productsDirectory.appendingPathComponent("ai-barrier").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "CLI not built")
        let hostHome = root + "/host-state"
        let hostDir = root + "/native-hosts"

        setenv("AI_BARRIER_HOME", hostHome, 1)
        let declaration = try BrowserNativeHost.install(binary: binary, stateDir: hostHome,
                                                       home: root, directory: hostDir)
        unsetenv("AI_BARRIER_HOME")
        try BrowserProtection.refresh(config: Config(folders: [], tools: []),
                                      path: hostHome + "/browser-manifest.json")

        let announced = try runCLI(binary: binary, arguments: ["browser", "uninstall", "--native-host-dir", hostDir],
                                   home: nil)

        XCTAssertNotNil(BrowserRetirement.load(path: hostHome + "/browser-retired.json"),
                        "the record must land in the state dir baked into the host wrapper: \(announced)")
        XCTAssertFalse(Paths.exists(Paths.hostStateDir(home: root) + "/browser-retired.json"),
                       "with nothing set explicitly, the account default is not what the host reads")
        XCTAssertTrue(Paths.exists(declaration), "the host stays registered until the extension answers")

        // The registered host serves the retirement, which is what unlocks deregistering it.
        XCTAssertEqual(try nativeHostReply(binary: binary, stateDir: hostHome)["retired"] as? Bool, true)
        _ = try runCLI(binary: binary, arguments: ["browser", "uninstall", "--native-host-dir", hostDir],
                       home: nil)
        XCTAssertFalse(Paths.exists(declaration), "an acknowledged retirement finishes the teardown")
    }

    /// review8-4: `refresh`, `status`, `grant` and `revoke` must write and report the state the
    /// installed host reads. Following the ambient environment instead leaves the CLI reporting a
    /// healthy manifest while the extension blocks a stale set from another directory.
    func testBrowserCommandsFollowTheInstalledHostStateDirRatherThanTheAmbientOne() throws {
        let root = try scratch("browser-state-dir")
        let binary = productsDirectory.appendingPathComponent("ai-barrier").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "CLI not built")
        let hostHome = root + "/host-state"
        let hostDir = root + "/native-hosts"
        let folder = root + "/Private"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let file = folder + "/secret.txt"
        try Data("protected\n".utf8).write(to: URL(fileURLWithPath: file))
        let configPath = root + "/config.json"
        try Config(folders: [ProtectedFolder(path: folder)], tools: []).save(path: configPath)

        setenv("AI_BARRIER_HOME", hostHome, 1)
        _ = try BrowserNativeHost.install(binary: binary, stateDir: hostHome, home: root, directory: hostDir)
        unsetenv("AI_BARRIER_HOME")

        let refreshed = try runCLI(binary: binary,
                                   arguments: ["browser", "refresh", "--config", configPath, "--native-host-dir", hostDir],
                                   home: nil)
        let hash = try BrowserProtection.sha256(file: file)

        XCTAssertEqual(try BrowserHashManifest.load(path: hostHome + "/browser-manifest.json").blockedHashes,
                       Set([hash]), "refresh must write what the installed host reads: \(refreshed)")
        XCTAssertFalse(Paths.exists(Paths.hostStateDir(home: root) + "/browser-manifest.json"),
                       "with nothing set explicitly, the account default is not what Chrome's host reads")
        XCTAssertTrue(refreshed.contains(hostHome + "/browser-manifest.json"),
                      "refresh must name the file it wrote: \(refreshed)")

        // The host serves exactly what the CLI just wrote.
        XCTAssertEqual(try nativeHostReply(binary: binary, stateDir: hostHome)["blockedHashes"] as? [String], [hash])

        let status = try runCLI(binary: binary,
                                arguments: ["browser", "status", "--native-host-dir", hostDir], home: nil)
        XCTAssertTrue(status.contains(hostHome + "/browser-manifest.json"), status)
        XCTAssertTrue(status.contains("protected hashes  1"), status)

        _ = try runCLI(binary: binary,
                       arguments: ["browser", "grant", file, "--native-host-dir", hostDir], home: nil)
        XCTAssertEqual(try BrowserHashManifest.load(path: hostHome + "/browser-manifest.json").allowedHashes, [hash])
        XCTAssertEqual(try nativeHostReply(binary: binary, stateDir: hostHome)["blockedHashes"] as? [String], [])

        _ = try runCLI(binary: binary,
                       arguments: ["browser", "revoke", file, "--native-host-dir", hostDir], home: nil)
        XCTAssertEqual(try BrowserHashManifest.load(path: hostHome + "/browser-manifest.json").blockedHashes, Set([hash]))
    }

    /// review8-3: the two-step handshake is deliberately a warning first — but a warning nobody
    /// prints is not a report, and an abandoned retirement must still fail.
    func testDoctorPrintsThePendingRetirementWarningAndExitsZeroUntilItIsAbandoned() throws {
        let root = try scratch("retirement-visible")
        let layout = SystemLayout.harness(root: root)
        let account = Account(name: "captain", uid: getuid(), gid: getgid(), home: root + "/Users/captain")
        let stateDir = account.home + "/.ai-barrier"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try BrowserHashManifest().save(path: stateDir + "/browser-manifest.json")
        _ = try BrowserNativeHost.install(binary: root + "/ai-barrier", stateDir: stateDir, home: account.home)
        let announced = Date()
        try BrowserRetirement(retiredAt: announced).save(path: Paths.browserRetirementPath(home: account.home))

        let pending = Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account },
                                           now: { announced.addingTimeInterval(Doctor.abandonedRetirementAfter - 60) })
        let warning = try XCTUnwrap(pending.first { $0.name == "browser retirement" })
        XCTAssertEqual(warning.verdict, .warn)
        // `cmdDoctor` prints every check line and exits on the fail count alone, so the reader has
        // to be able to see this one in the output while the command still exits 0.
        XCTAssertTrue(warning.line.lowercased().contains("warn"), warning.line)
        XCTAssertTrue(warning.line.contains("not blocking uploads"), warning.line)
        XCTAssertEqual(pending.filter { $0.verdict == .fail && $0.name == "browser retirement" }.count, 0)

        let abandoned = Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account },
                                             now: { announced.addingTimeInterval(Doctor.abandonedRetirementAfter + 60) })
        XCTAssertTrue(abandoned.contains { $0.verdict == .fail && $0.name == "browser retirement" })
    }

    /// review9-1: an explicitly set `AI_BARRIER_HOME` is how every scratch run in this repo
    /// isolates itself. Following the machine's registered native host instead makes a scratch
    /// `browser refresh` read and rewrite the captain's live manifest.
    func testExplicitStateDirWinsOverAnInstalledHostForEveryBrowserCommand() throws {
        let root = try scratch("state-dir-precedence")
        let binary = productsDirectory.appendingPathComponent("ai-barrier").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "CLI not built")
        let liveHome = root + "/live-state"
        let scratchHome = root + "/scratch-state"
        let hostDir = root + "/native-hosts"
        let liveFolder = root + "/Live"
        let scratchFolder = root + "/Scratch"
        for path in [liveFolder, scratchFolder] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        try Data("live secret\n".utf8).write(to: URL(fileURLWithPath: liveFolder + "/live.txt"))
        try Data("scratch fixture\n".utf8).write(to: URL(fileURLWithPath: scratchFolder + "/fixture.txt"))
        let scratchConfig = root + "/scratch-config.json"
        try Config(folders: [ProtectedFolder(path: scratchFolder)], tools: []).save(path: scratchConfig)

        // A real host is registered and its wrapper bakes in the live state dir.
        setenv("AI_BARRIER_HOME", liveHome, 1)
        _ = try BrowserNativeHost.install(binary: binary, stateDir: liveHome, home: root, directory: hostDir)
        try BrowserProtection.refresh(config: Config(folders: [ProtectedFolder(path: liveFolder)], tools: []),
                                      path: liveHome + "/browser-manifest.json")
        unsetenv("AI_BARRIER_HOME")
        let liveManifest = liveHome + "/browser-manifest.json"
        let liveBytes = try XCTUnwrap(FileManager.default.contents(atPath: liveManifest))

        for arguments in [["browser", "refresh", "--config", scratchConfig, "--native-host-dir", hostDir],
                          ["browser", "status", "--native-host-dir", hostDir],
                          ["browser", "grant", scratchFolder + "/fixture.txt", "--native-host-dir", hostDir],
                          ["browser", "revoke", scratchFolder + "/fixture.txt", "--native-host-dir", hostDir]] {
            _ = try runCLI(binary: binary, arguments: arguments, home: scratchHome)
        }

        XCTAssertEqual(FileManager.default.contents(atPath: liveManifest), liveBytes,
                       "a scratch run must leave the live manifest byte-identical")
        let scratchManifest = try BrowserHashManifest.load(path: scratchHome + "/browser-manifest.json")
        XCTAssertEqual(scratchManifest.blockedHashes,
                       Set([try BrowserProtection.sha256(file: scratchFolder + "/fixture.txt")]),
                       "the scratch state dir is where the scratch run's hashes belong")

        // The retirement handshake follows the same explicit setting.
        _ = try runCLI(binary: binary, arguments: ["browser", "uninstall", "--native-host-dir", hostDir],
                       home: scratchHome)
        XCTAssertNotNil(BrowserRetirement.load(path: scratchHome + "/browser-retired.json"))
        XCTAssertFalse(Paths.exists(liveHome + "/browser-retired.json"))
    }

    func testBrowserStateDirPrecedenceIsExplicitThenInstalledHostThenDefault() throws {
        let root = try scratch("state-dir-order")
        let home = root + "/Users/captain"
        let hostDir = root + "/native-hosts"
        let hostHome = root + "/host-state"
        let declaration = hostDir + "/dev.ai_barrier.browser.json"
        let wrapper = hostHome + "/browser-host.sh"
        let files: [String: Data] = [
            declaration: try BrowserNativeHost.manifestData(hostPath: wrapper),
            wrapper: Data("#!/bin/sh\nexport AI_BARRIER_HOME='\(hostHome)'\nexec x browser native-host\n".utf8)
        ]
        let contents: (String) -> Data? = { files[$0] }

        XCTAssertEqual(BrowserNativeHost.resolvedStateDir(home: home, directory: hostDir,
                                                          environment: ["AI_BARRIER_HOME": root + "/explicit"],
                                                          contents: contents),
                       root + "/explicit")
        XCTAssertEqual(BrowserNativeHost.resolvedStateDir(home: home, directory: hostDir,
                                                          environment: [:], contents: contents),
                       hostHome)
        XCTAssertEqual(BrowserNativeHost.resolvedStateDir(home: home, directory: hostDir,
                                                          environment: [:], contents: { _ in nil }),
                       Paths.hostStateDir(home: home))
        XCTAssertEqual(BrowserNativeHost.resolvedStateDir(home: home, directory: hostDir,
                                                          environment: ["AI_BARRIER_HOME": ""], contents: contents),
                       hostHome, "an empty setting is not an explicit one")
    }

    @discardableResult
    private func runCLI(binary: String, arguments: [String], home: String?) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        if let home { environment["AI_BARRIER_HOME"] = home } else { environment["AI_BARRIER_HOME"] = nil }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let raw = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: raw, as: UTF8.self)
    }

    private func nativeHostReply(binary: String, stateDir: String) throws -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["browser", "native-host"]
        var environment = ProcessInfo.processInfo.environment
        environment["AI_BARRIER_HOME"] = stateDir
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: NativeMessage.frame(Data(#"{"request":"manifest"}"#.utf8)))
        try input.fileHandleForWriting.close()
        let raw = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: try NativeMessage.unframe(raw)) as? [String: Any])
    }

    /// review-1: unchanged bytes are stat'd, not re-hashed, on every watcher cadence.
    func testRepeatedRefreshHashesOnlyChangedFiles() throws {
        let root = try scratch("cache")
        let folder = root + "/Private"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let stable = folder + "/stable.txt"
        let edited = folder + "/edited.txt"
        try Data("stable\n".utf8).write(to: URL(fileURLWithPath: stable))
        try Data("before\n".utf8).write(to: URL(fileURLWithPath: edited))
        let config = Config(folders: [ProtectedFolder(path: folder)], tools: [])
        let cache = BrowserHashCache()

        _ = try BrowserProtection.refresh(config: config, path: manifestPath, cache: cache)
        XCTAssertEqual(cache.computed, 2)
        _ = try BrowserProtection.refresh(config: config, path: manifestPath, cache: cache)
        XCTAssertEqual(cache.computed, 2, "unchanged files must not be re-hashed every refresh")

        // A changed file must still be picked up: caching may never drop protection.
        try Data("after the edit\n".utf8).write(to: URL(fileURLWithPath: edited))
        let manifest = try BrowserProtection.refresh(config: config, path: manifestPath, cache: cache)

        XCTAssertEqual(cache.computed, 3)
        XCTAssertTrue(manifest.blockedHashes.contains(try BrowserProtection.sha256(file: edited)))
        XCTAssertTrue(manifest.blockedHashes.contains(try BrowserProtection.sha256(file: stable)))
    }

    /// review-3: the daemon and Chrome's native messaging host must agree on one manifest path.
    func testDoctorFailsWhenTheRootDaemonWritesAManifestTheNativeHostCannotRead() throws {
        let root = try scratch("doctor-divergence")
        let layout = SystemLayout.harness(root: root)
        let account = Account(name: "captain", uid: 501, gid: 20, home: root + "/Users/captain")
        try FileManager.default.createDirectory(atPath: layout.stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: (layout.daemonPlistPath as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data(SystemInstall.daemonPlist(layout: layout, captain: account.name).utf8)
            .write(to: URL(fileURLWithPath: layout.daemonPlistPath))
        _ = try BrowserNativeHost.install(binary: root + "/ai-barrier",
                                          stateDir: account.home + "/.ai-barrier", home: account.home)
        try BrowserHashManifest(folderHashes: ["id": [String(repeating: "c", count: 64)]])
            .save(path: layout.stateDir + "/browser-manifest.json")

        // The daemon names the captain, so it writes their home — which is what the host reads.
        let agreed = Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account })
        XCTAssertFalse(agreed.contains { $0.verdict == .fail }, agreed.map(\.line).joined(separator: "\n"))

        // A daemon whose plist predates `--user` writes /var/db instead: nothing reaches Chrome.
        try Data(SystemInstall.daemonPlist(layout: layout, captain: nil).utf8)
            .write(to: URL(fileURLWithPath: layout.daemonPlistPath))
        let diverged = Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account })

        XCTAssertTrue(diverged.contains { $0.verdict == .fail && $0.name == "browser manifest" },
                      diverged.map(\.line).joined(separator: "\n"))
    }

    func testSystemDaemonPlistNamesTheCaptainSoTheWatcherCanWriteTheirManifest() throws {
        let layout = SystemLayout.harness(root: "/tmp/m6-harness")
        let data = Data(SystemInstall.daemonPlist(layout: layout, captain: "captain").utf8)

        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let arguments = try XCTUnwrap(plist["ProgramArguments"] as? [String])
        let flag = try XCTUnwrap(arguments.firstIndex(of: "--user"))

        XCTAssertEqual(arguments[flag + 1], "captain")
        XCTAssertEqual(arguments.first, layout.binaryPath)
        XCTAssertEqual(Doctor.daemonCaptain(layout: layout, contents: { _ in data }), "captain")
        XCTAssertEqual(Paths.browserManifestPath(home: "/Users/captain"),
                       "/Users/captain/.ai-barrier/browser-manifest.json")
    }

    /// review2-1: one unreadable file must not blank out, or freeze, the whole folder.
    func testAnUnreadableFileNeitherClearsNorFreezesTheRestOfTheFolder() throws {
        let root = try scratch("partial")
        let folder = root + "/Private"
        let manifestPath = root + "/browser-manifest.json"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let readable = folder + "/readable.txt"
        let sealed = folder + "/sealed.txt"
        try Data("readable\n".utf8).write(to: URL(fileURLWithPath: readable))
        try Data("sealed\n".utf8).write(to: URL(fileURLWithPath: sealed))
        let config = Config(folders: [ProtectedFolder(path: folder)], tools: [])
        let sealedHash = try BrowserProtection.sha256(file: sealed)
        _ = try BrowserProtection.refresh(config: config, path: manifestPath)

        XCTAssertEqual(chmod(sealed, 0), 0)
        addTeardownBlock { chmod(sealed, 0o644) }

        // Content added while the bad file sits there must still become protected.
        let added = folder + "/merger-terms.txt"
        try Data("added after the bad file appeared\n".utf8).write(to: URL(fileURLWithPath: added))
        XCTAssertThrowsError(try BrowserProtection.refresh(config: config, path: manifestPath))

        let blocked = try BrowserHashManifest.load(path: manifestPath).blockedHashes
        XCTAssertTrue(blocked.contains(try BrowserProtection.sha256(file: added)),
                      "a file added after an unreadable sibling must still be blocked")
        XCTAssertTrue(blocked.contains(try BrowserProtection.sha256(file: readable)))
        XCTAssertTrue(blocked.contains(sealedHash), "the unreadable file keeps its last known hash")
    }

    func testUnreadableSubdirectoryStillHashesItsReadableSiblings() throws {
        let root = try scratch("partial-tree")
        let folder = root + "/Private"
        let sealedDir = folder + "/Sealed"
        try FileManager.default.createDirectory(atPath: sealedDir, withIntermediateDirectories: true)
        let sibling = folder + "/sibling.txt"
        try Data("sibling\n".utf8).write(to: URL(fileURLWithPath: sibling))
        try Data("inside\n".utf8).write(to: URL(fileURLWithPath: sealedDir + "/inside.txt"))
        XCTAssertEqual(chmod(sealedDir, 0), 0)
        addTeardownBlock { chmod(sealedDir, 0o755) }

        let scan = BrowserProtection.scan(folder: folder, cache: BrowserHashCache())

        XCTAssertFalse(scan.failures.isEmpty, "the unreadable subdirectory must be reported")
        XCTAssertTrue(scan.hashes.contains(try BrowserProtection.sha256(file: sibling)),
                      "a sibling of an unreadable directory must still be hashed")
    }

    /// review2-3: an in-place upgrade leaves a stale plist and a leftover manifest, so *both* files
    /// exist. Existence is not agreement.
    func testDoctorFailsWhenBothManifestsExistButTheDaemonUpdatesTheWrongOne() throws {
        let root = try scratch("doctor-stale-plist")
        let layout = SystemLayout.harness(root: root)
        let account = Account(name: "captain", uid: 501, gid: 20, home: root + "/Users/captain")
        let stateDir = account.home + "/.ai-barrier"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: layout.stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: (layout.daemonPlistPath as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try BrowserHashManifest().save(path: stateDir + "/browser-manifest.json")
        try BrowserHashManifest().save(path: layout.stateDir + "/browser-manifest.json")
        _ = try BrowserNativeHost.install(binary: root + "/ai-barrier", stateDir: stateDir, home: account.home)
        try Data(SystemInstall.daemonPlist(layout: layout, captain: nil).utf8)
            .write(to: URL(fileURLWithPath: layout.daemonPlistPath))

        let checks = Doctor.browserChecks(layout: layout, account: account, lookup: { _ in account })

        XCTAssertTrue(checks.contains { $0.verdict == .fail && $0.name == "browser manifest" },
                      "both files existing must not read as healthy: \(checks.map(\.line))")
    }

    func testDoctorFollowsTheStateDirBakedIntoTheInstalledNativeHost() throws {
        let root = try scratch("doctor-baked-home")
        let home = root + "/Users/captain"
        let custom = root + "/scratch-state"
        try FileManager.default.createDirectory(atPath: custom, withIntermediateDirectories: true)
        setenv("AI_BARRIER_HOME", custom, 1)
        addTeardownBlock { unsetenv("AI_BARRIER_HOME") }
        _ = try BrowserNativeHost.install(binary: root + "/ai-barrier", stateDir: custom, home: home)
        try BrowserHashManifest().save(path: custom + "/browser-manifest.json")

        let account = Account(name: "captain", uid: getuid(), gid: getgid(), home: home)
        let checks = Doctor.browserChecks(layout: SystemLayout.harness(root: root), account: account,
                                          lookup: { _ in account })

        XCTAssertEqual(BrowserNativeHost.installedManifestPath(home: home), custom + "/browser-manifest.json")
        XCTAssertTrue(checks.contains { $0.verdict == .pass && $0.detail.contains(custom) },
                      "doctor must report on the manifest the installed host really reads: \(checks.map(\.line))")
    }

    func testNativeHostWrapperCarriesTheStateDirChromeWillNotHave() throws {
        let root = try scratch("native-host-wrapper")
        let stateDir = root + "/state"
        let hostDir = root + "/hosts"
        setenv("AI_BARRIER_HOME", stateDir, 1)
        addTeardownBlock { unsetenv("AI_BARRIER_HOME") }

        let manifestPath = try BrowserNativeHost.install(binary: "/opt/ai-barrier", stateDir: stateDir,
                                                         home: root, directory: hostDir)
        let declaration = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(FileManager.default.contents(atPath: manifestPath))) as? [String: Any])
        let wrapper = try XCTUnwrap(String(data: XCTUnwrap(FileManager.default.contents(
            atPath: try XCTUnwrap(declaration["path"] as? String))), encoding: .utf8))

        XCTAssertEqual(manifestPath, hostDir + "/dev.ai_barrier.browser.json")
        XCTAssertTrue(wrapper.contains("export AI_BARRIER_HOME='\(stateDir)'"), wrapper)
        XCTAssertTrue(wrapper.contains("exec '/opt/ai-barrier' browser native-host"), wrapper)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: try XCTUnwrap(declaration["path"] as? String)))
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
