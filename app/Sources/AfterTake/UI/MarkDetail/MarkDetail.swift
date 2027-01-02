import AppKit
import SwiftUI

enum MarkDetailSectionTag: Hashable {
    case askClaude, directEditLink, cardsSection, vocalRetake
}

struct MarkDetailSectionsKey: PreferenceKey {
    static var defaultValue: Set<MarkDetailSectionTag> = []
    static func reduce(value: inout Set<MarkDetailSectionTag>, nextValue: () -> Set<MarkDetailSectionTag>) {
        value.formUnion(nextValue())
    }
}

/// Unified marker detail page used by the right panel (`시안 A`: AI request card on top + 2×3 sound chips below,
/// 16pt alignment, calm 16/15/14/13.5/12.5pt hierarchy with Korean line spacing).
/// Entry priority is captured once per `(navigationGeneration, mark.id)` so late-arriving fixes
/// never jump away while listening; `AskClaude` and `DecisionBar` react live to `mark.requested` and arrivals.
struct MarkDetail: View {
    @ObservedObject var model: AppModel
    let mark: Mark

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
    @State private var workingDirectOpen = false
    @State private var directAIOpen = false
    @State private var compareAIOpen = false
    @State private var compareMemoOpen = false
    @State private var frozenTitle: String? = nil
    /// 비슷한 곳 찾기 was asked for from the ••• menu (a search made before shows without asking).
    @State private var similarShown = false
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

    /// Hide the pinned decision bar when nothing can be compared yet and the marker is either fresh, in the direct-edit subpage, or waiting on AI.
    static func hidesDecisionBar(_ model: AppModel, _ mark: Mark) -> Bool {
        if opensToCompare(model, mark) { return false }
        if model.isDirectEditSubpageOpen(for: mark) { return true }
        let mode = entryMode(model, mark)
        if mode == .ask { return true }
        if mode == .working && mark.requested != nil
            && !model.isRenderPending(for: mark.id) && model.renderFailed[mark.id] == nil {
            return true
        }
        return false
    }

    /// Promote to `.compare` only when the user's own app-rendered effect fix finishes (never on late AI arrivals or native `.directEdit`).
    static func shouldPromoteToCompare(ownFixReady: Bool, entryMode: MarkEntryMode) -> Bool {
        ownFixReady && entryMode != .directEdit && entryMode != .compare
    }

    /// Display title for the unified 2-line header (range shown directly when there is no memo or lyric anchor).
    static func headerTitle(_ model: AppModel, _ mark: Mark) -> String {
        if AppModel.memoTitle(mark) != nil || mark.anchor != nil {
            return model.markName(mark)
        }
        return mark.isPoint
            ? Fmt.clock(mark.start)
            : "\(Fmt.clock(mark.start))–\(Fmt.clock(mark.end))"
    }

    var body: some View {
        let fixes = model.shownCandidates(for: mark.id)
        let shelved = model.archivedCandidates(for: mark.id)
        let resolved = mark.status == "resolved"
        let hasComparable = !fixes.isEmpty || !shelved.isEmpty || resolved
        let inDirectSubpage = model.isDirectEditSubpageOpen(for: mark)
        let ownFixReady = model.cardCandidate(for: mark.id) != nil && !model.isRenderPending(for: mark.id)
        let isChosenMissing: Bool = {
            if case .chosenMissing = model.state(of: mark) { return true }
            return false
        }()

        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                titleBlock
                subHeader
            }
            noteAndBand

            if model.staleChosenMarkIDs.contains(mark.id) {
                staleFixBanner
            }
            if isChosenMissing {
                chosenMissingBanner
            }

            if inDirectSubpage {
                directEditSubpageBody(fixes: fixes)
            } else {
                primaryBody(
                    fixes: fixes,
                    shelved: shelved,
                    resolved: resolved,
                    hasComparable: hasComparable,
                    isChosenMissing: isChosenMissing
                )
            }

            if compareMemoOpen {
                memoField
            }

            if !inDirectSubpage, entryMode == .compare {
                compareMoreGroup(hasFixes: !fixes.isEmpty, resolved: resolved, isChosenMissing: isChosenMissing)
                    .padding(.top, 4)
            }

