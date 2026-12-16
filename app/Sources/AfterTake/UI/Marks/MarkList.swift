import SwiftUI

/// The markers, grouped by where each stands: 고를 것 (fixed versions wait for a choice), 요청 대기 (asked, not
/// answered yet), 새 마커, 끝남. A row is a marker's flag, as on the timeline's marker lane, its name and its time.
struct MarkList: View {
    @ObservedObject var model: AppModel
    /// After a row was picked (the heading's popover closes itself).
    var picked: (() -> Void)?
    @AccessibilityFocusState private var rowFocus: String?

    init(model: AppModel, picked: (() -> Void)? = nil) {
        _model = ObservedObject(wrappedValue: model)
        self.picked = picked
    }

    private static let rowHeight: CGFloat = 28, headHeight: CGFloat = 27

    private struct Row: Identifiable {
        let number: Int
        let mark: Mark
        var id: String { mark.id }
    }
    private struct Group: Identifiable {
        let id: Int
        let title: String
        let rows: [Row]
    }

    private var groups: [Group] {
        var choose: [Row] = [], waiting: [Row] = [], fresh: [Row] = [], done: [Row] = []
        for (i, m) in model.marks.enumerated() {
            let row = Row(number: i + 1, mark: m)
            switch model.state(of: m) {
            case .fixes, .chosenMissing: choose.append(row)
            case .requested: waiting.append(row)
            case .fresh: fresh.append(row)
            case .chosen, .keptOriginal: done.append(row)
            }
        }
        return [Group(id: 0, title: String(localized: "고를 것 \(choose.count)"), rows: choose),
                Group(id: 1, title: String(localized: "요청 대기 \(waiting.count)"), rows: waiting),
                Group(id: 2, title: String(localized: "새 마커 \(fresh.count)"), rows: fresh),
                Group(id: 3, title: String(localized: "끝남 \(done.count)"), rows: done)].filter { !$0.rows.isEmpty }
    }

    /// How tall the whole list is (the let-down list over an open marker takes this, up to a limit).
    static func height(_ model: AppModel) -> CGFloat {
        var kinds = Set<Int>()
        for m in model.marks {
            switch model.state(of: m) {
            case .fixes, .chosenMissing: kinds.insert(0)
            case .requested: kinds.insert(1)
            case .fresh: kinds.insert(2)
            case .chosen, .keptOriginal: kinds.insert(3)
            }
        }
        return 8 + CGFloat(kinds.count) * headHeight + CGFloat(model.marks.count) * rowHeight
    }

    var body: some View {
        let groups = groups
        if model.marks.isEmpty {
            Text("거슬리는 구간을 타임라인에서 드래그하거나 멈춘 뒤 마커 추가(M)를 누르면 여기에 쌓여요.")
                .font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
        } else {
            rows(groups)
        }
    }

    private func rows(_ groups: [Group]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(groups) { g in
                Text(g.title).font(Theme.digits(11.5, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                    .padding(.horizontal, 14).padding(.top, 8)
                    .frame(height: Self.headHeight, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                ForEach(g.rows) { r in
                    MarkRow(model: model, mark: r.mark, number: r.number, selected: r.mark.id == model.selectedMarkID) {
                        model.selectMark(r.mark.id)
                        picked?()
                    }
                    .frame(height: Self.rowHeight)
                    .id("row-" + r.mark.id)   // the 완성본 rows are keyed by the marker's id too
                    .accessibilityFocused($rowFocus, equals: r.mark.id)
                }
            }
        }
        .padding(.bottom, 8)
    }
}

struct LooseFixes: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let loose = model.shownCandidates(for: nil), shelf = model.archivedCandidates(for: nil)
        if !loose.isEmpty || !shelf.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("마커 없는 수정본").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                Card {
                    ForEach(Array(AppModel.listenItems(loose).enumerated()), id: \.element.id) { i, item in
                        if i > 0 { RowDivider() }
                        ListenRow(model: model, members: item.members, markID: nil, chosenID: nil, choose: nil)
                    }
                    if !shelf.isEmpty {
                        if !loose.isEmpty { RowDivider() }
                        ShelfRows(model: model, shelved: shelf, markID: nil)
                    }
                }
            }
        }
    }
}

