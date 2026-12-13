import AfterTakeCore
import SwiftUI
import UIKit

/// The AfterTake workbench look on iOS. The values are the Mac's (`app/Sources/AfterTake/UI/Theme.swift`): change a
/// value there and here together.
///
/// Everything is flat: no shadows, no gloss, no gradients. Surfaces, back to front: `canvas` (the screen) → `lane`
/// (where sound is drawn) and `surface` (bars) → `button` (keys). Colour only answers a question about the sound:
/// blue is the original, green is the fixed version being heard or chosen, coral is a marker, amber is the loop,
/// light red is what a fixed version took away. A marker's colour says its state, never its kind.
enum StudioTheme {
    /// The tokens as dynamic `UIColor`s (light / dark follow the trait collection).
    enum UI {
        private static func dyn(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1) -> UIColor {
            dyn(light, alpha, dark, alpha)
        }

        private static func dyn(_ light: UInt32, _ lightAlpha: CGFloat, _ dark: UInt32, _ darkAlpha: CGFloat) -> UIColor {
            UIColor { traitCollection in
                let isDark = traitCollection.userInterfaceStyle == .dark
                let hex = isDark ? dark : light
                return UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                               blue: CGFloat(hex & 0xFF) / 255, alpha: isDark ? darkAlpha : lightAlpha)
            }
        }

        // surfaces
        static let canvas = dyn(0xE9E9ED, 0x151517)
        static let surface = dyn(0xF7F7F9, 0x1E1E21)
        static let lane = dyn(0xFFFFFF, 0x19191B)
        static let panel = dyn(0xF7F7F9, 0x1B1B1E)
        static let well = dyn(0xFFFFFF, 0x0F0F11)
        static let button = dyn(0xE3E3E8, 0x2C2C31)
        static let selected = dyn(0xE4E4EA, 0x26262B)
        static let hairline = dyn(0xD6D6DC, 0x2B2B30)
        static let line2 = dyn(0xE6E6EB, 0x232327)
        static let edge = dyn(0xC4C4CC, 0x3A3A41)
        static let hud = dyn(0x1F2128, 0.95, 0x2C303A, 0.97)
        static let hudInk = dyn(0xF4F5F8, 0xF4F5F8)

        // ink
        static let ink = dyn(0x18181B, 0xF2F2F4)
        static let primaryInk = dyn(0xFFFFFF, 0x151517)
        static let soft = dyn(0x3F3F46, 0xCFCFD6)
        static let sub = dyn(0x5F5F68, 0x9C9CA6)
        static let faint = dyn(0xA5A5AE, 0x5E5E68)
        static let selection = dyn(0x18181B, 0xF2F2F4, alpha: 0.08)
        static let playhead = dyn(0x18181B, 0xFFFFFF)

