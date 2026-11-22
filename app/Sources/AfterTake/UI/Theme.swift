import AppKit
import SwiftUI

/// Design tokens from design-references/natural-plain (section 4). Light by default, dark follows the system.
enum Theme {
    private static func dyn(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { ap in
            let hex = ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
        }
    }

    static let bg = dyn(0xFFFFFF, 0x1C1C1E)
    static let panel = dyn(0xF6F6F8, 0x242426)       // grouped list background
    static let line = dyn(0xEBEBEE, 0x38383A)        // separators and list boxes, never a button's edge
    /// A button's edge (outline buttons, the choice ring, an off toggle): ≥3:1 on bg and panel in both themes, so a
    /// stroke means "press me" and nothing else does (2026-11-22, "뭐가 버튼이고 뭐가 뭔지 하나도 모르겠음")
    static let edge = dyn(0x8E8E93, 0x6E6E73)
    /// The selected cell of a segmented control (dark: lighter than its groove, so it reads as raised)
    static let segOn = dyn(0xFFFFFF, 0x48484A)
    /// A segmented control's groove: it shows on the panel grey as well as on a card (on the panel the old
    /// panel-coloured groove vanished and the options read as grey captions)
    static let groove = dyn(0xE3E3E8, 0x38383A)
    static let ink = dyn(0x1C1C1E, 0xF2F2F7)         // body text, primary button
    /// Secondary text, lane names. Light was #8E8E93 (3.3:1 on white, the same grey as a button's edge); #6E6E73
    /// reads at 5:1, so captions and statuses are legible and never look like an outline (2026-11-22).
    static let sub = dyn(0x6E6E73, 0x98989F)
    // Colour only answers a question about the song (2026-11-13 redesign, after "너무 칙칙함"):
    // blue = the song as it is, green = fixed / chosen, red = an open problem. Chrome stays ink and grey.
    static let wave = dyn(0x7D96DB, 0x6680C8)        // the original's waveform
    static let candidate = dyn(0x3F8F66, 0x66B78D)   // where the heard fixed version differs; 골랐어요
    static let fixed = candidate
    /// 구간 반복 on: the loop button, its tag and bar on the ruler (a deeper shade of the song's blue).
    static let loop = dyn(0x3E66C4, 0x4F74D6)
    static let selection = dyn(0x1C1C1E, 0xF2F2F7, alpha: 0.07)
    static let playhead = dyn(0x1C1C1E, 0xF2F2F7)
    static let lyricInk = dyn(0x3A3A3C, 0xD1D1D6)    // lyric text, a step softer than body text
    static let lyricBar = dyn(0xE6EBF7, 0x2B3140)    // where a word or line is sung (a breath of the song's blue)
    static let lyricNow = dyn(0x1C1C1E, 0xF2F2F7)    // the word / line being sung

    /// The accent: warnings (a stem fix that misses, a changed melody).
    static let accent = NSColor(srgbRed: 0xE5 / 255.0, green: 0x65 / 255.0, blue: 0x5B / 255.0, alpha: 1)
    /// The accent as small text (links, warnings): #E5655B is 3.1:1 on the light panel, this is 4.6:1.
    static let accentText = dyn(0xC4443B, 0xE5655B)
    /// A marker in its kind's colour, so markers tell apart at a glance ("뭐가 뭔지 구분이 안 돼", 2026-11-15);
    /// a resolved one turns grey.
    static func mark(_ m: Mark, done: Bool) -> NSColor { done ? sub : kind(m.kind) }

    /// Each kind's colour: its tag in the list, its pin, band and outline on the timeline.
    static func kind(_ k: MarkKind) -> NSColor {
        switch k {
        case .noise: return dyn(0xD0603F, 0xE07A5C)
        case .beat: return dyn(0x5B7FD6, 0x7D9BE8)
        case .melody: return dyn(0x7E6BB0, 0x9C8CC9)
        case .ending: return dyn(0x4E8E8B, 0x6FB0AD)
        case .other: return sub
        }
    }

    /// Spectrogram ramp, quiet → loud: the waveform's blue, deepening (light) or brightening (dark). No rainbow.
    static func spectrumStops(dark: Bool) -> [(Double, Double, Double)] {
        dark ? [(0x1C, 0x1C, 0x1E), (0x2E, 0x41, 0x60), (0x4C, 0x6C, 0x9C), (0x9D, 0xB9, 0xE8), (0xE8, 0xEF, 0xFB)]
             : [(0xFF, 0xFF, 0xFF), (0xC9, 0xD8, 0xEF), (0x7F, 0xA0, 0xD6), (0x3E, 0x66, 0xA8), (0x1E, 0x33, 0x66)]
    }

