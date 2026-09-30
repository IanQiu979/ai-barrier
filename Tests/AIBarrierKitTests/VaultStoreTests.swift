import XCTest
@testable import AIBarrierKit

/// Image backend for the policy/state tests: an "image" is a plain directory (the stash) and an
/// "attach" is a symlink from the mount point to it, so `ditto`/`diff` and the idle clock work on
/// real files while nothing touches hdiutil. Records every attach's read-only flag. Passwords are
/// keyed by the image's file name, which `moveIn`'s staging-to-`items/` rename keeps.
final class FakeImages {
    var passwords: [String: String] = [:]
    /// Runs in the middle of `copyAndVerify`, while a move-in's image is staged but unregistered.
    var duringCopy: (() -> Void)?
    var mounted: [String: (image: String, readOnly: Bool)] = [:]
    var attaches: [(image: String, readOnly: Bool)] = []
    var failCopy = false
    var failCreate = false

    var backend: VaultImageBackend {
        VaultImageBackend(
            create: { [self] image, _, _, pw in
                if failCreate { throw BarrierError.message("create failed (test)") }
                try FileManager.default.createDirectory(atPath: image, withIntermediateDirectories: true)
                passwords[(image as NSString).lastPathComponent] = pw
            },
            attach: { [self] image, mnt, pw, ro in
                guard passwords[(image as NSString).lastPathComponent] == pw else { throw BarrierError.message("wrong password for \(image)") }
                guard mounted[mnt] == nil else { throw BarrierError.message("already mounted at \(mnt)") }
                try? FileManager.default.removeItem(atPath: mnt)
                try FileManager.default.createSymbolicLink(atPath: mnt, withDestinationPath: image)
                mounted[mnt] = (image, ro)
                attaches.append((image, ro))
            },
            detach: { [self] mnt, _ in
                guard mounted[mnt] != nil else { return }
                mounted[mnt] = nil
                try? FileManager.default.removeItem(atPath: mnt)
                try? FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)
            },
            isMounted: { [self] mnt in mounted[mnt] != nil },
            copyAndVerify: { [self] src, dst in
                if failCopy { throw BarrierError.message("copy verification failed (test)") }
                duringCopy?()
                return try Vault.copyAndVerify(from: src, to: dst)
            },
            newestModification: { Vault.newestModification(under: $0) })
    }
}

class VaultStoreTestCase: XCTestCase {
    var root = ""
    var store: VaultStore!
    var images: FakeImages!
    var keychain: MemoryKeychain!
    var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "aib-store-\(getpid())-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        images = FakeImages(); keychain = MemoryKeychain()
        store = VaultStore(dir: root + "/vault", keychain: keychain, images: images.backend)
        store.now = { [unowned self] in clock }
    }

    override func tearDownWithError() throws {
        for (mnt, _) in images.mounted { try? FileManager.default.removeItem(atPath: mnt) }
        try? FileManager.default.removeItem(atPath: root)
    }

    func makeSource(_ name: String, files: [String: String] = ["a.txt": "alpha", "sub/b.txt": "beta"]) throws -> String {
        let dir = root + "/src/" + name
        for (rel, content) in files {
            let p = dir + "/" + rel
            try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try content.write(toFile: p, atomically: true, encoding: .utf8)
        }
        return dir
    }
}

// MARK: Owner key

final class OwnerKeyTests: XCTestCase {
    func testFormatIsFiveGroupsOfFiveFromTheUnambiguousAlphabet() {
        XCTAssertEqual(OwnerKey.alphabet.count, 32)
        for bad in "0O1Il" { XCTAssertFalse(OwnerKey.alphabet.contains(bad), "\(bad) is ambiguous") }
        let key = OwnerKey.generate()
        XCTAssertEqual(key.characters.count, 25)
        XCTAssertTrue(key.characters.allSatisfy { OwnerKey.alphabet.contains($0) })
        let groups = key.formatted.split(separator: "-")
        XCTAssertEqual(groups.count, 5); XCTAssertTrue(groups.allSatisfy { $0.count == 5 })
        // Every 5-bit value maps to one symbol, unbiased.
        let all = OwnerKey.generate(random: { n in (0..<n).map { UInt8($0 % 32) } })
        XCTAssertEqual(all.characters, String(OwnerKey.alphabet.prefix(25)))
        XCTAssertNotEqual(OwnerKey.generate(), OwnerKey.generate())
    }

    func testParsingIgnoresCaseDashesAndSpacesAndRejectsJunk() {
        let key = OwnerKey.generate()
        XCTAssertEqual(OwnerKey(key.formatted), key)
        XCTAssertEqual(OwnerKey(key.formatted.lowercased()), key)
        XCTAssertEqual(OwnerKey(key.characters), key)
        XCTAssertEqual(OwnerKey(" " + key.formatted.replacingOccurrences(of: "-", with: " ") + "\n"), key)
        XCTAssertNil(OwnerKey(String(key.characters.dropLast())), "24 characters")
        XCTAssertNil(OwnerKey(key.characters + "A"), "26 characters")
        XCTAssertNil(OwnerKey(key.characters.dropLast() + "0"), "0 is not in the alphabet")
        XCTAssertNil(OwnerKey(""))
    }

    func testRecordVerifiesOnlyItsOwnKeyAndDerivationIsDeterministic() {
        let key = OwnerKey.generate(), other = OwnerKey.generate()
        let record = OwnerKeyRecord.make(for: key, now: Date())
        XCTAssertTrue(record.matches(key)); XCTAssertFalse(record.matches(other))
        XCTAssertEqual(key.publicKeyData(salt: record.salt), record.publicKey)
        XCTAssertNotEqual(key.publicKeyData(salt: Data([1])), key.publicKeyData(salt: Data([2])), "the salt changes the pair")
        XCTAssertEqual(OwnerKey(key.formatted)!.privateKey(salt: record.salt).rawRepresentation, key.privateKey(salt: record.salt).rawRepresentation)
        XCTAssertFalse("\(OwnerUnlock(privateKey: key.privateKey(salt: record.salt), key: key))".contains(key.characters.prefix(5)), "never printed")
    }
}

final class VaultStoreOwnerKeyTests: VaultStoreTestCase {
    func testFirstRunCreatesTheKeyOnceAndVerifiesIt() throws {
        XCTAssertFalse(store.hasOwnerKey)
        let (key, created) = try store.ensureOwnerKey()
        XCTAssertTrue(created); XCTAssertNotNil(key)
        XCTAssertTrue(store.hasOwnerKey)
        XCTAssertEqual(keychain.secret?.count, 32, "the store secret went to the (memory) keychain")
        XCTAssertNotNil(store.registry().storeSecretWrapped, "and is recoverable with the owner key")
        XCTAssertEqual(Paths.mode(of: store.registryPath), 0o600); XCTAssertEqual(Paths.mode(of: store.dir), 0o700)
        XCTAssertFalse(String(decoding: FileManager.default.contents(atPath: store.registryPath)!, as: UTF8.self).contains(key!.characters), "the key is not on disk")
        XCTAssertTrue(store.verify(key!))
        XCTAssertEqual(try store.show(key!), key!.formatted)
        XCTAssertFalse(store.verify(OwnerKey.generate()))
        XCTAssertThrowsError(try store.show(OwnerKey.generate())) { XCTAssertTrue("\($0)".contains("not the owner key")) }
        XCTAssertEqual(store.activity().first?.kind, "vault-key-refused")
        let again = try store.ensureOwnerKey()
        XCTAssertFalse(again.created); XCTAssertNil(again.key)
        XCTAssertThrowsError(try store.createOwnerKey()) { XCTAssertTrue("\($0)".contains("cannot be regenerated")) }
    }

