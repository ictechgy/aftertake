import AppKit
import SwiftUI

/// The AfterTake look (2026-12-13, "담백"): the workbench's form (lanes, a side panel) on a plain white ground. The
/// DAW form was asked for on 12-12; drawn black and boxed it read as hard and without warmth ("너무 딱딱해",
/// "정감이 없어"), so the look follows the owner's natural-plain guide: white (dark: the system's own grey, never
/// near-black), one hairline between things, and colour for three things only: blue is sound, red is a marker or
/// a place to look at, black is what you press. The iOS app keeps its values in StudioTheme.swift.
///
/// Surfaces: `canvas`, `lane`, `surface` and `panel` are the same ground; `well` is the one grey (a group of
/// rows, a field, a segmented control's groove). Three kinds of button: the ink one, the outlined one, and a
/// small text one. Nothing has a gradient; the only shadow is under a segmented control's white cell.
enum Theme {
    private static func dyn(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1) -> NSColor {
        dyn(light, alpha, dark, alpha)
    }

    private static func dyn(_ light: UInt32, _ lightAlpha: CGFloat, _ dark: UInt32, _ darkAlpha: CGFloat) -> NSColor {
        NSColor(name: nil) { ap in
            let isDark = ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }

    // MARK: surfaces

    /// The window: warm alabaster paper / obsidian graphite.
    static let canvas = dyn(0xFFFFFF, 0x1C1C1E)
    /// Cards, bars, sheets' panels: pure paper / carbon.
    static let surface = dyn(0xFFFFFF, 0x1C1C1E)
    /// What sits on a card and can be pressed or is selected: a key, a segmented control's cell, a popover.
    static let elevated = dyn(0xFFFFFF, 0x2C2C2E)
    /// The lower half of a key's face (its top is `elevated`): the slight fall-off that makes it read as raised.
    static let elevatedLow = dyn(0xFFFFFF, 0x2C2C2E)
    /// Recessed: a segmented control's groove, a text field, a fader slot, a meter's bed.
    static let well = dyn(0xF6F6F8, 0x2C2C2E)
    /// A fader's rail and an empty meter: darker than a panel in both looks (`well` is white on a light panel,
    /// where a rail drawn in it disappears).
    static let rail = dyn(0xD1D1D6, 0x48484A)
    /// Separators and a card's edge. Never a button's edge on its own.
    static let hairline = dyn(0xEBEBEE, 0x38383A)
    /// The lit top edge of a raised surface (dark: a luminous hairline; light: the paper's own highlight).
    static let glowEdge = dyn(0xFFFFFF, 0, 0xFFFFFF, 0)
    /// A key's edge: stronger than a hairline, so with its shadow a raised surface says "press me" in both themes
    /// (2026-11-22, "뭐가 버튼이고 뭐가 뭔지 하나도 모르겠음": still true, now said by depth instead of a grey box).
    static let edge = dyn(0xD1D1D6, 0x48484A)
    /// The shadow under a card or a key (light: a micro-shadow; dark: a contact shadow on graphite).
    static let shadow = dyn(0x000000, 0, 0x000000, 0)
    /// The dark groove line inside a well's top edge.
    static let wellShade = dyn(0xEBEBEE, 0x38383A)
    /// A notice that floats over the window (toast, the one-time bubbles, "마커 3 삭제됨"): dark in both themes.
    static let hud = dyn(0x1C1C1E, 0.95, 0x3A3A3C, 0.97)
    static let hudInk = dyn(0xF4F5F8, 0xF4F5F8)

    // MARK: the workbench's own surfaces

    /// A lane's body, where a waveform, a clip or a spectrogram is drawn; also a card on the side panel.
    static let lane = dyn(0xFFFFFF, 0x1C1C1E)
    /// The side panel (the marker list and the open marker).
    static let panel = dyn(0xFFFFFF, 0x1C1C1E)
    /// The quieter line between two lanes or two rows (`hairline` frames a bar, a header, a field).
    static let line2 = dyn(0xF0F0F3, 0x2F2F31)
    /// A button's face: flat, no edge. The primary button is ink instead.
    static let button = dyn(0xF0F0F3, 0x2C2C2E)
    /// The selected row, the selected cell of a segmented control.
    static let selected = dyn(0xF0F0F3, 0x2C2C2E)
    /// Text a step under body text: a lyric not being sung, a section name.
    static let soft = dyn(0x48484A, 0xC7C7CC)

    // MARK: the old names (natural-plain, 2026-11-13), kept so every caller reads the new surfaces

    static let bg = canvas
    static let line = hairline
    /// The selected cell of a segmented control
    static let segOn = dyn(0xFFFFFF, 0x48484A)
    static let groove = well

    // MARK: ink

    static let ink = dyn(0x1C1C1E, 0xF2F2F7)         // body text, primary button
    /// What is written on the ink primary button.
    static let primaryInk = dyn(0xFFFFFF, 0x1C1C1E)
    /// Secondary text, lane names: 5.9:1 on the light canvas, 7:1 on the dark one. Captions and statuses are
    /// legible and never look like a control.
    static let sub = dyn(0x6E6E73, 0x98989F)
    /// Ticks, scale marks, the faintest labels: decoration, not text to be read.
    static let faint = dyn(0xC7C7CC, 0x545458)

    // MARK: what the colours mean. Blue is sound: pale for a waveform, the stronger `waveNow` for the sound being
    // heard (a fixed version's clip, the part already played, the loop's brace). Red is a marker that waits on the
    // user and what a fixed version took out. Everything else is ink and grey; 선택됨 is said with a check, in ink.
    // (Until 12-13 a heard fixed version was green and the loop amber: five colours at once read as cluttered.)

    static let wave = dyn(0xA9BBEC, 0x5068A8)        // a waveform at rest
    /// The sound being heard, and the part of the song already played.
    static let waveNow = dyn(0x5B7FD6, 0x8FA8F0)
    /// A row inside a grey group is parted from the next by this line (the hairline is lost on the grey).
    static let groupLine = dyn(0xE5E5EA, 0x3A3A3C)
    /// A text button: a step darker than a caption, so it reads as something to press.
    static let textButton = dyn(0x48484A, 0xC7C7CC)
    /// The original's clip: its fill and its edge.
    static let waveFill = dyn(0xEEF2FC, 0x262E45)
    static let waveEdge = dyn(0xC9D5F4, 0x3A4A78)
    static let candidate = dyn(0x5B7FD6, 0x8FA8F0)   // the fixed version being heard; 선택됨
    static let fixed = candidate
    /// The heard fixed version's clip: its waveform, fill and edge, and what is written on the green.
    static let heardWave = dyn(0x5B7FD6, 0x8FA8F0)
    static let heardFill = dyn(0xEEF2FC, 0x262E45)
    static let heardEdge = dyn(0x5B7FD6, 0x8FA8F0)
    static let heardInk = dyn(0xFFFFFF, 0x1C1C1E)
    /// The green as small text ("듣는 중", "선택됨"): 4.9:1 on the light panel.
    static let heardText = dyn(0x1C1C1E, 0xF2F2F7)
    /// A fixed version that is not being heard, and anything finished: grey clip, grey flag.
    static let dim = dyn(0x8E8E93, 0x8E8E93)
    static let dimFill = dyn(0xF6F6F8, 0x2C2C2E)
    static let dimEdge = dyn(0xD1D1D6, 0x48484A)
    /// A marker that waits on the user: its flag, its span over the lanes, its box on the spectrogram.
    static let markTone = dyn(0xE5655B, 0xFF8073)
    static let markInk = dyn(0xFFFFFF, 0x1C1C1E)
    static let markSoft = dyn(0xE5655B, 0.08, 0xFF8073, 0.13)
    /// What a fixed version took out (the 차이 lane): neutral grey so red stays reserved for pending markers and alerts.
    static let diff = dyn(0x6E6E73, 0x98989F)
    /// 구간 반복 on: the loop button and the brace on the ruler. Amber, with its own dark ink.
    static let cycle = dyn(0x5B7FD6, 0x8FA8F0)
    static let cycleInk = dyn(0xFFFFFF, 0x1C1C1E)
    /// A feature that is switched on and is not the loop (a solo lamp, a focused field).
    static let loop = dyn(0x5B7FD6, 0x8FA8F0)
    static let selection = dyn(0x1C1C1E, 0xF2F2F7, alpha: 0.08)
    static let playhead = dyn(0x1C1C1E, 0xF2F2F7)
    static let lyricInk = dyn(0x6E6E73, 0x98989F)    // lyric text, a step softer than body text
    static let lyricBar = dyn(0xE5E5EA, 0x3A3A3C)    // where a word or line is sung
    static let lyricNow = dyn(0x1C1C1E, 0xF2F2F7)    // the word / line being sung
    /// A label over a spectrogram (frequencies): on its own plate, so it reads over any colour.
    static let specLabel = dyn(0x4A3F66, 0xE9E4F5)

    /// Red: record, clip, a critical warning (a stem fix that misses, a changed melody), something that deletes.
    static let accent = dyn(0xD9453A, 0xFF6B60)
    /// The red as small text (links, warnings).
    static let accentText = dyn(0xC6372C, 0xFF8B80)
    /// A piano's keys, in the piano roll's left edge: ivory and ebony in both themes (a dark theme does not turn a
    /// keyboard inside out), with the note name always in dark ink on the ivory.
    static let keyWhite = dyn(0xFFFFFF, 0xD6D9E0)
    static let keyBlack = dyn(0x2A2C33, 0x0E0F12)
    static let keyInk = dyn(0x17181C, 0x17181C)
    /// Amber: a caution that is not an error (a meter's upper range, an offset or a ratchet on a step; darkened on light for AA text contrast).
    static let caution = dyn(0x8F500E, 0xF0A64A)

    /// A marker's colour says where it stands, not what kind it is (2026-12-12): coral while it waits on the
    /// user, grey once finished. Its kind is a word in the list.
    static func mark(_ m: Mark, done: Bool) -> NSColor { done ? dim : markTone }

    /// A marker kind's word (a badge in the list and on the page): one quiet colour for all kinds.
    static func kind(_ k: MarkKind) -> NSColor { sub }

    /// Spectrogram ramp, quiet → loud: deep violet through magenta to amber, so a thin whistle or a hiss stands
    /// out from the song around it.
    static func spectrumStops(dark: Bool) -> [(Double, Double, Double)] {
        Spectrogram.defaultStops(dark: dark)
    }

    static func isDark(_ view: NSView?) -> Bool {
        (view?.effectiveAppearance ?? NSApp.effectiveAppearance).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // MARK: shape and type

    enum Radius {
        static let card: CGFloat = 12      // a group of rows, sheets' panels
        static let tile: CGFloat = 10      // a choice tile, a banner
        static let control: CGFloat = 8    // buttons, segmented grooves, fields
        static let cell: CGFloat = 6       // a segmented cell, a chip, an LED pill
    }

    /// Counters (BPM, bars, time, dB, LUFS): the system face with tabular digits, so a running number does not
    /// shake what is beside it.
    static func digits(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }

    /// A readout that is read like a display (the transport clock, a PIN, LUFS): monospaced.
    static func readout(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

extension Color {
    init(_ ns: NSColor) { self.init(nsColor: ns) }
}

// MARK: surfaces

/// The face of a raised key: `elevated` falling to `elevatedLow`.
struct KeyFace: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> LinearGradient {
        LinearGradient(colors: [Color(Theme.elevated), Color(Theme.elevatedLow)], startPoint: .top, endPoint: .bottom)
    }
}

/// The lit top edge of a raised surface, fading out by its middle.
private struct TopGlow: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> LinearGradient {
        LinearGradient(colors: [Color(Theme.glowEdge), Color(Theme.glowEdge).opacity(0)], startPoint: .top,
                       endPoint: UnitPoint(x: 0.5, y: 0.55))
    }
}

/// A group: rows or a note on the one grey, no edge (a line around every group was the cage the old look had).
private struct StudioCard: ViewModifier {
    var radius: CGFloat
    var fill: NSColor
    var shadow: Bool
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background(shape.fill(Color(fill)))
    }
}

/// A well: the grey a segmented control's cells or a readout sit in.
private struct StudioWell: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background(shape.fill(Color(Theme.well)))
    }
}

