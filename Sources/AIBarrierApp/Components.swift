import AppKit
import SwiftUI

// Reusable pieces of the instrument. Every value here comes from `Theme`.

// MARK: - The mark

/// The captain's mark (Assets/Logo/README.md): a 120-unit machined block, corner radius 28, cut
/// by one 14-wide seam. `throwAmount` is the bolt: 0 is the straight seam (open), 1 the stepped
/// seam (sealed, the lower half offset 24 across the 14-deep overlap band), 0.5 the half throw
/// (sealing). Animating it is the product's one signature movement.
struct BarrierMark: Shape {
    var throwAmount: CGFloat = 1

    var animatableData: CGFloat {
        get { throwAmount }
        set { throwAmount = newValue }
    }

    static func forState(_ state: StateLight) -> BarrierMark {
        BarrierMark(throwAmount: state == .open ? 0 : 1)
    }

    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 120
        let ox = rect.midX - 60 * s, oy = rect.midY - 60 * s
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
        var block = Path()
        block.addRoundedRect(in: CGRect(x: ox, y: oy, width: 120 * s, height: 120 * s),
                             cornerSize: CGSize(width: 28 * s, height: 28 * s), style: .continuous)
        // The seam: an upper slot x 65…79 from the top to y 67, a lower slot 14 wide from y 53
        // to the bottom, its x sliding from 65 (aligned, open) to 41 (stepped, sealed).
        let lowerX = 65 - 24 * max(0, min(1, throwAmount))
        var seam = Path()
        seam.move(to: p(79, 0))
        seam.addLine(to: p(79, 67))
        seam.addLine(to: p(lowerX + 14, 67))
        seam.addLine(to: p(lowerX + 14, 120))
        seam.addLine(to: p(lowerX, 120))
        seam.addLine(to: p(lowerX, 53))
        seam.addLine(to: p(65, 53))
        seam.addLine(to: p(65, 0))
        seam.closeSubpath()
        // Two subpaths; the seam is cut out by even-odd filling (`MarkView` / `fillPath(using:)`).
        block.addPath(seam)
        return block
    }

    /// The menu-bar glyph. The shipped 18 pt template PNGs when the resource bundle is present
    /// (`StatusSealedTemplate` / `StatusOpenTemplate`, `isTemplate` so macOS inverts them), else
    /// the same geometry drawn with AppKit. Callers tint it by state.
    static func menuBarImage(state: StateLight) -> NSImage {
        let name = state == .open ? "StatusOpenTemplate" : "StatusSealedTemplate"
        if let url = DesignAssets.url("Logo/menubar/\(name).png"), let image = NSImage(contentsOf: url) {
            if let retina = DesignAssets.url("Logo/menubar/\(name)@2x.png").flatMap({ NSImageRep.imageReps(withContentsOf: $0)?.first }) {
                image.addRepresentation(retina)
            }
            image.isTemplate = true
            image.size = NSSize(width: 18, height: 18)
            return image
        }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(BarrierMark.forState(state).path(in: rect.insetBy(dx: 1, dy: 1)).cgPath)
            context.setFillColor(Theme.templateInk.cgColor)
            context.fillPath(using: .evenOdd)
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// The mark as a view: Ice by default, its seam following the vault's state, animated with the
/// `seal` motion unless Reduce Motion is on.
struct MarkView: View {
    var sealed = true
    var color: Color = Theme.Light.ice
    var size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        BarrierMark(throwAmount: sealed ? 1 : 0)
            .fill(color, style: FillStyle(eoFill: true))
            .frame(width: size, height: size)
            .animation(Theme.Motion.resolve(Theme.Motion.seal, reduceMotion: reduceMotion), value: sealed)
            .accessibilityHidden(true)
    }
}

/// Finds files under Assets/ whether the app runs from the built bundle, from `swift run`, or
/// from a copy that shipped without its resource bundle (then nil: every caller has a drawn
/// fallback, so a missing bundle never crashes the app).
enum DesignAssets {
    static let bundleName = "ai-barrier_AIBarrierApp.bundle"