    func testACallerGeneratedKeyIsCommittedOnlyWhenAskedAndOnlyOnce() throws {
        // The app shows a candidate first and persists nothing until Continue.
        let candidate = OwnerKey.generate()
        XCTAssertFalse(store.hasOwnerKey)
        XCTAssertFalse(store.exists, "generating a candidate wrote nothing")
        try store.createOwnerKey(using: candidate)
        XCTAssertTrue(store.hasOwnerKey)
        XCTAssertTrue(store.verify(candidate))
        XCTAssertEqual(keychain.secret?.count, 32)
        XCTAssertNotNil(store.registry().storeSecretWrapped)
        XCTAssertEqual(store.activity().first?.kind, "vault-key-created")
        XCTAssertThrowsError(try store.createOwnerKey(using: OwnerKey.generate())) { XCTAssertTrue("\($0)".contains("cannot be regenerated")) }
        XCTAssertTrue(store.verify(candidate), "a refused second key changes nothing")
    }

    func testKeychainRepairRestoresTheStoreSecretFromTheRegistry() throws {
        let key = try store.createOwnerKey()
        let secret = keychain.secret
        keychain.secret = nil
        XCTAssertThrowsError(try store.repairStoreSecret(key: OwnerKey.generate()))
        try store.repairStoreSecret(key: key)
        XCTAssertEqual(keychain.secret, secret)
    }
}

// MARK: Move in / out

final class VaultStoreMoveTests: VaultStoreTestCase {
    func testMoveInCopiesVerifiesRegistersThenRemovesTheOriginal() throws {
        _ = try store.createOwnerKey()
        let src = try makeSource("Tax 2025")
        XCTAssertThrowsError(try store.moveIn(path: src, policy: VaultPolicy())) { XCTAssertTrue("\($0)".contains("choose a policy")) }
        let item = try store.moveIn(path: src, policy: VaultPolicy(ownerOnly: .edit))
        XCTAssertFalse(Paths.exists(src), "nothing readable is left behind")
        XCTAssertEqual(item.name, "Tax 2025"); XCTAssertEqual(item.kind, .folder); XCTAssertEqual(item.entries, 3)
        XCTAssertEqual(item.policy.summary, "Owner-only · Edit")
        XCTAssertEqual(store.state(of: item), .sealed)
        XCTAssertTrue(Paths.isDirectory(item.image)); XCTAssertTrue(item.image.hasPrefix(store.itemsDir))
        XCTAssertTrue(images.mounted.isEmpty, "the staging mount was detached")
        XCTAssertEqual(try String(contentsOfFile: item.image + "/sub/b.txt", encoding: .utf8), "beta")
        XCTAssertNotNil(store.registry().secrets[item.id]?.ownerWrapped)
        XCTAssertNil(store.registry().secrets[item.id]?.storeSealed, "owner-only: never openable by the store alone")
        XCTAssertEqual(try store.item("Tax 2025").id, item.id)
        XCTAssertEqual(store.activity(item: item.id).first?.kind, "vault-moved-in")
        // A single file is an item too.
        let file = root + "/src/note.md"; try "hello".write(toFile: file, atomically: true, encoding: .utf8)
        let f = try store.moveIn(path: file, policy: VaultPolicy(ownerOnly: .view))
        XCTAssertEqual(f.kind, .file); XCTAssertEqual(f.entries, 1); XCTAssertFalse(Paths.exists(file))
        XCTAssertEqual(try String(contentsOfFile: f.image + "/note.md", encoding: .utf8), "hello")
        XCTAssertEqual(store.items().count, 2)
    }