/// Something to choose among others like it (a vibe card, a chord chip, a section block): a raised key when off;
/// tinted, with a ring in its colour, when it is the chosen one.
private struct StudioTile: ViewModifier {
    var on: Bool
    var radius: CGFloat
    var tint: NSColor
    var flat: Bool
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                if on {
                    shape.fill(Color(Theme.lane))
                    shape.fill(Color(tint).opacity(0.10))
                } else {
                    shape.fill(Color(Theme.well))
                }
            }
            .overlay(shape.strokeBorder(Color(tint).opacity(on ? 1 : 0), lineWidth: 1.5))
    }
}

/// A text field's bed: a well whose edge lights in the active blue while it has the keys.
private struct StudioField: ViewModifier {
    var focused: Bool
    var radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(Color(Theme.well)))
            .overlay(shape.strokeBorder(Color(Theme.ink).opacity(focused ? 1 : 0), lineWidth: 1.4))
    }
}

/// A bar along a window edge (the transport header, a footer): the card surface with a hairline on its inner edge.
private struct StudioBar: ViewModifier {
    var edge: VerticalEdge
    func body(content: Content) -> some View {
        content
            .background(Color(Theme.surface))
            .overlay(alignment: edge == .bottom ? .bottom : .top) {
                Rectangle().fill(Color(Theme.hairline)).frame(height: 1)
            }
    }
}

