import SwiftUI

// MARK: right panel

/// The right panel, one job at a time (2026-12-13, after the owner's "뭐가 많아서 뭐가 뭔지 모르겠다"): at rest the
/// marker list, grouped by where each marker stands, with the song's three tools (곡 점검, 스템, 완성본) as one
/// line each at the bottom; a tool's line opens it as a page; an open marker is a page too, with the list folded
/// into the heading (‹ back, "1 / 6" that opens the whole list, ∧ ∨). On 12-12 the list stayed in view over an
/// open marker and the three tools were folds under it: the panel then showed three jobs at once.
struct MarksPanel: View {
    @ObservedObject var model: AppModel
    var barHasSave = true
    @State private var page: PanePage? = MasterSection.debugOpen ? .master : nil
    /// With a marker open: the whole list let down over its page from the heading's "1 / 6".
    @State private var listShown = false

    var body: some View {
        let open = model.selectedMark
        VStack(spacing: 0) {
            MarksHeading(model: model, page: $page, listShown: $listShown)
            Rectangle().fill(Color(Theme.line2)).frame(height: 1)
            ZStack(alignment: .top) {
                // the resting panel stays under an open marker, so its scroll and folds are where they were
                GeometryReader { g in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if model.markCounts.toChoose > 0 {
                                Button { model.openNextToChoose() } label: {
                                    HStack(spacing: 8) {
                                        Text("다음 고를 곳").lineLimit(1).fixedSize()
                                        // where it goes: the marker's number and name
                                        if let next = model.nextToChoose(after: nil) {
                                            Text(verbatim: "\(model.number(of: next)) \(model.markName(next))")
                                                .fontWeight(.medium).opacity(0.72).lineLimit(1).truncationMode(.tail)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(PrimaryButtonStyle())
                                .help("수정본을 골라야 하는 마커를 차례로 열어요")
                                .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
                            }
                            MarkList(model: model)
                            LooseFixes(model: model).padding(.horizontal, 14).padding(.top, 16)
                            Spacer(minLength: 20)
                        }
                        .frame(minHeight: g.size.height, alignment: .top)
                        .opacity(page == nil ? 1 : 0)
                        .allowsHitTesting(page == nil)
                        .accessibilityHidden(page != nil)
                        .disabled(page != nil)
                    }
                    // a tool's page over the list: the three stay alive under it (a checkup or a split that runs
                    // keeps its state), only the one asked for shows
                    .overlay {
                        ScrollView {
                            ZStack(alignment: .top) {
                                ForEach(PanePage.allCases, id: \.self) { p in
                                    Group {
                                        switch p {
                                        case .checkup: CheckupSection(model: model)
                                        case .stems: StemsSection(model: model)
                                        case .master: MasterSection(model: model)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .opacity(page == p ? 1 : 0)
                                    .allowsHitTesting(page == p)
                                    .accessibilityHidden(page != p)
                                    .disabled(page != p)
                                }
                            }
                            .padding(14)
                        }
                        .background(Color(Theme.panel))
                        .opacity(page == nil ? 0 : 1)
                        .allowsHitTesting(page != nil)
                    }
                }
                .id(model.root)   // another song: its own folds, scroll and checkup state
                .opacity(open == nil ? 1 : 0)
                .allowsHitTesting(open == nil)
                .accessibilityHidden(open != nil)
                .disabled(open != nil)   // out of the Tab loop too
                if let m = open {
                    ScrollView {
                        MarkDetail(model: model, mark: m).padding(.horizontal, 14).padding(.vertical, 12)
                    }
                    .id(m.id)   // the next marker starts at the top
                    .background(Color(Theme.panel))
                    if listShown {
                        // straight to any marker without going back first; the page under it waits, dimmed
                        VStack(spacing: 0) {
                            ScrollView { MarkList(model: model) { listShown = false } }
                                .frame(height: min(MarkList.height(model), 336))
                                .background(Color(Theme.panel))
                            Rectangle().fill(Color(Theme.line2)).frame(height: 1)
                            Color.black.opacity(0.38)
                                .contentShape(Rectangle())
                                .onTapGesture { listShown = false }
                                .accessibilityHidden(true)
                        }
                        .transition(.opacity)
                    }
                }
            }
        }
        // under the list and the page, not over them: their last rows scroll out above the notices instead of
        // staying covered for as long as saving is stopped
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                SavingStoppedBar(model: model)
                DeletedBar(model: model)
                if let m = model.selectedMark {
                    // the choice stays in reach however long the page under it is (Codex 18차)
                    if MarkDetail.opensToCompare(model, m) { DecisionBar(model: model, mark: m) }
                    // the bar's own save is gone in a narrow window: without this one only ⌘S would save
                    if !barHasSave { SaveFooterBar(model: model) }
                } else {
                    if page == nil { PaneTools(model: model, page: $page) }
                    SaveFooterBar(model: model)
                }
            }
        }
        // a page that changed under a memo being typed (⌘Z bringing a marker back) leaves the keys nowhere:
        // give them back to the timeline
        .onChange(of: model.selectedMarkID) { _, _ in
            DispatchQueue.main.async {
                guard let t = TimelineContentView.keys, let w = t.window else { return }
                if w.firstResponder === w || w.firstResponder is NSTextView { w.makeFirstResponder(t) }
            }
        }
        .background(Color(Theme.panel))
        .onChange(of: model.root) { _, _ in page = nil; listShown = false }
        .onChange(of: model.selectedMarkID) { _, id in if id == nil { listShown = false } }
    }
}

/// The song's three tools, each a page of the right panel.
private enum PanePage: CaseIterable {
    case checkup, stems, master
    var title: String {
        switch self {
        case .checkup: return String(localized: "곡 점검")
        case .stems: return String(localized: "스템")
        case .master: return String(localized: "완성본")
        }
    }
}

/// 곡 점검, 스템, 완성본 as one line each under the marker list: the name, where it stands, and the way in. Only a
/// line with something to look at is in ink; the rest stay quiet.
private struct PaneTools: View {
    @ObservedObject var model: AppModel
    @Binding var page: PanePage?

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color(Theme.line2)).frame(height: 1)
            ForEach(Array(PanePage.allCases.enumerated()), id: \.element) { i, p in
                if i > 0 { Rectangle().fill(Color(Theme.line)).frame(height: 1).padding(.leading, 14) }
                let s = Self.state(p, model)
                Button { page = p } label: {
                    HStack(spacing: 8) {
                        Text(p.title).font(.system(size: 12.5, weight: s.calls ? .semibold : .regular))
                            .foregroundStyle(Color(Theme.ink)).lineLimit(1).fixedSize()
                        Spacer(minLength: 8)
                        if s.busy { ProgressView().controlSize(.mini) }
                        Text(s.text).font(Theme.digits(11.5, weight: s.calls ? .semibold : .regular))
                            .foregroundStyle(Color(s.calls ? Theme.accentText : Theme.sub)).lineLimit(1)
                        Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 8)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(p.title), \(s.text)")
                .accessibilityHint(String(localized: "열기"))
            }
        }
        .background(Color(Theme.panel))
    }

    /// Where a tool stands, in a few words. `calls`: something there waits for the user.
    static func state(_ p: PanePage, _ model: AppModel) -> (text: String, calls: Bool, busy: Bool) {
        switch p {
        case .checkup:
            if model.checkingUp { return (String(localized: "점검 중…"), false, true) }
            guard let c = model.checkup else { return (String(localized: "아직 안 함"), false, false) }
            let n = model.shownFindings.count
            if n > 0 { return (String(localized: "원곡에서 확인할 것 \(n)개"), true, false) }
            return (c.findings.isEmpty ? String(localized: "문제 없음") : String(localized: "모두 확인함"), false, false)
        case .stems:
            if model.splittingStems { return (String(localized: "나누는 중…"), false, true) }
            let n = model.stems?.present.count ?? 0
            return (n == 0 ? String(localized: "없음") : String(localized: "\(n)개"), false, false)
        case .master:
            if model.masterWork != nil { return (String(localized: "만드는 중…"), false, true) }
            if let m = model.master {
                if model.masterOutOfDate { return (String(localized: "선택이나 설정이 바뀌었어요"), true, false) }
                return ("\(Fmt.clock(m.duration)), \(MasterSection.lufs(m.loudness.after.i))", false, false)
            }
            let n = model.chosenFixes.count
            return (n == 0 ? String(localized: "선택한 수정본 없음") : String(localized: "선택한 수정본 \(n)개"), false, false)
        }
    }
}

