import AppKit
import SwiftUI
import AIBarrierKit

// The design system (docs/design/vault-design-round-1.md → design-system.md r1) as named tokens.
// This is the only file in the app target that may spell a colour: every view reads `Theme`.
// The idea: a black instrument with status lights. Colour never paints, it lights; hierarchy is a
// surface ladder plus hairlines, never shadows; SF Pro / SF Mono, weights 400/500/600 only.

enum Theme {
    // MARK: Surfaces — the black ladder, ~4 L* apart. Never derived from white opacity.

    enum Surface {
        /// Window background. True black: a closed vault is ciphertext, there is nothing to see.
        static let canvas = rgb(0x00, 0x00, 0x00)
        /// Sidebar, inspector, grouped regions.
        static let s1 = rgb(0x0B, 0x0B, 0x0D)
        /// Cards, rows, list backgrounds.
        static let s2 = rgb(0x12, 0x12, 0x14)
        /// Hover, selected row, inputs.
        static let s3 = rgb(0x19, 0x19, 0x1C)
        /// Pressed, popovers, menu items on hover.
        static let s4 = rgb(0x21, 0x21, 0x25)
        /// Sheets and dialogs, over `scrim`.
        static let sheet = rgb(0x0F, 0x0F, 0x11)
        /// The 60 % black behind a sheet.
        static let scrim = rgb(0x00, 0x00, 0x00).opacity(0.62)
        /// The one place pure black is text: on the Ice primary button and Ice switch knob.
        static let onIce = rgb(0x00, 0x00, 0x00)
        /// The sheet's single floating shadow.
        static let sheetShadow = rgb(0x00, 0x00, 0x00).opacity(0.65)
        /// A macOS traffic-light placeholder in headless renders.
        static let trafficLight = rgb(0x2A, 0x2A, 0x2E)
        /// The ring track behind a time-lock countdown.
        static let ringTrack = white(0.08)
        static let clear = Color.clear
    }

    // MARK: Hairlines

    enum Line {
        /// Row separators, card edges at rest.
        static let l1 = white(0.06)
        /// Card edges on lift, input borders.
        static let l2 = white(0.10)
        /// Focused/selected edges, sheet border.
        static let l3 = white(0.16)
    }

    // MARK: Text

    enum Ink {
        /// Primary. Apple's near-white; pure white on true black shimmers.
        static let ink1 = rgb(0xF5, 0xF5, 0xF7)
        /// Secondary: metadata, descriptions.
        static let ink2 = rgb(0xA1, 0xA1, 0xAA)
        /// Tertiary: timestamps, placeholders, disabled.
        static let ink3 = rgb(0x6E, 0x6E, 0x76)
        /// Structural: hairline glyphs, empty key groups. Never reading text.
        static let ink4 = rgb(0x3F, 0x3F, 0x46)
    }

    // MARK: State lights — the only chromatic elements. No green: success is the return to Ice.

    enum Light {
        /// Sealed. Also the brand, the focus ring and the single primary button.
        static let ice = rgb(0xAE, 0xE3, 0xFF)
        /// Open right now; plaintext exists. The only colour allowed to stay lit while you work.
        static let open = rgb(0xF5, 0xB5, 0x4A)
        /// Sealed by the clock.
        static let timed = rgb(0xB6, 0x9C, 0xFF)
        /// Refused, wrong key, needs the human.
        static let alert = rgb(0xF0, 0x60, 0x5F)

        static func color(_ state: StateLight) -> Color {
            switch state {
            case .sealed: ice
            case .open: open
            case .timed: timed
            case .alert: alert
            case .off: Ink.ink4
            }
        }

        /// Tinted background behind a badge or the selected sidebar item.
        static func dim(_ state: StateLight) -> Color { color(state).opacity(0.12) }
        static let iceSelection = ice.opacity(0.10)
        /// Badge hairline.
        static func edge(_ state: StateLight) -> Color { color(state).opacity(state == .sealed ? 0.28 : 0.30) }
        /// Halo behind a 7 px light. Only lights glow.
        static func glow(_ state: StateLight) -> Color { color(state).opacity(state == .sealed ? 0.45 : 0.50) }
        static func bigGlow(_ state: StateLight) -> Color { color(state).opacity(0.55) }
        /// Focused input edge and its 3 px ring.
        static let focusEdge = ice.opacity(0.60)
        static let focusRing = ice.opacity(0.14)
        /// A chosen policy card's edge and inset.
        static func choiceEdge(_ state: StateLight) -> Color { color(state).opacity(0.55) }
        static func choiceInset(_ state: StateLight) -> Color { color(state).opacity(0.20) }
        static let timedPresetEdge = timed.opacity(0.45)
        static let timedRowEdge = timed.opacity(0.45)
    }