/// A floating notice: the dark HUD plate with its own hairline and a soft drop shadow.
private struct StudioHUD: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .foregroundStyle(Color(Theme.hudInk))
            .background(shape.fill(Color(Theme.hud)).shadow(color: .black.opacity(0.28), radius: 8, y: 3))
            .overlay(shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
    }
}

extension View {
    /// A card on the canvas. `shadow: false` for a card inside another card or a long list of them.
    func studioCard(radius: CGFloat = Theme.Radius.card, fill: NSColor = Theme.well, shadow: Bool = true) -> some View {
        modifier(StudioCard(radius: radius, fill: fill, shadow: shadow))
    }

    func studioWell(radius: CGFloat = Theme.Radius.control) -> some View { modifier(StudioWell(radius: radius)) }

    /// `flat`: no shadow and no gradient, for many small tiles side by side (a grid of chips).
    func studioTile(on: Bool, radius: CGFloat = Theme.Radius.tile, tint: NSColor = Theme.loop, flat: Bool = false) -> some View {
        modifier(StudioTile(on: on, radius: radius, tint: tint, flat: flat))
    }

    func studioField(focused: Bool = false, radius: CGFloat = Theme.Radius.control) -> some View {
        modifier(StudioField(focused: focused, radius: radius))
    }