/// A marker's chip as on the timeline's marker lane: the red edge while it waits on the user (a wash of the red
/// with fixed versions to choose among), grey once finished.
struct NumberPin: View {
    let number: Int
    let done: Bool
    /// Nothing to choose among yet (a new marker, a request not answered).
    var hollow = false
    var color: NSColor = Theme.markTone
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Text("\(number)")
            .font(Theme.digits(11.5, weight: .bold))
            .foregroundStyle(Color(done ? Theme.sub : Theme.markTone))
            .frame(minWidth: 19, minHeight: 19)
            .background(shape.fill(done ? Color(Theme.well) : Color(Theme.markTone).opacity(hollow ? 0 : 0.12)))
            .overlay(shape.strokeBorder(Color(Theme.markTone), lineWidth: 1).opacity(done ? 0 : 1))
    }
}

/// "AI" in grey on a marker an AI added (add_marks): a word, not a button.
struct AITag: View {
    let size: CGFloat
    var body: some View {
        Text(verbatim: "AI").font(.system(size: size, weight: .medium)).foregroundStyle(Color(Theme.sub))
            .lineLimit(1).fixedSize()
            .help("AI가 추가한 마커예요")
    }
}

/// One line of the marker list: the flag, the marker's name, and where it is.
struct MarkRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let number: Int
    var selected = false
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        let state = model.state(of: mark)
        let done = model.isFinished(mark)
        let memo = AppModel.memoTitle(mark)
        let hollow: Bool = { if case .fixes = state { return false }; return true }()
        Button(action: open) {
            HStack(spacing: 9) {
                NumberPin(number: number, done: done, hollow: hollow)
                // the user's own words tell markers apart better than the nearest lyric (8 of 9 said 「방은」 중간)
                Text(memo ?? model.describe(mark)).font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(done && !selected ? Theme.sub : Theme.ink))
                    .lineLimit(1).truncationMode(.tail)
                if mark.source == "ai" { AITag(size: 11) }
                Spacer(minLength: 6)
                Text(verbatim: Fmt.cs(mark.start)).font(Theme.digits(11.5)).foregroundStyle(Color(Theme.sub))
                    .lineLimit(1).fixedSize()
                // what it waits for or how it ended, in its own column so the times line up
                Group {
                    if case .fixes = state {
                        Text("수정본 \(model.shownCandidates(for: mark.id).count)개").font(Theme.digits(11.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                    } else if case .chosenMissing = state {
                        Text("지워짐").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.accentText))
                    } else if case .chosen = state {
                        Text("선택됨").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.heardText))
                    } else if case .keptOriginal = state {
                        Text("원본 유지").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    }
                }
                .lineLimit(1).minimumScaleFactor(0.85)
                .frame(width: 74, alignment: .trailing)   // "Original kept" in English needs 74
            }
            .padding(.horizontal, 14)
            .frame(maxHeight: .infinity)
            .background(Color(selected ? Theme.selected : Theme.ink).opacity(selected ? 1 : hover ? 0.05 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(memo != nil ? "\(mark.kind.label), \(model.describe(mark))" : mark.kind.label)
        .accessibilityLabel(String(localized: "마커 \(number), \(mark.kind.label), \(memo ?? model.describe(mark)), \(Fmt.cs(mark.start))")
                            + (mark.source == "ai" ? ", AI" : ""))
        .accessibilityValue(Self.label(state))
        .accessibilityHint(String(localized: "열기"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    static func range(_ m: Mark) -> String {
        m.isPoint ? Fmt.cs(m.start) : "\(Fmt.cs(m.start))–\(Fmt.cs(m.end))"
    }

    /// What a marker waits for, plainly (no box). Nothing for a new one, so the markers whose fixes wait on the
    /// user (수정본 N개) stand out.
    static func status(_ s: AppModel.MarkState, inList: Bool) -> (String, StatusText.Tone)? {
        switch s {
        case .fresh: return nil
        case .requested: return (String(localized: "요청 대기"), .waiting)
        case .fixes(let n): return (String(localized: "수정본 \(n)개"), .needsYou)
        case .chosen: return (String(localized: "선택됨"), inList ? .kept : .done)
        case .keptOriginal: return (String(localized: "원본 유지"), .kept)
        case .chosenMissing: return (inList ? String(localized: "수정본 지워짐") : String(localized: "선택한 수정본이 지워졌어요"), .problem)
        }
    }

    static func label(_ s: AppModel.MarkState) -> String {
        switch s {
        case .fresh: return String(localized: "새 마커")
        default: return status(s, inList: true)?.0 ?? ""
        }
    }
}