    // MARK: Type — SF Pro (system) and SF Mono; only 400 / 500 / 600.

    enum Typography {
        /// 40/44 semibold, −0.02 em: the owner key reveal headline, the vault headline count.
        static let display = Font.system(size: 40, weight: .semibold)
        static let displayTracking: CGFloat = -0.02 * 40
        /// 28/34 semibold, −0.015 em: screen titles.
        static let title = Font.system(size: 28, weight: .semibold)
        static let titleTracking: CGFloat = -0.015 * 28
        /// 22/28 semibold, −0.01 em: sheet titles, section headings.
        static let heading = Font.system(size: 22, weight: .semibold)
        static let headingTracking: CGFloat = -0.01 * 22
        /// 17/22 medium: inspector titles.
        static let subhead = Font.system(size: 17, weight: .medium)
        /// 15/22 regular: sheet copy, long descriptions.
        static let body = Font.system(size: 15, weight: .regular)
        /// 14/20: sheet leads and statements (the mockups' sheet body size).
        static let sheetBody = Font.system(size: 14, weight: .regular)
        static let sheetEmphasis = Font.system(size: 14, weight: .medium)
        /// 14/18 medium: row titles.
        static let rowTitle = Font.system(size: 14, weight: .medium)
        /// 13/18 medium: buttons, sidebar items, table headers.
        static let label = Font.system(size: 13, weight: .medium)
        static let labelRegular = Font.system(size: 13, weight: .regular)
        /// 12/16 regular: metadata under rows, timestamps.
        static let meta = Font.system(size: 12, weight: .regular)
        static let metaMedium = Font.system(size: 12, weight: .medium)
        /// 11/14 medium, +0.01 em: badges, column headers, menu-bar text.
        static let micro = Font.system(size: 11, weight: .medium)
        static let microTracking: CGFloat = 0.01 * 11
        static let microRegular = Font.system(size: 11.5, weight: .regular)
        /// SF Mono for paths, sizes, hashes, timestamps. Tabular numerals.
        static let mono = Font.system(size: 13, weight: .regular, design: .monospaced)
        static let monoMeta = Font.system(size: 12, weight: .regular, design: .monospaced)
        static let monoSmall = Font.system(size: 11.5, weight: .regular, design: .monospaced)
        static let monoMicro = Font.system(size: 11, weight: .regular, design: .monospaced)
        /// 22/28 medium, +0.08 em: the owner key typed in groups of five.
        static let monoKey = Font.system(size: 22, weight: .medium, design: .monospaced)
        static let monoKeyTracking: CGFloat = 0.08 * 22
        /// 30 medium, +0.1 em: the owner key shown once at setup.
        static let monoKeyLarge = Font.system(size: 30, weight: .medium, design: .monospaced)
        static let monoKeyLargeTracking: CGFloat = 0.1 * 30
        /// The countdown ring's number: 26/30 semibold, −0.02 em.
        static let ringNumber = Font.system(size: 26, weight: .semibold)
        static let ringNumberTracking: CGFloat = -0.02 * 26
        static let ringNumberRow = Font.system(size: 17, weight: .medium)
        static let ringNumberSmall = Font.system(size: 12, weight: .medium)
        static let ringCaption = Font.system(size: 11, weight: .regular)
        /// Sidebar brand and popover title.
        static let brand = Font.system(size: 14, weight: .semibold)
        static let brandTracking: CGFloat = -0.01 * 14
    }

    // MARK: Spacing — 4-point base.