    func studioBar(edge: VerticalEdge = .bottom) -> some View { modifier(StudioBar(edge: edge)) }

    func studioHUD(radius: CGFloat = Theme.Radius.tile) -> some View { modifier(StudioHUD(radius: radius)) }
}

/// A word in a tinted capsule with a crisp hairline in its colour: a marker's kind, a mode, a state that is read
/// and never pressed.
struct StudioBadge: View {
    let text: String
    var color: NSColor = Theme.sub
    var size: CGFloat = 10.5
    var dot = false
    init(_ text: String, color: NSColor = Theme.sub, size: CGFloat = 10.5, dot: Bool = false) {
        self.text = text; self.color = color; self.size = size; self.dot = dot
    }

    var body: some View {
        HStack(spacing: 4) {
            if dot { LED(color: color, on: true, size: 6) }
            Text(text).font(.system(size: size, weight: .semibold)).foregroundStyle(Color(color)).lineLimit(1)
        }
        .padding(.horizontal, size * 0.55).padding(.vertical, size * 0.18)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(color).opacity(0.14)))
        .fixedSize()
    }
}

/// A status lamp: lit in its colour with a soft halo, or a dim bead in its socket.
struct LED: View {
    var color: NSColor
    var on: Bool
    var size: CGFloat = 7
    var body: some View {
        Circle()
            .fill(on ? Color(color) : Color(Theme.sub).opacity(0.35))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: buttons. Three kinds, all flat (2026-12-13): the ink primary button, an outlined button (an on/off one is
// the same button with an ink edge while on), and a small text button a step darker than a caption (red when it
// deletes). A status never gets a box (2026-11-22). No underlines (2026-12-12: they read as an old web page).

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.78) {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(Theme.primaryInk))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(shape.fill(Color(Theme.ink)))
        }
    }
}

