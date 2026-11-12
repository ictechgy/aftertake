import AppKit
import CoreText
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
    static let line = dyn(0xEBEBEE, 0x38383A)        // separators
    static let ink = dyn(0x1C1C1E, 0xF2F2F7)         // body text, primary button
    static let sub = dyn(0x8E8E93, 0x98989F)         // secondary text, lane names
    static let wave = dyn(0xA4A4AA, 0x6E6E74)        // the original's waveform (grey)
    static let candidate = dyn(0x1C1C1E, 0xF2F2F7)   // a fixed version being heard (ink)
    static let selection = dyn(0x1C1C1E, 0xF2F2F7, alpha: 0.07)
    static let playhead = dyn(0x1C1C1E, 0xF2F2F7)
    static let paper = dyn(0xFBF6E9, 0x2C2A26)       // handwritten note (night: warm dark grey, not muddy)
    static let paperInk = dyn(0x4A4032, 0xF5ECD7)

    /// The one accent: open marks. Resolved marks turn grey.
    static let accent = NSColor(srgbRed: 0xE5 / 255.0, green: 0x65 / 255.0, blue: 0x5B / 255.0, alpha: 1)
    static func mark(_ m: Mark) -> NSColor { m.status == "resolved" ? sub : accent }

    static func isDark(_ view: NSView?) -> Bool {
        (view?.effectiveAppearance ?? NSApp.effectiveAppearance).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// Gaegu (SIL OFL) for the handwritten note only. Registered once from the app bundle or the repo.
    static let handName: String = {
        var urls: [URL] = []
        if let u = Bundle.main.url(forResource: "Gaegu-Regular", withExtension: "ttf") { urls.append(u) }
        urls.append(Paths.repoRoot.appendingPathComponent("app/Resources/Gaegu-Regular.ttf"))
        for u in urls where FileManager.default.fileExists(atPath: u.path) {
            CTFontManagerRegisterFontsForURL(u as CFURL, .process, nil)
            return "Gaegu-Regular"
        }
        return NSFont.systemFont(ofSize: 13).fontName
    }()

    static func hand(_ size: CGFloat) -> Font { .custom(handName, size: size) }
}

extension Color {
    init(_ ns: NSColor) { self.init(nsColor: ns) }
}

// MARK: buttons (three kinds only: black primary, grey outline, grey small text)

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color(Theme.bg))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.ink)))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Rectangle())
    }
}

struct OutlineButtonStyle: ButtonStyle {
    var on = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: on ? .semibold : .regular))
            .foregroundStyle(Color(Theme.ink))
            .padding(.horizontal, 11).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color(Theme.panel) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(on ? Theme.ink : Theme.line), lineWidth: on ? 1.2 : 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Rectangle())
    }
}

struct TextButtonStyle: ButtonStyle {
    var size: CGFloat = 12
    var ink = false   // for the one action in a row that should read as clickable, not as a note
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size, weight: ink ? .medium : .regular))
            .foregroundStyle(Color(ink ? Theme.ink : Theme.sub))
            .underline(ink, color: Color(Theme.ink).opacity(0.35))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

/// Segmented control drawn by hand: a grey groove with a white cell (design guide 3.6).
struct Segmented<T: Hashable>: View {
    let items: [(T, String)]
    @Binding var selection: T
    var compact = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.0) { value, label in
                let on = value == selection
                Text(label)
                    .font(.system(size: compact ? 11.5 : 12.5, weight: on ? .semibold : .regular))
                    .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
                    .lineLimit(1)
                    .padding(.horizontal, compact ? 8 : 11).padding(.vertical, compact ? 3 : 4)
                    .frame(minWidth: compact ? 0 : 28)
                    .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color(Theme.bg) : Color.clear)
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
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.panel)))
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