        // what the colours mean
        static let wave = dyn(0x2F6FE4, 0x8FB8FF)
        static let waveFill = dyn(0xDCE8FF, 0x1D2B47)
        static let waveEdge = dyn(0x9DBBF2, 0x35558F)
        static let fixed = dyn(0x1E9E5A, 0x3CCB7F)
        static let heardWave = dyn(0x1E9E5A, 0x8BE3B4)
        static let heardFill = dyn(0xD6F3E2, 0x173A28)
        static let heardEdge = dyn(0x86D0A8, 0x2C7A51)
        static let heardInk = dyn(0xFFFFFF, 0x0B1F14)
        static let heardText = dyn(0x12703C, 0x3CCB7F)
        static let dim = dyn(0x6E6E78, 0x7A7A85)
        static let dimFill = dyn(0xEEEEF1, 0x232327)
        static let dimEdge = dyn(0xCFCFD6, 0x3A3A41)
        static let markTone = dyn(0xE5533D, 0xFF7A66)
        static let markInk = dyn(0xFFFFFF, 0x1E0A06)
        static let markSoft = dyn(0xE5533D, 0.11, 0xFF7A66, 0.16)
        static let diff = dyn(0xD9503B, 0xFF9C8C)
        static let cycle = dyn(0xE3A600, 0xF5C542)
        static let cycleInk = dyn(0x2A1F00, 0x1A1605)
        static let loop = dyn(0x2F6FE4, 0x6FA3FF)
        static let accent = dyn(0xD9433B, 0xFF6B60)
        static let accentText = dyn(0xC6372C, 0xFF8B80)
        static let caution = dyn(0xB86A14, 0xF0A64A)
    }

    // MARK: surfaces

    /// The screen, a sheet's background.
    static let canvas = Color(uiColor: UI.canvas)
    /// Bars: the ruler, the small player bar, a card.
    static let surface = Color(uiColor: UI.surface)
    /// Where sound is drawn.
    static let lane = Color(uiColor: UI.lane)
    static let panel = Color(uiColor: UI.panel)
    /// The bed of a switch or a text field.
    static let well = Color(uiColor: UI.well)
    /// A key's face.
    static let button = Color(uiColor: UI.button)
    /// The row that is open or being heard.
    static let selected = Color(uiColor: UI.selected)
    /// Separators that close a block.
    static let hairline = Color(uiColor: UI.hairline)
    /// Separators between rows and lanes.
    static let line2 = Color(uiColor: UI.line2)
    /// An outlined key's edge.
    static let edge = Color(uiColor: UI.edge)
    /// Floating notices: dark in both themes.
    static let hud = Color(uiColor: UI.hud)
    static let hudInk = Color(uiColor: UI.hudInk)

    // The names the older screens use.
    static let elevated = button
    static let elevatedLow = button
    static let segOn = selected

    // MARK: ink

    static let ink = Color(uiColor: UI.ink)
    /// The label on an ink key.
    static let primaryInk = Color(uiColor: UI.primaryInk)
    /// Text a step softer than body text: a word that is not being sung.
    static let soft = Color(uiColor: UI.soft)
    /// Secondary text. Never pressed.
    static let sub = Color(uiColor: UI.sub)
    static let faint = Color(uiColor: UI.faint)
    static let selection = Color(uiColor: UI.selection)
    static let playhead = Color(uiColor: UI.playhead)
    static let lyricInk = soft
    static let lyricBar = hairline
    static let lyricNow = ink

    // MARK: what the colours mean

    /// The original audio.
    static let wave = Color(uiColor: UI.wave)
    static let waveFill = Color(uiColor: UI.waveFill)
    static let waveEdge = Color(uiColor: UI.waveEdge)
    /// The fixed version being heard; chosen; connected.
    static let fixed = Color(uiColor: UI.fixed)
    static let candidate = fixed
    static let heardWave = Color(uiColor: UI.heardWave)
    static let heardFill = Color(uiColor: UI.heardFill)
    static let heardEdge = Color(uiColor: UI.heardEdge)
    /// The label on a green key.
    static let heardInk = Color(uiColor: UI.heardInk)
    /// Green as small text.
    static let heardText = Color(uiColor: UI.heardText)
    /// A fixed version that is not being heard; a finished marker.
    static let dim = Color(uiColor: UI.dim)
    static let dimFill = Color(uiColor: UI.dimFill)
    static let dimEdge = Color(uiColor: UI.dimEdge)
    /// A marker that still needs the user.
    static let markTone = Color(uiColor: UI.markTone)
    static let markInk = Color(uiColor: UI.markInk)
    static let markSoft = Color(uiColor: UI.markSoft)
    /// What a fixed version took away.
    static let diff = Color(uiColor: UI.diff)
    /// The loop.
    static let cycle = Color(uiColor: UI.cycle)
    static let cycleInk = Color(uiColor: UI.cycleInk)
    /// The keyboard's focus ring.
    static let loop = Color(uiColor: UI.loop)
    /// Deleting, a critical warning.
    static let accent = Color(uiColor: UI.accent)
    static let accentText = Color(uiColor: UI.accentText)
    /// Amber: waiting to sync, offline.
    static let caution = Color(uiColor: UI.caution)

    /// A marker's colour is its state, never its kind: kinds are words.
    static func markKind(_ kind: MarkKind) -> Color { sub }

    /// A finished marker turns grey.
    static func mark(_ mark: Mark) -> Color { mark.status == "resolved" ? dim : markTone }

    /// The label on a lit amber key.
    static let darkInk = cycleInk

    // MARK: shape and type

    enum Radius {
        static let card: CGFloat = 12
        static let tile: CGFloat = 12
        static let control: CGFloat = 10
        static let cell: CGFloat = 8
    }

    /// Counters (time, counts): the system face with tabular digits.
    static func digits(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }

    /// A readout that is read like a display (a PIN, an address): monospaced.
    static func readout(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

// MARK: - Surfaces

private struct StudioCardModifier: ViewModifier {
    var radius: CGFloat
    var fill: Color
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(StudioTheme.hairline, lineWidth: 1).allowsHitTesting(false))
    }
}

