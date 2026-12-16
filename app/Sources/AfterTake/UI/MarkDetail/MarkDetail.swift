import SwiftUI

/// The open marker, under the list: its name, what it is (유형, 위치, 구간, the memo), then what is being heard and
/// the choice (이걸로 선택 / 원본 유지 / 보관), then making more fixed versions. Comparing is on the timeline (a lane
/// per fixed version, the one 원본 | 수정본 switch over them), so the panel no longer lists the sounds again.
struct MarkDetail: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var note = ""
    @State private var editingID = ""
    @State private var moreOpen = false
    @State private var decisionFirst: Bool
    /// 비슷한 곳 찾기 was asked for from the ••• menu (a search made before shows without asking).
    @State private var similarShown = false
    @FocusState private var memoFocused: Bool
    @AccessibilityFocusState private var titleFocused: Bool

    enum FixWay: Hashable { case ai, cards }
    @State private var way: FixWay = .ai

    init(model: AppModel, mark: Mark) {
        _model = ObservedObject(wrappedValue: model)
        self.mark = mark
        // the first frame already with the memo
        _note = State(initialValue: mark.note)
        _editingID = State(initialValue: mark.id)
        _decisionFirst = State(initialValue: Self.opensToCompare(model, mark))
        let preferCards = mark.chain != nil
            || model.cardCandidate(for: mark.id) != nil
            || (!model.hasSeenMCP && mark.requested == nil)
        _way = State(initialValue: preferCards ? .cards : .ai)
    }

    /// A marker with fixes (or put-away ones) or a choice has something to compare.
    static func opensToCompare(_ model: AppModel, _ mark: Mark) -> Bool {
        !model.shownCandidates(for: mark.id).isEmpty || mark.status == "resolved" || !model.archivedCandidates(for: mark.id).isEmpty
    }

    var body: some View {
        let fixes = model.shownCandidates(for: mark.id)
        let shelved = model.archivedCandidates(for: mark.id)
        let resolved = mark.status == "resolved"
        let compare = !fixes.isEmpty || resolved || !shelved.isEmpty
        VStack(alignment: .leading, spacing: 12) {
            titleBlock
            VocalRetakeButton(model: model, mark: mark)
            if model.staleChosenMarks.contains(mark.id) {
                staleFixBanner
            }
            // a marker with something to compare: what it is in a line and its memo, the sounds to hear and choose
            // among, then making more. A new marker starts with its facts in full (the kind and the memo are the next
            // things to set). The order is set when the marker opens, so a fixed version made here appears in place
            // instead of moving the block being worked on.
            if decisionFirst {
                factsBlock
                Hairline()
                decisionBlock(fixes, shelved, resolved: resolved)
                Hairline()
                makeBlock(foldable: compare, hasFixes: !fixes.isEmpty, resolved: resolved)
            } else {
                infoBlock
                Hairline()
                decisionBlock(fixes, shelved, resolved: resolved)
                Hairline()
                makeBlock(foldable: compare, hasFixes: !fixes.isEmpty, resolved: resolved)
            }
            // asked for from the ••• menu, or found before: not a standing row of every marker
            if similarShown || model.search(for: mark.id) != nil || model.searchingMarkID == mark.id {
                Hairline()
                SimilarSection(model: model, mark: mark, startOpen: similarShown).id("\(mark.id)-\(similarShown)")
            }
        }
        .onAppear { titleFocused = true }
        .onChange(of: mark.id) { _, _ in sync(); similarShown = false; titleFocused = true }
        .onChange(of: mark.chain) { _, chain in if chain != nil { way = .cards } }
        .onChange(of: model.cardsOpened) { _, _ in way = .cards; moreOpen = true }
    }

    /// The marker's flag and name, where it stands, and the way back to the list alone.
    private var titleBlock: some View {
        let number = model.number(of: mark)
        let state = model.state(of: mark)
        let hollow: Bool = { if case .fixes = state { return false }; return true }()
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            NumberPin(number: number, done: model.isFinished(mark), hollow: hollow)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            Text(model.markName(mark)).font(.system(size: 16, weight: .bold)).foregroundStyle(Color(Theme.ink))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityFocused($titleFocused)
                .accessibilityLabel(String(localized: "마커 \(number), \(model.markName(mark))"))
            if mark.source == "ai" { AITag(size: 11.5) }
            Spacer(minLength: 6)
            // 선택됨 and 원본 유지 are on the rows under the title: here only what they do not say
            if case .fixes = state {
                StatusText(String(localized: "수정본 \(model.shownCandidates(for: mark.id).count)개"), .needsYou)
            } else if case .requested = state, let st = MarkRow.status(state, inList: false) {
                StatusText(st.0, st.1)
            } else if case .chosenMissing = state, let st = MarkRow.status(state, inList: false) {
                StatusText(st.0, st.1)
            }
            // used now and then: out of the page, one click away (the way back to the list is the heading's ‹, Esc)
            Menu {
                Picker("유형", selection: Binding(get: { mark.kind }, set: { model.setKind(mark.id, $0) })) {
                    ForEach(MarkKind.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Button("비슷한 곳 찾기") { withAnimation(.easeOut(duration: 0.15)) { similarShown = true } }
                Divider()
                Button("마커 삭제", role: .destructive) {
                    memoFocused = false
                    model.deleteMark(mark.id)
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                    .frame(width: 26, height: 22).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("유형 바꾸기, 비슷한 곳 찾기, 마커 삭제 (Delete)")
            .accessibilityLabel(String(localized: "마커 메뉴"))
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
        }
    }

    /// 들어 보고 고르기: every sound of this marker as a row (원본, then its fixed versions with their number keys).
    /// A click on a row plays it; the chosen one carries ✓. The buttons that settle it (이걸로 선택, 원본 유지, 보관)
    /// are in the bar pinned under the page (`DecisionBar`), always in the same places. A marker with nothing to
    /// compare yet has 원본 유지 alone.
    @ViewBuilder
    private func decisionBlock(_ fixes: [Candidate], _ shelved: [Candidate], resolved: Bool) -> some View {
        let chosenID = mark.chosen_candidate_id
        VStack(alignment: .leading, spacing: 9) {
            if fixes.isEmpty && shelved.isEmpty && !resolved {
                HStack {
                    Button("원본 유지") { model.choose(nil, for: mark.id) }
                        .buttonStyle(OutlineButtonStyle())
                        .help("수정하지 않고 이대로 둬요. 마커는 끝난 것으로 표시돼요")
                    Spacer()
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text("들어 보고 고르기").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                    Spacer(minLength: 6)
                    if resolved {
                        // here, not on a row: a choice whose sound was removed has no row and can still be undone
                        Button("선택 취소") { model.reopen(mark.id) }
                            .buttonStyle(TextButtonStyle(size: 11.5))
                            .padding(.trailing, 5)   // the face hangs 5 pt out: keep it inside the card's edge
                            .help("선택을 지우고 다시 골라요")
                    }
                }
                Card {
                    let pick: (Candidate?) -> Void = { model.choose($0, for: mark.id) }
                    ListenRow(model: model, members: [], markID: mark.id, chosenID: chosenID, choose: pick, bar: true)
                    ForEach(AppModel.listenItems(fixes)) { item in
                        RowDivider()
                        ListenRow(model: model, members: item.members, markID: mark.id, chosenID: chosenID, choose: pick, bar: true)
                    }
                }
                if !shelved.isEmpty {
                    Card { ShelfRows(model: model, shelved: shelved, markID: mark.id) }
                }
            }
        }
    }

    /// 새 수정본: ask an AI, or make one with the effect cards. Folded as 수정본 더 만들기 once there is something to compare.
    private func makeBlock(foldable: Bool, hasFixes: Bool, resolved: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if foldable, !moreOpen {
                Text("수정본 더 만들기").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                HStack(spacing: 7) {
                    Button { way = .ai; withAnimation(.easeOut(duration: 0.15)) { moreOpen = true } } label: {
                        Text("AI에게 맡기기").lineLimit(1).frame(maxWidth: .infinity)
                    }
                    .help("메모와 함께 AI에게 이 마커의 수정본을 요청해요")
                    Button { way = .cards; withAnimation(.easeOut(duration: 0.15)) { moreOpen = true } } label: {
                        Text("직접 수정").lineLimit(1).frame(maxWidth: .infinity)
                    }
                    .help("이펙트를 골라 이 마커의 수정본을 직접 만들어요")
                }
                .buttonStyle(OutlineButtonStyle(tall: true))
            }
            if foldable, moreOpen {
                DisclosureHeader(title: String(localized: "수정본 더 만들기"), open: true) {
                    withAnimation(.easeOut(duration: 0.15)) { moreOpen = false }
                }
            }
            if !foldable || moreOpen {
                HStack(spacing: 8) {
                    if !foldable { SectionTitle("새 수정본") }
                    Spacer()
                    Segmented(items: [(FixWay.ai, String(localized: "AI에게 맡기기")), (FixWay.cards, String(localized: "직접 수정"))],
                              selection: $way, compact: true)
                }
                switch way {
                case .ai: AskClaude(model: model, mark: mark, hasFixes: hasFixes, resolved: resolved)
                case .cards: CardsSection(model: model, mark: mark)
                }
            }
        }
    }

    /// What the marker is: the kind, where and how long, the note and band, and the memo (the marker's name in the
    /// list, and part of the request).
    private var infoBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledRow("유형") {
                Segmented(items: MarkKind.allCases.map { ($0, $0.label) },
                          selection: Binding(get: { mark.kind }, set: { model.setKind(mark.id, $0) }), compact: true)
            }
            LabeledRow("위치") {
                Text(model.describe(mark)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
            }
            LabeledRow("구간") {
                HStack(spacing: 8) {
                    Text(verbatim: MarkRow.range(mark)).font(Theme.digits(12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    if !mark.isPoint {
                        Text(Fmt.seconds(mark.end - mark.start)).font(Theme.digits(11.5)).foregroundStyle(Color(Theme.sub))
                    }
                }
                .help("마커 줄의 깃발이나 구간 끝을 드래그하거나 ← →(0.01초), ⇧← →(0.001초)로 옮겨요")
            }
            noteAndBand
            memoField(label: true)
        }
    }

    /// A marker with something to compare: where it is and its kind in one quiet line (유형 changes from the •••
    /// menu), the note and band it points at, and the memo.
    private var factsBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if model.describe(mark) != Fmt.clock(mark.start) {   // a lyric or a note, not the time again
                    Text(model.describe(mark)).lineLimit(1).truncationMode(.tail)
                }
                Text(verbatim: MarkRow.range(mark)).font(Theme.digits(11.5)).lineLimit(1).fixedSize()
                Text(mark.kind.label).lineLimit(1).fixedSize()
            }
            .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            .help("마커 줄의 깃발이나 구간 끝을 드래그하거나 ← →(0.01초), ⇧← →(0.001초)로 옮겨요")
            .accessibilityElement(children: .combine)
            noteAndBand
            memoField(label: false)
        }
    }

    @ViewBuilder private var noteAndBand: some View {
            if let p = mark.pitch, let part = mark.pitch_part {
                LabeledRow("음") {
                    HStack(spacing: 10) {
                        Text(verbatim: "\(model.melody?.track(part)?.shown ?? Names.part(part, fallback: part)) \(MelodyTrack.name(p))")
                            .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                        if model.notePart != part, model.melody?.track(part) != nil {
                            Button("음표 보기") { model.toggleNotes(part) }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                        }
                    }
                }
            }
            if let band = mark.band {
                LabeledRow("대역") {
                    HStack(spacing: 12) {
                        Text(Fmt.band(band)).font(Theme.digits(12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                        let solo = model.bandSolo && model.soloBand == band
                        Button(solo ? String(localized: "전체 듣기") : String(localized: "이 대역만 듣기")) { model.toggleBandSolo() }
                            .buttonStyle(TextButtonStyle(size: 11.5))
                            .help(solo ? String(localized: "전체 대역으로 돌아가기 (B)") : String(localized: "이 주파수 대역만 남겨서 듣기. 수정본에도 똑같이 적용돼요 (B)"))
                        Button("대역 지우기", role: .destructive) { model.clearBand(mark.id) }
                            .buttonStyle(TextButtonStyle(size: 11.5))
                            .help("대역 없이 이 구간 전체를 대상으로 해요. ⌘Z로 다시 되돌릴 수 있어요")
                    }
                }
            }
    }

    private func memoField(label: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if label { Text("메모").font(.system(size: 12)).foregroundStyle(Color(Theme.sub)) }
            TextField("무엇이 거슬리는지 (마커 이름이 되고, AI 요청에도 들어가요)", text: $note, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1...5)
                .focused($memoFocused)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .studioField(focused: memoFocused)
                .onChange(of: note) { _, _ in commitNote() }   // Esc ends typing: AppDelegate.escapeLeavesText
        }
    }

    private var staleFixBanner: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color(Theme.accentText))
            Text("고른 수정본 이후에 마커 위치나 설정이 바뀌었어요.")
                .font(.system(size: 11.5))
                .foregroundStyle(Color(Theme.ink))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(model.renderingMarkID == mark.id ? String(localized: "만드는 중…") : String(localized: "다시 만들기")) {
                model.scheduleRender(mark.id)
            }
            .buttonStyle(OutlineButtonStyle())
            .disabled(model.renderingMarkID == mark.id)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.accent).opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.3), lineWidth: 1))
    }

    private func sync() {
        editingID = mark.id; note = mark.note
        let preferCards = mark.chain != nil
            || model.cardCandidate(for: mark.id) != nil
            || (!model.hasSeenMCP && mark.requested == nil)
        way = preferCards ? .cards : .ai
        moreOpen = false
        decisionFirst = Self.opensToCompare(model, mark)
    }

    private func commitNote() {
        guard editingID == mark.id, note != mark.note else { return }
        let n = note
        model.updateMark(mark.id) { $0.note = n }
    }
}