    func testMoveInLeavesTheOriginalWhenVerificationFails() throws {
        _ = try store.createOwnerKey()
        let src = try makeSource("Keep")
        images.failCopy = true
        XCTAssertThrowsError(try store.moveIn(path: src, policy: VaultPolicy(ownerOnly: .edit))) {
            XCTAssertTrue("\($0)".contains("nothing was removed"), "\($0)")
        }
        XCTAssertTrue(Paths.exists(src + "/sub/b.txt"), "the original is untouched")
        XCTAssertTrue(store.items().isEmpty, "no item was registered")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: store.itemsDir)) ?? [], [], "the half-made image is gone")
        XCTAssertTrue(images.mounted.isEmpty)
        images.failCopy = false; images.failCreate = true
        XCTAssertThrowsError(try store.moveIn(path: src, policy: VaultPolicy(ownerOnly: .edit)))
        XCTAssertTrue(Paths.exists(src + "/a.txt"))
    }

    func testMoveInRefusesWithoutAnOwnerKeyOrForTheStoreItself() throws {
        let src = try makeSource("NoKey")
        XCTAssertThrowsError(try store.moveIn(path: src, policy: VaultPolicy(ownerOnly: .edit))) { XCTAssertTrue("\($0)".contains("no owner key")) }
        XCTAssertTrue(Paths.exists(src))
        _ = try store.createOwnerKey()
        XCTAssertThrowsError(try store.moveIn(path: store.registryPath, policy: VaultPolicy(ownerOnly: .edit))) { XCTAssertTrue("\($0)".contains("inside the vault store")) }
        XCTAssertThrowsError(try store.moveIn(path: root + "/missing", policy: VaultPolicy(ownerOnly: .edit)))
    }

    func testMoveOutNeedsTheKeyRestoresAndKeepsTheWatch() throws {
        let key = try store.createOwnerKey()
        let src = try makeSource("Out")
        let item = try store.moveIn(path: src, policy: VaultPolicy(ownerOnly: .edit))
        XCTAssertThrowsError(try store.moveOut(item, key: OwnerKey.generate())) { XCTAssertTrue("\($0)".contains("not the owner key")) }
        XCTAssertEqual(store.items().count, 1)
        var watched: [String] = []
        let result = try store.moveOut(item, key: key, addWatch: { watched.append($0) })
        XCTAssertEqual(result.restoredPath, src); XCTAssertTrue(result.watched); XCTAssertEqual(watched, [src])
        XCTAssertEqual(try String(contentsOfFile: src + "/sub/b.txt", encoding: .utf8), "beta")
        XCTAssertFalse(Paths.exists(src + "/" + Vault.neverIndexMarker))
        XCTAssertTrue(store.items().isEmpty); XCTAssertNil(store.registry().secrets[item.id])
        XCTAssertFalse(Paths.exists(item.image), "the image is gone with the item")
        XCTAssertEqual(images.attaches.last?.readOnly, true, "restoring reads the image, never writes it")
        XCTAssertEqual(store.activity().first?.kind, "vault-moved-out")
        // Elsewhere, no watch, and a file cannot be watched.
        let file = root + "/src/f.txt"; try "x".write(toFile: file, atomically: true, encoding: .utf8)
        let f = try store.moveIn(path: file, policy: VaultPolicy(ownerOnly: .view))
        let r2 = try store.moveOut(f, key: key, to: root + "/elsewhere/f.txt", keepBarrierWatch: true, addWatch: { watched.append($0) })
        XCTAssertEqual(r2.restoredPath, root + "/elsewhere/f.txt"); XCTAssertFalse(r2.watched); XCTAssertNotNil(r2.note)
        XCTAssertEqual(try String(contentsOfFile: root + "/elsewhere/f.txt", encoding: .utf8), "x")
        XCTAssertEqual(watched.count, 1)
    }

    func testMoveInRefusesASymlinkAndNeverFollowsIt() throws {
        _ = try store.createOwnerKey()
        let target = try makeSource("Target")
        let file = root + "/src/Target/a.txt"
        let dirLink = root + "/src/link-dir", fileLink = root + "/src/link-file"
        try FileManager.default.createSymbolicLink(atPath: dirLink, withDestinationPath: target)
        try FileManager.default.createSymbolicLink(atPath: fileLink, withDestinationPath: file)
        for link in [dirLink, fileLink] {
            XCTAssertThrowsError(try store.moveIn(path: link, policy: VaultPolicy(ownerOnly: .edit))) {
                XCTAssertTrue("\($0)".contains("is a symlink to"), "\($0)")
                XCTAssertTrue("\($0)".contains(link == dirLink ? target : file), "names the target: \($0)")
            }
            XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link), "the link is untouched")
        }
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "alpha", "the target is untouched")
        XCTAssertTrue(store.items().isEmpty)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: store.itemsDir)) ?? [], [])
    }

    func testMoveInOfAWatchedFolderReleasesTheWatchAndMoveOutPutsItBack() throws {
        let key = try store.createOwnerKey()
        let src = try makeSource("Watched")
        var configured = [ProtectedFolder(path: src), ProtectedFolder(path: root + "/src/Other")]
        var removed: [String] = []
        store.barrier = VaultBarrierLink(
            watchedFolder: { path in configured.first { $0.folder == path || Paths.realpath($0.folder) == Paths.realpath(path) } },
            removeWatch: { path in removed.append(path); configured.removeAll { $0.folder == path } })
        // Through a symlinked spelling of the same folder (/tmp vs /private/tmp).
        let alias = root + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: root + "/src")
        let item = try store.moveIn(path: alias + "/Watched", policy: VaultPolicy(ownerOnly: .edit))
        XCTAssertTrue(item.wasWatched)
        XCTAssertTrue(try store.item(item.id).wasWatched, "persisted")
        XCTAssertEqual(removed, [src], "the entry is removed by its configured spelling")
        XCTAssertEqual(configured.map(\.folder), [root + "/src/Other"], "the config entry left with the folder")
        XCTAssertFalse(Paths.exists(src))
        XCTAssertTrue(store.activity(item: item.id).contains { $0.kind == "vault-watch-removed" })
        // Default move-out re-adds the watch; --no-watch does not.
        var added: [String] = []
        let addWatch: (String) throws -> Void = { added.append($0); configured.append(ProtectedFolder(path: $0)) }
        let back = try store.moveOut(item, key: key, addWatch: addWatch)
        XCTAssertTrue(back.watched); XCTAssertEqual(added, [alias + "/Watched"])
        XCTAssertEqual(configured.count, 2, "the watch is back in the config")
        let again = try store.moveIn(path: src, policy: VaultPolicy(ownerOnly: .edit))
        XCTAssertTrue(again.wasWatched); XCTAssertEqual(configured.count, 1)
        let quiet = try store.moveOut(again, key: key, keepBarrierWatch: false, addWatch: addWatch)
        XCTAssertFalse(quiet.watched); XCTAssertEqual(added.count, 1); XCTAssertEqual(configured.count, 1, "no watch without keepBarrierWatch")
        // An unwatched folder records that it was not.
        let plain = try store.moveIn(path: try makeSource("Plain"), policy: VaultPolicy(ownerOnly: .view))
        XCTAssertFalse(plain.wasWatched); XCTAssertEqual(removed.count, 2)
    }

    func testMoveInRefusesAClosedFolderVaultAndAWatchThatCannotBeReleased() throws {
        _ = try store.createOwnerKey()
        let src = try makeSource("Private")
        let vault = ProtectedFolder(path: src, mode: .closedUntilHuman, vault: VaultConfig(image: root + "/Private.sparsebundle"))
        var removed = 0
        store.barrier = VaultBarrierLink(watchedFolder: { _ in vault }, removeWatch: { _ in removed += 1 })
        XCTAssertThrowsError(try store.moveIn(path: src, policy: VaultPolicy(ownerOnly: .edit))) {
            XCTAssertTrue("\($0)".contains("closed-until-human folder vault"), "\($0)")
            XCTAssertTrue("\($0)".contains("vault open --folder Private"), "tells the user to open it first: \($0)")
        }
        store.barrier = VaultBarrierLink(watchedFolder: { _ in throw BarrierError.message("only protected folder (test)") }, removeWatch: { _ in removed += 1 })
        XCTAssertThrowsError(try store.moveIn(path: src, policy: VaultPolicy(ownerOnly: .edit))) { XCTAssertTrue("\($0)".contains("only protected folder")) }
        XCTAssertTrue(Paths.exists(src + "/a.txt"), "refused before anything was copied")
        XCTAssertTrue(store.items().isEmpty); XCTAssertEqual(removed, 0)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: store.itemsDir)) ?? [], [])
    }

    func testBarrierControllerReleasesAWatchedFolderEvenTheLastOne() throws {
        let probe = Config.vaultStoreExists
        defer { Config.vaultStoreExists = probe }
        Config.vaultStoreExists = { [unowned self] in store.exists }
        _ = try store.createOwnerKey()
        let one = try makeSource("One"), two = try makeSource("Two")
        let configPath = root + "/config.json"
        try Config(folders: [ProtectedFolder(path: one), ProtectedFolder(path: two)], tools: []).save(path: configPath)
        let controller = BarrierController(configPath: configPath)
        store.barrier = VaultBarrierLink(watchedFolder: { try controller.releasableFolder(at: $0) }, removeWatch: { try controller.removeFolder(path: $0) })
        XCTAssertNil(try controller.releasableFolder(at: root + "/src/Elsewhere"))
        let item = try store.moveIn(path: one, policy: VaultPolicy(ownerOnly: .edit))
        XCTAssertTrue(item.wasWatched)
        XCTAssertEqual(try Config.load(path: configPath).folders.map(\.folder), [two], "the entry is gone from the saved config")
        XCTAssertFalse(Paths.exists(one))
        // The last watched folder may go too: the saved config decodes with an empty list because
        // the store exists, and the watcher still has the store to guard.
        let last = try store.moveIn(path: two, policy: VaultPolicy(ownerOnly: .edit))
        XCTAssertTrue(last.wasWatched); XCTAssertFalse(Paths.exists(two))
        XCTAssertEqual(try Config.load(path: configPath).folders.count, 0)
        XCTAssertNil(Watcher.parkReason(config: try Config.load(path: configPath)))
        Config.vaultStoreExists = { false }
        XCTAssertThrowsError(try Config.load(path: configPath), "without a store an empty list is still invalid")
        // Without a config nothing is watched.
        try FileManager.default.removeItem(atPath: configPath)
        XCTAssertNil(try controller.releasableFolder(at: two))
    }

    func testTheOnlyConfiguredFolderBeingAVaultGetsTheVaultRefusal() throws {
        _ = try store.createOwnerKey()
        let src = try makeSource("Private")
        let configPath = root + "/config.json"
        try Config(folders: [ProtectedFolder(path: src, mode: .closedUntilHuman, vault: VaultConfig(image: root + "/Private.sparsebundle"))], tools: []).save(path: configPath)
        let controller = BarrierController(configPath: configPath)
        store.barrier = VaultBarrierLink(watchedFolder: { try controller.releasableFolder(at: $0) }, removeWatch: { try controller.removeFolder(path: $0) })
        XCTAssertThrowsError(try store.moveIn(path: src, policy: VaultPolicy(ownerOnly: .edit))) {
            XCTAssertTrue("\($0)".contains("closed-until-human folder vault"), "\($0)")
            XCTAssertTrue("\($0)".contains("vault open --folder Private"), "\($0)")
        }
        XCTAssertTrue(Paths.exists(src + "/a.txt")); XCTAssertTrue(store.items().isEmpty)
        XCTAssertEqual(try Config.load(path: configPath).folders.count, 1)
        XCTAssertThrowsError(try controller.removeFolder(path: src)) { XCTAssertTrue("\($0)".contains("folder vault"), "\($0)") }
    }
}

