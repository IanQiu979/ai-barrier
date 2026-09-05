import XCTest
@testable import AIBarrierKit

final class M6SpotlightTests: XCTestCase {
    private func scratch(_ name: String) throws -> String {
        let root = NSTemporaryDirectory() + "ai-barrier-m6-spotlight-\(getpid())-\(name)"
        try? FileManager.default.removeItem(atPath: root)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: root) }
        return root
    }

    func testLegacyFolderDefaultsToMetadataNeverIndex() throws {
        let data = Data(#"{"folders":[{"path":"/tmp/Private","mode":"open-until-ai"}],"watcher":{},"tools":[]}"#.utf8)
        let config = try Config.decode(data)

        XCTAssertEqual(config.folders[0].indexing, .metadataNeverIndex)
    }

    func testApplyingMarkerPolicyCreatesSpotlightSentinel() throws {
        let folder = try scratch("marker") + "/Private"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

        let result = try SpotlightProtection.apply(to: folder, policy: .metadataNeverIndex)

        XCTAssertEqual(result, folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder + "/.metadata_never_index"))
    }

    func testApplyingNoIndexPolicyRenamesDirectoryAndPreservesContents() throws {
        let folder = try scratch("suffix") + "/Private"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: URL(fileURLWithPath: folder + "/notes.txt"))

        let result = try SpotlightProtection.apply(to: folder, policy: .noIndexSuffix)

        XCTAssertEqual(result, folder + ".noindex")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        XCTAssertEqual(FileManager.default.contents(atPath: result + "/notes.txt"), Data("secret".utf8))
    }

    func testNoIndexPolicyRejectsOccupiedDestination() throws {
        let root = try scratch("collision")
        let folder = root + "/Private"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: folder + ".noindex", withIntermediateDirectories: true)

        XCTAssertThrowsError(try SpotlightProtection.apply(to: folder, policy: .noIndexSuffix)) { error in
            XCTAssertTrue("\(error)".contains("already exists"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder))
    }

    func testDoctorReportsMarkerAndScreenTimeAsDifferentBoundaries() throws {
        let folder = try scratch("doctor") + "/Private"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        _ = try SpotlightProtection.apply(to: folder, policy: .metadataNeverIndex)
        let config = Config(folders: [ProtectedFolder(path: folder)], tools: [])

        let checks = Doctor.spotlightAndIntelligenceChecks(config: config)

        XCTAssertEqual(checks.first { $0.name == "Spotlight (Private)" }?.verdict, .pass)
        let screenTime = try XCTUnwrap(checks.first { $0.name == "Apple Intelligence / Screen Time" })
        XCTAssertEqual(screenTime.verdict, .info)
        XCTAssertTrue(screenTime.detail.contains("feature gates"))
        XCTAssertTrue(screenTime.detail.contains("not a folder boundary"))
    }

    func testDoctorTreatsClosedVaultAsPrimaryIndexingBoundary() throws {
        let root = try scratch("vault")
        let folder = root + "/Private"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        chmod(folder, 0o000)
        let item = ProtectedFolder(path: folder, mode: .closedUntilHuman,
                                   vault: VaultConfig(image: root + "/Private.sparsebundle"))
        let config = Config(folders: [item], tools: [])

        let check = try XCTUnwrap(Doctor.spotlightAndIntelligenceChecks(
            config: config, isMounted: { _ in false }
        ).first { $0.name == "Spotlight (Private)" })

        XCTAssertEqual(check.verdict, .pass)
        XCTAssertTrue(check.detail.contains("unmounted"))
    }

    /// review3-1: `apply` performs an irreversible rename, so it refuses whole-home / whole-disk
    /// itself rather than trusting each caller to have validated the right path.
    func testNoIndexPolicyRefusesToRenameTheHomeDirectory() throws {
        let root = NSTemporaryDirectory() + "ai-barrier-m6-spotlight-home-\(getpid())"
        try? FileManager.default.removeItem(atPath: root)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: root) }
        try Data("keepsake\n".utf8).write(to: URL(fileURLWithPath: root + "/keepsake.txt"))

        XCTAssertThrowsError(try SpotlightProtection.apply(to: root, policy: .noIndexSuffix, home: root))
        XCTAssertThrowsError(try SpotlightProtection.apply(to: root, policy: .metadataNeverIndex, home: root))

        XCTAssertTrue(Paths.isDirectory(root), "the home directory must not have been renamed")
        XCTAssertFalse(Paths.exists(root + ".noindex"))
        XCTAssertFalse(Paths.exists(root + "/" + SpotlightProtection.marker))
    }

    func testNoIndexPolicyRefusesTheVolumeRoot() {
        XCTAssertThrowsError(try SpotlightProtection.apply(to: "/", policy: .noIndexSuffix))
        XCTAssertFalse(Paths.exists("/.noindex"))
    }

    /// review4-1: doctor must not hard-fail with a repair `spotlight apply` refuses to perform.
    func testMountedVaultWithoutAMarkerWarnsRatherThanFailing() throws {
        let root = NSTemporaryDirectory() + "ai-barrier-m6-vault-doctor-\(getpid())"
        try? FileManager.default.removeItem(atPath: root)
        try FileManager.default.createDirectory(atPath: root + "/Vault", withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: root) }
        let item = ProtectedFolder(path: root + "/Vault", mode: .closedUntilHuman,
                                   vault: VaultConfig(image: root + "/Vault.sparsebundle"))
        let config = Config(folders: [item], tools: [])

        let mounted = Doctor.spotlightAndIntelligenceChecks(config: config, isMounted: { _ in true })
        let check = try XCTUnwrap(mounted.first { $0.name.hasPrefix("Spotlight") })

        XCTAssertEqual(check.verdict, .warn, "a mounted vault has no runnable spotlight repair")
        XCTAssertFalse(check.detail.contains("spotlight apply"))

        let closed = Doctor.spotlightAndIntelligenceChecks(config: config, isMounted: { _ in false })
        XCTAssertEqual(try XCTUnwrap(closed.first { $0.name.hasPrefix("Spotlight") }).verdict, .pass)
    }

    func testPlainFolderMissingItsMarkerStillFailsWithARunnableRepair() throws {
        let root = NSTemporaryDirectory() + "ai-barrier-m6-plain-doctor-\(getpid())"
        try? FileManager.default.removeItem(atPath: root)
        try FileManager.default.createDirectory(atPath: root + "/Private", withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: root) }
        let config = Config(folders: [ProtectedFolder(path: root + "/Private")], tools: [])

        let checks = Doctor.spotlightAndIntelligenceChecks(config: config, isMounted: { _ in false })
        let check = try XCTUnwrap(checks.first { $0.name.hasPrefix("Spotlight") })

        XCTAssertEqual(check.verdict, .fail)
        XCTAssertNoThrow(try SpotlightProtection.apply(to: root + "/Private", policy: .metadataNeverIndex))
        XCTAssertEqual(try XCTUnwrap(Doctor.spotlightAndIntelligenceChecks(config: config, isMounted: { _ in false })
            .first { $0.name.hasPrefix("Spotlight") }).verdict, .pass)
    }
}