    static func url(_ relativePath: String) -> URL? {
        let candidates = [Bundle.main.resourceURL, Bundle.main.bundleURL,
                          Bundle.main.bundleURL.deletingLastPathComponent()].compactMap { $0 }
        for base in candidates {
            let bundle = base.appendingPathComponent(bundleName)
            let url = bundle.appendingPathComponent("Assets").appendingPathComponent(relativePath)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }
}

// MARK: - Lights and badges

/// A 7 px lit disc with its halo. The only thing in the product that glows.
struct StatusLight: View {
    var state: StateLight
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(Theme.Light.color(state))
            .frame(width: size, height: size)
            .shadow(color: state == .off ? Theme.Surface.clear : (size > 7 ? Theme.Light.bigGlow(state) : Theme.Light.glow(state)),
                    radius: size > 7 ? 8 : 4)
            .accessibilityHidden(true)
    }
}

/// Light + label + optional dim note, e.g. "● Open for editing  11 min left".
struct StateLabel: View {
    var state: StateLight
    var text: String
    var note: String? = nil

    var body: some View {
        HStack(spacing: Theme.Space.x8) {
            StatusLight(state: state)
            Text(text).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink1)
            if let note { Text(note).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3) }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

/// State-colour text on a 12 % fill with a 28 % hairline. Never a solid chromatic fill.
struct StatePill: View {
    var text: String
    var state: StateLight

    var body: some View {
        Text(text)
            .font(Theme.Typography.micro).tracking(Theme.Typography.microTracking)
            .foregroundStyle(state == .off ? Theme.Ink.ink2 : Theme.Light.color(state))
            .padding(.horizontal, 9).frame(height: 22)
            .background(state == .off ? Theme.Surface.s3 : Theme.Light.dim(state), in: Capsule())
            .overlay(Capsule().stroke(state == .off ? Theme.Line.l2 : Theme.Light.edge(state)))
    }
}

// MARK: - Surfaces

/// `surface-2` with a `line-1` edge on the canvas. Lift is a step up the ladder, never a shadow.
struct Card<Content: View>: View {
    var surface: Color = Theme.Surface.s2
    var edge: Color = Theme.Line.l1
    var radius: CGFloat = Theme.Radius.card
    @ViewBuilder var content: Content