// MARK: Open / seal

final class VaultStoreOpenTests: VaultStoreTestCase {
    func testOpenDefaultsToReadOnlyAndHonoursThePolicyCeiling() throws {
        let key = try store.createOwnerKey()
        let editable = try store.moveIn(path: try makeSource("Edit"), policy: VaultPolicy(ownerOnly: .edit))
        let viewOnly = try store.moveIn(path: try makeSource("View"), policy: VaultPolicy(ownerOnly: .view))
        // Owner-only without the key is refused, and the refusal is the item's state.
        XCTAssertThrowsError(try store.open(editable)) { XCTAssertTrue("\($0)".contains("owner key is required")) }
        XCTAssertEqual(store.state(of: try store.item(editable.id)), .refused(reason: "owner-only: the owner key is required"))
        XCTAssertThrowsError(try store.open(editable, key: OwnerKey.generate()))
        // Default mode is read-only.
        let opened = try store.open(editable, key: key)
        XCTAssertEqual(images.attaches.last?.readOnly, true)
        XCTAssertEqual(opened.session?.mode, .view); XCTAssertEqual(opened.session?.mountpoint, store.openDir + "/Edit")
        XCTAssertEqual(store.state(of: opened), .open(mode: .view, resealsAt: clock.addingTimeInterval(15 * 60)))
        XCTAssertEqual(try String(contentsOfFile: opened.session!.mountpoint + "/a.txt", encoding: .utf8), "alpha")
        XCTAssertThrowsError(try store.open(editable, mode: .edit, key: key)) { XCTAssertTrue("\($0)".contains("already open")) }
        try store.seal(opened)
        XCTAssertEqual(store.state(of: try store.item(editable.id)), .sealed)
        XCTAssertFalse(Paths.exists(opened.session!.mountpoint), "the mount point is removed after sealing")
        // Edit when the policy allows; never for a View item.
        let rw = try store.open(editable, mode: .edit, idleMinutes: 0, key: key)
        XCTAssertEqual(images.attaches.last?.readOnly, false)
        XCTAssertEqual(store.state(of: rw), .open(mode: .edit, resealsAt: nil))
        XCTAssertThrowsError(try store.open(viewOnly, mode: .edit, key: key)) { XCTAssertTrue("\($0)".contains("never opens for editing")) }
        let ro = try store.open(viewOnly, mode: .view, key: key)
        XCTAssertEqual(images.attaches.last?.readOnly, true)
        XCTAssertEqual(store.sealAll(reason: "everything").sealed.map(\.name).sorted(), ["Edit", "View"])
        XCTAssertTrue(images.mounted.isEmpty)
        XCTAssertEqual(store.state(of: try store.item(ro.id)), .sealed)
    }

    func testOpenIsRefusedWhileAnUnsandboxedToolCouldRead() throws {
        let key = try store.createOwnerKey()
        let item = try store.moveIn(path: try makeSource("Guarded"), policy: VaultPolicy(ownerOnly: .edit))
        store.offenders = { ["Cursor"] }
        XCTAssertThrowsError(try store.open(item, key: key)) { XCTAssertTrue("\($0)".contains("Cursor"), "\($0)") }
        XCTAssertTrue(images.mounted.isEmpty)
        if case .refused(let why) = store.state(of: try store.item(item.id)) { XCTAssertTrue(why.contains("Cursor")) } else { XCTFail() }
        store.offenders = { [] }
        XCTAssertNoThrow(try store.open(item, key: key))
        XCTAssertEqual(store.state(of: try store.item(item.id)), .open(mode: .view, resealsAt: clock.addingTimeInterval(900)), "a successful open clears the refusal")
    }

