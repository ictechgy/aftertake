import SwiftUI

// MARK: - Unified right panel

/// Unified right panel for the song workbench (344pt):
/// - Permanent 34pt 3-tab bar at the top (`마커 N · 곡 점검 · 완성본 · ?`).
/// - Removes redundant 44pt heading on `곡 점검` / `완성본`; shows compact 36pt back bar on auxiliary `.stems` page.
struct MarksPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let open = model.selectedMark
        let toolOpen = model.activePanePage != nil
        let isStemsPage = model.activePanePage == .stems
        VStack(spacing: 0) {
            PaneToolStrip(model: model)
            Rectangle().fill(Color(Theme.line2)).frame(height: 1)
            if !toolOpen {
                MarksHeading(model: model)
                Rectangle().fill(Color(Theme.line2)).frame(height: 1)
            } else if isStemsPage {
                StemsBackBar(model: model)
                Rectangle().fill(Color(Theme.line2)).frame(height: 1)
            }
            ZStack(alignment: .top) {
                GeometryReader { g in
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                if !model.staleChosenMarkNumbers.isEmpty {
                                    staleBanner
                                        .padding(.horizontal, 16).padding(.top, 12)
                                }
                                if !model.marks.isEmpty {
                                    MarkList(model: model, highlightedID: model.lastClosedMarkID)
                                }
                                restingCheckup
                                    .padding(.horizontal, 16)
                                    .padding(.top, model.marks.isEmpty ? 16 : 8)
                                LooseFixes(model: model)
                                    .padding(.horizontal, 16)
                                    .padding(.top, 12)
                                Spacer(minLength: 20)
                            }
                            .frame(minHeight: g.size.height, alignment: .top)
                        }
                        .onChange(of: model.selectedMarkID) { old, id in
                            if old != nil, id == nil, let target = model.lastClosedMarkID {
                                DispatchQueue.main.async {
                                    proxy.scrollTo("row-" + target, anchor: .center)
                                }
                            }
                        }
                    }
                }
                .id(model.root)
                .opacity(open == nil && !toolOpen ? 1 : 0)
                .allowsHitTesting(open == nil && !toolOpen)
                .accessibilityHidden(open != nil || toolOpen)
                .disabled(open != nil || toolOpen)

                if let m = open {
                    ScrollView {
                        MarkDetail(model: model, mark: m)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 16)
                    }
                    .id("\(model.navigationGeneration)-\(m.id)")
                    .background(Color(Theme.panel))
                    .opacity(toolOpen ? 0 : 1)
                    .allowsHitTesting(!toolOpen)
                    .accessibilityHidden(toolOpen)
                    .disabled(toolOpen)
                }

                // Render only the active tool page so scroll height matches its content and resets on tab switch.
                if let p = model.activePanePage {
                    ScrollView {
                        Group {
                            switch p {
                            case .checkup: CheckupSection(model: model)
                            case .stems: StemsSection(model: model)
                            case .master: MasterSection(model: model)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
                    .id(p)
                    .background(Color(Theme.panel))
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                SavingStoppedBar(model: model)
                DeletedBar(model: model)
                if !toolOpen, let m = model.selectedMark, !MarkDetail.hidesDecisionBar(model, m) {
                    DecisionBar(model: model, mark: m)
                }
            }
        }
        .onChange(of: model.selectedMarkID) { _, _ in
            DispatchQueue.main.async {
                guard let t = TimelineContentView.keys, let w = t.window else { return }
                if w.firstResponder === w || w.firstResponder is NSTextView { w.makeFirstResponder(t) }
            }
        }
        .background(Color(Theme.panel))
    }

    private var staleBanner: some View {
        Button {
            if let m = model.marks.first(where: { model.staleChosenMarkIDs.contains($0.id) }) {
                model.openMarkToListen(m.id)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.accentText))
                Text("마커 \(MasterSection.list(model.staleChosenMarkNumbers)) 위치 변경됨, 다시 만들기 필요")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(Theme.accentText))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 5, height: 9)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.accent).opacity(0.09)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.3), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var restingCheckup: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.checkingUp {
                EasyGroup {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("곡 점검 중…")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if let job = model.activeJobs.first(where: { $0.kind == .checkup }), job.cancellable {
                            Button("취소") { model.cancelJob(job.id) }
                                .buttonStyle(TextButtonStyle(size: 12.5))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            } else if let c = model.checkup {
                let places = model.shownFindings.filter(\.isPlace)
                let notes = model.shownFindings.filter { !$0.isPlace }
                if model.marks.isEmpty && !places.isEmpty {
                    EasyGroup {
                        RestingFindingRow(model: model, f: places[0])
                    }
                    if places.count > 1 {
                        Button { model.openTool(.checkup) } label: {
                            HStack(spacing: 6) {
                                Text("앱이 찾은 곳 \(places.count)개 모두 보기")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Color(Theme.sub))
                                Spacer(minLength: 6)
                                Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                                    .frame(width: 5, height: 9)
                            }
                            .frame(minHeight: 32)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } else if !places.isEmpty || !notes.isEmpty {
                    Button { model.showTool(.checkup) } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .strokeBorder(Color(Theme.markTone), lineWidth: 1.4)
                                .frame(width: 8, height: 8)
                            if !places.isEmpty && !notes.isEmpty {
                                Text(String(localized: "앱이 찾은 곳 \(places.count) · 참고 \(notes.count)"))
                                    .font(Theme.digits(13, weight: .semibold))
                                    .foregroundStyle(Color(Theme.ink))
                            } else if !places.isEmpty {
                                Text("앱이 찾은 곳 \(places.count)")
                                    .font(Theme.digits(13, weight: .semibold))
                                    .foregroundStyle(Color(Theme.ink))
                            } else {
                                Text(String(localized: "곡 전체 참고 \(notes.count)"))
                                    .font(Theme.digits(13, weight: .semibold))
                                    .foregroundStyle(Color(Theme.ink))
                            }
                            Spacer(minLength: 6)
                            Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                                .frame(width: 5, height: 9)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.well)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if let fid = model.focusedFindingID, let focused = places.first(where: { $0.id == fid }) {
                        EasyGroup {
                            RestingFindingRow(model: model, f: focused)
                        }
                    }
                } else if model.marks.isEmpty && notes.isEmpty && c.findings.isEmpty {
                    emptyHintCard
                } else if model.marks.isEmpty && notes.isEmpty {
                    emptyHintCard
                }
                if model.marks.isEmpty {
                    ForEach(notes) { f in
                        EasyGroup {
                            RestingSongNote(model: model, f: f)
                        }
                    }
                }
            } else if model.marks.isEmpty {
                emptyHintCard
            }
        }
    }

    /// The empty list's animation runs only while the list is what the panel shows.
    static func emptyHintAnimates(_ model: AppModel) -> Bool {
        model.activePanePage == nil && model.selectedMark == nil
    }

    private var emptyHintCard: some View {
        EasyGroup {
            VStack(alignment: .leading, spacing: 10) {
                // the list layer stays in the panel (opacity 0) under an open marker or a tool page: paused there,
                // so a hidden animation does not redraw at the display's refresh rate
                LottieView(name: "onboarding-mark", playing: Self.emptyHintAnimates(model))
                    .frame(height: 116)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.canvas)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
                Text("파형에서 거슬리는 부분을 끌어 표시하세요.")
                    .font(.system(size: Easy.body))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("곡 점검 시작") { model.runCheckup() }
                        .buttonStyle(EasyButtonStyle(kind: .plain))
                    Button("사용법") { model.replayOnboarding() }
                        .buttonStyle(EasyButtonStyle(kind: .quiet))
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Compact 36pt back bar shown only for auxiliary `.stems` settings opened from the left stage bar.
private struct StemsBackBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Button { model.closeTool() } label: {
                HStack(spacing: 5) {
                    Chevron().stroke(Color(Theme.ink), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .frame(width: 6, height: 9).rotationEffect(.degrees(180))
                    Text("돌아가기")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "돌아가기 (Esc)"))
            Spacer(minLength: 6)
            Text("스템 설정")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(height: 36)
        .background(Color(Theme.panel))
    }
}

/// Recessed pill segmented tab bar at the top of the right panel (Hybrid v3, Option A):
/// `마커 N | 곡 점검 | 완성본` + quiet `?` button.
private struct PaneToolStrip: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                markersTab
                toolButton(.checkup)
                toolButton(.master)
            }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(Theme.well)))
            Spacer(minLength: 4)
            Button { model.replayOnboarding() } label: {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color(Theme.sub))
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "사용법"))
            .accessibilityLabel(String(localized: "사용법"))
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(Color(Theme.panel))
    }

    private var markersTab: some View {
        let active = model.activePanePage == nil
        let count = model.marks.count
        let label = count > 0 ? String(localized: "마커 \(count)") : String(localized: "마커")
        return Button { model.closeTool() } label: {
            Text(label)
                .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                .foregroundStyle(Color(active ? Theme.ink : Theme.sub))
                .lineLimit(1)
                .minimumScaleFactor(0.84)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background {
                    if active {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color(Theme.segOn))
                            .shadow(color: Color(Theme.shadow), radius: 2, x: 0, y: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityLabel(count > 0 ? String(localized: "마커 \(count)개") : String(localized: "마커"))
    }

    private func toolButton(_ p: PanePage) -> some View {
        let active = model.activePanePage == p
        let s = Self.status(p, model)
        return Button { model.showTool(p) } label: {
            HStack(spacing: 4) {
                Text(p.stripTitle)
                    .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(Color(active ? Theme.ink : Theme.sub))
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
                if s.busy {
                    ProgressView().controlSize(.mini).scaleEffect(0.65).frame(width: 10, height: 10)
                } else if s.dot {
                    Circle()
                        .fill(Color(s.calls ? Theme.accentText : Theme.markTone))
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(Theme.segOn))
                        .shadow(color: Color(Theme.shadow), radius: 2, x: 0, y: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityLabel(p.title)
    }

    private static func status(_ p: PanePage, _ model: AppModel) -> (busy: Bool, dot: Bool, calls: Bool) {
        switch p {
        case .checkup:
            if model.checkingUp { return (true, false, false) }
            let n = model.shownFindings.count
            return (false, n > 0, false)
        case .stems:
            if model.splittingStems { return (true, false, false) }
            return (false, false, false)
        case .master:
            if model.masterWork != nil { return (true, false, false) }
            return (false, model.masterOutOfDate, model.masterOutOfDate)
        }
    }
}

private struct RestingFindingRow: View {
    @ObservedObject var model: AppModel
    let f: Finding

    var body: some View {
        let text = AppModel.easyText(f)
        let title = text?.title ?? f.shownTitle
        let heard = f.start.map { s in model.isHearing(s, min(f.end ?? s, s + 6)) } ?? false
        let listenBtn = Button(heard && model.isPlaying ? String(localized: "듣는 중") : String(localized: "들어 보기")) {
            model.listenFinding(f)
        }
        .buttonStyle(EasyButtonStyle())
        .fixedSize()
        .help("이 자리의 원본을 되풀이해 들려줘요")
        let fixBtn = Button(AppModel.easyFixable(f) ? String(localized: "수정본 만들기") : String(localized: "마커로 남기기")) {
            if AppModel.easyFixable(f) { model.easyAccept(f) } else { model.acceptFinding(f) }
        }
            .buttonStyle(EasyButtonStyle(kind: .primary))
            .fixedSize()
            .help(AppModel.easyFixable(f)
                  ? String(localized: "이 자리에 마커를 붙이고 수정본을 만들어 들려줘요")
                  : String(localized: "이 곳에 마커를 추가해 AI 요청이나 직접 수정으로 다듬어요"))
        let okBtn = Button("괜찮아요") { model.dismissFinding(f) }
            .buttonStyle(EasyButtonStyle(kind: .quiet))
            .fixedSize()
            .help("문제로 보지 않고 목록에서 숨겨요")

        return HStack(alignment: .top, spacing: 10) {
            Circle()
                .strokeBorder(Color(Theme.markTone), lineWidth: 1.4)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "\(Fmt.clock(f.start ?? 0))쯤 \(title)"))
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Text(text?.detail ?? f.shownDetail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                if !AppModel.easyFixable(f) {
                    Text("앱이 바로 고쳐 주지는 못하는 곳이에요.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        listenBtn
                        if AppModel.easyFixable(f) { fixBtn }
                        okBtn
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            listenBtn
                            if AppModel.easyFixable(f) { fixBtn }
                        }
                        okBtn
                    }
                }
                .padding(.top, 6)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

private struct RestingSongNote: View {
    @ObservedObject var model: AppModel
    let f: Finding

    var body: some View {
        let text = AppModel.easyText(f)
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(text?.title ?? f.shownTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Text(text?.detail ?? f.shownDetail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button("괜찮아요") { model.dismissFinding(f) }
                .buttonStyle(EasyButtonStyle(kind: .quiet))
                .padding(.top, -6).padding(.trailing, -8)
                .help("문제로 보지 않고 목록에서 숨겨요")
        }
        .padding(14)
        .accessibilityElement(children: .contain)
    }
}

enum MarksHeadingControlTag: Hashable {
    case title, toChoose, editMode, addMark, selectAll, deleteSelected, doneEditing
}

struct MarksHeadingFramesKey: PreferenceKey {
    static var defaultValue: [MarksHeadingControlTag: CGRect] = [:]
    static func reduce(value: inout [MarksHeadingControlTag: CGRect], nextValue: () -> [MarksHeadingControlTag: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private extension View {
    func marksHeadingFrame(_ tag: MarksHeadingControlTag) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: MarksHeadingFramesKey.self,
                    value: [tag: proxy.frame(in: .global)]
                )
            }
        )
    }
}

struct MarksHeading: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let n = model.markCounts
        let open = model.selectedMark
        let openIdx = open.flatMap { m in model.marks.firstIndex { $0.id == m.id } }
        HStack(spacing: 8) {
            if let page = model.activePanePage {
                let backLabel: String = {
                    if let idx = openIdx { return String(localized: "마커 \(idx + 1)") }
                    return String(localized: "마커 목록")
                }()
                Button { model.closeTool() } label: {
                    HStack(spacing: 5) {
                        Chevron().stroke(Color(Theme.ink), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 9).rotationEffect(.degrees(180))
                        Text(backLabel)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "돌아가기 (Esc)"))
                .accessibilityLabel(String(localized: "돌아가기: \(backLabel)"))
                Spacer(minLength: 6)
                Text(page.title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
            } else if let m = open, let i = openIdx {
                let inSubpage = model.isDirectEditSubpageOpen(for: m)
                Button {
                    if inSubpage {
                        model.closeDirectEditSubpage()
                    } else {
                        model.closeMark()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Chevron().stroke(Color(Theme.ink), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 9).rotationEffect(.degrees(180))
                        Text(inSubpage ? String(localized: "마커로 돌아가기") : String(localized: "마커 목록"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(inSubpage ? String(localized: "이전 화면으로 (Esc)") : String(localized: "목록으로 (Esc)"))
                .accessibilityLabel(inSubpage ? String(localized: "마커 화면으로 돌아가기") : String(localized: "마커 목록으로 돌아가기"))
                Spacer(minLength: 6)
                // Grouped 3-part navigation: [ ↑ 이전 | 2 / 3 | 다음 ↓ ] (count is plain read-only text).
                HStack(spacing: 0) {
                    HeadingNavButton(symbol: "arrow.up", title: String(localized: "이전"), enabled: i > 0) {
                        model.openAdjacentMark(-1)
                    }
                    .help(String(localized: "이전 마커 (↑)"))
                    Rectangle().fill(Color(Theme.line2)).frame(width: 1, height: 16)
                    Text(verbatim: "\(i + 1) / \(model.marks.count)")
                        .font(Theme.digits(12, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                        .padding(.horizontal, 8)
                        .lineLimit(1)
                        .fixedSize()
                    Rectangle().fill(Color(Theme.line2)).frame(width: 1, height: 16)
                    HeadingNavButton(symbol: "arrow.down", title: String(localized: "다음"), enabled: i < model.marks.count - 1) {
                        model.openAdjacentMark(1)
                    }
                    .help(String(localized: "다음 마커 (↓)"))
                }
                .frame(height: 30)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.lane)))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).strokeBorder(Color(Theme.edge), lineWidth: 1))
                .fixedSize()
            } else {
                HStack(spacing: 6) {
                    if model.isSelectingMarks && !model.marks.isEmpty {
                        let allSelected = model.selectedMarkIDsForDeletion.count == model.marks.count
                        let selectedCount = model.selectedMarkIDsForDeletion.count
                        Button(allSelected ? String(localized: "전체 해제") : String(localized: "전체 선택")) {
                            model.toggleSelectAllMarksForDeletion()
                        }
                        .buttonStyle(OutlineButtonStyle())
                        .lineLimit(1)
                        .fixedSize()
                        .marksHeadingFrame(.selectAll)
                        Spacer(minLength: 0)
                        HStack(spacing: 10) {
                            Button(role: .destructive) {
                                model.requestDeleteMarks(model.selectedMarkIDsForDeletion)
                            } label: {
                                Text(selectedCount > 0 ? String(localized: "삭제 (\(selectedCount))") : String(localized: "삭제"))
                                    .lineLimit(1)
                            }
                            .buttonStyle(DestructiveOutlineButtonStyle())
                            .disabled(selectedCount == 0)
                            .fixedSize()
                            .marksHeadingFrame(.deleteSelected)
                            .accessibilityLabel(
                                selectedCount == 1
                                    ? String(localized: "선택한 마커 1개 삭제")
                                    : selectedCount > 1
                                        ? String(localized: "선택한 마커 \(selectedCount)개 삭제")
                                        : String(localized: "선택한 마커 삭제")
                            )
                            Button("완료") { model.exitMarkSelectionMode() }
                                .buttonStyle(OutlineButtonStyle())
                                .fixedSize()
                                .marksHeadingFrame(.doneEditing)
                                .help(String(localized: "마커 편집 끝내기 (Esc)"))
                        }
                    } else {
                        HStack(spacing: 6) {
                            Text(model.marks.isEmpty ? model.title : String(localized: "마커 \(model.marks.count)"))
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color(Theme.ink))
                                .lineLimit(1)
                                .minimumScaleFactor(model.marks.isEmpty ? 1 : 0.9)
                                .truncationMode(.tail)
                                .marksHeadingFrame(.title)
                            if n.toChoose > 0 {
                                Button(String(localized: "선택 필요 \(n.toChoose)")) {
                                    model.openNextToChoose()
                                }
                                .buttonStyle(TextButtonStyle(size: 12))
                                .lineLimit(1)
                                .fixedSize()
                                .marksHeadingFrame(.toChoose)
                                .help(String(localized: "수정본을 골라야 하는 마커를 차례로 열어요"))
                            }
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 10) {
                            if !model.marks.isEmpty {
                                Button("편집") { model.enterMarkSelectionMode() }
                                    .buttonStyle(OutlineButtonStyle())
                                    .lineLimit(1)
                                    .fixedSize()
                                    .marksHeadingFrame(.editMode)
                                    .help(String(localized: "마커를 여러 개 골라 한 번에 삭제해요"))
                                    .accessibilityIdentifier("marks.selectModeButton")
                            }
                            Button { model.addMark() } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11, weight: .bold))
                                    Text("마커 추가")
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(OutlineButtonStyle())
                            .fixedSize()
                            .marksHeadingFrame(.addMark)
                            .help("재생 위치나 선택한 구간에 마커 추가 (M)")
                            .accessibilityLabel(String(localized: "마커 추가"))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }
}

private struct HeadingNavButton: View {
    let symbol: String
    let title: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if symbol == "arrow.up" {
                    Image(systemName: symbol).font(.system(size: 10.5, weight: .bold))
                }
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                if symbol == "arrow.down" {
                    Image(systemName: symbol).font(.system(size: 10.5, weight: .bold))
                }
            }
            .foregroundStyle(Color(Theme.ink))
            .padding(.horizontal, 8)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .fixedSize()
        .accessibilityLabel(title)
    }
}

private struct DestructiveOutlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.72) {
            configuration.label
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(Theme.accentText))
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .background(shape.fill(Color(Theme.accent).opacity(0.08)))
                .overlay(shape.strokeBorder(Color(Theme.accent).opacity(0.35), lineWidth: 1))
        }
    }
}