private struct StudioWellModifier: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(StudioTheme.well))
            .overlay(shape.strokeBorder(StudioTheme.hairline, lineWidth: 1).allowsHitTesting(false))
    }
}

/// Something to choose among others like it: a grey key when off; the selected plate with an ink ring when chosen.
private struct StudioTileModifier: ViewModifier {
    var on: Bool
    var radius: CGFloat
    var tint: Color
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(on ? StudioTheme.selected : StudioTheme.button))
            .overlay(shape.strokeBorder(on ? tint : Color.clear, lineWidth: 1.5).allowsHitTesting(false))
    }
}

/// A text field's bed: a well whose edge turns ink while it has the keyboard.
private struct StudioFieldModifier: ViewModifier {
    var focused: Bool
    var radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(StudioTheme.well))
            .overlay(shape.strokeBorder(focused ? StudioTheme.loop : StudioTheme.hairline, lineWidth: focused ? 1.5 : 1)
                .allowsHitTesting(false))
    }
}

/// A floating notice: the dark plate.
private struct StudioHUDModifier: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .foregroundStyle(StudioTheme.hudInk)
            .background(shape.fill(StudioTheme.hud))
    }
}

extension View {
    /// A card on the canvas. (`shadow` is kept for the older call sites; nothing casts one.)
    func studioCard(radius: CGFloat = StudioTheme.Radius.card, fill: Color = StudioTheme.surface,
                    shadow: Bool = true) -> some View {
        modifier(StudioCardModifier(radius: radius, fill: fill))
    }

    func studioWell(radius: CGFloat = StudioTheme.Radius.control) -> some View {
        modifier(StudioWellModifier(radius: radius))
    }

    func studioTile(on: Bool, radius: CGFloat = StudioTheme.Radius.tile, tint: Color = StudioTheme.ink,
                    flat: Bool = false) -> some View {
        modifier(StudioTileModifier(on: on, radius: radius, tint: tint))
    }

    func studioField(focused: Bool = false, radius: CGFloat = 9) -> some View {
        modifier(StudioFieldModifier(focused: focused, radius: radius))
    }

    func studioHUD(radius: CGFloat = StudioTheme.Radius.tile) -> some View {
        modifier(StudioHUDModifier(radius: radius))
    }

    /// A section title: a group in a list, a block in a sheet.
    func studioSectionTitle() -> some View {
        font(.system(size: 13, weight: .semibold)).foregroundStyle(StudioTheme.sub)
    }
}

// MARK: - Badge and LED

/// A status dot: its colour when on, grey when off.
struct StudioLED: View {
    var color: Color
    var on: Bool = true
    var size: CGFloat = 8
    var body: some View {
        Circle()
            .fill(on ? color : StudioTheme.faint)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A word that says a state, as plain coloured text (read, never pressed). `dot` puts a status dot before it.
struct StudioBadge: View {
    let text: String
    var color: Color
    var size: CGFloat
    var dot: Bool

    init(_ text: String, color: Color = StudioTheme.sub, size: CGFloat = 12.5, dot: Bool = false) {
        self.text = text
        self.color = color
        self.size = size
        self.dot = dot
    }

    var body: some View {
        HStack(spacing: 5) {
            if dot { StudioLED(color: color, on: true, size: max(6, size * 0.55)) }
            Text(text).font(.system(size: size, weight: .semibold).monospacedDigit()).foregroundStyle(color).lineLimit(1)
        }
        .fixedSize()
    }
}

/// A marker's numbered flag. Filled coral: fixed versions to choose. Outlined coral: nothing to choose yet.
/// Grey: finished.
struct StudioFlag: View {
    enum Look { case choose, hollow, done }
    let number: Int
    var look: Look
    var size: CGFloat = 24

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
        Text(verbatim: "\(number)")
            .font(.system(size: size * 0.58, weight: .bold).monospacedDigit())
            .minimumScaleFactor(0.6)
            .lineLimit(1)
            .foregroundStyle(look == .choose ? StudioTheme.markInk : look == .done ? StudioTheme.canvas : StudioTheme.markTone)
            .frame(width: size, height: size)
            .background(shape.fill(look == .choose ? StudioTheme.markTone : look == .done ? StudioTheme.dim : Color.clear))
            .overlay(shape.strokeBorder(look == .hollow ? StudioTheme.markTone : Color.clear, lineWidth: 1.5))
            .accessibilityHidden(true)
    }
}

// MARK: - Buttons

/// A button's look while pressed, and faded while it cannot be pressed (a ButtonStyle cannot read isEnabled).
struct StudioDimmed<Content: View>: View {
    let pressed: Bool
    var pressedOpacity: Double = 0.7
    @ViewBuilder var content: Content
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        content
            .opacity(!enabled ? 0.38 : pressed ? pressedOpacity : 1)
            .animation(.easeOut(duration: 0.08), value: pressed)
            .contentShape(Rectangle())
    }
}