    var body: some View {
        content
            .background(surface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(edge))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

struct Hairline: View {
    var color: Color = Theme.Line.l1
    var body: some View { Rectangle().fill(color).frame(height: 1) }
}

struct VerticalHairline: View {
    var color: Color = Theme.Line.l1
    var body: some View { Rectangle().fill(color).frame(width: 1) }
}

/// An 11 px ink-3 label above a group ("Policy", "Recent"). Sentence case, never all-caps.
struct SectionLabel: View {
    var text: String
    var body: some View {
        Text(text).font(Theme.Typography.micro).tracking(Theme.Typography.microTracking).foregroundStyle(Theme.Ink.ink3)
    }
}

/// The inspector's key/value grid: 92 px ink-3 keys, ink-1 values (or mono ink-2).
struct KeyValueRow: View {
    var key: String
    var value: String
    var mono = false
    var detail: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.x12) {
            Text(key).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).frame(width: 92, alignment: .leading)
            if mono {
                Text(value).font(Theme.Typography.monoSmall).foregroundStyle(Theme.Ink.ink2)
            } else if let detail {
                (Text(value).foregroundColor(Theme.Ink.ink1) + Text(" · " + detail).foregroundColor(Theme.Ink.ink2))
                    .font(Theme.Typography.meta)
            } else {
                Text(value).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A light beside a sentence and its small print: the consequence of an action.
struct Statement: View {
    var state: StateLight
    var text: Text
    var detail: String? = nil
    var font: Font = Theme.Typography.sheetBody

    var body: some View {
        Card {
            HStack(alignment: .top, spacing: Theme.Space.x12) {
                StatusLight(state: state).padding(.top, 6)
                VStack(alignment: .leading, spacing: Theme.Space.x4) {
                    text.font(font).foregroundStyle(Theme.Ink.ink1).lineSpacing(3)
                    if let detail {
                        Text(detail).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).lineSpacing(2)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 14).padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The 14 px light with a title and a tabular subtitle at the top of an inspector.
struct HeroLight: View {
    var state: StateLight
    var title: String
    var subtitle: String

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: 14) {
                StatusLight(state: state, size: 14)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.Typography.rowTitle).foregroundStyle(Theme.Ink.ink1)
                    Text(subtitle).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Buttons

/// The one Ice button per screen. Black text on the light.
struct PrimaryButtonStyle: ButtonStyle {
    var large = false
    var fill = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(large ? Font.system(size: 14, weight: .medium) : Theme.Typography.label)
            .foregroundStyle(Theme.Surface.onIce)
            .padding(.horizontal, large ? 18 : 13)
            .frame(height: large ? Theme.Space.controlHeightLarge : Theme.Space.controlHeight)
            .frame(maxWidth: fill ? .infinity : nil)
            .background(Theme.Light.ice, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.4)
            .animation(Theme.Motion.micro, value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

/// `surface-3` fill, `line-2` edge, ink-1 text.
struct SecondaryButtonStyle: ButtonStyle {
    var large = false
    var destructive = false
    var fill = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(large ? Font.system(size: 14, weight: .medium) : Theme.Typography.label)
            .foregroundStyle(destructive ? Theme.Light.alert : Theme.Ink.ink1)
            .padding(.horizontal, large ? 18 : 13)
            .frame(height: large ? Theme.Space.controlHeightLarge : Theme.Space.controlHeight)
            .frame(maxWidth: fill ? .infinity : nil)
            .background(configuration.isPressed ? Theme.Surface.s4 : Theme.Surface.s3,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.Line.l2))
            .opacity(isEnabled ? 1 : 0.4)
            .animation(Theme.Motion.micro, value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}

/// Compact secondary button for popover rows (26 px).
struct CompactButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typography.metaMedium)
            .foregroundStyle(Theme.Ink.ink1)
            .padding(.horizontal, 10).frame(height: 26)
            .background(configuration.isPressed ? Theme.Surface.s4 : Theme.Surface.s3,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.Line.l2))
            .contentShape(Rectangle())
    }
}

/// No fill, ink-2 text: links and tertiary actions.
struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typography.label)
            .foregroundStyle(configuration.isPressed ? Theme.Ink.ink1 : Theme.Ink.ink2)
            .padding(.horizontal, 13).frame(height: Theme.Space.controlHeight)
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
    static var primaryLarge: PrimaryButtonStyle { PrimaryButtonStyle(large: true) }
    static var primaryFill: PrimaryButtonStyle { PrimaryButtonStyle(fill: true) }
}

extension ButtonStyle where Self == SecondaryButtonStyle {
    static var secondary: SecondaryButtonStyle { SecondaryButtonStyle() }
    static var secondaryLarge: SecondaryButtonStyle { SecondaryButtonStyle(large: true) }
    static var destructive: SecondaryButtonStyle { SecondaryButtonStyle(destructive: true) }
    static var secondaryFill: SecondaryButtonStyle { SecondaryButtonStyle(fill: true) }
}

extension ButtonStyle where Self == GhostButtonStyle {
    static var ghost: GhostButtonStyle { GhostButtonStyle() }
}

extension ButtonStyle where Self == CompactButtonStyle {
    static var compact: CompactButtonStyle { CompactButtonStyle() }
}

// MARK: - Controls

/// Two or more options in one `surface-3` well; the chosen one lifts to `surface-4`.
struct Segmented<Option: Hashable>: View {
    var options: [(Option, String)]
    @Binding var selection: Option
    var fill = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.0) { option, label in
                Button {
                    withAnimation(Theme.Motion.resolve(Theme.Motion.micro, reduceMotion: reduceMotion)) { selection = option }
                } label: {
                    Text(label)
                        .font(Theme.Typography.metaMedium)
                        .foregroundStyle(selection == option ? Theme.Ink.ink1 : Theme.Ink.ink2)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .frame(maxWidth: fill ? .infinity : nil)
                        .background(selection == option ? Theme.Surface.s4 : Theme.Surface.clear,
                                    in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Theme.Surface.s3, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.Line.l2))
    }
}

/// A 34 × 20 switch: `surface-4` off, Ice on with a black knob.
struct IceToggleStyle: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(Theme.Motion.resolve(Theme.Motion.micro, reduceMotion: reduceMotion)) { configuration.isOn.toggle() }
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule().fill(configuration.isOn ? Theme.Light.ice : Theme.Surface.s4)
                    .overlay(Capsule().stroke(configuration.isOn ? Theme.Surface.clear : Theme.Line.l2))
                Circle().fill(configuration.isOn ? Theme.Surface.onIce : Theme.Ink.ink2)
                    .frame(width: 14, height: 14).padding(3)
            }
            .frame(width: 34, height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// Title + small print on the left, an Ice switch on the right, a hairline above.
struct ToggleRow: View {
    var title: String
    var detail: String
    @Binding var isOn: Bool
    var hairline = true

    var body: some View {
        VStack(spacing: 0) {
            if hairline { Hairline() }
            HStack(alignment: .center, spacing: Theme.Space.x16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.Typography.label).foregroundStyle(Theme.Ink.ink1)
                    Text(detail).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Toggle(title, isOn: $isOn).toggleStyle(IceToggleStyle()).labelsHidden()
            }
            .padding(.vertical, Theme.Space.x12)
        }
    }
}

/// A 16 px square check: `surface-3` with a `line-3` edge, Ice when on.
struct CheckRow: View {
    var text: String
    @Binding var isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            withAnimation(Theme.Motion.resolve(Theme.Motion.micro, reduceMotion: reduceMotion)) { isOn.toggle() }
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isOn ? Theme.Light.ice : Theme.Surface.s3)
                        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(isOn ? Theme.Surface.clear : Theme.Line.l3))
                    if isOn {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.Surface.onIce)
                    }
                }
                .frame(width: 16, height: 16)
                Text(text).font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(text, isOn: $isOn) }
    }
}