/// An outlined button. `on`: an ink edge on the grey (a mode that is on).
struct OutlineButtonStyle: ButtonStyle {
    var on = false
    /// As tall as the primary button beside it.
    var tall = false
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.7) {
            configuration.label
                .font(.system(size: tall ? 13 : 12.5, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .padding(.horizontal, tall ? 12 : 11).padding(.vertical, tall ? 7 : 5.5)
                .background(shape.fill(Color(on ? Theme.selected : Theme.lane)))
                .overlay(shape.strokeBorder(Color(on ? Theme.ink : Theme.edge), lineWidth: on ? 1.5 : 1))
        }
    }
}

/// A button's look under the pointer and while pressed, and faded while it cannot be pressed (a ButtonStyle
/// cannot read isEnabled or the hover).
struct Dimmed<Content: View>: View {
    let pressed: Bool
    let pressedOpacity: Double
    @ViewBuilder var content: Content
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    @State private var hover = false

    var body: some View {
        content
            .brightness(enabled && hover && !pressed ? (scheme == .dark ? 0.05 : -0.025) : 0)
            .opacity(!enabled ? 0.35 : pressed ? pressedOpacity : 1)
            .scaleEffect(pressed && enabled ? 0.985 : 1)
            .animation(.easeOut(duration: 0.08), value: pressed)
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}

/// An on/off button: outlined when off; when on, an ink edge on the grey (구간 반복, the metronome), or filled with
/// `tint` where the state is an alarm (recording, in red).
struct ToggleButtonStyle: ButtonStyle {
    var on: Bool
    /// nil: the quiet on-state. A colour: filled with it while on.
    var tint: NSColor?
    var onInk: NSColor = Theme.primaryInk
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        let filled = on && tint != nil
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.7) {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(filled ? onInk : Theme.ink))
                .padding(.horizontal, 11).padding(.vertical, 6.5)
                .background(shape.fill(Color(filled ? tint ?? Theme.ink : on ? Theme.selected : Theme.lane)))
                .overlay(shape.strokeBorder(Color(on ? Theme.ink : Theme.edge).opacity(filled ? 0 : 1), lineWidth: on ? 1.5 : 1))
        }
    }
}

/// A small lamp key on a channel strip or a track's gutter (M, S, R, 모니터, AUTO): a dim socket when off, lit in
/// its colour when on. The label is drawn by the caller; this is the body around it.
struct LEDButtonStyle: ButtonStyle {
    var on: Bool
    var color: NSColor = Theme.loop
    var radius: CGFloat = 5
    /// The label on a lit lamp: white, or `LEDButtonStyle.darkInk` on the amber one.
    var onInk: Color = .white
    static let darkInk = Color(red: 0.11, green: 0.09, blue: 0.05)
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.7) {
            configuration.label
                .foregroundStyle(on ? onInk : Color(Theme.sub))
                .background(shape.fill(Color(on ? color : Theme.well)))
        }
    }
}

/// A small text action: a step darker than a caption and heavier, so it is told from one; a faint plate comes
/// under the pointer (drawn past the text's own box: the layout around it does not move). Red for a problem's
/// link (`accent`) and for anything that deletes (`role: .destructive`).
struct TextButtonStyle: ButtonStyle {
    var size: CGFloat = 12
    var accent = false   // a link to a problem (a place where a decode goes over full scale)
    func makeBody(configuration: Configuration) -> some View {
        TextButtonBody(configuration: configuration, size: size, accent: accent)
    }
}