    static func isDark(_ view: NSView?) -> Bool {
        (view?.effectiveAppearance ?? NSApp.effectiveAppearance).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}

extension Color {
    init(_ ns: NSColor) { self.init(nsColor: ns) }
}

// MARK: buttons. Three kinds: black primary, outline (an edge in Theme.edge), and a text link (ink, underlined;
// red when it deletes). Grey text is never clickable, and a status never gets a box (2026-11-22).

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.75) {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(Theme.bg))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.ink)))
        }
    }
}

struct OutlineButtonStyle: ButtonStyle {
    var on = false
    func makeBody(configuration: Configuration) -> some View {
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.7) {
            configuration.label
                .font(.system(size: 12.5, weight: on ? .semibold : .regular))
                .foregroundStyle(Color(Theme.ink))
                .padding(.horizontal, 11).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color(Theme.panel) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(on ? Theme.ink : Theme.edge), lineWidth: 1.2))
        }
    }
}

/// A button's look while pressed, and faded while it cannot be pressed (a ButtonStyle cannot read isEnabled).
private struct Dimmed<Content: View>: View {
    let pressed: Bool
    let pressedOpacity: Double
    @ViewBuilder var content: Content
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        content
            .opacity(!enabled ? 0.35 : pressed ? pressedOpacity : 1)
            .contentShape(Rectangle())
    }
}

/// An on/off button: outlined when off, filled with the loop blue when on, so its state reads from across the
/// window and never looks like the black primary button beside it.
struct ToggleButtonStyle: ButtonStyle {
    var on: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(on ? Color.white : Color(Theme.ink))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color(Theme.loop) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(on ? Color(Theme.loop) : Color(Theme.edge), lineWidth: 1.2))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Rectangle())
    }
}

/// A text action: ink, medium, underlined, so it never reads as a caption (grey text is never clickable). Red for a
/// problem's link (`accent`) and for anything that deletes (`role: .destructive`).
struct TextButtonStyle: ButtonStyle {
    var size: CGFloat = 12
    var accent = false   // a link to a problem (a place where a decode goes over full scale)
    func makeBody(configuration: Configuration) -> some View {
        let red = accent || configuration.role == .destructive
        let c = Color(red ? Theme.accentText : Theme.ink)
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.6) {
            configuration.label
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(c)
                .underline(true, color: c.opacity(0.35))
        }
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
            case .needsYou: Circle().fill(Color(Theme.ink)).frame(width: 6, height: 6)
            case .done: CheckGlyph().stroke(Color(Theme.fixed), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                .frame(width: 9, height: 9)
            case .kept: CheckGlyph().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                .frame(width: 9, height: 9)
            default: EmptyView()
            }
            Text(text)
                .font(.system(size: 11.5, weight: tone == .needsYou || tone == .done ? .semibold : tone == .problem ? .medium : .regular))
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
        case .done: return Theme.fixed
        case .problem: return Theme.accentText
        }
    }
}

/// A row you can hear: a faint tint under the pointer, and an ink bar at the left edge while it is the one heard.
struct RowState: ViewModifier {
    let heard: Bool
    @State private var hover = false
    func body(content: Content) -> some View {
        content
            .background(Color(Theme.ink).opacity(hover ? 0.04 : 0))
            .overlay(alignment: .leading) {
                if heard { Rectangle().fill(Color(Theme.ink)).frame(width: 3) }
            }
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
    let toggle: () -> Void
    @ViewBuilder var summary: Summary

    var body: some View {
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

/// Segmented control drawn by hand: a grey groove with a white cell (design guide 3.6).
struct Segmented<T: Hashable>: View {
    let items: [(T, String)]
    @Binding var selection: T
    var compact = false
    /// A key that picks an item, shown as a small key cap after its label (숫자 키로 고르는 것이 보이게).
    var keys: [T: String] = [:]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.0) { value, label in
                let on = value == selection
                HStack(spacing: 5) {
                    Text(label)
                        .font(.system(size: compact ? 11.5 : 12.5, weight: on ? .semibold : .regular))
                        .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
                        .lineLimit(1)
                    if let key = keys[value] { KeyCap(key: key) }
                }
                    .padding(.horizontal, compact ? 8 : 11).padding(.vertical, compact ? 3 : 4)
                    .frame(minWidth: compact ? 0 : 28)
                    .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color(Theme.segOn) : Color.clear)
                        .shadow(color: .black.opacity(on ? 0.08 : 0), radius: 1, y: 0.5))
                    .contentShape(Rectangle())
                    .onTapGesture { selection = value }
                    .accessibilityElement()
                    .accessibilityLabel(label)
                    .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { selection = value }
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.groove)))
    }
}

/// A keyboard key, drawn small and outlined: the digit or letter that does the thing it sits next to.
struct KeyCap: View {
    let key: String
    var color: Color = Color(Theme.sub)
    var body: some View {
        Text(verbatim: key)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(color.opacity(0.9))
            .frame(minWidth: 9)
            .padding(.horizontal, 3.5).padding(.vertical, 0.5)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(color.opacity(0.5), lineWidth: 1))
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