    func testIdleResealHappensOnTickAndActivityExtendsIt() throws {
        let key = try store.createOwnerKey()
        let item = try store.moveIn(path: try makeSource("Idle"), policy: VaultPolicy(ownerOnly: .edit))
        let opened = try store.open(item, mode: .edit, idleMinutes: 15, key: key)
        let mnt = opened.session!.mountpoint
        clock = clock.addingTimeInterval(14 * 60)
        let quiet = store.tick()
        XCTAssertTrue(quiet.isEmpty); XCTAssertEqual(quiet.open, 1)
        XCTAssertTrue(images.mounted[mnt] != nil)
        // A write at minute 14 restarts the window (the newest mtime is the evidence).
        try "more".write(toFile: mnt + "/c.txt", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: clock], ofItemAtPath: mnt + "/c.txt")
        clock = clock.addingTimeInterval(5 * 60)   // 19 min after open, 5 after the write
        XCTAssertEqual(store.tick().resealed, [])
        XCTAssertEqual(try store.item(item.id).session?.lastActivityAt, clock.addingTimeInterval(-5 * 60))
        clock = clock.addingTimeInterval(10 * 60)  // 15 min after the write
        XCTAssertEqual(store.tick().resealed, ["Idle"])
        XCTAssertTrue(images.mounted.isEmpty)
        XCTAssertEqual(store.state(of: try store.item(item.id)), .sealed)
        XCTAssertEqual(store.activity(item: item.id).first?.detail, "idle for 15 min; resealed")
        // An explicit touch also counts, an extension pushes the moment, 0 never idles out, and
        // an externally ejected volume clears the session.
        let again = try store.open(item, mode: .view, idleMinutes: 1, key: key)
        XCTAssertNotNil(try store.item(item.id).lastOpenedAt)
        clock = clock.addingTimeInterval(50); store.touch(again)
        clock = clock.addingTimeInterval(50); XCTAssertEqual(store.tick().resealed, [])
        try store.extend(again, minutes: 2)
        XCTAssertEqual(try store.item(item.id).session?.resealsAt, clock.addingTimeInterval(10 + 120))
        clock = clock.addingTimeInterval(5); store.touch(again)
        XCTAssertEqual(try store.item(item.id).session?.resealsAt, clock.addingTimeInterval(5 + 120), "activity never shortens an extension")
        clock = clock.addingTimeInterval(15); XCTAssertEqual(store.tick().resealed, [])
        clock = clock.addingTimeInterval(120); XCTAssertEqual(store.tick().resealed, ["Idle"])
        XCTAssertThrowsError(try store.extend(again, minutes: 5), "not open")
        let forever = try store.open(item, mode: .view, idleMinutes: 0, key: key)
        clock = clock.addingTimeInterval(86400 * 30); XCTAssertEqual(store.tick().resealed, [])
        images.mounted[forever.session!.mountpoint] = nil
        XCTAssertEqual(store.tick().resealed, ["Idle"])
        XCTAssertNil(try store.item(item.id).session)
        XCTAssertNil(store.nextDeadline())
    }

    func testACorruptRegistryStillGetsEveryOpenMountSealed() throws {
        let key = try store.createOwnerKey()
        let a = try store.open(try store.moveIn(path: try makeSource("A"), policy: VaultPolicy(ownerOnly: .edit)), key: key)
        let b = try store.open(try store.moveIn(path: try makeSource("B"), policy: VaultPolicy(ownerOnly: .view)), key: key)
        let mounts = [a.session!.mountpoint, b.session!.mountpoint]
        XCTAssertEqual(images.mounted.count, 2)
        let intact = FileManager.default.contents(atPath: store.registryPath)!
        try Data("{not json".utf8).write(to: URL(fileURLWithPath: store.registryPath))
        XCTAssertTrue(store.registryCorrupt)
        let out = store.tick()
        XCTAssertEqual(out.tampering, ["\(store.registryPath) does not decode"], "still reported")
        XCTAssertEqual(Set(out.resealed), ["A", "B"])
        XCTAssertTrue(images.mounted.isEmpty, "nothing stays open behind a broken registry")
        for m in mounts { XCTAssertFalse(Paths.exists(m)) }
        XCTAssertEqual(Data("{not json".utf8), FileManager.default.contents(atPath: store.registryPath), "never overwritten")
        XCTAssertEqual(store.tick().resealed, [], "one pass was enough")
        // `seal --all` seals by the directory contract too, and a mount the registry does not
        // account for is sealed (and reported) even when it decodes.
        try intact.write(to: URL(fileURLWithPath: store.registryPath))
        let c = try store.open(try store.item(a.id), key: key)
        try Data("{not json".utf8).write(to: URL(fileURLWithPath: store.registryPath))
        let everything = store.sealAll(reason: "everything")
        XCTAssertEqual(everything.sealed, []); XCTAssertEqual(everything.strayMounts, ["A"], "reported as detached, not \"nothing was open\"")
        XCTAssertNil(images.mounted[c.session!.mountpoint])
        try intact.write(to: URL(fileURLWithPath: store.registryPath))
        try FileManager.default.createDirectory(atPath: store.openDir + "/Ghost", withIntermediateDirectories: true)
        images.mounted[store.openDir + "/Ghost"] = (a.image, true)
        let ghost = store.tick()
        XCTAssertTrue(ghost.resealed.contains("Ghost"))
        XCTAssertTrue(ghost.tampering.contains { $0.contains("Ghost") })
        XCTAssertNil(images.mounted[store.openDir + "/Ghost"])
    }

    func testOffendersDuringATickEjectEverythingOpenAndMarkItRefused() throws {
        let key = try store.createOwnerKey()
        let a = try store.moveIn(path: try makeSource("A"), policy: VaultPolicy(ownerOnly: .edit))
        let b = try store.moveIn(path: try makeSource("B"), policy: VaultPolicy(ownerOnly: .view))
        try store.open(a, mode: .edit, key: key); try store.open(b, key: key)
        let out = store.tick(offenders: ["Claude Code"])
        XCTAssertEqual(out.ejected.sorted(), ["A", "B"]); XCTAssertEqual(out.open, 0)
        XCTAssertTrue(images.mounted.isEmpty)
        XCTAssertEqual(store.state(of: try store.item(a.id)), .refused(reason: "ejected: Claude Code started outside the barrier"))
        XCTAssertEqual(store.activity(item: b.id).first?.kind, "vault-ejected")
        XCTAssertTrue(store.tick(offenders: ["Claude Code"]).ejected.isEmpty, "nothing open, nothing to eject")
    }

    func testTickReportsTamperingWithoutGivingUp() throws {
        _ = try store.createOwnerKey()
        let item = try store.moveIn(path: try makeSource("T"), policy: VaultPolicy(ownerOnly: .edit))
        try FileManager.default.createDirectory(atPath: store.itemsDir + "/stray.sparsebundle", withIntermediateDirectories: true)
        try FileManager.default.removeItem(atPath: item.image)
        let out = store.tick()
        XCTAssertEqual(out.tampering.count, 2, "\(out.tampering)")
        XCTAssertTrue(out.tampering.contains { $0.contains("image missing") })
        XCTAssertTrue(out.tampering.contains { $0.contains("unregistered") })
        try "garbage".write(toFile: store.registryPath, atomically: true, encoding: .utf8)
        XCTAssertTrue(store.registryCorrupt)
        XCTAssertEqual(store.tick().tampering, ["\(store.registryPath) does not decode"])
        XCTAssertThrowsError(try store.createOwnerKey(), "a corrupt registry is never overwritten")
    }
}

final class VaultStoreDoctorTests: VaultStoreTestCase {
    func testDoctorReportsTheStoreWithoutTouchingTheKeychain() throws {
        XCTAssertTrue(Doctor.vaultStoreChecks(store: store).isEmpty, "no registry, no checks")
        let key = try store.createOwnerKey()
        keychain.failReads = true   // doctor must never read the keychain
        let item = try store.moveIn(path: try makeSource("Doc"), policy: VaultPolicy(ownerOnly: .edit))
        var checks = Doctor.vaultStoreChecks(store: store, now: clock)
        XCTAssertEqual(checks.first { $0.name == "owner key" }?.verdict, .pass)
        XCTAssertEqual(checks.first { $0.name == "vault store secret" }?.verdict, .pass)
        XCTAssertFalse(checks.contains { $0.verdict == .fail }, checks.map(\.line).joined(separator: "\n"))
        keychain.failReads = false
        try store.open(item, key: key)
        clock = clock.addingTimeInterval(3600)
        checks = Doctor.vaultStoreChecks(store: store, now: clock)
        XCTAssertTrue(checks.contains { $0.name == "vault item Doc" && $0.verdict == .warn && $0.detail.contains("idle window") })
        try store.seal(item)
        try FileManager.default.removeItem(atPath: item.image)
        try FileManager.default.createDirectory(atPath: store.itemsDir + "/x.sparsebundle", withIntermediateDirectories: true)
        checks = Doctor.vaultStoreChecks(store: store, now: clock)
        XCTAssertEqual(checks.filter { $0.verdict == .fail }.count, 2, checks.map(\.line).joined(separator: "\n"))
        try "junk".write(toFile: store.registryPath, atomically: true, encoding: .utf8)
        XCTAssertEqual(Doctor.vaultStoreChecks(store: store).map(\.verdict), [.fail])
    }