private struct TextButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let size: CGFloat
    let accent: Bool
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        let red = accent || configuration.role == .destructive
        configuration.label
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(Color(red ? Theme.accentText : Theme.textButton))
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color(red ? Theme.accent : Theme.ink).opacity(configuration.isPressed ? 0.12 : hover && enabled ? 0.07 : 0)))
            .padding(.horizontal, -5).padding(.vertical, -2)
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}

/// What a row or a marker is at (no box: a status is read, never pressed). One line, never wraps.
struct StatusText: View {
    enum Tone { case needsYou, waiting, done, kept, problem }
    let text: String
    let tone: Tone
    /// false: the text may shorten instead of pushing what is beside it (a long summary on a folded row)
    var fixed = true
    init(_ text: String, _ tone: Tone, fixed: Bool = true) { self.text = text; self.tone = tone; self.fixed = fixed }

    var body: some View {
        HStack(spacing: 4) {
            switch tone {
            case .needsYou: Circle().fill(Color(Theme.markTone)).frame(width: 6, height: 6)
            case .done: CheckGlyph().stroke(Color(Theme.heardText), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                .frame(width: 9, height: 9)
            case .kept: CheckGlyph().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                .frame(width: 9, height: 9)
            default: EmptyView()
            }
            Text(text)
                .font(.system(size: 12, weight: tone == .needsYou || tone == .done ? .semibold : tone == .problem ? .medium : .regular))
                .foregroundStyle(Color(color))
                .lineLimit(1)
        }
        .fixedSize(horizontal: fixed, vertical: false)
        .accessibilityElement(children: .ignore)   // the dot and the check are drawn, the words say it
        .accessibilityLabel(text)
    }

    private var color: NSColor {
        switch tone {
        case .needsYou: return Theme.ink
        case .waiting, .kept: return Theme.sub
        case .done: return Theme.heardText
        case .problem: return Theme.accentText
        }
    }
}

/// A row you can hear: a faint tint under the pointer, and a wash of the heard blue while it is the one heard.
struct RowState: ViewModifier {
    let heard: Bool
    @State private var hover = false
    func body(content: Content) -> some View {
        content
            .background(Color(heard ? Theme.waveNow : Theme.ink).opacity(heard ? 0.10 : hover ? 0.045 : 0))
            .onHover { hover = $0 }
    }
}

extension View {
    func rowState(heard: Bool) -> some View { modifier(RowState(heard: heard)) }
}

/// A heading that folds what is under it: the hand-drawn chevron, the title, then an optional summary.
struct DisclosureHeader<Summary: View>: View {
    let title: String
    let open: Bool
    var size: CGFloat = 13
    /// false: the heading of a page (nothing to fold): the title and the summary, no chevron and no button.
    var folds = true
    let toggle: () -> Void
    @ViewBuilder var summary: Summary

    var body: some View {
        if folds { button } else {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 15, weight: .bold)).foregroundStyle(Color(Theme.ink))
                    .accessibilityAddTraits(.isHeader)
                summary
            }
        }
    }

    private var button: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 7, height: 9)
                    .rotationEffect(.degrees(open ? 90 : 0))
                Text(title).font(.system(size: size, weight: size >= 13 ? .semibold : .medium)).foregroundStyle(Color(Theme.ink))
                summary
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)   // VoiceOver reads the title and the summary (the label's text)
        .accessibilityValue(open ? String(localized: "펼쳐짐") : String(localized: "접힘"))
    }
}

/// Segmented control drawn by hand: a grey groove with a white cell (dark: a lighter grey one).
struct Segmented<T: Hashable>: View {
    let items: [(T, String)]
    @Binding var selection: T
    var compact = false
    /// A key that picks an item, shown as a small key cap after its label (숫자 키로 고르는 것이 보이게).
    var keys: [T: String] = [:]
    /// An item whose selected cell fills with its own colour, with `tintInk` written on it.
    var tints: [T: NSColor] = [:]
    var tintInk: NSColor = Theme.heardInk

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.0) { value, label in
                let on = value == selection
                Button { selection = value } label: {
                    HStack(spacing: 5) {
                        let tinted = on && tints[value] != nil
                        Text(label)
                            .font(.system(size: compact ? 12 : 12.5, weight: on ? .semibold : .medium).monospacedDigit())
                            .foregroundStyle(Color(tinted ? tintInk : on ? Theme.ink : Theme.sub))
                            .lineLimit(1)
                        if let key = keys[value] { KeyCap(key: key, color: Color(tinted ? tintInk : Theme.sub)) }
                    }
                    .padding(.horizontal, compact ? 9 : 11).padding(.vertical, compact ? 3.5 : 4)
                    .frame(minWidth: compact ? 0 : 28)
                    .background(SegmentCell(on: on, tint: tints[value]))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(2.5)
        .studioWell(radius: Theme.Radius.control)
    }
}

