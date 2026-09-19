import XCTest
@testable import AIBarrierApp

/// The design system's rules, enforced on the source: every colour is a token in Theme.swift,
/// nothing is green, and no biometric ever appears except in the copy that rejects it.
final class DesignSystemTests: XCTestCase {
    private static let sourceDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/AIBarrierApp")

    private func appSources() throws -> [(name: String, text: String)] {
        let files = try FileManager.default.contentsOfDirectory(atPath: Self.sourceDir.path).filter { $0.hasSuffix(".swift") }.sorted()
        XCTAssertGreaterThan(files.count, 8, "expected the app's Swift sources at \(Self.sourceDir.path)")
        return try files.map { ($0, try String(contentsOf: Self.sourceDir.appendingPathComponent($0), encoding: .utf8)) }
    }

    /// Strip `//` comments so prose in a comment cannot trip the lint.
    private func code(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                if let range = line.range(of: "//") { return String(line[..<range.lowerBound]) }
                return String(line)
            }
            .joined(separator: "\n")
    }

    func testNoLiteralColoursOutsideTheme() throws {
        let banned = ["Color.white", "Color.black", "Color.red", "Color.green", "Color.blue", "Color.gray",
                      "Color.yellow", "Color.orange", "Color.purple", "Color.pink", "Color.accentColor", "Color.primary",
                      "Color.secondary", "NSColor(", "NSColor.", ".foregroundStyle(.red", ".foregroundStyle(.white",
                      ".foregroundStyle(.secondary", ".foregroundStyle(.primary", ".tint("]
        for (name, text) in try appSources() where name != "Theme.swift" {
            let body = code(text)
            XCTAssertNil(body.range(of: #"(?<![A-Za-z])Color\("#, options: .regularExpression),
                         "\(name) constructs a Color; add a token to Theme.swift instead")
            for token in banned {
                XCTAssertFalse(body.contains(token), "\(name) spells a colour with '\(token)'; add a token to Theme.swift instead")
            }
        }
    }

    func testNoGreenAnywhere() throws {
        // Theme.swift is allowed the `green:` channel label of Color(red:green:blue:).
        for (name, text) in try appSources() where name != "Theme.swift" {
            XCTAssertFalse(code(text).lowercased().contains("green"), "\(name) mentions green; success is the return to Ice")
        }
    }

    func testNoBiometricsExceptTheRejection() throws {
        // The copy that rejects biometrics, and the Kit's legacy M2 presence enum (retired by Lane B).
        let allowed = ["Touch ID is not used. A key is something you hold; a fingerprint is something on this Mac.",
                       "no fingerprint stands in for it", "Touch-ID-era", ".biometryOrPassword", "fingerprint is ever required"]
        for (name, text) in try appSources() {
            var body = code(text)
            for phrase in allowed { body = body.replacingOccurrences(of: phrase, with: "") }
            for word in ["Touch ID", "biometr", "fingerprint", "LAContext", "touchid", "faceid"] {
                XCTAssertFalse(body.lowercased().contains(word.lowercased()), "\(name) references '\(word)'; the owner key replaces biometrics")
            }
        }
    }

    func testOnlyThreeTypeWeights() throws {
        for (name, text) in try appSources() {
            let body = code(text)
            for weight in [".bold", ".heavy", ".black", ".light", ".thin", ".ultraLight"] {
                XCTAssertFalse(body.contains("weight: \(weight)"), "\(name) uses \(weight); only regular, medium and semibold exist")
            }
        }
    }

    func testThemeTokensMatchTheDesignSystem() {
        // The four lights and the near-white, as the design system spells them.
        XCTAssertEqual(Theme.nsColor(.sealed).hexString, "#AEE3FF")
        XCTAssertEqual(Theme.nsColor(.open).hexString, "#F5B54A")
        XCTAssertEqual(Theme.nsColor(.timed).hexString, "#B69CFF")
        XCTAssertEqual(Theme.nsColor(.alert).hexString, "#F0605F")
        XCTAssertEqual(Theme.nsColor(.off).hexString, "#3F3F46")
        XCTAssertEqual(Theme.Space.sidebarWidth, 208)
        XCTAssertEqual(Theme.Space.inspectorWidth, 300)
        XCTAssertEqual(Theme.Radius.control, 6)
        XCTAssertEqual(Theme.Radius.card, 10)
        XCTAssertEqual(Theme.Radius.sheet, 14)
    }

    func testBrandNameIsTheOnlyProductNameLiteral() throws {
        for (name, text) in try appSources() where name != "Theme.swift" {
            XCTAssertFalse(code(text).contains("\"AI Barrier\""), "\(name) spells the product name; use Brand.name")
        }
    }

    func testMarkGeometryHasASeamInEveryState() {
        let rect = CGRect(x: 0, y: 0, width: 120, height: 120)
        let sealed = BarrierMark(throwAmount: 1).path(in: rect)
        let open = BarrierMark(throwAmount: 0).path(in: rect)
        XCTAssertFalse(sealed.isEmpty)
        XCTAssertNotEqual(sealed.description, open.description, "the seam must step when sealed and straighten when open")
        XCTAssertEqual(sealed.boundingRect, rect)
    }

    func testMenuBarImagesAreTemplates() {
        for state in [StateLight.sealed, .open] {
            let image = BarrierMark.menuBarImage(state: state)
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
        }
    }
}

private extension NSColor {
    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
    }
}