    func testADeletedRegistryWithImagesBehindItIsOneFailureAndStillCountsAsAStore() throws {
        let probe = Config.vaultStoreExists
        defer { Config.vaultStoreExists = probe }
        Config.vaultStoreExists = { [unowned self] in VaultStore.storeExists(dir: store.dir) }
        XCTAssertFalse(VaultStore.storeExists(dir: store.dir))
        XCTAssertThrowsError(try Config(folders: [], tools: []).validate(), "no store yet: an empty folder list is invalid")
        _ = try store.createOwnerKey()
        XCTAssertTrue(VaultStore.storeExists(dir: store.dir))
        let item = try store.moveIn(path: try makeSource("Doc"), policy: VaultPolicy(ownerOnly: .edit))
        try FileManager.default.removeItem(atPath: store.registryPath)
        XCTAssertTrue(VaultStore.storeExists(dir: store.dir), "images behind a deleted registry are still a store to guard")
        XCTAssertNotNil(VaultStore.liveIfPresent(dir: store.dir, keychain: MemoryKeychain(), images: images.backend))
        XCTAssertNoThrow(try Config(folders: [], tools: []).validate(), "the watcher must still start on an empty folder list")
        let checks = Doctor.vaultStoreChecks(store: store)
        XCTAssertEqual(checks.map(\.verdict), [.fail], checks.map(\.line).joined(separator: "\n"))
        XCTAssertEqual(checks.first?.name, "vault registry")
        XCTAssertTrue(checks.first?.detail.contains(store.registryPath) ?? false)
        XCTAssertTrue(checks.first?.detail.contains((item.image as NSString).lastPathComponent) ?? false, "names the leftover image")
        XCTAssertEqual(store.tick().tampering, [checks.first!.detail], "doctor and the watcher banner say the same thing")
        XCTAssertFalse(Paths.exists(store.registryPath), "nothing recreates the registry")
        // An empty store directory (registry gone, nothing behind it) is not a store.
        try FileManager.default.removeItem(atPath: item.image)
        XCTAssertFalse(VaultStore.storeExists(dir: store.dir))
        XCTAssertTrue(Doctor.vaultStoreChecks(store: store).isEmpty)
        XCTAssertNil(VaultStore.liveIfPresent(dir: store.dir, keychain: MemoryKeychain(), images: images.backend))
    }
}

// MARK: Time-lock

final class VaultStoreTimeLockTests: VaultStoreTestCase {
    func testTimeLockRefusesEarlyOpenEvenWithTheKeyAndFiresOnTheDate() throws {
        let key = try store.createOwnerKey()
        let opensAt = clock.addingTimeInterval(7 * 86400)
        XCTAssertThrowsError(try store.moveIn(path: try makeSource("Past"), policy: VaultPolicy(timeLock: VaultTimeLock(opensAt: clock, setAt: clock))))
        let item = try store.moveIn(path: try makeSource("Letter"), policy: VaultPolicy(timeLock: VaultTimeLock(opensAt: opensAt, setAt: clock)))
        XCTAssertEqual(item.policy.summary, "Time-lock")
        XCTAssertEqual(store.state(of: item), .timeLocked(opensAt: opensAt))
        XCTAssertNotNil(store.registry().secrets[item.id]?.storeSealed, "time-lock only: opens without a human after the date")
        XCTAssertThrowsError(try store.open(item, key: key)) { XCTAssertTrue("\($0)".contains("not even the owner key"), "\($0)") }
        XCTAssertThrowsError(try store.open(item))
        XCTAssertThrowsError(try store.moveOut(item, key: key)) { XCTAssertTrue("\($0)".contains("time-locked")) }
        XCTAssertEqual(store.state(of: try store.item(item.id)), .timeLocked(opensAt: opensAt), "the clock outranks the refusal light")
        XCTAssertEqual(store.nextDeadline(), opensAt)
        // One second early: still locked. On the date: fires once, recorded as nobody being asked.
        clock = opensAt.addingTimeInterval(-1)
        XCTAssertEqual(store.tick().fired, [])
        clock = opensAt
        XCTAssertEqual(store.tick().fired, ["Letter"])
        XCTAssertEqual(store.tick().fired, [], "fires exactly once")
        let fired = try store.item(item.id)
        XCTAssertEqual(fired.policy.timeLock?.firedAt, opensAt)
        XCTAssertEqual(store.state(of: fired), .sealed)
        let auto = store.activity(item: item.id).first
        XCTAssertEqual(auto?.kind, "vault-timelock-opened")
        XCTAssertTrue(auto?.detail.contains("nobody was asked") ?? false)
        // Now it opens without any key, through the keychain's store secret.
        let opened = try store.open(fired, mode: .edit)
        XCTAssertEqual(images.attaches.last?.readOnly, false)
        XCTAssertEqual(store.state(of: opened), .open(mode: .edit, resealsAt: clock.addingTimeInterval(900)))
        try store.seal(opened)
        keychain.secret = nil
        XCTAssertThrowsError(try store.open(fired)) { XCTAssertTrue("\($0)".contains("keychain"), "\($0)") }
        XCTAssertNoThrow(try store.open(fired, key: key), "the owner key always works")
    }

    func testAnUnnoticedDateStillOpensAtTheNextTouch() throws {
        // No daemon ran: the first open after the date fires the lock itself.
        let opensAt = clock.addingTimeInterval(3600)
        _ = try store.createOwnerKey()
        let item = try store.moveIn(path: try makeSource("Late"), policy: VaultPolicy(timeLock: VaultTimeLock(opensAt: opensAt, setAt: clock)))
        clock = opensAt.addingTimeInterval(86400)
        XCTAssertEqual(store.state(of: try store.item(item.id)), .sealed)
        XCTAssertNoThrow(try store.open(item))
        XCTAssertEqual(try store.item(item.id).policy.timeLock?.firedAt, clock)
        XCTAssertEqual(store.activity(item: item.id).map(\.kind).prefix(2), ["vault-opened", "vault-timelock-opened"], "the firing is recorded before the open")
    }

    func testStackingOwnerOnlyAndTimeLock() throws {
        let key = try store.createOwnerKey()
        let opensAt = clock.addingTimeInterval(86400)
        let policy = VaultPolicy(ownerOnly: .edit, timeLock: VaultTimeLock(opensAt: opensAt, setAt: clock))
        let item = try store.moveIn(path: try makeSource("Both"), policy: policy)
        XCTAssertEqual(item.policy.summary, "Owner-only · Edit + Time-lock")
        XCTAssertNil(store.registry().secrets[item.id]?.storeSealed, "not even the store can open it")
        XCTAssertThrowsError(try store.open(item, key: key), "not even me until the date")
        clock = opensAt
        XCTAssertEqual(store.tick().fired, ["Both"])
        XCTAssertEqual(store.state(of: try store.item(item.id)), .sealed)
        XCTAssertThrowsError(try store.open(item)) { XCTAssertTrue("\($0)".contains("owner key is required")) }
        XCTAssertNoThrow(try store.open(item, mode: .edit, key: key), "back to owner-only after the date")
        try store.seal(item)
        XCTAssertTrue(store.activity(item: item.id).contains { $0.detail.contains("owner-only from here") })
    }

