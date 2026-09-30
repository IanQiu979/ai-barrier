import XCTest
import AIBarrierKit
@testable import AIBarrierApp

/// Image backend for the adapter tests, the same shape as the Kit suite's: an "image" is a plain
/// directory and an "attach" a symlink to it, so nothing here touches hdiutil or the keychain.
/// Passwords are keyed by the image's file name, which `moveIn`'s staging-to-`items/` rename keeps.
private final class FakeImages {
    var passwords: [String: String] = [:]
    var mounted: [String: (image: String, readOnly: Bool)] = [:]
    var attaches: [(image: String, readOnly: Bool)] = []

    var backend: VaultImageBackend {
        VaultImageBackend(
            create: { [self] image, _, _, pw in
                try FileManager.default.createDirectory(atPath: image, withIntermediateDirectories: true)
                passwords[(image as NSString).lastPathComponent] = pw
            },
            attach: { [self] image, mnt, pw, ro in
                guard passwords[(image as NSString).lastPathComponent] == pw else { throw BarrierError.message("wrong password for \(image)") }
                try? FileManager.default.removeItem(atPath: mnt)
                try FileManager.default.createSymbolicLink(atPath: mnt, withDestinationPath: image)
                mounted[mnt] = (image, ro)
                attaches.append((image, ro))
            },
            detach: { [self] mnt, _ in
                mounted[mnt] = nil
                try? FileManager.default.removeItem(atPath: mnt)
                try? FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)
            },
            isMounted: { [self] mnt in mounted[mnt] != nil },
            copyAndVerify: { try Vault.copyAndVerify(from: $0, to: $1) },
            newestModification: { Vault.newestModification(under: $0) })
    }
}

