import XCTest
@testable import AIBarrierApp

/// The view-model contract and its sample store: what Lane B's store must also satisfy.
@MainActor
final class VaultPresentableTests: XCTestCase {
    func testOwnerKeyFormatCleansAndGroups() {
        XCTAssertEqual(OwnerKeyFormat.clean("7kq4m-2xhnb 9rtc6/d3vwp_l8jzf"), "7KQ4M2XHNB9RTC6D3VWPL8JZF")
        XCTAssertEqual(OwnerKeyFormat.clean("IO01"), "")   // I, O, 0 and 1 are not in the alphabet
        XCTAssertEqual(OwnerKeyFormat.groups("7KQ4M2XHNB9RTC6"), ["7KQ4M", "2XHNB", "9RTC6"])
        XCTAssertEqual(OwnerKeyFormat.groups("7KQ4M2X", padTo: 5), ["7KQ4M", "2X", "", "", ""])
        XCTAssertEqual(OwnerKeyFormat.formatted(PreviewVaultStore.sampleKey), "7KQ4M 2XHNB 9RTC6 D3VWP L8JZF")
        XCTAssertTrue(OwnerKeyFormat.isComplete(PreviewVaultStore.sampleKey))
        XCTAssertFalse(OwnerKeyFormat.isComplete("7KQ4M"))
        XCTAssertEqual(OwnerKeyFormat.clean(PreviewVaultStore.sampleKey + "EXTRA").count, 25)
    }

    func testSampleMatchesTheMockups() {
        let store = PreviewVaultStore()
        XCTAssertEqual(store.items.count, 10)
        XCTAssertEqual(store.openItems.map(\.name), ["Rune — investor notes"])
        XCTAssertEqual(store.timeLockedItems.count, 3)
        XCTAssertEqual(store.items.first?.kind, .ownerKey)
        XCTAssertEqual(store.items.first?.policy.title, "Always sealed")
        XCTAssertEqual(store.item("journal")?.policy.title, "Owner-only + Time-lock")
        XCTAssertEqual(store.item("letter")?.policy.title, "Time-lock")
        XCTAssertEqual(store.item("letter")?.policy.detail(now: PreviewVaultStore.now), "Opens 24 Oct 2026, 09:00")
        XCTAssertEqual(store.item("tax-2025")?.sizeLine, "38 items · 214 MB")
        XCTAssertEqual(store.item("letter")?.sizeLine, "14 KB")
        XCTAssertEqual(store.barrier.blockedToolCount, 13)
    }