/// A `surface-3` input well with a `line-2` edge; Ice edge and ring when focused.
struct InputWell<Content: View>: View {
    var focused = false
    var height: CGFloat = Theme.Space.inputHeight
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(.horizontal, 12)
            .frame(height: height)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Surface.s3, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                .stroke(focused ? Theme.Light.focusEdge : Theme.Line.l2))
            .background(RoundedRectangle(cornerRadius: Theme.Radius.control + 3, style: .continuous)
                .stroke(focused ? Theme.Light.focusRing : Theme.Surface.clear, lineWidth: 3).padding(-3))
    }
}

/// A preset chip ("1 week"); the chosen one lights violet, because presets belong to the clock.
struct PresetChip: View {
    var label: String
    var selected: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Theme.Typography.metaMedium)
                .foregroundStyle(selected ? Theme.Light.timed : Theme.Ink.ink2)
                .padding(.horizontal, 12).frame(height: 28)
                .background(selected ? Theme.Light.dim(.timed) : Theme.Surface.s3, in: Capsule())
                .overlay(Capsule().stroke(selected ? Theme.Light.timedPresetEdge : Theme.Line.l2))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A keyboard shortcut rendered as a key cap.
struct Kbd: View {
    var text: String
    var body: some View {
        Text(text)
            .font(Theme.Typography.monoMicro).foregroundStyle(Theme.Ink.ink3)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Theme.Surface.s2, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(Theme.Line.l2))
    }
}