/// The ink key: the one thing a screen asks for.
struct StudioPrimaryButtonStyle: ButtonStyle {
    var fullWidth = false
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: compact ? StudioTheme.Radius.control : 14, style: .continuous)
        StudioDimmed(pressed: configuration.isPressed) {
            configuration.label
                .font(.system(size: compact ? 15 : 17, weight: .bold))
                .foregroundStyle(StudioTheme.primaryInk)
                .lineLimit(1)
                .padding(.horizontal, compact ? 14 : 18)
                .frame(minHeight: compact ? 44 : 54)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .background(shape.fill(StudioTheme.ink))
        }
    }
}

/// A grey key. `on`: the selected plate with an ink ring.
struct StudioRaisedButtonStyle: ButtonStyle {
    var on = false
    var fullWidth = false
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: compact ? StudioTheme.Radius.control : 12, style: .continuous)
        StudioDimmed(pressed: configuration.isPressed) {
            configuration.label
                .font(.system(size: compact ? 14.5 : 15.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(StudioTheme.ink)
                .lineLimit(1)
                .padding(.horizontal, compact ? 12 : 16)
                .frame(minHeight: compact ? 44 : 48)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .background(shape.fill(on ? StudioTheme.selected : StudioTheme.button))
                .overlay(shape.strokeBorder(on ? StudioTheme.ink : Color.clear, lineWidth: 1.5).allowsHitTesting(false))
        }
    }
}

/// An on/off key: grey when off, filled with its colour when on (amber for the loop).
struct StudioToggleButtonStyle: ButtonStyle {
    var on: Bool
    var tint: Color = StudioTheme.cycle
    var onInk: Color = StudioTheme.cycleInk
    var fullWidth = false
    var compact = false
    var height: CGFloat = 48
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        StudioDimmed(pressed: configuration.isPressed) {
            configuration.label
                .font(.system(size: 15, weight: on ? .bold : .semibold))
                .foregroundStyle(on ? onInk : StudioTheme.ink)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(minHeight: compact ? 44 : height)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .background(shape.fill(on ? tint : StudioTheme.button))
        }
    }
}

/// A small on/off key whose caller pads the label.
struct StudioLEDKeyStyle: ButtonStyle {
    var on: Bool
    var color: Color = StudioTheme.cycle
    var radius: CGFloat = StudioTheme.Radius.cell
    var onInk: Color = StudioTheme.cycleInk
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        StudioDimmed(pressed: configuration.isPressed) {
            configuration.label
                .foregroundStyle(on ? onInk : StudioTheme.ink)
                .background(shape.fill(on ? color : StudioTheme.button))
        }
    }
}

/// A text action: semibold ink on a faint plate, so it never reads as a caption. Red when it deletes.
struct StudioTextButtonStyle: ButtonStyle {
    var size: CGFloat = 14
    var destructive = false
    func makeBody(configuration: Configuration) -> some View {
        let red = destructive || configuration.role == .destructive
        StudioDimmed(pressed: configuration.isPressed) {
            configuration.label
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(red ? StudioTheme.accentText : StudioTheme.ink)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(StudioTheme.selection))
                .frame(minHeight: 44)
        }
    }
}

