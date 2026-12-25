import SwiftUI

/// Single chronological marker list (exact match with ↑/↓ navigation and timeline pins).
struct MarkList: View {
    @ObservedObject var model: AppModel
    var highlightedID: String?
    /// After a row was picked.
    var picked: (() -> Void)?
    @AccessibilityFocusState private var rowFocus: String?

    init(model: AppModel, highlightedID: String? = nil, picked: (() -> Void)? = nil) {
        _model = ObservedObject(wrappedValue: model)
        self.highlightedID = highlightedID
        self.picked = picked
    }

    private static let rowHeight: CGFloat = 38

    static func height(_ model: AppModel) -> CGFloat {
        8 + CGFloat(model.marks.count) * rowHeight
    }

    var body: some View {
        let nextChooseID = model.nextToChoose(after: nil)?.id
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.marks.enumerated()), id: \.element.id) { idx, m in
                MarkRow(
                    model: model,
                    mark: m,
                    number: idx + 1,
                    selected: m.id == model.selectedMarkID,
                    isNextToChoose: m.id == nextChooseID,
                    isRecentlyClosed: m.id == highlightedID && model.selectedMarkID == nil
                ) {
                    model.openMarkToListen(m.id)
                    picked?()
                }
                .frame(height: Self.rowHeight)
                .id("row-" + m.id)
                .accessibilityFocused($rowFocus, equals: m.id)
            }
        }
        .padding(.vertical, 6)
    }
}

/// Unassigned comparison versions (`mark_id == nil`) folded under one quiet row.
/// Deleted-marker orphans are hidden from the resting list (still reachable via `⋯` if needed).
struct LooseFixes: View {
    @ObservedObject var model: AppModel
    @State private var expanded = false