/// The folder / document glyph in its `surface-3` tile. Symbols are ink, never a state colour.
struct ItemIcon: View {
    var symbol: String
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size / 2, weight: .regular))
            .foregroundStyle(Theme.Ink.ink2)
            .frame(width: size, height: size)
            .background(Theme.Surface.s3, in: RoundedRectangle(cornerRadius: size > 30 ? 8 : Theme.Radius.icon, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size > 30 ? 8 : Theme.Radius.icon, style: .continuous).stroke(Theme.Line.l1))
            .accessibilityHidden(true)
    }
}

// MARK: - Owner key

/// The key shown as an object: 25 characters in five groups of five, SF Mono. It never
/// animates — credentials are not theatre.
struct OwnerKeyDisplay: View {
    var key: String
    var large = false

    var body: some View {
        let groups = OwnerKeyFormat.groups(key)
        let columns = large ? 3 : 5
        VStack(spacing: large ? 12 : 10) {
            ForEach(0..<Int((Double(groups.count) / Double(columns)).rounded(.up)), id: \.self) { rowIndex in
                HStack(spacing: large ? 12 : 10) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = rowIndex * columns + column
                        if index < groups.count {
                            cell(groups[index])
                        } else {
                            cell("").hidden()
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Owner key")
        .accessibilityValue(groups.joined(separator: " "))
    }

    private func cell(_ text: String) -> some View {
        Text(text)
            .font(large ? Theme.Typography.monoKeyLarge : Theme.Typography.monoKey)
            .tracking(large ? Theme.Typography.monoKeyLargeTracking : Theme.Typography.monoKeyTracking)
            .foregroundStyle(Theme.Ink.ink1)
            .monospacedDigit()
            .frame(maxWidth: .infinity).frame(height: large ? 72 : 56)
            .background(large ? Theme.Surface.s2 : Theme.Surface.s3,
                        in: RoundedRectangle(cornerRadius: large ? Theme.Radius.card : Theme.Radius.keyGroup, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: large ? Theme.Radius.card : Theme.Radius.keyGroup, style: .continuous).stroke(Theme.Line.l2))
    }
}

/// Five groups of five for typing the key. One hidden text field holds the whole value; the
/// groups are a rendering of it, so ⌘V pastes a full key in one go.
struct OwnerKeyEntry: View {
    @Binding var text: String
    var autofocus = true
    @FocusState private var focused: Bool
    @Environment(\.staticRender) private var staticRender
    @Environment(\.sampleKeyEntry) private var sampleKeyEntry

    var body: some View {
        let groups = OwnerKeyFormat.groups(text, padTo: 5)
        let activeIndex = min(OwnerKeyFormat.clean(text).count / 5, 4)
        HStack(spacing: 10) {
            ForEach(0..<5, id: \.self) { index in
                let value = groups[index]
                let isActive = (focused || (staticRender && autofocus)) && index == activeIndex && OwnerKeyFormat.clean(text).count < 25
                ZStack {
                    if value.isEmpty && !isActive {
                        Text("·····").font(Theme.Typography.monoKey).tracking(Theme.Typography.monoKeyTracking).foregroundStyle(Theme.Ink.ink4)
                    } else {
                        HStack(spacing: 0) {
                            Text(value).font(Theme.Typography.monoKey).tracking(Theme.Typography.monoKeyTracking).foregroundStyle(Theme.Ink.ink1)
                            if isActive {
                                Rectangle().fill(Theme.Light.ice).frame(width: 1.5, height: 24).accessibilityHidden(true)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 56)
                .background(Theme.Surface.s3, in: RoundedRectangle(cornerRadius: Theme.Radius.keyGroup, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.keyGroup, style: .continuous)
                    .stroke(isActive ? Theme.Light.focusEdge : Theme.Line.l2))
                .background(RoundedRectangle(cornerRadius: Theme.Radius.keyGroup + 3, style: .continuous)
                    .stroke(isActive ? Theme.Light.focusRing : Theme.Surface.clear, lineWidth: 3).padding(-3))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .background(
            TextField("Owner key", text: Binding(get: { text }, set: { text = OwnerKeyFormat.clean($0) }))
                .textFieldStyle(.plain)
                .focused($focused)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .accessibilityLabel("Owner key, 25 characters in five groups")
        )
        .onAppear {
            if autofocus { focused = true }
            if text.isEmpty, autofocus, let sampleKeyEntry { text = OwnerKeyFormat.clean(sampleKeyEntry) }
        }
    }
}

enum OwnerKeyFormat {
    static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    /// Upper-cases and drops anything outside the alphabet, so pasted "7kq4m-2xhnb" still lands.
    static func clean(_ raw: String) -> String {
        String(raw.uppercased().filter { alphabet.contains($0) }.prefix(25))
    }

    static func groups(_ raw: String, padTo count: Int? = nil) -> [String] {
        let chars = Array(clean(raw))
        var out = stride(from: 0, to: chars.count, by: 5).map { String(chars[$0..<min($0 + 5, chars.count)]) }
        if let count { while out.count < count { out.append("") } }
        return out
    }

    static func formatted(_ raw: String) -> String { groups(raw).joined(separator: " ") }

    static func isComplete(_ raw: String) -> Bool { clean(raw).count == 25 }
}

// MARK: - The time-lock ring

/// A violet arc that drains as the date approaches; Ice and a tick once it has opened. Redraws
/// per minute, never animates its progress.
struct CountdownRing: View {
    var progress: Double          // 0 … 1 remaining fraction; 1 means all the way round.
    var big: String
    var small: String? = nil
    var size: CGFloat = 132
    var done = false

    private var stroke: CGFloat { size >= 100 ? 6 : 4 }

    var body: some View {
        ZStack {
            Circle().stroke(Theme.Surface.ringTrack, lineWidth: stroke)
            Circle()
                .trim(from: 0, to: done ? 1 : max(0, min(1, progress)))
                .stroke(done ? Theme.Light.ice : Theme.Light.timed, style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 2) {
                if done {
                    Image(systemName: "checkmark").font(.system(size: size >= 100 ? 26 : 16, weight: .medium)).foregroundStyle(Theme.Light.ice)
                } else {
                    Text(big)
                        .font(size >= 100 ? Theme.Typography.ringNumber : (size >= 70 ? Theme.Typography.ringNumberRow : Theme.Typography.ringNumberSmall))
                        .tracking(size >= 100 ? Theme.Typography.ringNumberTracking : 0)
                        .foregroundStyle(Theme.Ink.ink1).monospacedDigit()
                    if let small, size >= 70 {
                        Text(small).font(size >= 100 ? Theme.Typography.ringCaption : Font.system(size: 10)).foregroundStyle(Theme.Ink.ink3)
                    }
                }
            }
        }
        .padding(stroke / 2)
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(done ? "Time-lock ended" : "\(big) remaining\(small.map { ", " + $0 } ?? "")")
    }
}

// MARK: - Sheet chrome

/// The sheet's item card: icon, name, mono meta, and the "→ Vault / encrypted, sealed" arrow.
struct SheetItemCard: View {
    var symbol: String
    var name: String
    var meta: String
    var arrowTitle: String
    var arrowDetail: String

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: Theme.Space.x12) {
                ItemIcon(symbol: symbol, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(Theme.Typography.rowTitle).foregroundStyle(Theme.Ink.ink1).lineLimit(1)
                    Text(meta).font(Theme.Typography.monoSmall).foregroundStyle(Theme.Ink.ink3).lineLimit(1)
                }
                Spacer(minLength: Theme.Space.x8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(arrowTitle).font(Theme.Typography.monoMeta).foregroundStyle(Theme.Ink.ink2)
                    Text(arrowDetail).font(Theme.Typography.monoMeta).foregroundStyle(Theme.Ink.ink3)
                }
            }
            .padding(.vertical, 12).padding(.horizontal, 14)
        }
    }
}

/// Title, lead and content in the `sheet` surface with the `line-3` edge — the product's one
/// floating layer, over a 62 % scrim. One at a time, never stacked.
struct SheetChrome<Content: View>: View {
    var title: String
    var lead: String
    var width: CGFloat = 560
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(Theme.Typography.heading).tracking(Theme.Typography.headingTracking).foregroundStyle(Theme.Ink.ink1)
            Text(lead).font(Theme.Typography.sheetBody).foregroundStyle(Theme.Ink.ink2).lineSpacing(3)
                .padding(.top, Theme.Space.x8).frame(maxWidth: 60 * 8, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            content
        }
        .padding(Theme.Space.sheetPadding)
        .frame(width: width)
        .background(Theme.Surface.sheet, in: RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sheet, style: .continuous).stroke(Theme.Line.l3))
        .shadow(color: Theme.Surface.sheetShadow, radius: 32, y: 24)
    }
}

/// The sheet's footer: a dim note on the left, Cancel and the primary on the right.
struct SheetFooter<Primary: View>: View {
    var note: String
    var cancel: () -> Void
    @ViewBuilder var primary: Primary

    var body: some View {
        HStack(spacing: Theme.Space.x8) {
            Text(note).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3)
            Spacer(minLength: Theme.Space.x8)
            Button("Cancel", action: cancel).buttonStyle(.secondary).keyboardShortcut(.cancelAction)
            primary
        }
        .padding(.top, 28)
    }
}

// MARK: - Helpers

extension View {
    /// A hairline-separated list: the caller draws rows, this draws the separators.
    func rowSeparator(isLast: Bool) -> some View {
        VStack(spacing: 0) {
            self
            if !isLast { Hairline() }
        }
    }
}

extension Text {
    static func emphasis(_ parts: [(String, Bool)]) -> Text {
        parts.reduce(Text("")) { acc, part in
            acc + (part.1 ? Text(part.0).fontWeight(.medium) : Text(part.0))
        }
    }
}

/// A dropdown drawn entirely in SwiftUI: an input well that opens a `surface-4` list beneath
/// it. (An AppKit `Menu` cannot be drawn by `ImageRenderer`, and the list matches the sheet.)
struct DropdownWell<Option: Hashable>: View {
    var options: [(Option, String)]
    @Binding var selection: Option
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var label: String { options.first { $0.0 == selection }?.1 ?? "" }

    var body: some View {
        Button {
            withAnimation(Theme.Motion.resolve(Theme.Motion.micro, reduceMotion: reduceMotion)) { expanded.toggle() }
        } label: {
            InputWell(focused: expanded) {
                HStack {
                    Text(label).font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink1)
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.Ink.ink3)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) {
            if expanded {
                VStack(spacing: 0) {
                    ForEach(options, id: \.0) { option, text in
                        Button {
                            selection = option
                            withAnimation(Theme.Motion.resolve(Theme.Motion.micro, reduceMotion: reduceMotion)) { expanded = false }
                        } label: {
                            HStack {
                                Text(text).font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink1)
                                Spacer()
                                if option == selection {
                                    Image(systemName: "checkmark").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.Ink.ink2)
                                }
                            }
                            .padding(.horizontal, 12).frame(height: 30)
                            .background(option == selection ? Theme.Surface.s4 : Theme.Surface.clear,
                                        in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(option == selection ? .isSelected : [])
                    }
                }
                .padding(4)
                .background(Theme.Surface.s3, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).stroke(Theme.Line.l3))
                .offset(y: Theme.Space.inputHeight + 4)
                .transition(.opacity)
                .zIndex(1)
            }
        }
        .zIndex(expanded ? 1 : 0)
        .accessibilityElement(children: .contain)
        .accessibilityValue(label)
    }
}
