import AppKit
import SwiftUI

/// Unified marker detail page used by both song panels (single 14.5pt density, zero mode branching).
/// Entry priority is captured once per `(navigationGeneration, mark.id)` so late-arriving fixes
/// never jump or replace what the user is actively working on; `DecisionBar` below updates live.
struct MarkDetail: View {
    @ObservedObject var model: AppModel
    let mark: Mark

    enum FixWay: Hashable { case ai, cards }

    enum MarkEntryMode: Equatable {
        case compare
        case working
        case outside(EasySound)
        case directEdit
        case ask
    }

    @State private var note = ""
    @State private var editingID = ""
    @State private var entryMode: MarkEntryMode
    @State private var userPickedSound = false
    @State private var repickSound = false
    @State private var moreOpen: Bool
    @State private var showOutsideChoices = false
    @State private var askMemoOpen = false
    /// 비슷한 곳 찾기 was asked for from the ••• menu (a search made before shows without asking).
    @State private var similarShown = false
    @State private var way: FixWay
    @FocusState private var memoFocused: Bool
    @AccessibilityFocusState private var titleFocused: Bool

    private var entryKey: String { "\(model.navigationGeneration)-\(mark.id)" }

    init(model: AppModel, mark: Mark) {
        _model = ObservedObject(wrappedValue: model)
        self.mark = mark
        let mode = Self.entryMode(model, mark)
        _note = State(initialValue: mark.note)
        _editingID = State(initialValue: mark.id)
        _entryMode = State(initialValue: mode)
        _moreOpen = State(initialValue: mode == .directEdit)
        _way = State(initialValue: Self.preferredFixWay(model, mark))
    }

    /// A marker with fixes (including shelved-only ones) or a choice has something to compare.
    static func opensToCompare(_ model: AppModel, _ mark: Mark) -> Bool {
        !model.shownCandidates(for: mark.id).isEmpty
            || mark.status == "resolved"
            || !model.archivedCandidates(for: mark.id).isEmpty
    }

    /// 5-tier entry priority fixed when opening a marker.
    static func entryMode(_ model: AppModel, _ mark: Mark) -> MarkEntryMode {
        if opensToCompare(model, mark) { return .compare }
        if model.isRenderPending(for: mark.id) || model.renderFailed[mark.id] != nil || mark.requested != nil {
            return .working
        }
        if let out = model.easyOutside(mark) { return .outside(out) }
        if mark.band != nil || mark.pitch != nil || mark.stem != nil || mark.harmonics != nil
            || mark.chain != nil || mark.kind == .ending {
            return .directEdit
        }
        return .ask
    }

    static func hidesDecisionBar(_ model: AppModel, _ mark: Mark) -> Bool {
        entryMode(model, mark) == .ask
    }

    static func preferredFixWay(_ model: AppModel, _ mark: Mark) -> FixWay {
        if mark.requested != nil && mark.chain == nil { return .ai }
        if mark.chain != nil || model.cardCandidate(for: mark.id) != nil { return .cards }
        if !model.hasSeenMCP { return .cards }
        return mark.kind == .ending ? .ai : .cards
    }