/// `LiveVaultStore` over the Kit's store: the presented shapes, the two-step owner key, and the
/// app-side rules (wrong-key pause, "until quit", refresh-time ticking).
@MainActor
final class LiveVaultStoreTests: XCTestCase {
    private var root = ""
    private var images: FakeImages!
    private var kit: AIBarrierKit.VaultStore!
    private var store: LiveVaultStore!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "aib-live-\(getpid())-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        images = FakeImages()
        kit = AIBarrierKit.VaultStore(dir: root + "/vault", keychain: MemoryKeychain(), images: images.backend)
        store = LiveVaultStore(store: kit, controller: nil) { [unowned self] in clock }
    }

    override func tearDownWithError() throws {
        for (mnt, _) in images.mounted { try? FileManager.default.removeItem(atPath: mnt) }
        try? FileManager.default.removeItem(atPath: root)
    }

    private func makeSource(_ name: String) throws -> String {
        let dir = root + "/src/" + name
        try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
        try "alpha".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
        try "beta".write(toFile: dir + "/sub/b.txt", atomically: true, encoding: .utf8)
        return dir
    }

    @discardableResult
    private func createKey() async throws -> String {
        let key = try await store.generateOwnerKey()
        try await store.commitOwnerKey()
        return key
    }

    func testTheKeyIsPersistedOnlyOnContinueAndTheOwnerKeyRowAppears() async throws {
        XCTAssertNil(store.ownerKey)
        XCTAssertTrue(store.items.isEmpty, "no owner-key row before a key exists")
        await XCTAssertThrowsErrorAsync(try await store.commitOwnerKey())
        let candidate = try await store.generateOwnerKey()
        XCTAssertTrue(OwnerKeyFormat.isComplete(candidate))
        XCTAssertNil(store.ownerKey)
        XCTAssertFalse(kit.exists, "generating writes nothing")
        try await store.commitOwnerKey()
        XCTAssertNotNil(store.ownerKey)
        XCTAssertTrue(kit.verify(OwnerKey(candidate)!))
        XCTAssertEqual(store.items.map(\.kind), [.ownerKey])
        XCTAssertEqual(store.items.first?.recent.first?.title, "Owner key created")
        await XCTAssertThrowsErrorAsync(try await store.commitOwnerKey(), "the candidate is consumed")
        let revealed = try await store.revealOwnerKey(candidate)
        XCTAssertEqual(revealed, OwnerKey(candidate)!.formatted)
    }

    func testMoveInOpenReadOnlySealAndTheWrongKeyPause() async throws {
        let key = try await createKey()
        let source = try makeSource("Tax 2025")
        try await store.moveIn(sourcePath: source, policy: .ownerOnly(.edit))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source), "the original is gone")
        let item = try XCTUnwrap(store.items.first { $0.name == "Tax 2025" })
        XCTAssertEqual(item.kind, .folder)
        XCTAssertEqual(item.itemCount, 3, "two files and a directory")
        XCTAssertEqual(item.policy.title, "Owner-only")
        XCTAssertEqual(item.policy.detail(), "Edit")
        XCTAssertEqual(item.state, .sealed)
        XCTAssertEqual(item.originalPath, source)
        XCTAssertEqual(item.recent.first?.title, "Moved in")
        XCTAssertTrue(item.recent.first!.detail.hasSuffix("· Owner-only · Edit · 3 entries verified"), item.recent.first!.detail)

        // Three misses, then a pause; the Kit records each refusal.
        for left in [2, 1] {
            await XCTAssertThrowsErrorAsync(try await store.open(id: item.id, mode: .view, window: .idle15, ownerKey: "AAAAAAAAAAAAAAAAAAAAAAAAA")) {
                XCTAssertEqual($0 as? VaultUIError, .wrongKey(attemptsLeft: left))
            }
        }
        await XCTAssertThrowsErrorAsync(try await store.open(id: item.id, mode: .view, window: .idle15, ownerKey: "AAAAAAAAAAAAAAAAAAAAAAAAA")) {
            XCTAssertEqual($0 as? VaultUIError, .paused(seconds: 30))
        }
        await XCTAssertThrowsErrorAsync(try await store.open(id: item.id, mode: .view, window: .idle15, ownerKey: key)) {
            XCTAssertEqual($0 as? VaultUIError, .paused(seconds: 30), "even the right key waits out the pause")
        }
        XCTAssertEqual(store.activity.filter { $0.title == "Owner key refused" }.count, 3)
        clock = clock.addingTimeInterval(31)

        try await store.open(id: item.id, mode: .view, window: .idle15, ownerKey: key)
        let opened = try XCTUnwrap(store.item(item.id))
        XCTAssertEqual(opened.state, .open(mode: .view, resealsAt: clock.addingTimeInterval(15 * 60)))
        XCTAssertEqual(images.attaches.last?.readOnly, true, "read-only is a read-only attach")
        XCTAssertEqual(opened.mountPath, PathDisplay.abbreviate(kit.openDir + "/Tax 2025"))
        XCTAssertEqual(opened.recent.first?.title, "Opened read-only")
        XCTAssertEqual(opened.recent.first?.detail, "with the owner key · reseals after 15 min idle")
        XCTAssertEqual(store.openItems.count, 1)

        try await store.seal(id: item.id)
        XCTAssertEqual(store.item(item.id)?.state, .sealed)
        XCTAssertEqual(store.item(item.id)?.recent.first?.detail, "by you")
        XCTAssertTrue(images.mounted.isEmpty)
    }

    func testIdleResealAndUntilQuitAreAppSideRules() async throws {
        let key = try await createKey()
        try await store.moveIn(sourcePath: try makeSource("Notes"), policy: .ownerOnly(.edit))
        let id = try XCTUnwrap(store.items.first { $0.name == "Notes" }).id
        try await store.open(id: id, mode: .edit, window: .idle15, ownerKey: key)
        XCTAssertEqual(images.attaches.last?.readOnly, false)
        clock = clock.addingTimeInterval(10 * 60)
        await store.refresh()
        if case .open = store.item(id)?.state {} else { XCTFail("still open at 10 min") }
        clock = clock.addingTimeInterval(6 * 60)
        await store.refresh()
        XCTAssertEqual(store.item(id)?.state, .sealed, "the refresh ticked the store")
        XCTAssertEqual(store.item(id)?.recent.first?.title, "Resealed")
        XCTAssertEqual(store.item(id)?.recent.first?.detail, "after 15 min idle")

        try await store.open(id: id, mode: .edit, window: .untilQuit, ownerKey: key)
        XCTAssertEqual(store.item(id)?.state, .open(mode: .edit, resealsAt: nil))
        clock = clock.addingTimeInterval(24 * 3600)
        await store.refresh()
        XCTAssertEqual(store.item(id)?.state, .open(mode: .edit, resealsAt: nil), "no idle window, so a day later it is still open")
        store.sealUntilQuitSessions()
        await store.refresh()
        XCTAssertEqual(store.item(id)?.state, .sealed)
        XCTAssertEqual(store.item(id)?.recent.first?.detail, "when the app quit")
    }

    func testOnlyThisProcessesUntilQuitSessionClaimsToSealOnQuit() async throws {
        let key = try await createKey()
        try await store.moveIn(sourcePath: try makeSource("Drafts"), policy: .ownerOnly(.edit))
        let id = try XCTUnwrap(store.items.first { $0.name == "Drafts" }).id
        try await store.open(id: id, mode: .edit, window: .untilQuit, ownerKey: key)
        XCTAssertEqual(store.item(id)?.sealsWhenAppQuits, true)

        // A relaunch after a crash: the session is still open, but this process never opened it.
        let relaunched = LiveVaultStore(store: kit, controller: nil) { [unowned self] in clock }
        await relaunched.refresh()
        XCTAssertEqual(relaunched.item(id)?.state, .open(mode: .edit, resealsAt: nil))
        XCTAssertEqual(relaunched.item(id)?.sealsWhenAppQuits, false)
        relaunched.sealUntilQuitSessions()
        await relaunched.refresh()
        XCTAssertEqual(relaunched.item(id)?.state, .open(mode: .edit, resealsAt: nil), "quitting a process that does not own it seals nothing")

        try await relaunched.seal(id: id)
        await store.refresh()
        XCTAssertEqual(store.item(id)?.sealsWhenAppQuits, false, "sealed elsewhere, so the claim is dropped")
    }

    func testARegistryReadStartedBeforeAnUntilQuitOpenDoesNotUnownIt() async throws {
        let key = try await createKey()
        try await store.moveIn(sourcePath: try makeSource("Journal"), policy: .ownerOnly(.edit))
        let id = try XCTUnwrap(store.items.first { $0.name == "Journal" }).id
        let stale = await store.readSnapshot()
        try await store.open(id: id, mode: .edit, window: .untilQuit, ownerKey: key)
        store.apply(stale)
        await store.refresh()
        XCTAssertEqual(store.item(id)?.state, .open(mode: .edit, resealsAt: nil))
        XCTAssertEqual(store.item(id)?.sealsWhenAppQuits, true, "the sampler's older read must not drop the claim")
        store.sealUntilQuitSessions()
        await store.refresh()
        XCTAssertEqual(store.item(id)?.state, .sealed)
        XCTAssertTrue(images.mounted.isEmpty)
    }

    func testAStoreProblemLightsTheMenuBarRedAndSealEverythingSweepsWhatIsStillMounted() async throws {
        let key = try await createKey()
        try await store.moveIn(sourcePath: try makeSource("Ledger"), policy: .ownerOnly(.edit))
        let id = try XCTUnwrap(store.items.first { $0.name == "Ledger" }).id
        try await store.open(id: id, mode: .edit, window: .idle15, ownerKey: key)
        XCTAssertFalse(images.mounted.isEmpty)
        try Data("{ not json".utf8).write(to: URL(fileURLWithPath: kit.registryPath))
        await store.refresh()
        let model = AppModel(frozenSample: LiveVaultStoreTests.emptySample, vault: store)
        XCTAssertTrue(store.openItems.isEmpty, "nothing reads as open without a registry")
        XCTAssertNotNil(model.vaultStoreProblem)
        XCTAssertEqual(model.menuLight, .alert, "never the sealed glyph while the store cannot be trusted")
        XCTAssertTrue(model.canSealEverything)
        try await store.sealEverything()
        XCTAssertTrue(images.mounted.isEmpty, "the stray mount was detached without a registry")
        XCTAssertEqual(try String(contentsOfFile: kit.registryPath), "{ not json")
    }

    func testAnUndecodableRegistryIsLitRedAndNeverOfferedANewOwnerKey() async throws {
        try FileManager.default.createDirectory(atPath: kit.dir, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: URL(fileURLWithPath: kit.registryPath))
        let live = LiveVaultStore(store: kit, controller: nil) { [unowned self] in clock }
        let model = AppModel(frozenSample: LiveVaultStoreTests.emptySample, vault: live)
        XCTAssertNil(live.ownerKey)
        XCTAssertFalse(model.needsOwnerKeySetup)
        XCTAssertTrue(try XCTUnwrap(model.vaultStoreProblem).contains("does not decode"))
        await XCTAssertThrowsErrorAsync(_ = try await live.generateOwnerKey()) {
            XCTAssertTrue($0.localizedDescription.contains("does not decode"), $0.localizedDescription)
        }
        await XCTAssertThrowsErrorAsync(try await live.commitOwnerKey())
        XCTAssertEqual(try String(contentsOfFile: kit.registryPath), "{ not json", "nothing is overwritten")
    }

    func testAMissingRegistryWithImagesBehindItKeepsReportingTamperingAndNeverStartsOver() async throws {
        let candidate = try await store.generateOwnerKey()
        XCTAssertTrue(OwnerKeyFormat.isComplete(candidate))
        try FileManager.default.createDirectory(atPath: kit.dir + "/items/left-behind.sparsebundle", withIntermediateDirectories: true)
        await store.refresh()
        let model = AppModel(frozenSample: LiveVaultStoreTests.emptySample, vault: store)
        XCTAssertNil(store.ownerKey)
        XCTAssertFalse(model.needsOwnerKeySetup)
        XCTAssertTrue(try XCTUnwrap(model.vaultStoreProblem).contains("is missing but the store is not empty"))
        await XCTAssertThrowsErrorAsync(try await store.commitOwnerKey()) {
            XCTAssertTrue($0.localizedDescription.contains("is missing"), $0.localizedDescription)
        }
        XCTAssertFalse(kit.exists, "the candidate from before the images appeared is not committed over them")
        XCTAssertNotNil(kit.missingRegistryTampering)
        await XCTAssertThrowsErrorAsync(_ = try await store.generateOwnerKey())
    }

    func testTheMenuBarNamesTheRunningToolsOwnVerdict() {
        let codex = ToolSpec(id: "codex", name: "Codex", mode: .alert, executables: ["codex"])
        let claude = ToolSpec(id: "claude-code", name: "Claude Code", mode: .block, executables: ["claude"])
        let process = ProcessRecord(pid: 4242, ppid: 1, uid: 501, name: "codex", path: "/opt/homebrew/bin/codex")
        func facts(_ activity: [ToolActivity]) -> BarrierFacts {
            let sample = AppSample(config: nil, configLoadError: nil,
                                   snapshot: DashboardSnapshot(folders: [], activity: activity, launchTools: [], events: [], accent: .protected),
                                   rootInstalled: false, rootRunning: false, userWatcherRunning: false, rootConfigOutOfDate: false,
                                   autostartEnabled: false, logPath: "")
            return AppModel.barrierFacts(sample, browserBlockedFileCount: 0)
        }
        let allowed = facts([ToolActivity(tool: codex, processes: [process], verdict: .allowed)])
        XCTAssertEqual(allowed.runningShort, "Codex allowed")
        XCTAssertEqual(allowed.runningNow, "Codex · allowed")
        let both = facts([ToolActivity(tool: codex, processes: [process], verdict: .allowed),
                          ToolActivity(tool: claude, processes: [process], verdict: .denied)])
        XCTAssertEqual(both.runningShort, "Claude Code denied", "a denied tool is named first")
        XCTAssertEqual(both.runningNow, "Claude Code · denied by kernel")
        XCTAssertNil(facts([ToolActivity(tool: claude, processes: [], verdict: .notRunning)]).runningShort)
    }

    private static let emptySample = AppSample(config: nil, configLoadError: nil,
                                               snapshot: DashboardSnapshot(folders: [], activity: [], launchTools: [], events: [], accent: .protected),
                                               rootInstalled: false, rootRunning: false, userWatcherRunning: false, rootConfigOutOfDate: false,
                                               autostartEnabled: false, logPath: "")

    func testTimeLockFiresOnRelaunchAndReadsAsOpenedAutomatically() async throws {
        let key = try await createKey()
        try await store.moveIn(sourcePath: try makeSource("Letter"), policy: .ownerOnly(.edit))
        let id = try XCTUnwrap(store.items.first { $0.name == "Letter" }).id
        let opensAt = clock.addingTimeInterval(120)
        // Dropping owner-only needs the key; without it the Kit refuses.
        await XCTAssertThrowsErrorAsync(try await store.createTimeLock(id: id, opensAt: opensAt, requireOwnerKeyAfter: false, ownerKey: nil))
        try await store.createTimeLock(id: id, opensAt: opensAt, requireOwnerKeyAfter: false, ownerKey: key)
        var item = try XCTUnwrap(store.item(id))
        XCTAssertEqual(item.state, .timeLocked(opensAt: opensAt))
        XCTAssertEqual(item.policy.title, "Time-lock")
        XCTAssertEqual(item.policy.timeLock?.requireOwnerKeyAfter, false)
        XCTAssertEqual(store.timeLockedItems.count, 1)
        await XCTAssertThrowsErrorAsync(try await store.open(id: id, mode: .view, window: .idle15, ownerKey: key)) {
            XCTAssertTrue($0.localizedDescription.contains("time-locked until"), $0.localizedDescription)
        }
        XCTAssertEqual(store.item(id)?.state, .timeLocked(opensAt: opensAt), "a refused early open stays on the clock")

        // A relaunch after the date: the presenter's refresh fires it.
        clock = clock.addingTimeInterval(180)
        let relaunched = LiveVaultStore(store: kit, controller: nil) { [unowned self] in clock }
        await relaunched.refresh()
        item = try XCTUnwrap(relaunched.item(id))
        XCTAssertEqual(item.state, .sealed)
        XCTAssertEqual(item.policy.timeLock?.openedAt, clock)
        XCTAssertEqual(item.policy.detail(), "Ended · opens without a key")
        XCTAssertEqual(item.recent.first?.title, "Opened automatically")
        XCTAssertTrue(item.recent.first!.detail.hasPrefix("nobody was asked"))
        XCTAssertEqual(relaunched.activity.first?.title, "Letter · Opened automatically")
        // …and it opens without a key from here.
        try await relaunched.open(id: id, mode: .view, window: .idle15, ownerKey: "")
        if case .open(.view, _) = relaunched.item(id)?.state {} else { XCTFail("not open") }
        try await relaunched.sealEverything()
        XCTAssertTrue(relaunched.openItems.isEmpty)
    }

    func testMoveOutRestoresBesideTheOriginalAndNeedsTheKey() async throws {
        let key = try await createKey()
        let source = try makeSource("Contracts")
        try await store.moveIn(sourcePath: source, policy: .ownerOnly(.view))
        let id = try XCTUnwrap(store.items.first { $0.name == "Contracts" }).id
        await XCTAssertThrowsErrorAsync(try await store.moveOut(id: id, destinationPath: root + "/out", keepBarrier: false,
                                                                removeFromBrowserManifest: false, ownerKey: "nope"))
        var restored: [String] = []
        store.addWatch = { restored.append($0) }
        try await store.moveOut(id: id, destinationPath: root + "/out", keepBarrier: true, removeFromBrowserManifest: false, ownerKey: key)
        XCTAssertNil(store.item(id))
        XCTAssertEqual(try String(contentsOfFile: root + "/out/Contracts/sub/b.txt"), "beta")
        XCTAssertEqual(restored, [root + "/out/Contracts"], "the watch goes on the restored folder")
        XCTAssertEqual(store.activity.first?.title, "Contracts · Moved out")
        XCTAssertTrue(store.activity.first!.detail.hasSuffix("/out/Contracts · barrier watch kept on"), store.activity.first!.detail)
    }

    func testTheOwnerKeyRowIsNotAnItem() async throws {
        try await createKey()
        await XCTAssertThrowsErrorAsync(try await store.open(id: LiveVaultStore.ownerKeyEntryID, mode: .view, window: .idle15, ownerKey: "")) {
            XCTAssertEqual($0 as? VaultUIError, .ownerKeyIsNotAnItem)
        }
    }

    func testActivityMapping() {
        let at = Date()
        func log(_ kind: String, _ detail: String, item: String? = "Tax") -> VaultLogEntry {
            LiveVaultStore.log(VaultActivity(at: at, itemID: item.map { _ in "id" }, itemName: item, kind: kind, detail: detail), withItem: true)
        }
        let opened = log("vault-opened", "opened for editing at /x; reseals Sat 19 Sep 2026 13:35 if idle (15 min) (owner key)")
        XCTAssertEqual(opened.title, "Tax · Opened for editing")
        XCTAssertEqual(opened.detail, "with the owner key · reseals after 15 min idle")
        XCTAssertEqual(log("vault-opened", "opened read-only at /x; until sealed").detail, "without a key · until sealed")
        XCTAssertEqual(log("vault-sealed", "sealed on request (everything)").detail, "by you · Seal everything")
        XCTAssertEqual(log("vault-sealed", "idle for 30 min; resealed").title, "Tax · Resealed")
        XCTAssertTrue(log("vault-ejected", "x").isAlert)
        XCTAssertTrue(log("vault-open-refused", "x").isAlert)
        let fired = log("vault-timelock-opened", "opened automatically — nobody was asked (due Sat 19 Sep 2026 13:19); owner-only from here")
        XCTAssertEqual(fired.detail, "nobody was asked · owner-only from here")
        XCTAssertEqual(log("vault-key-created", "owner key created; shown once, never stored", item: nil).title, "Owner key created")
        XCTAssertEqual(log("vault-something-new", "detail", item: nil).title, "Something New")
    }
}

private func XCTAssertThrowsErrorAsync(_ expression: @autoclosure () async throws -> Void, _ message: String = "",
                                       file: StaticString = #filePath, line: UInt = #line,
                                       _ handler: (Error) -> Void = { _ in }) async {
    do {
        try await expression()
        XCTFail("expected an error \(message)", file: file, line: line)
    } catch { handler(error) }
}