/// A square transport key (처음으로, −5, +5) or the wider ink play key.
struct StudioTransportKeyStyle: ButtonStyle {
    var primary = false
    var width: CGFloat = 48
    var height: CGFloat = 48
    func makeBody(configuration: Configuration) -> some View {
        StudioDimmed(pressed: configuration.isPressed) {
            configuration.label
                .font(.system(size: 14, weight: .bold).monospacedDigit())
                .foregroundStyle(primary ? StudioTheme.primaryInk : StudioTheme.ink)
                .frame(width: width, height: height)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(primary ? StudioTheme.ink : StudioTheme.button))
        }
    }
}

// MARK: - Segmented control

/// The selected cell of a segmented control (clear when it is not the selected one).
struct StudioSegmentCell: View {
    var on: Bool
    var radius: CGFloat = StudioTheme.Radius.cell
    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(on ? StudioTheme.button : Color.clear)
    }
}

/// A segmented control: a well with the selected cell on a grey plate. Cells share the width.
struct StudioSegmented<T: Hashable>: View {
    let items: [(T, String)]
    @Binding var selection: T
    var compact = false

    var body: some View {
        HStack(spacing: 3) {
            ForEach(items, id: \.0) { value, label in
                let on = value == selection
                Button {
                    selection = value
                } label: {
                    Text(label)
                        .font(.system(size: compact ? 14 : 15, weight: on ? .bold : .semibold).monospacedDigit())
                        .foregroundStyle(on ? StudioTheme.ink : StudioTheme.sub)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: compact ? 36 : 40)
                        .background(StudioSegmentCell(on: on))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(3)
        .studioWell(radius: 12)
    }
}

// MARK: - Glyphs (hand-drawn, as on the Mac)

struct StudioPlayGlyph: Shape {
    var playing: Bool
    func path(in r: CGRect) -> Path {
        var p = Path()
        if playing {
            let w = r.width * 0.24
            p.addRoundedRect(in: CGRect(x: r.minX + r.width * 0.18, y: r.minY + r.height * 0.12, width: w, height: r.height * 0.76),
                             cornerSize: CGSize(width: 1.5, height: 1.5))
            p.addRoundedRect(in: CGRect(x: r.maxX - r.width * 0.18 - w, y: r.minY + r.height * 0.12, width: w, height: r.height * 0.76),
                             cornerSize: CGSize(width: 1.5, height: 1.5))
        } else {
            p.move(to: CGPoint(x: r.minX + r.width * 0.24, y: r.minY + r.height * 0.1))
            p.addLine(to: CGPoint(x: r.maxX - r.width * 0.08, y: r.midY))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.24, y: r.maxY - r.height * 0.1))
            p.closeSubpath()
        }
        return p
    }
}

/// 처음으로: a bar and a triangle pointing at it.
struct StudioToStartGlyph: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.addRect(CGRect(x: r.minX + r.width * 0.12, y: r.minY + r.height * 0.14, width: r.width * 0.1, height: r.height * 0.72))
        p.move(to: CGPoint(x: r.maxX - r.width * 0.1, y: r.minY + r.height * 0.14))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.34, y: r.midY))
        p.addLine(to: CGPoint(x: r.maxX - r.width * 0.1, y: r.maxY - r.height * 0.14))
        p.closeSubpath()
        return p
    }
}

struct StudioCheckGlyph: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + r.width * 0.08, y: r.minY + r.height * 0.55))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.4, y: r.maxY - r.height * 0.1))
        p.addLine(to: CGPoint(x: r.maxX - r.width * 0.06, y: r.minY + r.height * 0.12))
        return p
    }
}

/// The app's emblem for empty states: a short waveform, the original's blue with the fixed part in green.
struct StudioWaveEmblem: View {
    var size: CGFloat = 112
    private static let bars: [CGFloat] = [0.22, 0.38, 0.62, 0.9, 0.55, 0.34, 0.7, 1.0, 0.64, 0.42, 0.8, 0.5, 0.3, 0.18]

    var body: some View {
        HStack(alignment: .center, spacing: size * 0.022) {
            ForEach(Array(Self.bars.enumerated()), id: \.offset) { idx, h in
                Capsule()
                    .fill((6...9).contains(idx) ? StudioTheme.fixed : StudioTheme.wave)
                    .frame(width: size * 0.034, height: size * 0.5 * h)
            }
        }
        .frame(width: size, height: size * 0.62)
        .accessibilityHidden(true)
    }
}
