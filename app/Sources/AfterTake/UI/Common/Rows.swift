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