    enum Space {
        static let x4: CGFloat = 4
        static let x8: CGFloat = 8
        static let x12: CGFloat = 12
        static let x16: CGFloat = 16
        static let x24: CGFloat = 24
        static let x32: CGFloat = 32
        static let x48: CGFloat = 48
        static let x64: CGFloat = 64
        /// Content column inset and the top inset that clears the unified title bar.
        static let contentInset: CGFloat = 24
        static let titleBarInset: CGFloat = 52
        static let sidebarInset: CGFloat = 12
        static let cardPadding: CGFloat = 16
        static let sheetPadding: CGFloat = 24
        static let sidebarWidth: CGFloat = 208
        static let inspectorWidth: CGFloat = 300
        /// The inspector hides below this window width.
        static let inspectorThreshold: CGFloat = 1100
        static let rowMinHeight: CGFloat = 52
        static let sidebarRowHeight: CGFloat = 32
        static let controlHeight: CGFloat = 30
        static let controlHeightLarge: CGFloat = 36
        static let inputHeight: CGFloat = 34
    }

    // MARK: Radii — a control never has a larger radius than its container.

    enum Radius {
        static let control: CGFloat = 6
        static let card: CGFloat = 10
        static let sheet: CGFloat = 14
        static let pill: CGFloat = 999
        static let icon: CGFloat = 7
        static let keyGroup: CGFloat = 8
    }

    // MARK: Motion — durations and easings; everything else in the product is still.

    enum Motion {
        /// 120 ms ease-out: hover fills, press, badge colour change.
        static let micro = Animation.easeOut(duration: 0.12)
        /// 200 ms ease-out: a light changing colour, a row's badge swapping.
        static let state = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.2)
        /// 320 ms spring: sheet in/out, popover in/out, inspector slide.
        static let sheet = Animation.spring(response: 0.32, dampingFraction: 0.86)
        /// 420 ms ease-in-out: the one orchestrated moment, sealing.
        static let seal = Animation.easeInOut(duration: 0.42)

        /// Reduce Motion collapses every duration to zero; state colour changes become instant.
        static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : animation
        }
    }

    private static func rgb(_ r: Int, _ g: Int, _ b: Int) -> Color {
        Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
    }

    private static func white(_ opacity: Double) -> Color { Color.white.opacity(opacity) }

    /// The menu-bar template glyph is drawn black; macOS inverts it as the bar needs.
    static let templateInk = NSColor.black

    /// AppKit needs the same values for the menu-bar image.
    static func nsColor(_ state: StateLight) -> NSColor {
        switch state {
        case .sealed: NSColor(red: 0xAE / 255, green: 0xE3 / 255, blue: 0xFF / 255, alpha: 1)
        case .open: NSColor(red: 0xF5 / 255, green: 0xB5 / 255, blue: 0x4A / 255, alpha: 1)
        case .timed: NSColor(red: 0xB6 / 255, green: 0x9C / 255, blue: 0xFF / 255, alpha: 1)
        case .alert: NSColor(red: 0xF0 / 255, green: 0x60 / 255, blue: 0x5F / 255, alpha: 1)
        case .off: NSColor(red: 0x3F / 255, green: 0x3F / 255, blue: 0x46 / 255, alpha: 1)
        }
    }
}

/// One of the four lights, or none. Text beside a light is always ink, never the light's colour.
enum StateLight: Equatable {
    case sealed, open, timed, alert, off
}

extension StateLight {
    /// The menu-bar tint for the barrier's overall accent. The mark is white when everything is
    /// sealed (a template glyph), amber while something is open, red after a refusal.
    init(_ accent: BarrierAccent) {
        switch accent {
        case .protected: self = .sealed
        case .open: self = .open
        case .alert: self = .alert
        }
    }

    init(_ mode: ToolMode) {
        switch mode {
        case .block: self = .sealed
        case .alert: self = .alert
        case .off: self = .off
        }
    }

    init(_ verdict: KernelVerdict) {
        switch verdict {
        case .allowed: self = .open
        case .denied: self = .alert
        case .notRunning: self = .off
        }
    }
}

/// The product's user-visible name, in one place: it will be renamed before v1.0, and the mark
/// swapped with it. Views never spell the name themselves.
enum Brand {
    static let name = "AI Barrier"
    static let windowID = "main"
    static var openCommand: String { "Open \(name)" }
}