    func testTimeLockLaterIsOneWayAndTheKeyGuardsWeakening() throws {
        let key = try store.createOwnerKey()
        let item = try store.moveIn(path: try makeSource("Later"), policy: VaultPolicy(ownerOnly: .view))
        let far = clock.addingTimeInterval(30 * 86400), near = clock.addingTimeInterval(86400)
        XCTAssertThrowsError(try store.timeLock(item, until: clock, requireOwnerKeyAfter: true))
        // Strengthening needs nobody.
        try store.timeLock(item, until: far, requireOwnerKeyAfter: true)
        XCTAssertEqual(store.state(of: try store.item(item.id)), .timeLocked(opensAt: far))
        XCTAssertEqual(try store.item(item.id).policy.ownerOnly, .view)
        XCTAssertThrowsError(try store.timeLock(item, until: near, requireOwnerKeyAfter: true)) { XCTAssertTrue("\($0)".contains("never shortened"), "\($0)") }
        XCTAssertNoThrow(try store.timeLock(item, until: far.addingTimeInterval(86400), requireOwnerKeyAfter: true), "extending is fine")
        // Dropping the owner-key requirement after the lock is a weakening: it needs the key.
        XCTAssertThrowsError(try store.timeLock(item, until: far.addingTimeInterval(86400), requireOwnerKeyAfter: false)) { XCTAssertTrue("\($0)".contains("needs the owner key"), "\($0)") }
        try store.timeLock(item, until: far.addingTimeInterval(86400), requireOwnerKeyAfter: false, key: key)
        XCTAssertNil(try store.item(item.id).policy.ownerOnly)
        XCTAssertNotNil(store.registry().secrets[item.id]?.storeSealed)
        // Re-requiring the key is strengthening again.
        try store.timeLock(item, until: far.addingTimeInterval(2 * 86400), requireOwnerKeyAfter: true, access: .edit)
        XCTAssertEqual(try store.item(item.id).policy.ownerOnly, .edit)
        XCTAssertNil(store.registry().secrets[item.id]?.storeSealed)
        // An open item cannot be time-locked.
        let other = try store.moveIn(path: try makeSource("Open"), policy: VaultPolicy(ownerOnly: .edit))
        try store.open(other, key: key)
        XCTAssertThrowsError(try store.timeLock(other, until: far, requireOwnerKeyAfter: true)) { XCTAssertTrue("\($0)".contains("is open")) }
    }
}

// MARK: Watcher integration

final class VaultStoreWatcherTests: XCTestCase {
    func testWatcherSealsOpenItemsWhenABlockToolRunsUnsandboxed() throws {
        let home = NSTemporaryDirectory() + "aib-vsw-\(getpid())"
        let folder = home + "/watched", storeDir = home + "/vault"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        defer { chmod(folder, 0o755); try? FileManager.default.removeItem(atPath: home) }
        let executable = ProcessInfo.processInfo.arguments[0]
        let basename = (executable as NSString).lastPathComponent
        let config = Config(protectedFolder: folder, tools: [ToolSpec(id: "me", name: "Test runner", mode: .block, executables: [basename])])
        let sink = EventSink(notify: false); sink.quiet = true
        let watcher = Watcher(config: config, sink: sink)
        watcher.ignoredPids = []
        watcher.vaultStoreDir = storeDir
        watcher.snapshot = { _ in [ProcessRecord(pid: getpid(), ppid: getppid(), uid: Int(getuid()), name: basename, path: executable)] }
        var seen: [[String]] = []
        watcher.vaultStoreTick = { offenders in
            seen.append(offenders)
            var out = VaultStore.TickOutcome(); out.ejected = offenders.isEmpty ? [] : ["Notes"]; out.tampering = ["x"]
            return out
        }
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let r = watcher.tick()
        XCTAssertEqual(seen, [["Test runner"]], "the unsandboxed test binary can read the store directory")
        XCTAssertEqual(r.vaultStore.ejected, ["Notes"]); XCTAssertTrue(r.ejected)
        XCTAssertEqual(events.filter { $0.kind == "vault-tamper" }.count, 1)
        _ = watcher.tick()
        XCTAssertEqual(events.filter { $0.kind == "vault-tamper" }.count, 1, "tampering is reported once, not every poll")
        // No store directory: no offenders are computed for it.
        watcher.vaultStoreDir = home + "/absent"
        _ = watcher.tick()
        XCTAssertEqual(seen.last, [])
    }

    /// The watcher's default `vaultStoreTick` resolves the store through `liveIfPresent`; the
    /// test mirrors it with a scratch dir so a deleted registry is exercised on the same path.
    func testADeletedRegistryStillGetsItsOpenMountSealedByTheWatcher() throws {
        let home = NSTemporaryDirectory() + "aib-vsw-gone-\(getpid())-\(UUID().uuidString.prefix(6))"
        let folder = home + "/watched", storeDir = home + "/vault"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/src/Notes", withIntermediateDirectories: true)
        try "n".write(toFile: home + "/src/Notes/n.txt", atomically: true, encoding: .utf8)
        let images = FakeImages()
        defer { for (mnt, _) in images.mounted { try? FileManager.default.removeItem(atPath: mnt) }; chmod(folder, 0o755); try? FileManager.default.removeItem(atPath: home) }
        XCTAssertNil(VaultStore.liveIfPresent(dir: storeDir, keychain: MemoryKeychain(), images: images.backend), "no store directory yet")
        let store = VaultStore(dir: storeDir, keychain: MemoryKeychain(), images: images.backend)
        let key = try store.createOwnerKey()
        let opened = try store.open(try store.moveIn(path: home + "/src/Notes", policy: VaultPolicy(ownerOnly: .edit)), key: key)
        let mnt = opened.session!.mountpoint
        try FileManager.default.removeItem(atPath: store.registryPath)
        XCTAssertTrue(images.mounted[mnt] != nil)
        let config = Config(protectedFolder: folder, tools: [])
        let sink = EventSink(notify: false); sink.quiet = true
        let watcher = Watcher(config: config, sink: sink)
        watcher.ignoredPids = []
        watcher.vaultStoreDir = storeDir
        watcher.snapshot = { _ in [] }
        watcher.vaultStoreTick = { offenders in
            guard let live = VaultStore.liveIfPresent(dir: storeDir, keychain: MemoryKeychain(), images: images.backend) else { return VaultStore.TickOutcome() }
            live.sink = sink
            return live.tick(offenders: offenders)
        }
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let r = watcher.tick()
        XCTAssertEqual(r.vaultStore.resealed, ["Notes"])
        XCTAssertNil(images.mounted[mnt], "the volume is detached on the next poll")
        XCTAssertFalse(Paths.exists(mnt))
        XCTAssertFalse(Paths.exists(store.registryPath), "nothing recreates the registry")
        XCTAssertEqual(events.filter { $0.kind == "vault-tamper" }.count, 1, "a removed registry with images behind it is tampering")
        _ = watcher.tick()
        XCTAssertEqual(events.filter { $0.kind == "vault-tamper" }.count, 1, "latched")
    }

