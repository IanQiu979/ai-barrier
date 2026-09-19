import XCTest
@testable import AIBarrierKit

final class VaultConfigTests: XCTestCase {
    func testDefaultModeIsOpenUntilAIAndRoundTrips() throws {
        let cfg = try Config.decode(#"{"protectedFolder":"/tmp/x"}"#.data(using: .utf8)!)
        XCTAssertEqual(cfg.mode, .openUntilAI); XCTAssertNil(cfg.vault); XCTAssertFalse(cfg.isVault)
        let again = try Config.decode(try cfg.encoded())
        XCTAssertEqual(again, cfg)
        XCTAssertTrue(String(decoding: try cfg.encoded(), as: UTF8.self).contains("\"mode\" : \"open-until-ai\""))
    }

    func testVaultConfigRoundTripsAndFillsDefaults() throws {
        let json = #"{"protectedFolder":"~/Documents/Private","mode":"closed-until-human","vault":{"image":"~/Library/Application Support/ai-barrier/vaults/Private.sparsebundle"}}"#
        let cfg = try Config.decode(json.data(using: .utf8)!)
        XCTAssertTrue(cfg.isVault)
        XCTAssertEqual(cfg.vault?.windowMinutes, 15)
        XCTAssertEqual(cfg.vault?.imagePath, Paths.home + "/Library/Application Support/ai-barrier/vaults/Private.sparsebundle")
        XCTAssertEqual(cfg.vault?.keyPath, Paths.home + "/Library/Application Support/ai-barrier/vaults/Private.vaultkey")
        XCTAssertEqual(try Config.decode(try cfg.encoded()), cfg)
        let r = cfg.resolvingHome("/Users/other")
        XCTAssertEqual(r.vault?.image, "/Users/other/Library/Application Support/ai-barrier/vaults/Private.sparsebundle")
        XCTAssertEqual(r.folder, "/Users/other/Documents/Private")
    }

    func testVaultModeNeedsAVaultSectionOutsideTheFolder() {
        XCTAssertThrowsError(try Config.decode(#"{"protectedFolder":"/tmp/x","mode":"closed-until-human"}"#.data(using: .utf8)!))
        XCTAssertThrowsError(try Config.decode(#"{"protectedFolder":"/tmp/x","mode":"closed-until-human","vault":{"image":"/tmp/x/img.sparsebundle"}}"#.data(using: .utf8)!))
        XCTAssertThrowsError(try Config.decode(#"{"protectedFolder":"/tmp/x","mode":"closed-until-human","vault":{"image":"/tmp/i.sparsebundle","windowMinutes":-1}}"#.data(using: .utf8)!))
        // The M2 `presence` key (Touch ID) is ignored, never an error.
        XCTAssertNoThrow(try Config.decode(#"{"protectedFolder":"/tmp/x","mode":"closed-until-human","vault":{"image":"/tmp/i.sparsebundle","windowMinutes":0,"presence":"biometry-or-password"}}"#.data(using: .utf8)!))
    }

    func testDefaultImagePathAvoidsICloudFolders() {
        let p = VaultConfig.defaultImagePath(forFolder: "/Users/me/Documents/Private", home: "/Users/me")
        XCTAssertTrue(p.hasPrefix("/Users/me/Library/Application Support/ai-barrier/vaults/Private-"), p)
        XCTAssertTrue(p.hasSuffix(".sparsebundle"), p)
    }

    /// The digest is a SHA-256 prefix of the normalized folder path, so the same folder resolves to
    /// the same image after a restart or a reinstall. A literal expectation is the only way to prove
    /// that from one process: a per-process seed (`Hasher`) could not reproduce it.
    func testDefaultImagePathIsStablePerFolderAndDistinctPerSameNamedFolder() {
        let projects = VaultConfig.defaultImagePath(forFolder: "/Users/me/Projects/Private", home: "/Users/me")
        let work = VaultConfig.defaultImagePath(forFolder: "/Users/me/Work/Private", home: "/Users/me")
        XCTAssertNotEqual(projects, work, "two folders named Private must not share one image")
        XCTAssertEqual(projects, "/Users/me/Library/Application Support/ai-barrier/vaults/Private-07f80f4f.sparsebundle")
        XCTAssertEqual(work, "/Users/me/Library/Application Support/ai-barrier/vaults/Private-ae8bb283.sparsebundle")
        XCTAssertEqual(VaultConfig.defaultImagePath(forFolder: "/Users/me/Projects/Private/", home: "/Users/me"), projects,
                       "a trailing slash is the same folder")
        XCTAssertEqual(VaultConfig.keyPath(forImage: projects),
                       "/Users/me/Library/Application Support/ai-barrier/vaults/Private-07f80f4f.vaultkey")
    }

    func testProfileForVaultDeniesImageAndRawDisks() {
        let cfg = Config(protectedFolder: "/tmp/v", mode: .closedUntilHuman, vault: VaultConfig(image: "/tmp/img.sparsebundle"), tools: [])
        let p = Sandbox.profile(for: cfg)
        XCTAssertTrue(p.contains("(subpath \"/tmp/v\")"))
        XCTAssertTrue(p.contains("(subpath \"/private/tmp/v\")"), "realpath form too")
        XCTAssertTrue(p.contains("(subpath \"/tmp/img.sparsebundle\")"))
        XCTAssertTrue(p.contains("(regex #\"^/dev/r?disk[0-9]\")"))
        // A plain folder's profile is unchanged.
        let plain = Sandbox.profile(for: Config(protectedFolder: "/tmp/v", tools: []), vaultStoreDir: nil)
        XCTAssertFalse(plain.contains("/dev/"))
        XCTAssertEqual(plain, Sandbox.profile(protecting: "/tmp/v"))
        // The M8 item store is denied by every config profile, with the raw disks, even before it exists.
        let withStore = Sandbox.profile(for: Config(protectedFolder: "/tmp/v", tools: []), vaultStoreDir: "/tmp/home/.ai-barrier/vault")
        XCTAssertTrue(withStore.contains("(subpath \"/tmp/home/.ai-barrier/vault\")"))
        XCTAssertTrue(withStore.contains("(subpath \"/private/tmp/home/.ai-barrier/vault\")"))
        XCTAssertTrue(withStore.contains("/dev/"))
    }

    func testKernelDeniesRawDisksUnderVaultProfile() throws {
        let p = Sandbox.profile(for: Config(protectedFolder: "/tmp/v", mode: .closedUntilHuman, vault: VaultConfig(image: "/tmp/img.sparsebundle"), tools: []))
        let (st, out) = try Sandbox.runCaptured(profile: p, argv: ["/bin/ls", "-l", "/dev/disk0"])
        XCTAssertNotEqual(st, 0); XCTAssertTrue(out.contains("not permitted"), out)
        let (ok, out2) = try Sandbox.runCaptured(profile: p, argv: ["/bin/ls", "/dev/null"])
        XCTAssertEqual(ok, 0, out2)
    }
}

final class VaultSessionTests: XCTestCase {
    func testMultipleSessionsCoexistAndClearByFolder() throws {
        let home = NSTemporaryDirectory() + "aib-vs-multi-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let first = VaultSession(folder: "/tmp/one", image: "/tmp/one.img", closesAt: nil)
        let second = VaultSession(folder: "/tmp/two", image: "/tmp/two.img", closesAt: nil)

        try Vault.saveSession(first)
        try Vault.saveSession(second)
        XCTAssertEqual(Set(Vault.sessions().map(\.folder)), Set(["/tmp/one", "/tmp/two"]))
        XCTAssertEqual(Vault.session(for: "/tmp/one")?.id, first.id)
        XCTAssertEqual(Vault.session(for: "/tmp/two")?.id, second.id)

        Vault.clearSession(folder: "/tmp/one")
        XCTAssertNil(Vault.session(for: "/tmp/one"))
        XCTAssertEqual(Vault.session(for: "/tmp/two")?.id, second.id)
        Vault.clearSession(folder: "/tmp/two")
        XCTAssertTrue(Vault.sessions().isEmpty)
    }

    func testConcurrentSessionUpdatesDoNotLoseOtherVaults() {
        let home = NSTemporaryDirectory() + "aib-vault-concurrent-home-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let errorLock = NSLock()
        var errors: [Error] = []

        DispatchQueue.concurrentPerform(iterations: 24) { index in
            do {
                try Vault.saveSession(VaultSession(folder: "/tmp/vault-\(index)", image: "/tmp/vault-\(index).img", closesAt: nil))
            } catch {
                errorLock.lock(); errors.append(error); errorLock.unlock()
            }
        }

        XCTAssertTrue(errors.isEmpty, errors.map(String.init(describing:)).joined(separator: ", "))
        XCTAssertEqual(Set(Vault.sessions().map(\.folder)).count, 24)
    }

    func testExpiryAndRoundTrip() throws {
        let home = NSTemporaryDirectory() + "aib-vs-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let t = Date(timeIntervalSince1970: 1_000_000)
        let s = VaultSession(folder: "/tmp/v", image: "/tmp/i", openedAt: t, closesAt: t.addingTimeInterval(900))
        XCTAssertFalse(s.expired(at: t.addingTimeInterval(899)))
        XCTAssertTrue(s.expired(at: t.addingTimeInterval(900)))
        XCTAssertFalse(VaultSession(folder: "/tmp/v", image: "/tmp/i", closesAt: nil).expired(at: .distantFuture), "until closed never expires")
        XCTAssertNil(Vault.session(for: "/tmp/v"))
        try Vault.saveSession(s)
        XCTAssertEqual(Vault.session(for: "/tmp/v")?.id, s.id)
        XCTAssertEqual(Vault.session(for: "/tmp/v")?.closesAt?.timeIntervalSince1970, 1_000_900)
        XCTAssertEqual(Paths.mode(of: Vault.sessionPath), 0o600)
        Vault.clearSession(folder: "/tmp/v")
        XCTAssertNil(Vault.session(for: "/tmp/v"))
    }
}

final class VaultKeyTests: XCTestCase {
    /// Wrap to the owner's public half (no human), unwrap with the typed key, tamper fails closed,
    /// and the on-disk file keeps mode 600.
    func testWrapUnwrapRoundTripWithOwnerKey() throws {
        let key = OwnerKey.generate()
        let record = OwnerKeyRecord.make(for: key, now: Date())
        let secret = "correct horse battery".data(using: .utf8)!
        let w = try VaultKey.wrap(secret: secret, toOwner: record.publicKey)
        XCTAssertEqual(w.version, WrappedSecret.currentVersion); XCTAssertFalse(w.isLegacy)
        XCTAssertFalse(String(decoding: w.box, as: UTF8.self).contains("horse"))
        let dir = NSTemporaryDirectory() + "aib-vk-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/Private.vaultkey"
        try VaultKey.save(w, to: path)
        XCTAssertEqual(Paths.mode(of: path), 0o600)
        let loaded = try VaultKey.load(path)
        XCTAssertEqual(loaded, w)
        let unlock = OwnerUnlock(privateKey: key.privateKey(salt: record.salt), key: key)
        XCTAssertEqual(try VaultKey.unwrap(loaded, with: unlock), secret)
        // A tampered box fails closed; another owner key cannot open it.
        var bad = loaded; bad.box[bad.box.count - 1] ^= 0xff
        XCTAssertThrowsError(try VaultKey.unwrap(bad, with: unlock))
        let other = OwnerKey.generate()
        XCTAssertThrowsError(try VaultKey.unwrap(loaded, with: OwnerUnlock(privateKey: other.privateKey(salt: record.salt), key: other)))
    }

    /// An M2 (Secure Enclave, Touch ID) key file decodes as legacy and is refused with the rewrap hint.
    func testLegacySecureEnclaveFileIsRecognisedNotOpened() throws {
        let json = #"{"version":1,"keyBlob":"AAEC","ephemeralPublicKey":"AAEC","box":"AAEC","presence":"biometry","createdAt":"2026-09-01T00:00:00Z"}"#
        let w = try JSONDecoder().decode(WrappedSecret.self, from: json.data(using: .utf8)!)
        XCTAssertTrue(w.isLegacy)
        let key = OwnerKey.generate()
        XCTAssertThrowsError(try VaultKey.unwrap(w, with: OwnerUnlock(privateKey: key.privateKey(salt: Data()), key: key))) { e in
            XCTAssertTrue("\(e)".contains("rewrap"), "\(e)")
        }
    }

    func testStoreSecretSealRoundTrip() throws {
        let s = Data(OwnerKey.secureRandom(32))
        let sealed = try VaultKey.seal(Data("pw".utf8), storeSecret: s)
        XCTAssertEqual(try VaultKey.open(sealed, storeSecret: s), Data("pw".utf8))
        XCTAssertThrowsError(try VaultKey.open(sealed, storeSecret: Data(OwnerKey.secureRandom(32))))
    }
}

final class VaultImageTests: XCTestCase {
    /// Real hdiutil: create, attach at a folder path, the never-index marker, no plaintext in the
    /// bands, forced detach, and the mount facts the watcher relies on.
    func testCreateAttachDetachRoundTrip() throws {
        let dir = NSTemporaryDirectory() + "aib-img-\(getpid())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let image = dir + "/Test.sparsebundle", mnt = dir + "/Private"
        defer { try? Vault.detach(mountpoint: mnt, force: true); chmod(mnt, 0o700); try? FileManager.default.removeItem(atPath: dir) }
        let pw = Vault.generatePassword()
        XCTAssertEqual(pw.count, 44)
        try Vault.create(image: image, volumeName: "Private", sizeMB: 32, password: pw)
        XCTAssertTrue(Paths.isDirectory(image + "/bands"))
        XCTAssertEqual(Paths.mode(of: image), 0o700)
        XCTAssertTrue(Vault.isExcludedFromTimeMachine(image))
        XCTAssertFalse(Vault.isMounted(mnt))
        XCTAssertThrowsError(try Vault.attach(image: image, mountpoint: mnt, password: "wrong")) { XCTAssertTrue("\($0)".contains("wrong password"), "\($0)") }
        try Vault.attach(image: image, mountpoint: mnt, password: pw)
        XCTAssertTrue(Vault.isMounted(mnt))
        XCTAssertTrue(Vault.isRemovable(mnt), "disk images carry MNT_REMOVABLE (TCC still ignores them)")
        XCTAssertTrue(Vault.device(of: mnt)?.hasPrefix("/dev/disk") ?? false)
        XCTAssertTrue(Paths.exists(mnt + "/" + Vault.neverIndexMarker))
        XCTAssertThrowsError(try Vault.attach(image: image, mountpoint: mnt, password: pw), "double attach refused")
        try "TOP SECRET 42".write(toFile: mnt + "/notes.txt", atomically: true, encoding: .utf8)
        // A process holding the file open: after the forced detach its reads fail, the path is gone.
        let fd = open(mnt + "/notes.txt", O_RDONLY); XCTAssertGreaterThan(fd, 0)
        try Vault.detach(mountpoint: mnt, force: true)
        XCTAssertFalse(Vault.isMounted(mnt))
        var buf = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(pread(fd, &buf, 8, 0), -1); XCTAssertTrue([EIO, EBADF, ENXIO, ENOENT].contains(errno), "\(errno)")
        close(fd)
        XCTAssertEqual(Paths.mode(of: mnt), Vault.sealedMode, "closed mount point is sealed (mode 000)")
        XCTAssertEqual(Vault.strayEntries(in: mnt), [])
        XCTAssertEqual(Paths.mode(of: mnt), Vault.sealedMode, "peeking restores the seal")
        // A stray plaintext file in the closed mount point blocks the next open instead of being hidden.
        chmod(mnt, 0o700); try "oops".write(toFile: mnt + "/stray.txt", atomically: true, encoding: .utf8); chmod(mnt, Vault.sealedMode)
        XCTAssertEqual(Vault.strayEntries(in: mnt), ["stray.txt"])
        XCTAssertThrowsError(try Vault.attach(image: image, mountpoint: mnt, password: pw)) { XCTAssertTrue("\($0)".contains("not empty"), "\($0)") }
        chmod(mnt, 0o700); try FileManager.default.removeItem(atPath: mnt + "/stray.txt"); chmod(mnt, Vault.sealedMode)
        // Attaching over the sealed directory works (diskarbitrationd mounts as root).
        try Vault.attach(image: image, mountpoint: mnt, password: pw)
        XCTAssertTrue(Vault.isMounted(mnt)); XCTAssertEqual(try String(contentsOfFile: mnt + "/notes.txt", encoding: .utf8), "TOP SECRET 42")
        try Vault.detach(mountpoint: mnt, force: false)
        XCTAssertFalse(Vault.isMounted(mnt)); XCTAssertEqual(Paths.mode(of: mnt), Vault.sealedMode)
        // Ciphertext at rest: the secret is nowhere in the bundle.
        let (st, out) = try Vault.run(["/usr/bin/grep", "-rl", "TOP SECRET", image])
        XCTAssertEqual(st, 1, "grep found plaintext: \(out)")
        try Vault.detach(mountpoint: mnt, force: false)   // not mounted: a no-op
    }
}

final class VaultWatcherTests: XCTestCase {
    func testWatcherEjectsEveryMountedVaultIndependently() throws {
        let first = NSTemporaryDirectory() + "aib-vault-one-\(getpid())"
        let second = NSTemporaryDirectory() + "aib-vault-two-\(getpid())"
        // A mounted vault's mount point is always a real directory; the watcher skips absent ones.
        for path in [first, second] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        defer { for path in [first, second] { chmod(path, 0o755); try? FileManager.default.removeItem(atPath: path) } }
        let executable = ProcessInfo.processInfo.arguments[0]
        let basename = (executable as NSString).lastPathComponent
        let config = Config(
            folders: [
                ProtectedFolder(path: first, mode: .closedUntilHuman, vault: VaultConfig(image: first + ".sparsebundle")),
                ProtectedFolder(path: second, mode: .closedUntilHuman, vault: VaultConfig(image: second + ".sparsebundle")),
            ],
            tools: [ToolSpec(id: "test-runner", name: "Test runner", mode: .block, executables: [basename])]
        )
        let sink = EventSink(notify: false); sink.quiet = true
        let watcher = Watcher(config: config, sink: sink)
        watcher.ignoredPids = []
        watcher.snapshot = { _ in
            [ProcessRecord(pid: getpid(), ppid: getppid(), uid: Int(getuid()), name: basename, path: executable)]
        }
        var mounted = Set([first, second])
        var ejected: [String] = []
        var sessions = Dictionary(uniqueKeysWithValues: [first, second].map {
            ($0, VaultSession(folder: $0, image: $0 + ".sparsebundle", closesAt: nil))
        })
        watcher.vaultIsMounted = { mounted.contains($0) }
        watcher.vaultEject = { ejected.append($0); mounted.remove($0) }
        watcher.vaultSession = { sessions[$0] }
        watcher.vaultClearSession = { sessions[$0] = nil }

        let result = watcher.tick()
        XCTAssertEqual(Set(ejected), Set([first, second]))
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertFalse(result.vaultOpen)
        XCTAssertTrue(result.ejected)
        XCTAssertEqual(Set(result.folderStates.filter(\.value.ejected).map(\.key)), Set([first, second]))
    }

    /// Vault mode reactions with the mount and eject stubbed: an unsandboxed block-mode tool
    /// ejects while mounted (and only logs while closed), an expired window closes, and the
    /// folder is never chmod-locked.
    func testOffenderEjectsOnlyWhileMountedAndWindowExpiryCloses() throws {
        let home = NSTemporaryDirectory() + "aib-vw-home-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let folder = NSTemporaryDirectory() + "aib-vw-\(getpid())"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { chmod(folder, 0o755); try? FileManager.default.removeItem(atPath: folder) }
        let binName = "aibvlt\(getpid())"
        let binPath = NSTemporaryDirectory() + binName
        try? FileManager.default.removeItem(atPath: binPath)
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: binPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binPath)
        defer { try? FileManager.default.removeItem(atPath: binPath) }
        var cfg = Config(protectedFolder: folder, mode: .closedUntilHuman, vault: VaultConfig(image: NSTemporaryDirectory() + "aib-vw.sparsebundle"),
                         tools: [ToolSpec(id: "sleepy", name: "Sleepy", mode: .block, executables: [binName])])
        cfg.watcher.notify = false
        let sink = EventSink(notify: true); sink.quiet = true; sink.postsBanners = false
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let w = Watcher(config: cfg, sink: sink)
        var mounted = false, ejects = 0, session: VaultSession? = nil
        var clock = Date(timeIntervalSince1970: 1_000)
        w.now = { clock }
        w.vaultIsMounted = { _ in mounted }
        w.vaultEject = { _ in ejects += 1; mounted = false }
        w.vaultSession = { _ in session }
        w.vaultClearSession = { _ in session = nil }

        // Closed, no tools: nothing.
        var r = w.tick()
        XCTAssertFalse(r.vaultOpen); XCTAssertFalse(r.ejected); XCTAssertTrue(events.isEmpty)

        // Closed, tool appears: logged without a banner, no eject, no lock.
        let child = Process(); child.executableURL = URL(fileURLWithPath: binPath); child.arguments = ["30"]
        try child.run(); defer { child.terminate() }
        r = w.tick()
        XCTAssertEqual(r.offenders.count, 1, events.map { $0.line }.joined(separator: "\n"))
        XCTAssertEqual(ejects, 0); XCTAssertFalse(r.locked); XCTAssertFalse(FolderLock.isLocked(folder)); XCTAssertEqual(Paths.mode(of: folder), 0o755)
        let seen = events.filter { $0.kind == "unsandboxed-tool" }
        XCTAssertEqual(seen.count, 1); XCTAssertNil(seen[0].banner); XCTAssertTrue(seen[0].detail.contains("vault is closed"), seen[0].detail)

        // Tool still running when the vault is opened by hand: ejected within one tick, banner, session cleared.
        mounted = true; session = VaultSession(folder: folder, image: cfg.vault!.imagePath, openedAt: clock, closesAt: clock.addingTimeInterval(900))
        r = w.tick()
        XCTAssertTrue(r.ejected); XCTAssertEqual(ejects, 1); XCTAssertFalse(r.vaultOpen); XCTAssertNil(session)
        let ej = events.filter { $0.kind == "ejected" }
        XCTAssertEqual(ej.count, 1); XCTAssertEqual(ej[0].tool, "sleepy"); XCTAssertNotNil(ej[0].banner); XCTAssertTrue(ej[0].detail.contains("Sleepy"), ej[0].detail)
        XCTAssertEqual(events.filter { $0.kind == "locked" }.count, 0)

        // Tool gone, vault opened again: stays open while inside the window, closes when it ends.
        child.terminate(); child.waitUntilExit()
        mounted = true; session = VaultSession(folder: folder, image: cfg.vault!.imagePath, openedAt: clock, closesAt: clock.addingTimeInterval(900))
        r = w.tick()
        XCTAssertTrue(r.vaultOpen); XCTAssertFalse(r.ejected); XCTAssertEqual(ejects, 1)
        XCTAssertEqual(events.filter { $0.kind == "tool-stopped" }.count, 1)
        clock = clock.addingTimeInterval(901)
        r = w.tick()
        XCTAssertTrue(r.ejected); XCTAssertEqual(ejects, 2); XCTAssertFalse(r.vaultOpen); XCTAssertNil(session)
        XCTAssertEqual(events.filter { $0.kind == "vault-closed" }.count, 1)
        // Until-closed sessions never expire on their own.
        mounted = true; session = VaultSession(folder: folder, image: cfg.vault!.imagePath, openedAt: clock, closesAt: nil)
        clock = clock.addingTimeInterval(100_000)
        r = w.tick()
        XCTAssertTrue(r.vaultOpen); XCTAssertEqual(ejects, 2)
    }
}

final class VaultDoctorTests: XCTestCase {
    func testVaultChecksCoverEveryVaultFolder() throws {
        let root = NSTemporaryDirectory() + "aib-multi-vault-doctor-\(getpid())"
        let one = root + "/one", two = root + "/two"
        try FileManager.default.createDirectory(atPath: one, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: two, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let config = Config(folders: [
            ProtectedFolder(path: one, mode: .closedUntilHuman, vault: VaultConfig(image: root + "/one.sparsebundle")),
            ProtectedFolder(path: two, mode: .closedUntilHuman, vault: VaultConfig(image: root + "/two.sparsebundle")),
        ], tools: [])

        let checks = Doctor.vaultChecks(config: config, home: root, ownerKeyExists: true, mounted: { _ in false },
                                        session: { _ in nil }, tmExcluded: { _ in false })
        XCTAssertEqual(checks.filter { $0.name.hasPrefix("vault image") }.count, 2)
        XCTAssertTrue(checks.contains { $0.detail.contains("one.sparsebundle") })
        XCTAssertTrue(checks.contains { $0.detail.contains("two.sparsebundle") })
    }

    func testVaultChecksReportMissingPiecesAndPlacement() throws {
        let dir = NSTemporaryDirectory() + "aib-vd-\(getpid())"
        try FileManager.default.createDirectory(atPath: dir + "/Private", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let cfg = Config(protectedFolder: dir + "/Private", mode: .closedUntilHuman,
                         vault: VaultConfig(image: dir + "/Documents/Private.sparsebundle"), tools: [])
        let checks = Doctor.vaultChecks(config: cfg, home: dir, ownerKeyExists: false,
                                        mounted: { _ in false }, session: { _ in nil }, tmExcluded: { _ in false })
        func verdict(_ name: String) -> Doctor.Verdict? { checks.first { $0.name == name }?.verdict }
        XCTAssertEqual(verdict("vault image"), .fail)
        XCTAssertEqual(verdict("vault key"), .fail)
        XCTAssertEqual(verdict("owner key"), .fail)
        XCTAssertEqual(verdict("vault image location"), .warn, checks.map { $0.line }.joined(separator: "\n"))
        XCTAssertEqual(verdict("vault state"), .info)
        XCTAssertTrue(Doctor.vaultChecks(config: Config(protectedFolder: "/tmp/x", tools: []), ownerKeyExists: false).isEmpty, "plain folders have no vault checks")
        // Mounted past its window, with the image present and excluded: warn about the stale window.
        try FileManager.default.createDirectory(atPath: cfg.vault!.imagePath, withIntermediateDirectories: true)
        let stale = VaultSession(folder: cfg.folder, image: cfg.vault!.imagePath, openedAt: .distantPast, closesAt: Date(timeIntervalSince1970: 1))
        let c2 = Doctor.vaultChecks(config: cfg, home: dir, ownerKeyExists: true, mounted: { _ in true }, session: { _ in stale }, tmExcluded: { _ in true })
        XCTAssertEqual(c2.first { $0.name == "vault image" }?.verdict, .pass)
        XCTAssertEqual(c2.first { $0.name == "vault backups" }?.verdict, .pass)
        XCTAssertEqual(c2.first { $0.name == "vault state" }?.verdict, .warn)
        XCTAssertNil(c2.first { $0.name == "owner key" })
        // A legacy (M2 Touch ID) key file is a failure naming the rewrap.
        let legacy = #"{"version":1,"keyBlob":"AAEC","ephemeralPublicKey":"AAEC","box":"AAEC","presence":"biometry","createdAt":"x"}"#
        try legacy.write(toFile: cfg.vault!.keyPath, atomically: true, encoding: .utf8)
        let c3 = Doctor.vaultChecks(config: cfg, home: dir, ownerKeyExists: true, mounted: { _ in false }, session: { _ in nil }, tmExcluded: { _ in true })
        XCTAssertEqual(c3.first { $0.name == "vault key" }?.verdict, .fail)
        XCTAssertTrue(c3.first { $0.name == "vault key" }?.detail.contains("rewrap") ?? false)
    }
}

final class DefaultVaultImageOwnershipTests: XCTestCase {
    private var root = ""
    private var configPath: String { root + "/config.json" }

    private let operations = BarrierVaultOperations(
        create: { _, _ in nil },
        open: { item, _, _ in VaultSession(folder: item.folder, image: item.vault!.imagePath, closesAt: nil) },
        close: { _ in }
    )

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "aib-vault-image-\(getpid())-\(UUID().uuidString)"
        for name in ["Projects/Private", "Work/Private"] {
            try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        for name in ["Projects/Private", "Work/Private"] { chmod(root + "/" + name, 0o755) }
        try? FileManager.default.removeItem(atPath: root)
    }

    /// Regression: the default image was `<basename>.sparsebundle`, so the second folder named
    /// `Private` collided with the first and `validate()` refused it — with no way to pick another
    /// image from the window.
    func testTwoFoldersWithTheSameNameEachGetTheirOwnVault() throws {
        let controller = BarrierController(configPath: configPath, vaultOperations: operations)
        try controller.createVault(path: root + "/Projects/Private")
        try controller.createVault(path: root + "/Work/Private")

        let saved = try Config.load(path: configPath)
        let images = saved.folders.compactMap { $0.vault?.imagePath }
        XCTAssertEqual(images.count, 2)
        XCTAssertEqual(Set(images).count, 2, "each vault folder needs its own image")
        XCTAssertNoThrow(try saved.validate())
    }

    func testTheSameFolderKeepsOneImageAcrossConfigReload() throws {
        let folder = root + "/Projects/Private"
        let controller = BarrierController(configPath: configPath, vaultOperations: operations)
        try controller.createVault(path: folder)
        let first = try Config.load(path: configPath).folders.first?.vault?.imagePath

        // A config rewrite (any other mutation) must not move the image.
        try Config.load(path: configPath).save(path: configPath)
        let reloaded = try Config.load(path: configPath).folders.first?.vault?.imagePath
        XCTAssertEqual(reloaded, first)
        XCTAssertEqual(reloaded, VaultConfig.defaultImagePath(forFolder: folder),
                       "a fresh derivation of the same folder resolves to the same image")
    }

    func testAnImageOwnedByAnotherFolderIsRefusedByName() throws {
        let owner = root + "/Projects/Private", other = root + "/Work/Private"
        let controller = BarrierController(configPath: configPath, vaultOperations: operations)
        try controller.createVault(path: owner)
        let ownerImage = try XCTUnwrap(Config.load(path: configPath).folders.first?.vault?.imagePath)

        XCTAssertThrowsError(try controller.createVault(path: other, image: ownerImage)) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains(owner), text)
            XCTAssertTrue(text.contains(other), text)
        }
        let after = try Config.load(path: configPath)
        XCTAssertEqual(after.folders.count, 1, "the second folder must not silently attach to the first vault")
    }
}

final class ConfigWriteDurabilityTests: XCTestCase {
    /// Regression: a non-atomic write truncates the file in place, so the app's 1 s sampler could
    /// decode a partial config and replace the whole window with the "config needs attention"
    /// screen. An atomic write replaces the directory entry instead, which is observable as a new
    /// inode, and a concurrent reader only ever sees a complete document.
    func testSaveReplacesTheFileAndNeverExposesAPartialConfig() throws {
        let root = NSTemporaryDirectory() + "aib-config-atomic-\(getpid())-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = root + "/config.json"
        var config = Config(folders: [ProtectedFolder(path: "/tmp/one")], tools: Config.defaultTools())
        try config.save(path: path)

        func inode(_ p: String) throws -> UInt64 {
            var st = stat()
            guard stat(p, &st) == 0 else { throw BarrierError.message("stat failed") }
            return UInt64(st.st_ino)
        }
        let before = try inode(path)
        config.tools[0].mode = .alert
        try config.save(path: path)
        XCTAssertNotEqual(try inode(path), before, "an atomic save swaps in a new file rather than truncating in place")

        var readFailure: String?
        let stop = DispatchSemaphore(value: 0)
        let reader = Thread {
            while stop.wait(timeout: .now()) == .timedOut {
                do { _ = try Config.load(path: path) }
                catch { readFailure = "\(error)"; return }
            }
        }
        reader.start()
        for index in 0..<200 {
            config.tools[0].mode = index % 2 == 0 ? .block : .alert
            try config.save(path: path)
        }
        stop.signal()
        while !reader.isFinished { usleep(2_000) }
        XCTAssertNil(readFailure, "a concurrent reader must never observe a half-written config")
        XCTAssertEqual(try Config.load(path: path).tools[0].mode, config.tools[0].mode)
    }
}