    var body: some View {
        let loose = model.visibleComparisonFixes
        let shelf = model.archivedComparisonFixes
        if !loose.isEmpty || !shelf.isEmpty {
            let label = loose.isEmpty
                ? String(localized: "보관한 비교용 수정본 \(shelf.count)")
                : String(localized: "비교용 수정본 \(loose.count)")
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 8)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                        Text(label)
                            .font(Theme.digits(12.5, weight: .medium))
                            .foregroundStyle(Color(Theme.sub))
                        Spacer(minLength: 6)
                    }
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? String(localized: "펼쳐짐") : String(localized: "접힘"))

                if expanded {
                    Text("마커에 연결되지 않은 수정본이에요. 들어 볼 수만 있고 저장하는 곡에는 들어가지 않아요.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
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
    var isNextToChoose = false
    var isRecentlyClosed = false
    let open: () -> Void
    @State private var hover = false
    @State private var trashHover = false

    var body: some View {
        let state = model.state(of: mark)
        let done = model.isFinished(mark)
        let memo = AppModel.memoTitle(mark)
        let hollow: Bool = { if case .fixes = state { return false }; return true }()
        let selecting = model.isSelectingMarks
        let isChecked = selecting && model.selectedMarkIDsForDeletion.contains(mark.id)
        let rowBG: Color = isChecked
            ? Color(Theme.selected)
            : selected
                ? Color(Theme.selected)
                : isNextToChoose
                    ? Color(Theme.markTone).opacity(0.08)
                    : isRecentlyClosed
                        ? Color(Theme.selected).opacity(0.55)
                        : Color(Theme.ink).opacity(hover ? 0.05 : 0)
        HStack(spacing: 0) {
            Button {
                if selecting {
                    let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    model.toggleMarkForDeletion(mark.id, extendRange: shift)
                } else {
                    open()
                }
            } label: {
                HStack(spacing: 9) {
                    if selecting {
                        let box = RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        ZStack {
                            box.fill(Color(isChecked ? Theme.ink : Theme.lane))
                            if isChecked {
                                CheckGlyph()
                                    .stroke(Color(Theme.primaryInk), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                                    .frame(width: 9, height: 9)
                            } else {
                                box.strokeBorder(Color(Theme.edge), lineWidth: 1.2)
                            }
                        }
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                    }
                    NumberPin(number: number, done: done, hollow: hollow)
                    Text(memo ?? model.describe(mark))
                        .font(.system(size: 13.5, weight: isNextToChoose ? .semibold : .medium))
                        .foregroundStyle(Color(done && !selected && !isChecked ? Theme.sub : Theme.ink))
                        .lineLimit(1).truncationMode(.tail)
                    if mark.source == "ai" { AITag(size: 11) }
                    Spacer(minLength: 6)
                    Text(verbatim: Fmt.cs(mark.start)).font(Theme.digits(12)).foregroundStyle(Color(Theme.sub))
                        .lineLimit(1).fixedSize()
                    Group {
                        if case .fixes = state {
                            Text("수정본 \(model.shownCandidates(for: mark.id).count)개").font(Theme.digits(12, weight: .medium))
                                .foregroundStyle(Color(Theme.ink))
                        } else if case .chosenMissing = state {
                            Text("지워짐").font(.system(size: 12, weight: .medium)).foregroundStyle(Color(Theme.accentText))
                        } else if case .chosen = state {
                            Text("선택됨").font(.system(size: 12, weight: .medium)).foregroundStyle(Color(Theme.heardText))
                        } else if case .keptOriginal = state {
                            Text("원본 유지").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        }
                    }
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .frame(width: selecting ? 74 : 64, alignment: .trailing)
                }
                .padding(.leading, 16)
                .padding(.trailing, selecting ? 16 : 4)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label(state, memo))
            .accessibilityValue(selecting ? (isChecked ? String(localized: "선택됨") : String(localized: "선택 안 됨")) : "")
            .accessibilityAddTraits((selecting ? isChecked : selected) ? [.isButton, .isSelected] : .isButton)

            if !selecting {
                Button {
                    model.requestDeleteMarks([mark.id])
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(trashHover ? Theme.accentText : Theme.sub))
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.accent).opacity(trashHover ? 0.12 : 0)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hover || trashHover ? 1 : 0)
                .onHover { trashHover = $0 }
                .padding(.trailing, 10)
                .help(String(localized: "마커 삭제…"))
                .accessibilityLabel(String(localized: "마커 \(number) 삭제"))
            }
        }
        .background(rowBG)
        .onHover { hover = $0 }
        .contextMenu {
            if !selecting {
                Button("마커 열기") { open() }
                if model.marks.count > 1 {
                    Button("여러 개 선택…") { model.enterMarkSelectionMode(preselecting: mark.id) }
                }
                Divider()
                Button("마커 삭제…", role: .destructive) { model.requestDeleteMarks([mark.id]) }
            } else {
                Button(isChecked ? String(localized: "선택 해제") : String(localized: "선택")) {
                    model.toggleMarkForDeletion(mark.id)
                }
                if !model.selectedMarkIDsForDeletion.isEmpty {
                    let selectedCount = model.selectedMarkIDsForDeletion.count
                    Divider()
                    Button(
                        selectedCount == 1
                            ? String(localized: "선택한 마커 삭제…")
                            : String(localized: "선택한 마커 \(selectedCount)개 삭제…"),
                        role: .destructive
                    ) {
                        model.requestDeleteMarks(model.selectedMarkIDsForDeletion)
                    }
                }
            }
        }
    }

    private func label(_ state: AppModel.MarkState, _ memo: String?) -> String {
        var parts = [String(localized: "마커 \(number)"), memo ?? model.describe(mark), Fmt.cs(mark.start)]
        if mark.source == "ai" { parts.append(String(localized: "AI가 추가")) }
        if let st = Self.status(state, inList: true)?.0 { parts.append(st) }
        return parts.joined(separator: ", ")
    }

    /// A marker's state as a short word: in the list or on its page.
    static func status(_ state: AppModel.MarkState, inList: Bool) -> (String, StatusText.Tone)? {
        switch state {
        case .fixes: return (String(localized: "고를 것"), .needsYou)
        case .chosenMissing: return (String(localized: "지워짐"), .problem)
        case .requested: return (String(localized: "요청 대기"), .waiting)
        case .chosen: return (String(localized: "선택됨"), .done)
        case .keptOriginal: return (String(localized: "원본 유지"), .kept)
        case .fresh: return nil
        }
    }

    /// The marker's range: one time for a point, start–end for a stretch.
    static func range(_ m: Mark) -> String { m.isPoint ? Fmt.cs(m.start) : "\(Fmt.cs(m.start))–\(Fmt.cs(m.end))" }
}