            if similarShown || model.search(for: mark.id) != nil || model.searchingMarkID == mark.id {
                Hairline()
                SimilarSection(model: model, mark: mark, startOpen: similarShown)
                    .id("\(mark.id)-\(similarShown)")
            }
        }
        .onAppear { titleFocused = true }
        .onChange(of: entryKey) { _, _ in sync() }
        .onChange(of: memoFocused) { _, focused in
            if focused {
                if frozenTitle == nil { frozenTitle = Self.headerTitle(model, mark) }
            } else {
                frozenTitle = nil
            }
        }
        .onChange(of: note) { _, _ in commitNote() }
        .onChange(of: mark.note) { _, new in
            if !memoFocused, editingID == mark.id, note != new { note = new }
        }
        .onChange(of: ownFixReady) { _, ready in
            guard Self.shouldPromoteToCompare(ownFixReady: ready, entryMode: entryMode) else { return }
            userPickedSound = false
            repickSound = false
            entryMode = .compare
        }
        .onChange(of: mark.requested) { old, new in
            guard old != nil, new == nil,
                  !Self.opensToCompare(model, mark),
                  !model.isRenderPending(for: mark.id),
                  model.renderFailed[mark.id] == nil else { return }
            entryMode = Self.entryMode(model, mark)
        }
        .onChange(of: model.cardsOpened) { _, _ in
            showCards()
        }
    }

    // MARK: - Unified 2-Line Header

    private var titleBlock: some View {
        let number = model.number(of: mark)
        let state = model.state(of: mark)
        let hollow: Bool = { if case .fixes = state { return false }; return true }()
        let shownTitle = frozenTitle ?? Self.headerTitle(model, mark)
        let hasMemo = AppModel.memoTitle(mark) != nil
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            NumberPin(number: number, done: model.isFinished(mark), hollow: hollow)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            Text(shownTitle)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(hasMemo ? 2 : 1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: hasMemo)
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
            }
            Menu {
                Picker("유형", selection: Binding(get: { mark.kind }, set: { model.setKind(mark.id, $0) })) {
                    ForEach(MarkKind.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Button("메모 고치기") {
                    if aiMemoInputVisible {
                        DispatchQueue.main.async { memoFocused = true }
                    } else {
                        withAnimation(.easeOut(duration: 0.15)) {
                            compareMemoOpen = true
                        }
                        DispatchQueue.main.async { memoFocused = true }
                    }
                }
                Button("비슷한 곳 찾기") { withAnimation(.easeOut(duration: 0.15)) { similarShown = true } }
                Button("직접 다시 부르기…") {
                    model.stop()
                    model.vocalRetakeMark = mark
                }
                if mark.chain != nil || model.easyOutside(mark) != nil {
                    Button("다른 소리였어요") {
                        if model.easyOutside(mark) != nil {
                            model.clearEasyOutside(mark.id)
                        }
                        pickAnotherSound()
                    }
                }
                Divider()
                Button("마커 삭제…", role: .destructive) {
                    memoFocused = false
                    model.requestDeleteMarks([mark.id])
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(Theme.sub))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("유형 바꾸기, 메모 고치기, 비슷한 곳 찾기, 직접 다시 부르기, 마커 삭제 (Delete)")
            .accessibilityLabel(String(localized: "마커 메뉴"))
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
        }
    }

    private var subHeader: some View {
        let titleHasRange = AppModel.memoTitle(mark) == nil && mark.anchor == nil
        let showLooping = model.looping && entryMode == .ask && mark.requested == nil
        var parts: [String] = []
        if !titleHasRange {
            parts.append(MarkRow.range(mark))
        }
        if !mark.isPoint {
            parts.append(Fmt.seconds(mark.end - mark.start))
        }
        if showLooping {
            parts.append(String(localized: "반복 중"))
        } else if entryMode != .ask {
            parts.append(mark.kind.label)
        }
        return HStack(spacing: 8) {
            Text(verbatim: parts.joined(separator: " · "))
                .font(Theme.digits(12.5))
                .foregroundStyle(Color(Theme.sub))
                .lineLimit(1)
                .truncationMode(.tail)
                .help("마커 줄의 깃발이나 구간 끝을 드래그하거나 ← →(0.01초), ⇧← →(0.001초)로 옮겨요")
            Spacer(minLength: 4)
            if model.canToggleLoopPadding {
                loopPaddingButton
            }
        }
        .padding(.leading, 27)
        .frame(minHeight: 18)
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
                        .buttonStyle(TextButtonStyle(size: 12.5))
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
                        .buttonStyle(TextButtonStyle(size: 12.5))
                        .help(solo ? String(localized: "전체 대역으로 돌아가기 (B)") : String(localized: "이 주파수 대역만 남겨서 듣기. 수정본에도 똑같이 적용돼요 (B)"))
                    Button("대역 지우기", role: .destructive) { model.clearBand(mark.id) }
                        .buttonStyle(TextButtonStyle(size: 12.5))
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
                .lineSpacing(3)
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
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(Theme.accentText))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            Button("선택 취소") { model.reopen(mark.id) }
                .buttonStyle(PanelActionButtonStyle(kind: .plain))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.accent).opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.3), lineWidth: 1))
    }

    // MARK: - Primary Body (5-Tier Fixed Entry)

    @ViewBuilder
    private func directEditSubpageBody(fixes: [Candidate]) -> some View {
        Text("이펙트로 직접 고치기")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color(Theme.ink))
            .accessibilityAddTraits(.isHeader)

        subpagePreviewBar(fixes: fixes)

        if let err = model.renderFailed[mark.id] {
            renderFailureCard(err)
        }

        CardsSection(model: model, mark: mark)
    }

    static func subpagePreviewSelection(
        activeSlot: Int,
        activeCandidateID: String?,
        previewCandidateID: String,
        hearingRemoved: Bool
    ) -> Int? {
        if activeSlot == 0 { return 0 }
        return (activeCandidateID == previewCandidateID && !hearingRemoved) ? 1 : nil
    }

    private func subpagePreviewBar(fixes: [Candidate]) -> some View {
        let previewFix = model.cardCandidate(for: mark.id) ?? fixes.first
        let rendering = model.isRenderPending(for: mark.id)
        return EasyGroup {
            HStack(spacing: 8) {
                if let previewFix {
                    let activeCand = model.activeSlot == 0 ? nil : model.candidate(slot: model.activeSlot)
                    let selectedPreview = Self.subpagePreviewSelection(
                        activeSlot: model.activeSlot,
                        activeCandidateID: activeCand?.id,
                        previewCandidateID: previewFix.id,
                        hearingRemoved: model.hearingRemoved
                    )
                    Text("미리듣기")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                    if rendering {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer(minLength: 6)
                    Segmented(
                        items: [(Int?(0), String(localized: "원본")), (Int?(1), String(localized: "수정본"))],
                        selection: Binding<Int?>(
                            get: { selectedPreview },
                            set: { v in
                                if v == 0 {
                                    model.listen(to: nil, at: mark.id)
                                } else if v == 1 {
                                    model.listen(to: previewFix, at: mark.id, removed: false)
                                }
                            }
                        ),
                        compact: true,
                        tints: [Int?(1): Theme.candidate]
                    )
                    .fixedSize()
                } else if rendering {
                    ProgressView().controlSize(.mini)
                    Text("수정본 만드는 중…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                } else {
                    Text("이펙트를 켜면 원본과 바로 비교할 수 있어요")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
        }
    }

    @ViewBuilder
    private func primaryBody(
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        hasComparable: Bool,
        isChosenMissing: Bool
    ) -> some View {
        switch entryMode {
        case .compare:
            compareBlock(fixes: fixes, shelved: shelved, resolved: resolved, isChosenMissing: isChosenMissing)
            if model.easyOutside(mark) != nil {
                outsideSection(compact: true)
            }
        case .working:
            workingBody(fixes: fixes, shelved: shelved, resolved: resolved, hasComparable: hasComparable, isChosenMissing: isChosenMissing)
        case .outside:
            outsideBody(fixes: fixes, shelved: shelved, resolved: resolved, hasComparable: hasComparable, isChosenMissing: isChosenMissing)
        case .directEdit:
            directEditBody(fixes: fixes, shelved: shelved, resolved: resolved, hasComparable: hasComparable, isChosenMissing: isChosenMissing)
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
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Spacer(minLength: 6)
                        Button("들어 보기") { model.listen(to: first, at: mark.id) }
                            .buttonStyle(PanelActionButtonStyle(kind: .primary))
                    }
                }
                compareBlock(fixes: fixes, shelved: shelved, resolved: resolved, isChosenMissing: isChosenMissing)
            }
        } else if model.easyOutside(mark) != nil {
            outsideSection(compact: false)
        } else if mark.requested == nil {
            if Self.entryMode(model, mark) == .directEdit {
                directEditBody(
                    fixes: fixes,
                    shelved: shelved,
                    resolved: resolved,
                    hasComparable: hasComparable,
                    isChosenMissing: isChosenMissing
                )
            } else {
                askBody(
                    fixes: fixes,
                    shelved: shelved,
                    resolved: resolved,
                    hasComparable: hasComparable,
                    isChosenMissing: isChosenMissing
                )
            }
        }
        if mark.requested != nil {
            AskClaude(model: model, mark: mark, hasFixes: !fixes.isEmpty, resolved: resolved, note: $note, memoFocused: $memoFocused)
            if !hasComparable && !repickSound && !model.isRenderPending(for: mark.id) && model.renderFailed[mark.id] == nil {
                workingDirectDrawer
            }
        }
    }

    private var workingDirectDrawer: some View {
        EasyGroup {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { workingDirectOpen.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("기다리지 않고 직접 고치기")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer(minLength: 6)
                    Chevron()
                        .stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: 6, height: 9)
                        .rotationEffect(.degrees(workingDirectOpen ? 90 : 0))
                }
                .padding(.horizontal, 14)
                .frame(height: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(workingDirectOpen ? String(localized: "펼쳐짐") : String(localized: "접힘"))

            if workingDirectOpen {
                EasyRowLine()
                VStack(alignment: .leading, spacing: 12) {
                    soundChipGrid
                    if mark.isPoint { pointNudgeButtons }
                    askFooterLinks
                }
                .padding(14)
            }
        }
    }

    @ViewBuilder
    private func outsideBody(
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        hasComparable: Bool,
        isChosenMissing: Bool
    ) -> some View {
        if repickSound {
            soundPickerBlock(again: mark.chain != nil)
        } else {
            if hasComparable {
                compareBlock(fixes: fixes, shelved: shelved, resolved: resolved, isChosenMissing: isChosenMissing)
            }
            if !resolved {
                AskClaude(
                    model: model,
                    mark: mark,
                    hasFixes: !fixes.isEmpty,
                    resolved: resolved,
                    note: $note,
                    memoFocused: $memoFocused,
                    primaryAction: !hasComparable
                )
            }
            if model.isRenderPending(for: mark.id) {
                makingCard
            } else if let err = model.renderFailed[mark.id] {
                renderFailureCard(err)
            }
            outsideSection(compact: false)
        }
    }

    @ViewBuilder
    private func directEditBody(
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        hasComparable: Bool,
        isChosenMissing: Bool
    ) -> some View {
        if repickSound {
            soundPickerBlock(again: mark.chain != nil)
        }
        if hasComparable {
            compareBlock(fixes: fixes, shelved: shelved, resolved: resolved, isChosenMissing: isChosenMissing)
        }
        if model.easyOutside(mark) != nil {
            outsideSection(compact: true)
        }
        CardsSection(model: model, mark: mark)
        EasyGroup {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { directAIOpen.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("AI에게 요청")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer(minLength: 6)
                    Chevron()
                        .stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: 6, height: 9)
                        .rotationEffect(.degrees(directAIOpen ? 90 : 0))
                }
                .padding(.horizontal, 14)
                .frame(height: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(directAIOpen ? String(localized: "펼쳐짐") : String(localized: "접힘"))

            if directAIOpen {
                EasyRowLine()
                AskClaude(
                    model: model,
                    mark: mark,
                    hasFixes: !fixes.isEmpty,
                    resolved: resolved,
                    note: $note,
                    memoFocused: $memoFocused,
                    flat: true,
                    primaryAction: false,
                    showCardHeader: false
                )
                .padding(14)
            }
        }
        if mark.kind == .noise && !repickSound {
            Button("소리 칩으로 고르기") { withAnimation(.easeOut(duration: 0.15)) { repickSound = true } }
                .buttonStyle(TextButtonStyle(size: 12.5))
        }
    }

    @ViewBuilder
    private func askBody(
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        hasComparable: Bool,
        isChosenMissing: Bool
    ) -> some View {
        if userPickedSound || repickSound {
            if repickSound {
                soundPickerBlock(again: mark.chain != nil)
            } else if model.easyOutside(mark) != nil {
                outsideSection(compact: false)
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
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.waveNow).opacity(0.10)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            // In-place switch when the user clicks "요청 목록에 추가" on a fresh marker.
            AskClaude(
                model: model,
                mark: mark,
                hasFixes: !fixes.isEmpty,
                resolved: resolved,
                note: $note,
                memoFocused: $memoFocused,
                primaryAction: !hasComparable
            )
            .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.markerAI: $0] }

            if mark.requested != nil && !hasComparable {
                workingDirectDrawer
            } else if mark.requested == nil {
                VStack(alignment: .leading, spacing: 10) {
                    Text("소리를 고르면 앱이 바로 고쳐요")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                        .accessibilityAddTraits(.isHeader)
                    soundChipGrid
                    if mark.isPoint {
                        pointNudgeButtons
                    }
                    askFooterLinks
                        .padding(.top, 4)
                }
                .padding(.top, 4)
                .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.markerQuickFix: $0] }
            }
        }
    }

    // MARK: - Compare, Strength & Status Cards

    private func compareBlock(
        fixes: [Candidate],
        shelved: [Candidate],
        resolved: Bool,
        isChosenMissing: Bool
    ) -> some View {
        let own = model.cardCandidate(for: mark.id)
        let heard: Candidate? = model.activeSlot == 0 ? nil
            : model.candidate(slot: model.activeSlot).flatMap { $0.mark_id == mark.id ? $0 : nil }
        let chosenID = mark.chosen_candidate_id
        let made = own != nil && fixes.count == 1 ? model.easyCard(of: mark).map(EasySound.made) : nil

        return VStack(alignment: .leading, spacing: 10) {
            if let made {
                Text(made)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline) {
                Text("들어 보고 고르기")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer(minLength: 6)
                if resolved {
                    Button("선택 취소") { model.reopen(mark.id) }
                        .buttonStyle(TextButtonStyle(size: 12.5))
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
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        HStack(spacing: 8) {
                            if let nextTarget {
                                Button(String(localized: "다음 고를 곳 · \(model.number(of: nextTarget))")) {
                                    model.openMarkToListen(nextTarget.id)
                                }
                                .buttonStyle(PanelActionButtonStyle(kind: .primary))
                            } else {
                                Button("목록으로") { model.closeMark() }
                                    .buttonStyle(PanelActionButtonStyle(kind: .primary))
                            }
                            Button("선택 취소") { model.reopen(mark.id) }
                                .buttonStyle(TextButtonStyle(size: 12.5))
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
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                EasySwitch(
                    items: [(MarkAmount.soft, MarkAmount.soft.label),
                            (.normal, MarkAmount.normal.label),
                            (.hard, MarkAmount.hard.label)],
                    selection: Binding(get: { mark.amount }, set: { model.setEasyLevel(mark.id, $0) }),
                    wide: true
                )
                Text("세게 할수록 목소리가 조금 먹먹해질 수 있어요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                Button("다른 소리였어요") { pickAnotherSound() }
                    .buttonStyle(TextButtonStyle(size: 12.5))
                    .help("소리를 다시 골라 수정본을 새로 만들어요")
            }
            .padding(.top, 4)
        case .custom:
            VStack(alignment: .leading, spacing: 8) {
                Text("직접 설정됨")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text("직접 조정한 이펙트 설정이에요. 소리를 다시 고르면 새 설정으로 바뀌어요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button("직접 고치기") { showCards() }
                    .buttonStyle(PanelActionButtonStyle(kind: .plain))
                    Button("소리로 다시 고르기…") { pickAnotherSound() }
                    .buttonStyle(TextButtonStyle(size: 12.5))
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
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("몇 초 걸려요. 다 되면 바로 들려줘요.")
                        .font(.system(size: 13))
                        .foregroundStyle(Color(Theme.sub))
                        .lineSpacing(3)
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
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.accentText))
                Text(err)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("다시 시도") { model.scheduleRender(mark.id) }
                        .buttonStyle(PanelActionButtonStyle(kind: .primary))
                    Button("다른 소리로 고르기") { pickAnotherSound() }
                        .buttonStyle(PanelActionButtonStyle(kind: .plain))
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 2×3 Sound Chips & Outside Choices

    private var soundChipGrid: some View {
        let fixSounds = EasySound.allCases.filter { !$0.outside }
        return LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
            spacing: 8
        ) {
            ForEach(fixSounds) { sound in
                Button {
                    repickSound = false
                    userPickedSound = true
                    workingDirectOpen = false
                    model.easyFix(mark.id, sound)
                } label: {
                    Text(sound.label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                        .minimumScaleFactor(0.84)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.lane)))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(Theme.edge), lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var askFooterLinks: some View {
        Button {
            workingDirectOpen = false
            withAnimation(.easeOut(duration: 0.15)) {
                model.openDirectEditSubpage(for: mark.id)
            }
        } label: {
            HStack(spacing: 5) {
                Text("이펙트로 직접 고치기")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(Theme.textButton))
                Chevron()
                    .stroke(Color(Theme.textButton), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                    .frame(width: 5, height: 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .preference(key: MarkDetailSectionsKey.self, value: [.directEditLink])
    }

    private var pointNudgeButtons: some View {
        HStack(spacing: 8) {
            Button("조금 앞부터") { model.easyNudge(mark.id, earlier: true) }
                .buttonStyle(PanelActionButtonStyle(kind: .plain))
                .disabled(mark.start < 0.02)
                .help("되풀이하는 자리를 2초 앞으로 옮겨요")
            Button("더 길게") { model.easyNudge(mark.id, earlier: false) }
                .buttonStyle(PanelActionButtonStyle(kind: .plain))
                .disabled(mark.start < 0.02)
                .help("3초 더 앞에서부터 들려줘요")
        }
    }

    private func soundPickerBlock(again: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("소리를 고르면 앱이 바로 고쳐요")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .accessibilityAddTraits(.isHeader)
            if again, mark.chain != nil {
                Text("소리를 고르면 지금 이펙트 설정이 새 소리로 바뀌어요. ⌘Z로 한 번에 되돌릴 수 있어요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.caution))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            soundChipGrid
            if again {
                Button("그대로 두기") { repickSound = false }
                    .buttonStyle(PanelActionButtonStyle(kind: .plain))
            } else if mark.isPoint {
                pointNudgeButtons
            }
        }
    }

    private func outsideSection(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VocalRetakeButton(model: model, mark: mark, prominent: false)
                .preference(key: MarkDetailSectionsKey.self, value: [.vocalRetake])
            if !compact {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        askFooterLinks
                        Button("소리 칩으로 고르기") {
                            withAnimation(.easeOut(duration: 0.15)) { repickSound = true }
                        }
                        .buttonStyle(TextButtonStyle(size: 12.5))
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        askFooterLinks
                        Button("소리 칩으로 고르기") {
                            withAnimation(.easeOut(duration: 0.15)) { repickSound = true }
                        }
                        .buttonStyle(TextButtonStyle(size: 12.5))
                    }
                }
            }
        }
    }

    // MARK: - Memo & Compare Folded Drawers

    private var aiMemoInputVisible: Bool {
        guard !model.isDirectEditSubpageOpen(for: mark), mark.status != "resolved" else { return false }
        let readyOrAnswered = mark.requested == nil || model.answers(to: mark) > 0
        guard readyOrAnswered else { return false }
        switch entryMode {
        case .ask:
            return !userPickedSound && !repickSound
        case .working:
            return mark.requested != nil
        case .directEdit:
            return directAIOpen
        case .compare:
            return compareAIOpen
        case .outside:
            return !repickSound
        }
    }

    private func showCards() {
        switch entryMode {
        case .compare:
            withAnimation(.easeOut(duration: 0.15)) { moreOpen = true }
        case .directEdit:
            break
        default:
            model.openDirectEditSubpage(for: mark.id)
        }
    }

    private func pickAnotherSound() {
        model.closeDirectEditSubpage()
        withAnimation(.easeOut(duration: 0.15)) { repickSound = true }
    }

    private var memoField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("메모")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                Spacer(minLength: 6)
                if compareMemoOpen {
                    Button("닫기") {
                        memoFocused = false
                        withAnimation(.easeOut(duration: 0.15)) { compareMemoOpen = false }
                    }
                    .buttonStyle(TextButtonStyle(size: 12))
                }
            }
            TextField("무엇이 거슬리나요? (비워 두어도 돼요)", text: $note, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .foregroundStyle(Color(Theme.ink))
                .lineSpacing(3)
                .lineLimit(1...5)
                .focused($memoFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.well)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(memoFocused ? Theme.ink : Theme.edge), lineWidth: 1))
        }
    }

    private func compareMoreGroup(hasFixes: Bool, resolved: Bool, isChosenMissing: Bool) -> some View {
        let showAIRow = !(resolved && !isChosenMissing)
        let aiTeaser: String = {
            if mark.requested != nil {
                let waiting = model.answers(to: mark) == 0
                if !waiting { return String(localized: "수정본 도착") }
                return model.markRequestSeenByAI(mark) ? String(localized: "AI가 읽었어요") : String(localized: "요청 대기")
            }
            return String(localized: "추가 요청")
        }()
        let activeCount = mark.chain?.filter(\.isActive).count ?? 0
        let directTeaser = activeCount > 0 ? String(localized: "\(activeCount)개 켜짐") : ""

        return EasyGroup {
            if showAIRow {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { compareAIOpen.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Text("AI에게 다시 요청")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                        Spacer(minLength: 6)
                        Text(aiTeaser)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                        Chevron()
                            .stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 9)
                            .rotationEffect(.degrees(compareAIOpen ? 90 : 0))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 42)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(compareAIOpen ? String(localized: "펼쳐짐") : String(localized: "접힘"))

                if compareAIOpen {
                    AskClaude(
                        model: model,
                        mark: mark,
                        hasFixes: hasFixes,
                        resolved: resolved,
                        note: $note,
                        memoFocused: $memoFocused,
                        flat: true,
                        primaryAction: false,
                        showCardHeader: false
                    )
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
                }

                EasyRowLine()
            }

            Button {
                withAnimation(.easeOut(duration: 0.15)) { moreOpen.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("이펙트로 직접 고치기")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer(minLength: 6)
                    if !directTeaser.isEmpty {
                        Text(directTeaser)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                    }
                    Chevron()
                        .stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: 6, height: 9)
                        .rotationEffect(.degrees(moreOpen ? 90 : 0))
                }
                .padding(.horizontal, 14)
                .frame(height: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(moreOpen ? String(localized: "펼쳐짐") : String(localized: "접힘"))

            if moreOpen {
                CardsSection(model: model, mark: mark)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            }
        }
    }

    // MARK: - Helpers

    private func sync() {
        editingID = mark.id
        note = mark.note
        let mode = Self.entryMode(model, mark)
        entryMode = mode
        moreOpen = (mode == .directEdit)
        userPickedSound = false
        repickSound = false
        workingDirectOpen = false
        directAIOpen = false
        compareAIOpen = false
        compareMemoOpen = false
        frozenTitle = nil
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
        .buttonStyle(TextButtonStyle(size: 12.5))
        .help(model.padShortLoop
              ? String(localized: "짧은 마커의 앞뒤 맥락 없이 선택한 구간만 반복해 들어요")
              : String(localized: "짧은 마커 앞뒤를 함께 들려줘서 맥락을 파악하기 쉽게 해요"))
    }
}
