import SwiftUI

/// The round play key: ink, lit from above, sitting in the transport's well.
struct TransportKnob: View {
    var color: NSColor = Theme.ink
    var body: some View {
        Circle().fill(Color(color))
            .overlay(Circle().fill(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0)], startPoint: .top,
                                                  endPoint: .center)))
            .shadow(color: Color(Theme.shadow), radius: 2, y: 1)
    }
}

/// A shortcut letter inside a button, in the colour of what is written on it.
struct KeyHint: View {
    let key: String
    var ink: NSColor = Theme.sub
    var body: some View {
        let c = Color(ink)
        Text(verbatim: key)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(c.opacity(0.9))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(c.opacity(0.55), lineWidth: 1))
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    /// On a grey button face (the transport's 처음으로) instead of bare.
    var filled = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color(Theme.ink))
                .frame(width: filled ? 30 : 28, height: filled ? 30 : 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(filled ? Color(Theme.button) : Color(Theme.ink).opacity(hover && enabled ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}
