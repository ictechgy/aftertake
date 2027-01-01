import SwiftUI

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .studioCard()
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

struct RowDivider: View {
    var body: some View { Rectangle().fill(Color(Theme.line)).frame(height: 1).padding(.leading, 14) }
}

/// A heading inside the open marker, with a hairline above, so its groups read apart.
struct SectionTitle: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }
    var body: some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Color(Theme.line)).frame(height: 1).padding(.vertical, 2) }
}

struct LabeledRow<Content: View>: View {
    let label: LocalizedStringKey
    @ViewBuilder var content: Content
    init(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) { self.label = label; self.content = content() }
    var body: some View {
        // side by side when it fits; longer words in another language put the content under its label
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(label).font(.system(size: 12)).foregroundStyle(Color(Theme.sub)).lineLimit(1).fixedSize()
                    .frame(minWidth: 52, alignment: .leading)
                content.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                content
            }
        }
    }
}

// MARK: - Tool-page primitives (Checkup, Stems, Master)

struct ToolSectionLabel: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }
    var body: some View {
        Text(title)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(Color(Theme.sub))
            .padding(.leading, 2)
    }
}

struct ToolBadge: View {
    let text: String
    var monospaced = false
    var tint: NSColor? = nil

    var body: some View {
        let fg: Color = tint.map { Color($0) } ?? Color(Theme.sub)
        let bg: Color = tint.map { Color($0).opacity(0.12) } ?? Color(Theme.lane)
        Text(verbatim: text)
            .font(monospaced ? .system(size: 11.5, weight: .medium).monospacedDigit() : .system(size: 11.5, weight: .medium))
            .foregroundStyle(fg)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(bg))
            .overlay {
                if tint == nil {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color(Theme.hairline), lineWidth: 1)
                }
            }
    }
}

struct ToolIconBadge: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color(Theme.ink))
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.lane)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
    }
}

struct ToolDisclosure<Content: View>: View {
    let title: LocalizedStringKey
    var summary: String? = nil
    @Binding var isOpen: Bool
    @ViewBuilder var content: Content

    var body: some View {
        EasyGroup {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { isOpen.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let summary, !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                    }
                    Chevron()
                        .stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: 6, height: 9)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            if isOpen {
                EasyRowLine()
                content
            }
        }
    }
}

struct PopoverRowStyle: ButtonStyle {
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(enabled ? 1 : 0.4)
            .background(
                Color(Theme.ink).opacity(!enabled ? 0 : (configuration.isPressed ? 0.09 : (hover ? 0.05 : 0)))
            )
            .onHover { hover = $0 }
    }
}

struct ToolActionRow: View {
    let symbol: String
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey? = nil
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(Theme.sub))
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                Chevron()
                    .stroke(Color(Theme.sub).opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 6, height: 9)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.45)
        }
        .buttonStyle(PopoverRowStyle())
    }
}

/// Immediate action row inside popovers (no trailing chevron).
struct PopoverActionRow: View {
    let symbol: String
    var title: LocalizedStringKey? = nil
    var verbatimTitle: String? = nil
    var subtitle: LocalizedStringKey? = nil
    var badge: String? = nil
    var trailingText: String? = nil
    var truncationMode: Text.TruncationMode = .tail
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color(Theme.sub))
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Group {
                            if let verbatimTitle {
                                Text(verbatim: verbatimTitle)
                            } else if let title {
                                Text(title)
                            }
                        }
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                        .truncationMode(truncationMode)
                        if let badge {
                            ToolBadge(text: badge)
                        }
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if let trailingText, !trailingText.isEmpty {
                    Text(verbatim: trailingText)
                        .font(Theme.digits(11.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, subtitle == nil ? 6 : 8)
            .frame(maxWidth: .infinity, minHeight: subtitle == nil ? 34 : 48, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.45)
        }
        .buttonStyle(PopoverRowStyle())
    }
}