    var body: some View {
        let fixes = model.shownCandidates(for: mark.id)
        let shelved = model.archivedCandidates(for: mark.id)
        let resolved = mark.status == "resolved"
        let hasComparable = !fixes.isEmpty || !shelved.isEmpty || resolved
        let retakePromoted = model.easyOutside(mark) != nil
        let isChosenMissing: Bool = {
            if case .chosenMissing = model.state(of: mark) { return true }
            return false
        }()

        let compactAsk = (entryMode == .ask && !userPickedSound && !repickSound)

        VStack(alignment: .leading, spacing: 14) {
            titleBlock
            if !compactAsk {
                factsHeader
            }
            noteAndBand

            if model.staleChosenMarkIDs.contains(mark.id) {
                staleFixBanner
            }
            if isChosenMissing {
                chosenMissingBanner
            }

            primaryBody(
                fixes: fixes,
                shelved: shelved,
                resolved: resolved,
                hasComparable: hasComparable,
                retakePromoted: retakePromoted,
                isChosenMissing: isChosenMissing
            )

            if compactAsk {
                if askMemoOpen || !mark.note.isEmpty {
                    memoField
                }
                if moreOpen {
                    Hairline()
                    fixEditor(hasFixes: !fixes.isEmpty, resolved: resolved, allowAI: true, retakePromoted: retakePromoted)
                } else {
                    HStack(spacing: 16) {
                        Button("직접 고치기 ›") {
                            way = .cards
                            withAnimation(.easeOut(duration: 0.15)) {
                                moreOpen = true
                                entryMode = .directEdit
                            }
                        }
                        .buttonStyle(TextButtonStyle(size: 13))
                        if !askMemoOpen && mark.note.isEmpty {
                            Button("메모") {
                                withAnimation(.easeOut(duration: 0.15)) { askMemoOpen = true }
                            }
                            .buttonStyle(TextButtonStyle(size: 13))
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 2)
                }
            } else {
                Hairline()
                memoField

                if entryMode != .directEdit {
                    Hairline()
                    moreBlock(hasFixes: !fixes.isEmpty, resolved: resolved, retakePromoted: retakePromoted)
                }
            }

            if similarShown || model.search(for: mark.id) != nil || model.searchingMarkID == mark.id {
                Hairline()
                SimilarSection(model: model, mark: mark, startOpen: similarShown)
                    .id("\(mark.id)-\(similarShown)")
            }
        }
        .onAppear { titleFocused = true }
        .onChange(of: entryKey) { _, _ in sync() }
        .onChange(of: mark.note) { _, new in
            if !memoFocused, editingID == mark.id, note != new { note = new }
        }
        .onChange(of: mark.chain) { _, chain in
            if chain != nil { way = .cards }
        }
        .onChange(of: model.cardsOpened) { _, _ in
            way = .cards
            moreOpen = true
        }
    }

    // MARK: - Header & Facts

    private var titleBlock: some View {
        let number = model.number(of: mark)
        let state = model.state(of: mark)
        let hollow: Bool = { if case .fixes = state { return false }; return true }()
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            NumberPin(number: number, done: model.isFinished(mark), hollow: hollow)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            Text(model.markName(mark))
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityFocused($titleFocused)
                .accessibilityLabel(String(localized: "마커 \(number), \(model.markName(mark))"))
            if mark.source == "ai" { AITag(size: 11.5) }
            Spacer(minLength: 6)
            if case .fixes = state {
                StatusText(String(localized: "수정본 \(model.shownCandidates(for: mark.id).count)개"), .needsYou)
            } else if case .chosenMissing = state, let st = MarkRow.status(state, inList: false) {
                StatusText(st.0, st.1)
            } else if model.isRenderPending(for: mark.id) {
                StatusText(String(localized: "만드는 중…"), .waiting)
            } else if case .requested = state, let st = MarkRow.status(state, inList: false) {
                StatusText(st.0, st.1)
            }
            Menu {
                Picker("유형", selection: Binding(get: { mark.kind }, set: { model.setKind(mark.id, $0) })) {
                    ForEach(MarkKind.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Button("비슷한 곳 찾기") { withAnimation(.easeOut(duration: 0.15)) { similarShown = true } }
                if mark.chain != nil || model.easyOutside(mark) != nil {
                    Button("다른 소리였어요") {
                        if model.easyOutside(mark) != nil {
                            model.clearEasyOutside(mark.id)
                        }
                        withAnimation(.easeOut(duration: 0.15)) { repickSound = true }
                    }
                }
                Divider()
                Button("마커 삭제", role: .destructive) {
                    memoFocused = false
                    model.deleteMark(mark.id)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(Theme.sub))
                    .frame(width: 28, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("유형 바꾸기, 비슷한 곳 찾기, 마커 삭제 (Delete)")
            .accessibilityLabel(String(localized: "마커 메뉴"))
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
        }
    }

    private var factsHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                if model.describe(mark) != Fmt.clock(mark.start) {
                    Text(model.describe(mark)).lineLimit(1).truncationMode(.tail)
                }
                Text(verbatim: MarkRow.range(mark)).font(Theme.digits(12)).lineLimit(1).fixedSize()
                if !mark.isPoint {
                    Text(Fmt.seconds(mark.end - mark.start)).font(Theme.digits(12)).lineLimit(1).fixedSize()
                }
                Text(mark.kind.label).lineLimit(1).fixedSize()
            }
            .font(.system(size: 12))
            .foregroundStyle(Color(Theme.sub))
            .help("마커 줄의 깃발이나 구간 끝을 드래그하거나 ← →(0.01초), ⇧← →(0.001초)로 옮겨요")
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            if model.canToggleLoopPadding {
                loopPaddingButton
            }
        }
    }

    @ViewBuilder private var noteAndBand: some View {
        if let p = mark.pitch, let part = mark.pitch_part {
            LabeledRow("음") {
                HStack(spacing: 10) {
                    Text(verbatim: "\(model.melody?.track(part)?.shown ?? Names.part(part, fallback: part)) \(MelodyTrack.name(p))")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    if model.notePart != part, model.melody?.track(part) != nil {
                        Button("음표 보기") {
                            model.setDetailStage(true)
                            model.selectNoteTrack(part)
                        }
                        .buttonStyle(TextButtonStyle(size: 12))
                    }
                }
            }
        }
        if let band = mark.band {
            LabeledRow("대역") {
                HStack(spacing: 12) {
                    Text(Fmt.band(band))
                        .font(Theme.digits(13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    let solo = model.bandSolo && model.soloBand == band
                    Button(solo ? String(localized: "전체 듣기") : String(localized: "이 대역만 듣기")) { model.toggleBandSolo() }
                        .buttonStyle(TextButtonStyle(size: 12))
                        .help(solo ? String(localized: "전체 대역으로 돌아가기 (B)") : String(localized: "이 주파수 대역만 남겨서 듣기. 수정본에도 똑같이 적용돼요 (B)"))
                    Button("대역 지우기", role: .destructive) { model.clearBand(mark.id) }
                        .buttonStyle(TextButtonStyle(size: 12))
                        .help("대역 없이 이 구간 전체를 대상으로 해요. ⌘Z로 다시 되돌릴 수 있어요")
                }
            }
        }
    }

    private var staleFixBanner: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color(Theme.accentText))
            Text("고른 수정본 이후에 마커 위치나 설정이 바뀌었어요.")
                .font(.system(size: 12.5))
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

    private var chosenMissingBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("선택한 수정본이 지워졌어요. 다른 수정본을 고르거나 선택을 취소해 주세요.")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color(Theme.accentText))
                .fixedSize(horizontal: false, vertical: true)
            Button("선택 취소") { model.reopen(mark.id) }
                .buttonStyle(EasyButtonStyle())
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.accent).opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.3), lineWidth: 1))
    }

    // MARK: - Primary Body (5-Tier Fixed Entry)

    @ViewBuilder
    private func primaryBody(
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        hasComparable: Bool,
        retakePromoted: Bool,
        isChosenMissing: Bool
    ) -> some View {
        switch entryMode {
        case .compare:
            compareBlock(fixes: fixes, shelved: shelved, resolved: resolved, isChosenMissing: isChosenMissing)
            if let out = model.easyOutside(mark) {
                outsideSection(out, compact: true)
            }
        case .working:
            workingBody(fixes: fixes, shelved: shelved, resolved: resolved, hasComparable: hasComparable, isChosenMissing: isChosenMissing)
        case .outside(let sound):
            outsideBody(sound: sound, fixes: fixes, shelved: shelved, resolved: resolved, hasComparable: hasComparable, isChosenMissing: isChosenMissing)
        case .directEdit:
            directEditBody(fixes: fixes, shelved: shelved, resolved: resolved, hasComparable: hasComparable, retakePromoted: retakePromoted, isChosenMissing: isChosenMissing)
        case .ask:
            askBody(fixes: fixes, shelved: shelved, resolved: resolved, hasComparable: hasComparable, isChosenMissing: isChosenMissing)
        }
    }

    @ViewBuilder
    private func workingBody(
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        hasComparable: Bool,
        isChosenMissing: Bool
    ) -> some View {
        if repickSound {
            soundPickerBlock(again: mark.chain != nil)
        } else if model.isRenderPending(for: mark.id) {
            makingCard
        } else if let err = model.renderFailed[mark.id] {
            renderFailureCard(err)
        } else if hasComparable {
            VStack(alignment: .leading, spacing: 10) {
                if let first = fixes.first {
                    HStack(spacing: 10) {
                        Text("수정본이 준비됐어요")
                            .font(.system(size: Easy.body, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Spacer(minLength: 6)
                        Button("들어 보기") { model.listen(to: first, at: mark.id) }
                            .buttonStyle(EasyButtonStyle(kind: .primary))
                    }
                }
                compareBlock(fixes: fixes, shelved: shelved, resolved: resolved, isChosenMissing: isChosenMissing)
            }
        } else if let out = model.easyOutside(mark) {
            outsideSection(out, compact: false)
        } else if mark.requested == nil {
            if mark.chain != nil {
                fixEditor(hasFixes: !fixes.isEmpty, resolved: resolved, allowAI: true, retakePromoted: false)
            } else {
                soundPickerBlock(again: false)
            }
        }
        if mark.requested != nil {
            AskClaude(model: model, mark: mark, hasFixes: !fixes.isEmpty, resolved: resolved)
        }
    }

    @ViewBuilder
    private func outsideBody(
        sound: EasySound,
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        hasComparable: Bool,
        isChosenMissing: Bool
    ) -> some View {
        if repickSound {
            soundPickerBlock(again: false)
        } else if let activeOutside = model.easyOutside(mark) {
            outsideSection(activeOutside, compact: false)
        } else if model.isRenderPending(for: mark.id) {
            makingCard
        } else if let err = model.renderFailed[mark.id] {
            renderFailureCard(err)
        } else if !hasComparable {
            soundPickerBlock(again: false)
        }
        if hasComparable {
            compareBlock(fixes: fixes, shelved: shelved, resolved: resolved, isChosenMissing: isChosenMissing)
        }
        // Keep the initial classification referenced so unused-warning never fires.
        let _ = sound
    }

    @ViewBuilder
    private func directEditBody(
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        hasComparable: Bool,
        retakePromoted: Bool,
        isChosenMissing: Bool
    ) -> some View {
        LabeledRow("유형") {
            Segmented(
                items: MarkKind.allCases.map { ($0, $0.label) },
                selection: Binding(get: { mark.kind }, set: { model.setKind(mark.id, $0) }),
                compact: true
            )
        }
        if mark.kind == .noise && !repickSound {
            Button("소리로 고르기") { withAnimation(.easeOut(duration: 0.15)) { repickSound = true } }
                .buttonStyle(EasyButtonStyle(kind: .quiet))
                .padding(.leading, -8)
        }
        if repickSound {
            soundPickerBlock(again: mark.chain != nil)
        }
        if hasComparable {
            compareBlock(fixes: fixes, shelved: shelved, resolved: resolved, isChosenMissing: isChosenMissing)
        }
        if let out = model.easyOutside(mark) {
            outsideSection(out, compact: true)
        }
        fixEditor(hasFixes: !fixes.isEmpty, resolved: resolved, allowAI: true, retakePromoted: retakePromoted)
    }

    @ViewBuilder
    private func askBody(
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        hasComparable: Bool,
        isChosenMissing: Bool
    ) -> some View {
        if userPickedSound {
            if repickSound {
                soundPickerBlock(again: mark.chain != nil)
            } else if let out = model.easyOutside(mark) {
                outsideSection(out, compact: false)
            } else if model.isRenderPending(for: mark.id) {
                makingCard
            } else if let err = model.renderFailed[mark.id] {
                renderFailureCard(err)
            } else if hasComparable {
                compareBlock(fixes: fixes, shelved: shelved, resolved: resolved, isChosenMissing: isChosenMissing)
            } else {
                soundPickerBlock(again: false)
            }
        } else {
            if hasComparable {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { entryMode = .compare }
                } label: {
                    HStack(spacing: 8) {
                        Text(fixes.isEmpty
                             ? String(localized: "보관된 수정본이 있어요 · 비교하기")
                             : String(localized: "수정본 \(fixes.count)개 도착 · 비교하기"))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Spacer(minLength: 6)
                        Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 5, height: 9)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.selected)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            soundPickerBlock(again: false)
        }
    }

    // MARK: - Compare, Strength & Status Cards

    private func compareBlock(fixes: [Candidate], shelved: [Candidate], resolved: Bool, isChosenMissing: Bool) -> some View {
        let own = model.cardCandidate(for: mark.id)
        let heard: Candidate? = model.activeSlot == 0 ? nil
            : model.candidate(slot: model.activeSlot).flatMap { $0.mark_id == mark.id ? $0 : nil }
        let chosenID = mark.chosen_candidate_id
        let made = own != nil && fixes.count == 1 ? model.easyCard(of: mark).map(EasySound.made) : nil

        return VStack(alignment: .leading, spacing: 10) {
            if let made {
                Text(made)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline) {
                Text("들어 보고 고르기")
                    .font(.system(size: Easy.body, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer(minLength: 6)
                if resolved {
                    Button("선택 취소") { model.reopen(mark.id) }
                        .buttonStyle(TextButtonStyle(size: 12.5))
                        .padding(.trailing, 5)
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
            .anchorPreference(key: CompareCardAnchor.self, value: .bounds) { $0 }
            if !shelved.isEmpty {
                Card { ShelfRows(model: model, shelved: shelved, markID: mark.id) }
            }
            if model.isRenderPending(for: mark.id) {
                makingCard
            } else if let err = model.renderFailed[mark.id] {
                renderFailureCard(err)
            }
            if repickSound && entryMode == .compare {
                soundPickerBlock(again: mark.chain != nil)
            } else if let own, heard == nil || heard?.id == own.id {
                strengthSection(for: mark)
            }
            if resolved && !isChosenMissing {
                let nextTarget = model.nextToChoose(after: mark.id)
                EasyGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(chosenID == "original"
                             ? String(localized: "이 곳은 원본 그대로 두기로 했어요.")
                             : String(localized: "이 곳은 수정본으로 정했어요."))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        HStack(spacing: 8) {
                            if let nextTarget {
                                Button(String(localized: "다음 고를 곳 · \(model.number(of: nextTarget))")) {
                                    model.openMarkToListen(nextTarget.id)
                                }
                                .buttonStyle(EasyButtonStyle(kind: .primary))
                            } else {
                                Button("목록으로") { model.closeMark() }
                                    .buttonStyle(EasyButtonStyle(kind: .primary))
                            }
                            Button("선택 취소") { model.reopen(mark.id) }
                                .buttonStyle(EasyButtonStyle(kind: .quiet))
                        }
                        .padding(.top, 2)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder
    private func strengthSection(for mark: Mark) -> some View {
        switch model.strengthState(for: mark) {
        case .preset:
            VStack(alignment: .leading, spacing: 8) {
                Text("줄이는 정도")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color(Theme.sub))
                EasySwitch(
                    items: [(MarkAmount.soft, String(localized: "약하게")),
                            (.normal, String(localized: "알맞게")),
                            (.hard, String(localized: "세게"))],
                    selection: Binding(get: { mark.amount }, set: { model.setEasyLevel(mark.id, $0) }),
                    wide: true
                )
                Text("세게 할수록 거슬리는 소리는 줄지만 목소리가 조금 먹먹해질 수 있어요. 차이가 안 들리면 원본 유지를 고르세요.")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                Button("다른 소리였어요") { withAnimation(.easeOut(duration: 0.15)) { repickSound = true } }
                    .buttonStyle(EasyButtonStyle(kind: .quiet))
                    .padding(.leading, -8)
                    .help("소리를 다시 골라 수정본을 새로 만들어요")
            }
            .padding(.top, 4)
        case .custom:
            VStack(alignment: .leading, spacing: 8) {
                Text("직접 설정됨")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text("직접 조정한 이펙트 설정이에요. 아래에서 소리를 다시 고르면 새 설정으로 바뀌어요.")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("직접 수정 열기") {
                        way = .cards
                        withAnimation(.easeOut(duration: 0.15)) { moreOpen = true }
                    }
                    .buttonStyle(EasyButtonStyle())
                    Button("소리로 다시 고르기…") {
                        withAnimation(.easeOut(duration: 0.15)) { repickSound = true }
                    }
                    .buttonStyle(EasyButtonStyle(kind: .quiet))
                }
            }
            .padding(.top, 4)
        case .none, .outside:
            EmptyView()
        }
    }

    private var makingCard: some View {
        EasyGroup {
            VStack(alignment: .leading, spacing: 8) {
                Text("수정본을 만들고 있어요")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("몇 초 걸려요. 다 되면 바로 들려줘요.")
                        .font(.system(size: Easy.body))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func renderFailureCard(_ err: String) -> some View {
        EasyGroup {
            VStack(alignment: .leading, spacing: 10) {
                Text("수정본을 만들지 못했어요")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Color(Theme.accentText))
                Text(err)
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("다시 시도") { model.scheduleRender(mark.id) }
                        .buttonStyle(EasyButtonStyle(kind: .primary))
                    Button("다른 소리로 고르기") { withAnimation(.easeOut(duration: 0.15)) { repickSound = true } }
                        .buttonStyle(EasyButtonStyle())
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Sound Picker & Outside (Suno / Retake)

    private func soundPickerBlock(again: Bool) -> some View {
        let range = EasyMarkPage.heardRange(mark: mark, loopRange: model.loopRange, looping: model.looping)
        let rangeLine = model.looping
            ? String(localized: "▶ \(Fmt.clock(range.lowerBound))–\(Fmt.clock(range.upperBound)) 반복 중")
            : String(localized: "\(Fmt.clock(range.lowerBound))–\(Fmt.clock(range.upperBound)) 구간")
        let fixSounds = EasySound.allCases.filter { !$0.outside }
        let outsideSounds = EasySound.allCases.filter(\.outside)
        return VStack(alignment: .leading, spacing: 10) {
            Text("어떤 소리가 거슬리나요?")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Color(Theme.ink))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                Text(rangeLine)
                    .font(Theme.digits(13))
                    .foregroundStyle(Color(Theme.sub))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if model.canToggleLoopPadding {
                    loopPaddingButton
                }
            }
            if again, mark.chain != nil {
                Text("소리를 고르면 지금 이펙트 설정이 새 소리로 바뀌어요. ⌘Z로 한 번에 되돌릴 수 있어요.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color(Theme.caution))
                    .fixedSize(horizontal: false, vertical: true)
            }
            EasyGroup {
                ForEach(Array(fixSounds.enumerated()), id: \.element.id) { i, sound in
                    if i > 0 { EasyRowLine().padding(.leading, 14) }
                    soundChoiceRow(sound)
                }
            }
            Button {
                withAnimation(.easeOut(duration: 0.15)) { showOutsideChoices.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("가사나 멜로디를 바꾸고 싶어요")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: 6, height: 8)
                        .rotationEffect(.degrees(showOutsideChoices ? 90 : 0))
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous).fill(Color(Theme.well)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showOutsideChoices {
                EasyGroup {
                    ForEach(Array(outsideSounds.enumerated()), id: \.element.id) { i, sound in
                        if i > 0 { EasyRowLine().padding(.leading, 14) }
                        soundChoiceRow(sound)
                    }
                }
            }
            if again {
                Button("그대로 두기") { repickSound = false }
                    .buttonStyle(EasyButtonStyle())
            } else if mark.isPoint {
                HStack(spacing: 8) {
                    Button("조금 앞부터") { model.easyNudge(mark.id, earlier: true) }
                        .buttonStyle(EasyButtonStyle())
                        .disabled(mark.start < 0.02)
                        .help("되풀이하는 자리를 2초 앞으로 옮겨요")
                    Button("더 길게") { model.easyNudge(mark.id, earlier: false) }
                        .buttonStyle(EasyButtonStyle())
                        .disabled(mark.start < 0.02)
                        .help("3초 더 앞에서부터 들려줘요")
                }
            }
        }
    }

    private func soundChoiceRow(_ sound: EasySound) -> some View {
        Button {
            repickSound = false
            userPickedSound = true
            model.easyFix(mark.id, sound)
        } label: {
            HStack(spacing: 8) {
                Text(sound.label)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if sound.outside {
                    Text("다시 부르기")
                        .font(.system(size: 13))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                } else if sound == .unsure {
                    Text("앱이 골라서 들려줘요")
                        .font(.system(size: 13))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                }
                Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 5, height: 9)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func outsideSection(_ sound: EasySound, compact: Bool) -> some View {
        let memo = model.sunoMemo(for: mark, sound: sound)
        return VStack(alignment: .leading, spacing: 12) {
            if !compact {
                Text("직접 부르거나 Suno에서 다시 만들 수 있어요")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            VocalRetakeButton(model: model, mark: mark, prominent: true)
            EasyGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Suno에 가져갈 메모")
                        .font(.system(size: 13))
                        .foregroundStyle(Color(Theme.sub))
                    Text(memo)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("메모 복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(memo, forType: .string)
                model.status = String(localized: "메모를 복사했어요")
            }
            .buttonStyle(EasyButtonStyle())
            if !compact {
                Text("Suno에서 이 곡을 열어 그 부분만 다시 만들면 돼요. 다시 만들면 다른 부분도 조금 달라질 수 있고 Suno 크레딧이 들어요. 다시 만든 곡은 여기로 가져와 이어서 다듬을 수 있어요.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                Button("다른 소리였어요") {
                    model.clearEasyOutside(mark.id)
                    withAnimation(.easeOut(duration: 0.15)) { repickSound = true }
                }
                .buttonStyle(EasyButtonStyle(kind: .quiet))
                .padding(.leading, -8)
            }
        }
    }

    // MARK: - Memo & Folded More

    private var memoField: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("메모")
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
            TextField("무엇이 거슬리는지 (마커 이름이 되고, AI 요청에도 들어가요)", text: $note, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1...5)
                .focused($memoFocused)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .studioField(focused: memoFocused)
                .onChange(of: note) { _, _ in commitNote() }
        }
    }

    private func moreBlock(hasFixes: Bool, resolved: Bool, retakePromoted: Bool) -> some View {
        let allowAI = !(entryMode == .working && mark.requested != nil)
        let teaser = retakePromoted
            ? String(localized: "직접 수정")
            : String(localized: "직접 수정 · 다시 부르기")
        return VStack(alignment: .leading, spacing: 10) {
            if !moreOpen {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { moreOpen = true }
                } label: {
                    HStack(spacing: 8) {
                        Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 7, height: 9)
                        Text("수정본 더 만들기")
                            .font(.system(size: Easy.body, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Spacer(minLength: 6)
                        Text(teaser)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                    }
                    .frame(minHeight: Easy.button)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(String(localized: "접힘"))
            } else {
                DisclosureHeader(title: String(localized: "수정본 더 만들기"), open: true, size: Easy.body) {
                    withAnimation(.easeOut(duration: 0.15)) { moreOpen = false }
                }
                fixEditor(hasFixes: hasFixes, resolved: resolved, allowAI: allowAI, retakePromoted: retakePromoted)
            }
        }
    }

    @ViewBuilder
    private func fixEditor(hasFixes: Bool, resolved: Bool, allowAI: Bool, retakePromoted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if allowAI {
                Segmented(
                    items: [(FixWay.cards, String(localized: "직접 수정")),
                            (FixWay.ai, String(localized: "AI에게 맡기기"))],
                    selection: $way,
                    compact: true
                )
                switch way {
                case .cards: CardsSection(model: model, mark: mark)
                case .ai: AskClaude(model: model, mark: mark, hasFixes: hasFixes, resolved: resolved)
                }
            } else {
                CardsSection(model: model, mark: mark)
            }
            if !retakePromoted {
                VocalRetakeButton(model: model, mark: mark)
                sunoMemoRow
            }
        }
    }

    private var sunoMemoRow: some View {
        let memo = model.sunoMemo(for: mark)
        return HStack(spacing: 8) {
            Text("Suno에 가져갈 메모")
                .font(.system(size: 13))
                .foregroundStyle(Color(Theme.sub))
            Spacer(minLength: 6)
            Button("메모 복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(memo, forType: .string)
                model.status = String(localized: "메모를 복사했어요")
            }
            .buttonStyle(EasyButtonStyle())
        }
    }

    // MARK: - Helpers

    private func sync() {
        editingID = mark.id
        note = mark.note
        let mode = Self.entryMode(model, mark)
        entryMode = mode
        way = Self.preferredFixWay(model, mark)
        moreOpen = (mode == .directEdit)
        userPickedSound = false
        repickSound = false
        showOutsideChoices = false
        askMemoOpen = false
        similarShown = false
        titleFocused = true
    }

    private func commitNote() {
        guard editingID == mark.id, note != mark.note else { return }
        let n = note
        model.updateMark(mark.id) { $0.note = n }
    }

    private var loopPaddingButton: some View {
        Button(model.padShortLoop ? String(localized: "구간만 듣기") : String(localized: "앞뒤 3초 포함")) {
            model.toggleLoopPadding()
        }
        .buttonStyle(TextButtonStyle(size: 12))
        .help(model.padShortLoop
              ? String(localized: "짧은 마커의 앞뒤 맥락 없이 선택한 구간만 반복해 들어요")
              : String(localized: "짧은 마커 앞뒤를 함께 들려줘서 맥락을 파악하기 쉽게 해요"))
    }
}