    func testOpenRequiresTheOwnerKeyAndReadOnlyIsTheDefaultMode() async throws {
        let store = PreviewVaultStore()
        do {
            try await store.open(id: "tax-2025", mode: .view, window: .idle15, ownerKey: "WRONGWRONGWRONGWRONGWRONG")
            XCTFail("a wrong key must not open anything")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("Wrong owner key."))
        }
        XCTAssertEqual(store.item("tax-2025")?.state, .sealed)
        try await store.open(id: "tax-2025", mode: .view, window: .idle15, ownerKey: PreviewVaultStore.sampleKey)
        guard case .open(let mode, let resealsAt?)? = store.item("tax-2025")?.state else { return XCTFail("not open") }
        XCTAssertEqual(mode, .view)
        XCTAssertEqual(resealsAt.timeIntervalSinceNow, 15 * 60, accuracy: 5)
        XCTAssertEqual(store.openItems.count, 2)
        try await store.sealEverything()
        XCTAssertTrue(store.openItems.isEmpty)
    }

    func testTimeLockRoundTrip() async throws {
        let store = PreviewVaultStore()
        let opensAt = Formatters.date(2027, 3, 1, 9, 0)
        try await store.createTimeLock(id: "contracts", opensAt: opensAt, requireOwnerKeyAfter: true, ownerKey: nil)
        let item = try XCTUnwrap(store.item("contracts"))
        XCTAssertEqual(item.state, .timeLocked(opensAt: opensAt))
        XCTAssertEqual(item.policy.title, "Owner-only + Time-lock")
        XCTAssertEqual(item.policy.timeLock?.requireOwnerKeyAfter, true)
        XCTAssertEqual(store.timeLockedItems.count, 4)
        // Sealing a time-locked item keeps it on the clock; nothing opens it sooner.
        try await store.seal(id: "contracts")
        XCTAssertEqual(store.item("contracts")?.state, .timeLocked(opensAt: opensAt))
    }

    func testOwnerKeyIsNotPersistedUntilCommitted() async throws {
        let store = PreviewVaultStore(ownerKey: nil)
        await XCTAssertThrowsErrorAsync(try await store.commitOwnerKey())
        XCTAssertNil(store.ownerKey)
        let key = try await store.generateOwnerKey()
        XCTAssertTrue(OwnerKeyFormat.isComplete(key))
        XCTAssertNil(store.ownerKey, "a quit before Continue must leave the vault without a key, not with a lost one")
        try await store.commitOwnerKey()
        XCTAssertNotNil(store.ownerKey)
        await XCTAssertThrowsErrorAsync(try await store.commitOwnerKey())
    }

    func testMoveOutNeedsTheKeyAndRemovesTheItem() async throws {
        let store = PreviewVaultStore()
        await XCTAssertThrowsErrorAsync(try await store.moveOut(id: "contracts", destinationPath: "/tmp", keepBarrier: true,
                                                                removeFromBrowserManifest: false, ownerKey: "nope"))
        XCTAssertNotNil(store.item("contracts"))
        try await store.moveOut(id: "contracts", destinationPath: "/tmp", keepBarrier: true,
                                removeFromBrowserManifest: false, ownerKey: PreviewVaultStore.sampleKey)
        XCTAssertNil(store.item("contracts"))
    }

    func testFormatters() {
        let now = PreviewVaultStore.now
        XCTAssertEqual(Formatters.bytes(214_000_000), "214 MB")
        XCTAssertEqual(Formatters.bytes(1_200_000), "1.2 MB")
        XCTAssertEqual(Formatters.bytes(14_000), "14 KB")
        XCTAssertEqual(Formatters.bytes(2_400_000_000), "2.4 GB")
        // Wall-clock spans in a zone with no DST transition, so the expectation holds wherever the
        // suite runs; the sample dates themselves are local because the mockups are.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let utcDate = { (y: Int, m: Int, d: Int, h: Int, min: Int) in
            utc.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
        }
        let utcNow = utcDate(2026, 9, 18, 22, 53)
        XCTAssertEqual(Formatters.remaining(utcDate(2026, 10, 24, 9, 0), now: utcNow, hours: true), "35 d 10 h")
        XCTAssertEqual(Formatters.remaining(utcDate(2027, 1, 1, 9, 0), now: utcNow), "104 d")
        XCTAssertEqual(Formatters.remaining(now.addingTimeInterval(11 * 60 + 42), now: now), "11 min")
        XCTAssertEqual(Formatters.countdown(now.addingTimeInterval(11 * 60 + 42), now: now), "11:42")
        XCTAssertEqual(Formatters.lastOpened(nil, now: now), "Never")
        XCTAssertEqual(Formatters.lastOpened(now, now: now), "Now")
        XCTAssertEqual(Formatters.lastOpened(Formatters.date(2026, 9, 17, 21, 14), now: now), "Yesterday 21:14")
        XCTAssertEqual(Formatters.lastOpened(Formatters.date(2026, 9, 12, 10, 0), now: now), "12 Sep")
        XCTAssertEqual(Formatters.fullDate(Formatters.date(2027, 1, 1, 9, 0)), "Friday 1 January 2027")
        XCTAssertEqual(Formatters.ringProgress(sealedAt: now.addingTimeInterval(-100), opensAt: now.addingTimeInterval(300), now: now), 0.75)
        XCTAssertEqual(PathDisplay.abbreviate("/Users/x/Documents/Tax", home: "/Users/x"), "~/Documents/Tax")
        XCTAssertEqual(PathDisplay.abbreviate("/tmp/x", home: "/Users/x"), "/tmp/x")
    }
}

private func XCTAssertThrowsErrorAsync(_ expression: @autoclosure () async throws -> Void,
                                       file: StaticString = #filePath, line: UInt = #line) async {
    do {
        try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {}
}