    func testAnEmptyFolderListStillTicksTheVaultStore() throws {
        let probe = Config.vaultStoreExists
        defer { Config.vaultStoreExists = probe }
        Config.vaultStoreExists = { true }
        let home = NSTemporaryDirectory() + "aib-vsw-empty-\(getpid())"
        let storeDir = home + "/vault"
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let config = try Config.decode(Data(#"{"folders":[],"tools":[]}"#.utf8))
        let sink = EventSink(notify: false); sink.quiet = true
        let watcher = Watcher(config: config, sink: sink)
        watcher.vaultStoreDir = storeDir
        watcher.snapshot = { _ in [] }
        var polls = 0
        watcher.vaultStoreTick = { _ in polls += 1; var out = VaultStore.TickOutcome(); out.resealed = ["Notes"]; return out }
        let r = watcher.tick()
        XCTAssertEqual(polls, 1); XCTAssertEqual(r.vaultStore.resealed, ["Notes"])
        _ = watcher.tick()
        XCTAssertEqual(polls, 2)
    }
}

final class VaultStoreEmptyConfigDoctorTests: XCTestCase {
    func testDoctorReportsNoFoldersPlusAStoreAsInformation() throws {
        let probe = Config.vaultStoreExists
        defer { Config.vaultStoreExists = probe }
        Config.vaultStoreExists = { true }
        let dir = NSTemporaryDirectory() + "aib-doctor-empty-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let home = dir + "/captain"
        let store = VaultStore(dir: Paths.vaultDir(home: home), keychain: MemoryKeychain())
        _ = try store.createOwnerKey()
        let config = try Config.decode(Data(#"{"folders":[],"tools":[]}"#.utf8))
        let account = Account(name: "captain", uid: getuid(), gid: getgid(), home: home)
        let checks = Doctor.run(config: config, layout: SystemLayout.harness(root: dir + "/system"), account: account)
        let line = checks.first { $0.name == "protected folders" }
        XCTAssertEqual(line?.verdict, .info, checks.map(\.line).joined(separator: "\n"))
        XCTAssertTrue(line?.detail.contains("vault store") ?? false)
        XCTAssertEqual(checks.first { $0.name == "owner key" }?.verdict, .pass)
        XCTAssertNil(checks.first { $0.name == "config" }, "an empty folder list is not a missing config")
    }
}

// MARK: Real images (hdiutil)

final class VaultStoreImageIntegrationTests: XCTestCase {
    /// The whole cycle on real encrypted images, kept tiny: move in, view is read-only at the
    /// kernel (EROFS), edit is not, seal, move out restores the bytes, and an M2 image is rewrapped.
    func testMoveInOpenViewEditSealMoveOutWithRealImages() throws {
        let root = NSTemporaryDirectory() + "aib-store-real-\(getpid())"
        try FileManager.default.createDirectory(atPath: root + "/src/Real", withIntermediateDirectories: true)
        try "TOP SECRET 7".write(toFile: root + "/src/Real/secret.txt", atomically: true, encoding: .utf8)
        let store = VaultStore(dir: root + "/vault", keychain: MemoryKeychain())
        store.imageSizeMB = 32
        defer {
            _ = store.sealAll(reason: "test teardown")
            try? FileManager.default.removeItem(atPath: root)
        }
        let key = try store.createOwnerKey()
        let item = try store.moveIn(path: root + "/src/Real", policy: VaultPolicy(ownerOnly: .edit))
        XCTAssertFalse(Paths.exists(root + "/src/Real"))
        XCTAssertTrue(Paths.isDirectory(item.image + "/bands"))
        let (grepStatus, _) = try Vault.run(["/usr/bin/grep", "-rl", "TOP SECRET", item.image])
        XCTAssertEqual(grepStatus, 1, "ciphertext at rest")
        // View: the kernel refuses writes.
        let ro = try store.open(item, mode: .view, key: key)
        let mnt = ro.session!.mountpoint
        XCTAssertTrue(Vault.isMounted(mnt))
        XCTAssertEqual(try String(contentsOfFile: mnt + "/secret.txt", encoding: .utf8), "TOP SECRET 7")
        XCTAssertThrowsError(try "x".write(toFile: mnt + "/new.txt", atomically: false, encoding: .utf8), "read-only attach")
        try store.seal(ro)
        XCTAssertFalse(Vault.isMounted(mnt)); XCTAssertFalse(Paths.exists(mnt))
        // Edit: writes land in the image.
        let rw = try store.open(item, mode: .edit, key: key)
        try "added".write(toFile: rw.session!.mountpoint + "/new.txt", atomically: true, encoding: .utf8)
        try store.seal(rw)
        let result = try store.moveOut(item, key: key)
        XCTAssertEqual(result.restoredPath, root + "/src/Real")
        XCTAssertEqual(try String(contentsOfFile: root + "/src/Real/new.txt", encoding: .utf8), "added")
        XCTAssertEqual(try String(contentsOfFile: root + "/src/Real/secret.txt", encoding: .utf8), "TOP SECRET 7")
        XCTAssertFalse(Paths.exists(item.image))
    }

    func testRewrapOfAnM2ImageToTheOwnerKey() throws {
        let root = NSTemporaryDirectory() + "aib-rewrap-\(getpid())"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let image = root + "/Private.sparsebundle"
        let password = Vault.generatePassword()   // what M2 printed once as the recovery key
        try Vault.create(image: image, volumeName: "Private", sizeMB: 32, password: password)
        let folder = ProtectedFolder(path: root + "/Private", mode: .closedUntilHuman, vault: VaultConfig(image: image))
        let legacy = #"{"version":1,"keyBlob":"AAEC","ephemeralPublicKey":"AAEC","box":"AAEC","presence":"biometry","createdAt":"2026-09-01T00:00:00Z"}"#
        try legacy.write(toFile: folder.vault!.keyPath, atomically: true, encoding: .utf8)
        XCTAssertEqual(VaultStore.legacyFolderVaults(config: Config(folders: [folder], tools: [])).map(\.folder), [folder.folder])
        let store = VaultStore(dir: root + "/vault", keychain: MemoryKeychain())
        let key = try store.createOwnerKey()
        XCTAssertThrowsError(try store.rewrapLegacy(folder: folder, imagePassword: "wrong")) { XCTAssertTrue("\($0)".contains("does not open"), "\($0)") }
        XCTAssertTrue(try VaultKey.load(folder.vault!.keyPath).isLegacy, "a failed rewrap leaves the M2 file alone")
        try store.rewrapLegacy(folder: folder, imagePassword: password)
        let rewrapped = try VaultKey.load(folder.vault!.keyPath)
        XCTAssertFalse(rewrapped.isLegacy)
        XCTAssertEqual(store.activity().first?.kind, "vault-rewrapped")
        XCTAssertEqual(try BarrierVaultOperations.password(for: folder.vault!, unlock: .ownerKey(key), store: store), password)
        XCTAssertThrowsError(try BarrierVaultOperations.password(for: folder.vault!, unlock: .ownerKey(OwnerKey.generate()), store: store))
        XCTAssertTrue(VaultStore.legacyFolderVaults(config: Config(folders: [folder], tools: [])).isEmpty)
    }
}