/// At rest: "마커 목록 6" and how far along the song is ("6곳 중 2곳 끝남"). Over a tool's page or an open marker:
/// the way back to the list; with a marker open also 다음 고를 곳, "1 / 6" (the whole list in a popover, for going
/// straight to another marker) and ∧ ∨.
private struct MarksHeading: View {
    @ObservedObject var model: AppModel
    @Binding var page: PanePage?
    @Binding var listShown: Bool

    var body: some View {
        let n = model.markCounts
        let open = model.selectedMark
        let i = open.flatMap { m in model.marks.firstIndex { $0.id == m.id } }
        HStack(spacing: 6) {
            if open != nil || page != nil {
                // back to what is under this page: the list, or the tool the marker was opened from
                let under = open != nil ? (page?.title ?? String(localized: "마커 목록")) : String(localized: "마커 목록")
                Button { if open != nil { model.closeMark() } else { page = nil } } label: {
                    HStack(spacing: 6) {
                        Chevron().stroke(Color(Theme.ink), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 9).rotationEffect(.degrees(180))
                        Text(under).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(open != nil ? String(localized: "목록으로 (Esc)") : String(localized: "마커 목록으로"))
                .accessibilityLabel(String(localized: "돌아가기: \(under)"))
            } else {
                Text("마커 목록").font(.system(size: 13, weight: .bold)).foregroundStyle(Color(Theme.ink))
                if !model.marks.isEmpty {
                    Text(verbatim: "\(model.marks.count)").font(Theme.digits(12.5, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                }
            }
            Spacer(minLength: 8)
            if let open, let i {
                if model.nextToChoose(after: open.id) != nil {
                    Button("다음 고를 곳") { model.openNextToChoose() }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                        .help("수정본을 골라야 하는 다음 마커를 열어요")
                        .padding(.trailing, 4)
                }
                Button { withAnimation(.easeOut(duration: 0.12)) { listShown.toggle() } } label: {
                    HStack(spacing: 5) {
                        Text(verbatim: "\(i + 1) / \(model.marks.count)").font(Theme.digits(11.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 5, height: 7).rotationEffect(.degrees(listShown ? -90 : 90))
                    }
                    .padding(.horizontal, 7).frame(height: 22)
                    .studioWell(radius: 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("마커 목록을 펼쳐 바로 골라요")
                .accessibilityLabel(String(localized: "마커 \(i + 1) / \(model.marks.count), 목록 펼치기"))
                .accessibilityValue(listShown ? String(localized: "펼쳐짐") : String(localized: "접힘"))
                StepButton(up: true, enabled: i > 0) { model.openAdjacentMark(-1) }
                    .help("이전 마커 (↑)")
                StepButton(up: false, enabled: i < model.marks.count - 1) { model.openAdjacentMark(1) }
                    .help("다음 마커 (↓)")
            } else if page != nil {
                EmptyView()
            } else if !model.marks.isEmpty {
                Text("\(model.marks.count)곳 중 \(n.done)곳 끝남")
                    .font(Theme.digits(11.5, weight: .medium)).foregroundStyle(Color(Theme.sub))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
    }
}

/// ∧ or ∨ in the marker page's header: the previous or next marker.
private struct StepButton: View {
    let up: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Chevron().stroke(Color(Theme.ink), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                .frame(width: 6, height: 10)
                .rotationEffect(.degrees(up ? -90 : 90))
                .frame(width: 26, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(up ? String(localized: "이전 마커") : String(localized: "다음 마커"))
    }
}