/// The selected cell of a segmented control (clear when it is not the selected one): white on the grey groove with
/// the look's one shadow; in dark a lighter grey, no shadow.
struct SegmentCell: View {
    var on: Bool
    var radius: CGFloat = Theme.Radius.cell
    /// The selected cell's own colour (red while 차이 is heard in the 원본 | 수정본 switch).
    var tint: NSColor?
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if on {
            shape.fill(Color(tint ?? Theme.segOn))
                .shadow(color: .black.opacity(tint == nil && scheme == .light ? 0.12 : 0), radius: 1.5, y: 1)
        } else {
            shape.fill(Color.clear)
        }
    }
}

/// A keyboard key, drawn small: the digit or letter that does the thing it sits next to.
struct KeyCap: View {
    let key: String
    var color: Color = Color(Theme.sub)
    var body: some View {
        Text(verbatim: key)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(color)
            .frame(minWidth: 9)
            .padding(.horizontal, 3.5).padding(.vertical, 0.5)
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(color.opacity(0.5), lineWidth: 1))
            .accessibilityLabel(String(localized: "\(key) 키"))
    }
}

/// Says something to VoiceOver without moving its focus (a marker deleted, with how to bring it back).
enum Announce {
    static func say(_ text: String) {
        guard let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

/// Hand-drawn style play / pause glyphs (round joins, slightly uneven), instead of SF Symbols.
struct PlayGlyph: Shape {
    var playing: Bool
    func path(in r: CGRect) -> Path {
        var p = Path()
        if playing {
            let w = r.width * 0.22
            p.addRoundedRect(in: CGRect(x: r.minX + r.width * 0.2, y: r.minY + r.height * 0.15, width: w, height: r.height * 0.7),
                             cornerSize: CGSize(width: 1.5, height: 1.5))
            p.addRoundedRect(in: CGRect(x: r.maxX - r.width * 0.2 - w, y: r.minY + r.height * 0.16, width: w, height: r.height * 0.69),
                             cornerSize: CGSize(width: 1.5, height: 1.5))
        } else {
            p.move(to: CGPoint(x: r.minX + r.width * 0.24, y: r.minY + r.height * 0.13))
            p.addLine(to: CGPoint(x: r.maxX - r.width * 0.12, y: r.midY + r.height * 0.01))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.26, y: r.maxY - r.height * 0.12))
            p.closeSubpath()
        }
        return p
    }
}

extension DisclosureHeader where Summary == EmptyView {
    init(title: String, open: Bool, size: CGFloat = 13, toggle: @escaping () -> Void) {
        self.init(title: title, open: open, size: size, toggle: toggle, summary: { EmptyView() })
    }
}

/// A small hand-drawn check, for a chosen sound and a finished marker.
struct CheckGlyph: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + r.width * 0.08, y: r.minY + r.height * 0.55))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.4, y: r.maxY - r.height * 0.1))
        p.addLine(to: CGPoint(x: r.maxX - r.width * 0.06, y: r.minY + r.height * 0.12))
        return p
    }
}

/// A small hand-drawn "open this" chevron pointing right (rotate 90° when open).
struct Chevron: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + r.width * 0.22, y: r.minY + r.height * 0.08))
        p.addLine(to: CGPoint(x: r.maxX - r.width * 0.12, y: r.midY + r.height * 0.02))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.25, y: r.maxY - r.height * 0.1))
        return p
    }
}
