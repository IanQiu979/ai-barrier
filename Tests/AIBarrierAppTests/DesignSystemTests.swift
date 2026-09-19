import XCTest
@testable import AIBarrierApp

/// The design system as behaviour: the tokens' values, the mark's geometry and the menu-bar
/// images. The textual rules (no colour outside Theme.swift, no green, no biometrics, three
/// weights, one product-name literal) are `scripts/lint-design.sh`, run by test-packaging.sh.
final class DesignSystemTests: XCTestCase {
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
