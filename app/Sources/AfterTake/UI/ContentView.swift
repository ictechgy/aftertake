import SwiftUI

/// One window: a top bar, the timeline, and on the right the marked spots.
/// Flow: listen → 짚기 → ask Claude (in the app, or by pasting a sentence) → listen at the spot → 고르기.
struct ContentView: View {
    @ObservedObject var model: AppModel
    @AppStorage("introSeen") private var introSeen = false
    @AppStorage("abHintSeen") private var abHintSeen = false
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        if let beat = model.beat {
            BeatView(model: model, beat: beat)
                .id(ObjectIdentifier(beat))
        } else {
            songBody
        }
    }

    private var songBody: some View {
        VStack(spacing: 0) {
            TopBar(model: model, clock: model.clock)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            HStack(spacing: 0) {
                TimelineRepresentable(model: model)
                    .frame(minWidth: 520, minHeight: 300)
                    .overlay(alignment: .topLeading) {
                        // over the solo / mute buttons: one click hears the whole song again
                        if model.stemListening != nil, !(model.stems?.present.isEmpty ?? true) {
                            Button("솔로·뮤트 해제") { model.hearAllStems() }
                                .buttonStyle(TextButtonStyle(size: 11))
                                .help(model.stemListening ?? "")
                                .frame(width: TimelineLayout.gutterStems - 18, alignment: .leading)
                                .padding(.leading, 10).padding(.top, 12)
                        }
                    }
                    .overlay(alignment: .bottomLeading) { Toast(text: model.status) }
                    .overlay(alignment: .topTrailing) {
                        if !introSeen, model.root != nil, model.marks.isEmpty { Intro { introSeen = true } }
                    }
                Rectangle().fill(Color(Theme.line)).frame(width: 1)
                MarksPanel(model: model)
                    .frame(width: 340)
            }
        }
        .frame(minWidth: 960, minHeight: 540)
        // the second one-time bubble (design guide 3.7): under the 원본 | 고친 소리 switch, the first time a
        // fixed version exists. Drawn over the whole window so the timeline below can't cover it.
        .overlayPreferenceValue(ABSwitchAnchor.self) { anchor in
            GeometryReader { g in
                if let anchor, !abHintSeen, AppModel.showsHints, !model.candidates.isEmpty {
                    Bubble(text: String(localized: "수정본이 생겼어요. 여기서 원본과 바꿔 들어 보세요 (` 키).")) { abHintSeen = true }
                        .fixedSize()
                        .offset(x: g[anchor].minX, y: g[anchor].maxY + 8)
                }
            }
        }
        .background(Color(Theme.bg))
        .overlay { if model.root == nil { EmptyProject(model: model) } }
        .onChange(of: model.marks.count) { _, n in if n > 0 { introSeen = true } }
        .onAppear { model.undoManager = undoManager }
    }
}

// MARK: top bar

private struct TopBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var clock: PlayClock
    @AppStorage("abHintSeen") private var abHintSeen = false

    var body: some View {
        HStack(spacing: 12) {
            Text(model.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1)
                .frame(minWidth: 40, maxWidth: 200, alignment: .leading)
                .layoutPriority(-1)

            IconButton(symbol: "backward.end.fill", help: String(localized: "처음으로 (Home)")) { model.goToStart() }
                .padding(.trailing, -6)

            Button { model.togglePlay() } label: {
                PlayGlyph(playing: model.isPlaying)
                    .fill(Color(Theme.bg))
                    .frame(width: 13, height: 13)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color(Theme.ink)))
            }
            .buttonStyle(.plain)
            .help(model.isPlaying ? String(localized: "일시정지 (Space)") : String(localized: "재생 (Space)"))
            .accessibilityLabel(model.isPlaying ? String(localized: "일시정지") : String(localized: "재생"))

            Text(Fmt.time(clock.time))
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(Color(Theme.ink))
                .frame(width: 58, alignment: .leading)

            RangeReadout(model: model)

            // what is heard right now: the original or a fixed version (` key flips, digits pick)
            HStack(spacing: 8) {
                if let c = model.codecPair, let v = model.codecVersion(slot: c) {
                    // 코덱 미리듣기: the 완성본 against one codec version (` flips them; 0 and 1–9 leave the pair)
                    Segmented(items: [(0, String(localized: "완성본")),
                                      (1, model.activeSlot == c ? model.activeLabel : AppModel.codecName(v))],
                              selection: Binding(get: { model.activeSlot == Player.masterSlot ? 0 : 1 },
                                                 set: { s in if (s == 0) != (model.activeSlot == Player.masterSlot) { model.toggleAB() } }),
                              compact: true)
                    .frame(minWidth: 110, maxWidth: 280, alignment: .leading)
                    .layoutPriority(1)
                    .help("완성본과 코덱 미리듣기 전환 (` 키). 0은 원본, 1–9는 열린 마커의 수정본으로 가요")
                } else if !model.candidates.isEmpty || model.master != nil {
                    Segmented(items: [(0, String(localized: "원본")), (1, model.fixedLabel)],
                              selection: Binding(get: { model.activeSlot == 0 ? 0 : 1 },
                                                 set: { v in if (v == 0) != (model.activeSlot == 0) { model.toggleAB() } }),
                              compact: true, keys: model.fixedKey.map { [0: "0", 1: "\($0)"] } ?? [0: "0"])
                    .frame(minWidth: 110, maxWidth: 280, alignment: .leading)
                    .layoutPriority(1)
                    .help("원본과 수정본 전환 (` 키). 숫자 키로 바로 골라 들어요: 0 원본, 1–9 열린 마커의 수정본 (마커의 비교 듣기에 번호가 있어요)")
                    .anchorPreference(key: ABSwitchAnchor.self, value: .bounds) { $0 }
                    .onChange(of: model.activeSlot) { _, _ in if !AppModel.debugRun { abHintSeen = true } }
                }
                if let band = model.bandSolo ? model.soloBand : nil {
                    Text("\(Fmt.band(band))만").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                }
            }

            Spacer(minLength: 12)

            // on a narrow window the shortcut letters and the 속도 label go first, then the zoom icons
            ViewThatFits(in: .horizontal) {
                controls(keys: true, zoom: true)
                controls(keys: false, zoom: true)
                controls(keys: false, zoom: false)
                controls(keys: false, zoom: false, speedMenu: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(Theme.bg))
    }
}

extension TopBar {
    @ViewBuilder func controls(keys: Bool, zoom: Bool, speedMenu: Bool = false) -> some View {
        HStack(spacing: 12) {
            Group {
                if speedMenu {
                    Menu {
                        ForEach(AppModel.speeds, id: \.self) { r in
                            Button(Fmt.speed(r)) { model.speed = r }
                        }
                    } label: {
                        Text(Fmt.speed(model.speed)).font(.system(size: 12, weight: .semibold).monospacedDigit())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                } else {
                    HStack(spacing: 6) {
                        if keys { Text("속도").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)) }
                        Segmented(items: AppModel.speeds.map { ($0, Fmt.speed($0)) },
                                  selection: Binding(get: { model.speed }, set: { model.speed = $0 }), compact: true)
                    }
                }
            }
            .help("음높이는 그대로 두고 느리게 재생 ([ ] 키)")
            if zoom {
                HStack(spacing: 2) {
                    IconButton(symbol: "arrow.left.and.right", help: String(localized: "곡 전체 보기 (F)")) { model.zoom(.fit) }
                    IconButton(symbol: "minus.magnifyingglass", help: String(localized: "축소 (−)")) { model.zoom(.zoomOut) }
                    IconButton(symbol: "plus.magnifyingglass", help: String(localized: "확대 (+)")) { model.zoom(.zoomIn) }
                }
            }
            Button { model.looping.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "repeat").font(.system(size: 12, weight: .semibold))
                    Text("구간 반복").lineLimit(1)
                    if keys { KeyHint(key: "L", light: model.looping) }
                }
            }
            .buttonStyle(ToggleButtonStyle(on: model.looping))
            .help(model.looping ? String(localized: "구간 반복 끄기 (L)") : String(localized: "선택한 구간이나 마커를 반복 재생 (L)"))
            .accessibilityLabel(model.looping ? String(localized: "구간 반복, 켜짐") : String(localized: "구간 반복, 꺼짐"))
            Button { model.addMark() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "mappin.and.ellipse").font(.system(size: 12, weight: .semibold))
                    Text("마커 추가").lineLimit(1)
                    if keys { KeyHint(key: "M", inverted: true) }
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .help("재생 위치나 선택한 구간에 마커 추가 (M)")
        }
        .fixedSize()
    }
}

/// The range being worked on, spelled out: "구간 0:30.00–0:32.00 · 2.00초" (or "마커 3 …").
private struct RangeReadout: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if let (n, r) = model.readoutRange {
            HStack(spacing: 6) {
                Text(n.map { String(localized: "마커 \($0)") } ?? String(localized: "구간"))
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.sub))
                Text(verbatim: r.upperBound - r.lowerBound < 0.005 ? Fmt.cs(r.lowerBound) : "\(Fmt.cs(r.lowerBound))–\(Fmt.cs(r.upperBound))")
                    .font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Color(Theme.ink))
                if r.upperBound - r.lowerBound >= 0.005 {
                    Text(Fmt.seconds(r.upperBound - r.lowerBound))
                        .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Color(Theme.sub))
                }
                if model.looping {
                    Image(systemName: "repeat").font(.system(size: 10, weight: .bold)).foregroundStyle(Color(Theme.loop))
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(Theme.panel)))
            .fixedSize()
        }
    }
}

/// A shortcut letter inside a button.
private struct KeyHint: View {
    let key: String
    var inverted = false   // on the black primary button
    var light = false      // on a coloured (on) button
    var body: some View {
        let c = light ? Color.white : Color(inverted ? Theme.bg : Theme.sub)
        Text(verbatim: key)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(c.opacity(0.85))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(c.opacity(0.55), lineWidth: 1))
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color(Theme.ink))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The one first-run hint the design guide allows (3.7): shown once, gone on any click.
private struct Intro: View {
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("듣다가 거슬리는 곳에서 마커 추가(M)를 누르세요.")
            Text("타임라인을 드래그하면 구간 마커가 돼요.")
        }
        .font(.system(size: 12.5))
        .foregroundStyle(Color(Theme.bg))
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.ink)))
        .padding(12)
        .onTapGesture(perform: dismiss)
    }
}

private struct ABSwitchAnchor: PreferenceKey {
    static var defaultValue: SwiftUI.Anchor<CGRect>? = nil
    static func reduce(value: inout SwiftUI.Anchor<CGRect>?, nextValue: () -> SwiftUI.Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// A black speech bubble shown once; any click on it closes it for good.
private struct Bubble: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(Color(Theme.bg))
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.ink)))
            .onTapGesture(perform: dismiss)
            .zIndex(10)
    }
}

/// A status line that shows for a few seconds at the bottom left of the timeline.
struct Toast: View {
    let text: String
    @State private var shown = ""

    var body: some View {
        Group {
            if !shown.isEmpty {
                Text(shown)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.bg))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.ink).opacity(0.88)))
                    .padding(12)
                    .transition(.opacity)
            }
        }
        .task(id: text) {
            withAnimation(.easeOut(duration: 0.15)) { shown = text }
            try? await Task.sleep(for: .seconds(3))
            withAnimation(.easeIn(duration: 0.3)) { shown = "" }
        }
        .allowsHitTesting(false)
    }
}

private struct EmptyProject: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("열린 곡이 없어요").font(.system(size: 20, weight: .semibold))
            Text("곡 폴더를 선택하면 사본으로 열어요. 원래 폴더는 바뀌지 않아요.")
                .font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
            HStack(spacing: 10) {
                Button("곡 가져오기") { Panels.importSong(model) }.buttonStyle(PrimaryButtonStyle())
                Button("새 비트") { Panels.newBeat(model) }.buttonStyle(OutlineButtonStyle())
                Button("프로젝트 열기") { Panels.openProject(model) }.buttonStyle(OutlineButtonStyle())
            }
            .padding(.top, 6)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(Theme.bg))
    }
}

// MARK: right panel

/// The right panel shows the list (song-level rows, then the markers) or one marker's page over it. A marker
/// never opens inside the list any more: with 20+ markers the open one lost its name and pushed the rest away
/// (2026-11-22, "마커 많아지고 수정본 많아지면 뭐가 버튼이고 뭐가 뭔지 하나도 모르겠음").
private struct MarksPanel: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let open = model.selectedMark
        ZStack(alignment: .top) {
            // the list stays under an open marker, so its scroll and folds are where they were on the way back
            MarkList(model: model)
                .id(model.root)   // another song: its own folds, scroll and checkup state
                .allowsHitTesting(open == nil)
                .accessibilityHidden(open != nil)
                .disabled(open != nil)   // out of the Tab loop too (the opaque page hides the dimming)
            if let m = open {
                MarkPage(model: model, mark: m)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    .zIndex(1)
            }
        }
        .animation(.easeOut(duration: 0.18), value: open == nil)
        .clipped()
        // under the list and the page, not over them: their last rows (and the page's footer) scroll out above the
        // notices instead of staying covered for as long as saving is stopped
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                SavingStoppedBar(model: model)
                DeletedBar(model: model)
            }
        }
        // a page that changed under a memo being typed (⌘Z bringing a marker back) leaves the keys nowhere:
        // give them back to the timeline
        .onChange(of: model.selectedMarkID) { _, _ in
            DispatchQueue.main.async {
                guard let t = TimelineContentView.keys, let w = t.window else { return }
                // the old page's memo may still be sliding out: any text field here is that one
                if w.firstResponder === w || w.firstResponder is NSTextView { w.makeFirstResponder(t) }
            }
        }
        .background(Color(Theme.panel))
    }
}

private struct MarkList: View {
    @ObservedObject var model: AppModel
    /// The marker last opened by tapping its row here: coming back to it leaves the list where it was. One opened
    /// another way (a pin, ↑/↓, M, 고를 것) is scrolled into view. Either way its row lights up for a moment.
    @State private var tapped: String?
    @State private var lastOpen: String?
    @State private var flash: String?
    @AccessibilityFocusState private var rowFocus: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        CheckupSection(model: model)
                        StemsSection(model: model)
                        MasterSection(model: model)
                    }
                    MarksHeading(model: model).padding(.top, 24).padding(.bottom, 8)
                    if model.marks.isEmpty {
                        Text("마커 추가(M)를 누르면 여기에 쌓여요. 타임라인을 드래그하면 구간 마커가 돼요.")
                            .font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Card {
                            ForEach(Array(model.marks.enumerated()), id: \.element.id) { i, m in
                                if i > 0 { RowDivider() }
                                MarkRow(model: model, mark: m, number: i + 1, flash: flash == m.id) {
                                    tapped = m.id
                                    model.selectMark(m.id)
                                }
                                .id("row-" + m.id)   // the 완성본 rows are keyed by the marker's id too
                                .accessibilityFocused($rowFocus, equals: m.id)
                            }
                        }
                    }
                    LooseFixes(model: model).padding(.top, 20)
                }
                .padding(16)
            }
            .onChange(of: model.selectedMarkID) { old, new in
                if let new { lastOpen = new; return }
                let id = lastOpen ?? old
                lastOpen = nil
                guard let id, model.marks.contains(where: { $0.id == id }) else { tapped = nil; return }
                if id != tapped { DispatchQueue.main.async { proxy.scrollTo("row-" + id, anchor: .center) } }
                tapped = nil
                flash = id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { rowFocus = id }   // after the page has gone
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    withAnimation(.easeOut(duration: 0.5)) { if flash == id { flash = nil } }
                }
            }
        }
    }
}

/// "마커 21" and how many wait on the user. 고를 것 (fixes made, none chosen yet) is a link to the next one.
private struct MarksHeading: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let n = model.markCounts
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("마커").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(Theme.ink))
            if !model.marks.isEmpty {
                Text(verbatim: "\(model.marks.count)").font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
            }
            Spacer(minLength: 8)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if n.toChoose > 0 {
                    Button(String(localized: "고를 것 \(n.toChoose)")) { model.openNextToChoose() }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                        .help("수정본을 골라야 하는 마커를 차례로 열어요")
                }
                if n.waiting > 0 {
                    Text("요청 대기 \(n.waiting)").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                }
                if n.done > 0 {
                    Text("끝남 \(n.done)").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                }
            }
            .lineLimit(1)
            .fixedSize()
        }
    }
}

private struct LooseFixes: View {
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

/// marks.json is there but does not read, so nothing is saved until it does. A notice that stays while it lasts: a
/// toast said it once, and every change after it looked saved.
private struct SavingStoppedBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            if model.marksUnreadable {
                VStack(alignment: .leading, spacing: 1) {
                    Text("marks.json을 읽지 못해 저장을 멈췄어요").font(.system(size: 12, weight: .semibold))
                    Text("파일을 고치거나 다른 곳으로 옮기면 다시 저장해요").font(.system(size: 11)).opacity(0.75)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(Color(Theme.bg))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.ink).opacity(0.92)))
                .padding(.horizontal, 12).padding(.top, 12)
                .padding(.bottom, model.deletedMark == nil ? 12 : 0)   // the delete bar below brings its own
                .accessibilityElement(children: .combine)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task { Announce.say(String(localized: "marks.json을 읽지 못해 저장을 멈췄어요")) }
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.marksUnreadable)
    }
}

/// Right after a marker is deleted: which one, and 되돌리기 (⌘Z does the same). At the bottom of the panel, where the
/// user was looking, not on the timeline like the other notices.
private struct DeletedBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            if let d = model.deletedMark {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("마커 \(d.number) 삭제됨").font(.system(size: 12, weight: .semibold))
                        Text(d.title).font(.system(size: 11)).opacity(0.75).lineLimit(1)
                    }
                    .foregroundStyle(Color(Theme.bg))
                    Spacer(minLength: 8)
                    Button { model.undoDelete() } label: {
                        Text("되돌리기").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(Theme.bg))
                            .underline(true, color: Color(Theme.bg).opacity(0.5))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // once AI marks came in after the delete, ⌘Z takes them back first: no ⌘Z promise then
                    .help(d.commandZ ? String(localized: "⌘Z로도 되돌려요") : "")
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.ink).opacity(0.92)))
                .padding(12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: d.token) {
                    Announce.say(String(localized: "마커 \(d.number) 삭제됨. ⌘Z로 되돌려요"))
                    try? await Task.sleep(for: .seconds(8))
                    model.dismissDeleted(d.token)
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.deletedMark?.token)
    }
}

/// One marker: a fixed header (back, ∧ ∨, its name and status) and its blocks below.
private struct MarkPage: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        let i = model.marks.firstIndex { $0.id == mark.id } ?? 0
        VStack(spacing: 0) {
            header(i)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            ScrollView {
                MarkDetail(model: model, mark: mark).padding(16)
            }
            .id(mark.id)   // the next marker starts at the top
        }
        .background(Color(Theme.panel))
        .onAppear { titleFocused = true }
        .onChange(of: mark.id) { _, _ in titleFocused = true }
    }

    private func header(_ i: Int) -> some View {
        let memo = AppModel.memoTitle(mark)
        let state = model.state(of: mark)
        let done = model.isFinished(mark)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 2) {
                Button { model.closeMark() } label: {
                    HStack(spacing: 5) {
                        Chevron().stroke(Color(Theme.ink), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 9)
                            .rotationEffect(.degrees(180))
                        Text("마커 목록").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color(Theme.ink))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("목록으로 (Esc)")
                Spacer(minLength: 8)
                if model.nextToChoose(after: mark.id) != nil {
                    Button("다음 고를 곳") { model.openNextToChoose() }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                        .help("수정본을 골라야 하는 다음 마커를 열어요")
                        .padding(.trailing, 8)
                }
                StepButton(up: true, enabled: i > 0) { model.openAdjacentMark(-1) }
                    .help("이전 마커 (↑)")
                StepButton(up: false, enabled: i < model.marks.count - 1) { model.openAdjacentMark(1) }
                    .help("다음 마커 (↓)")
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                NumberPin(number: i + 1, done: done, color: Theme.kind(mark.kind))
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                Text(model.markName(mark)).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityFocused($titleFocused)
                    .accessibilityLabel(String(localized: "마커 \(i + 1), \(model.markName(mark))"))
                Spacer(minLength: 6)
                if let st = MarkRow.status(state, inList: false) { StatusText(st.0, st.1) }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(mark.kind.label).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color(Theme.kind(mark.kind)))
                    .fixedSize()
                if mark.source == "ai" { AITag(size: 11.5) }
                if memo != nil {
                    Text(model.describe(mark)).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                }
                Text(verbatim: MarkRow.range(mark)).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Color(Theme.sub))
                    .lineLimit(1).fixedSize()
                    .help("눈금자의 마커 핀 가장자리를 드래그하거나 ← →(0.01초), ⇧← →(0.001초)로 옮겨요")
            }
            .padding(.leading, 30)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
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

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.bg)))
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct RowDivider: View {
    var body: some View { Rectangle().fill(Color(Theme.line)).frame(height: 1).padding(.leading, 14) }
}

private struct NumberPin: View {
    let number: Int
    let done: Bool
    var color: NSColor = Theme.accent
    var body: some View {
        Text("\(number)")
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(Circle().fill(Color(done ? Theme.sub : color)))
    }
}

/// "AI" in grey on a marker an AI added (add_marks): a word, not a button.
private struct AITag: View {
    let size: CGFloat
    var body: some View {
        Text(verbatim: "AI").font(.system(size: size, weight: .medium)).foregroundStyle(Color(Theme.sub))
            .lineLimit(1).fixedSize()
            .help("AI가 추가한 마커예요")
    }
}

private struct MarkRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let number: Int
    var flash = false
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        let state = model.state(of: mark)
        let done = model.isFinished(mark)   // a choice whose fix was removed waits again
        let memo = AppModel.memoTitle(mark)
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                NumberPin(number: number, done: done, color: Theme.kind(mark.kind))
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                VStack(alignment: .leading, spacing: 3) {
                    // line 1 ends with the status and ›; line 2 runs under them, to the row's edge
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        // the user's own words tell markers apart better than the nearest lyric (8 of 9 said 「방은」 중간)
                        Text(memo ?? model.describe(mark)).font(.system(size: 13))
                            .foregroundStyle(Color(done ? Theme.sub : Theme.ink))
                            .lineLimit(1).truncationMode(.tail)
                        if done {   // one line once finished, but with its time: two markers can share a name
                            Text(verbatim: Fmt.cs(mark.start)).font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(Color(Theme.sub)).lineLimit(1).fixedSize()
                        }
                        Spacer(minLength: 6)
                        if let st = Self.status(state, inList: true) { StatusText(st.0, st.1) }
                        Chevron().stroke(Color(Theme.sub).opacity(0.8), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 9)
                    }
                    if !done { details(memo: memo) }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, done ? 7 : 8)
            .background(Color(Theme.ink).opacity(flash ? 0.09 : hover ? 0.04 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(String(localized: "마커 \(number), \(mark.kind.label), \(memo ?? model.describe(mark)), \(Fmt.cs(mark.start))")
                            + (mark.source == "ai" ? ", AI" : ""))
        .accessibilityValue(Self.label(state))
        .accessibilityHint(String(localized: "열기"))
    }

    /// Line 2: the start time (a column to scan), the kind word, then the place when the memo is the name, or the
    /// band when there is no memo (it tells apart markers on the same word).
    private func details(memo: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: Fmt.cs(mark.start)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.sub))
                .lineLimit(1).fixedSize()
            Text(mark.kind.label).font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(Theme.kind(mark.kind)))
                .lineLimit(1).fixedSize()
            if mark.source == "ai" { AITag(size: 11) }
            if memo != nil {
                Text(model.describe(mark)).font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
            } else if let b = mark.band {
                Text(Fmt.band(b)).font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
            }
        }
    }

    static func range(_ m: Mark) -> String {
        m.isPoint ? Fmt.cs(m.start) : "\(Fmt.cs(m.start))–\(Fmt.cs(m.end)) · \(Fmt.seconds(m.end - m.start))"
    }

    /// What a marker waits for, plainly (no box). Nothing for a new one, so the markers whose fixes wait on the
    /// user (수정본 N개) stand out. In the list a finished one is a grey check; green is for the page.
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

/// The marker page's blocks. A marker opened with fixes to compare starts with 비교 듣기 and folds 수정본 더
/// 만들기; a new one starts with 정보 (the memo becomes its name) and 새 수정본. The order is set when the page
/// opens, so a fix made here (직접 수정) appears in place instead of moving the block being worked on.
private struct MarkDetail: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var note = ""
    @State private var editingID = ""
    @State private var listenFirst = false
    @State private var moreOpen = false
    @FocusState private var memoFocused: Bool

    enum FixWay: Hashable { case ai, cards }
    @State private var way: FixWay = .ai

    init(model: AppModel, mark: Mark) {
        _model = ObservedObject(wrappedValue: model)
        self.mark = mark
        // the first frame already in its order, with the memo (on appear it drew the new-marker order first)
        _note = State(initialValue: mark.note)
        _editingID = State(initialValue: mark.id)
        _way = State(initialValue: mark.chain != nil || model.cardCandidate(for: mark.id) != nil ? .cards : .ai)
        _listenFirst = State(initialValue: Self.opensToCompare(model, mark))
    }

    /// A marker with fixes (or put-away ones) or a choice opens on 비교 듣기.
    static func opensToCompare(_ model: AppModel, _ mark: Mark) -> Bool {
        !model.shownCandidates(for: mark.id).isEmpty || mark.status == "resolved" || !model.archivedCandidates(for: mark.id).isEmpty
    }

    var body: some View {
        let fixes = model.shownCandidates(for: mark.id)
        let shelved = model.archivedCandidates(for: mark.id)
        let resolved = mark.status == "resolved"
        let compare = !fixes.isEmpty || resolved || !shelved.isEmpty
        VStack(alignment: .leading, spacing: 20) {
            if listenFirst {
                if compare { compareBlock(fixes, shelved, resolved: resolved) }
                makeBlock(foldable: true, hasFixes: !fixes.isEmpty, resolved: resolved)
                infoBlock
            } else {
                infoBlock
                if compare { compareBlock(fixes, shelved, resolved: resolved) }
                makeBlock(foldable: false, hasFixes: !fixes.isEmpty, resolved: resolved)
            }
            SimilarSection(model: model, mark: mark).id(mark.id)
            footer(keepOriginal: !compare)
        }
        .onChange(of: mark.id) { _, _ in sync() }
        .onChange(of: Self.opensToCompare(model, mark)) { _, c in if !c { listenFirst = false } }
        .onChange(of: mark.chain) { _, chain in if chain != nil { way = .cards } }
        .onChange(of: model.cardsOpened) { _, _ in way = .cards; moreOpen = true }
    }

    /// 비교 듣기: the original and each fix. A row plays; the row being heard offers 이걸로 선택 (원본 유지 on the
    /// original), so one button at a time says what choosing is.
    private func compareBlock(_ fixes: [Candidate], _ shelved: [Candidate], resolved: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SectionTitle("비교 듣기")
                Spacer(minLength: 6)
                if resolved {
                    // here too, so a choice whose sound was removed can still be undone
                    Button("선택 취소") { model.reopen(mark.id) }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                        .help("선택을 지우고 다시 골라요")
                }
            }
            Card {
                ListenRow(model: model, members: [], markID: mark.id, chosenID: mark.chosen_candidate_id,
                          choose: { model.choose($0, for: mark.id) })
                ForEach(AppModel.listenItems(fixes)) { item in
                    RowDivider()
                    ListenRow(model: model, members: item.members, markID: mark.id, chosenID: mark.chosen_candidate_id,
                              choose: { model.choose($0, for: mark.id) })
                }
                if !shelved.isEmpty {
                    RowDivider()
                    ShelfRows(model: model, shelved: shelved, markID: mark.id)
                }
            }
        }
    }

    /// 새 수정본: ask an AI, or make one with the effect cards. Folded as 수정본 더 만들기 on a page opened to compare.
    private func makeBlock(foldable: Bool, hasFixes: Bool, resolved: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if foldable {
                DisclosureHeader(title: String(localized: "수정본 더 만들기"), open: moreOpen) {
                    withAnimation(.easeOut(duration: 0.15)) { moreOpen.toggle() }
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

    /// 정보: the kind, the note and band, and the memo (the marker's name in the list, and part of the request).
    private var infoBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("정보")
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledRow("유형") {
                        Segmented(items: MarkKind.allCases.map { ($0, $0.label) },
                                  selection: Binding(get: { mark.kind }, set: { model.setKind(mark.id, $0) }), compact: true)
                    }
                    if let p = mark.pitch, let part = mark.pitch_part {
                        LabeledRow("음") {
                            HStack(spacing: 10) {
                                Text(verbatim: "\(model.melody?.track(part)?.shown ?? Names.part(part, fallback: part)) \(MelodyTrack.name(p))")
                                    .font(.system(size: 13)).foregroundStyle(Color(Theme.ink))
                                if model.notePart != part, model.melody?.track(part) != nil {
                                    Button("음표 보기") { model.toggleNotes(part) }
                                        .buttonStyle(TextButtonStyle(size: 11.5))
                                }
                            }
                        }
                    }
                    if let band = mark.band {
                        LabeledRow("대역") {
                            HStack(spacing: 10) {
                                Text(Fmt.band(band)).font(.system(size: 13)).foregroundStyle(Color(Theme.ink))
                                let solo = model.bandSolo && model.soloBand == band
                                Button(solo ? String(localized: "전체 듣기") : String(localized: "이 대역만 듣기")) { model.toggleBandSolo() }
                                    .buttonStyle(TextButtonStyle(size: 11.5))
                                    .help(solo ? String(localized: "전체 대역으로 돌아가기 (B)") : String(localized: "이 주파수 대역만 남겨서 듣기. 수정본에도 똑같이 적용돼요 (B)"))
                                Button("대역 지우기", role: .destructive) { model.clearBand(mark.id) }
                                    .buttonStyle(TextButtonStyle(size: 11.5))
                                    .help("대역 없이 이 구간 전체를 대상으로 해요. 지운 대역은 다시 넣을 수 없어요")
                            }
                        }
                    }
                    memoField
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var memoField: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("메모").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
            TextField("무엇이 거슬리는지 (마커 이름이 되고, AI 요청에도 들어가요)", text: $note, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1...5)
                .focused($memoFocused)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(Theme.panel)))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .stroke(memoFocused ? Color(Theme.ink).opacity(0.5) : Color(Theme.line), lineWidth: 1))
                .onChange(of: note) { _, _ in commitNote() }   // Esc ends typing: AppDelegate.escapeLeavesText
        }
    }

    private func footer(keepOriginal: Bool) -> some View {
        VStack(spacing: 12) {
            Hairline()
            HStack {
                if keepOriginal {
                    Button("원본 유지") { model.choose(nil, for: mark.id) }
                        .buttonStyle(OutlineButtonStyle())
                        .help("수정하지 않고 이대로 둬요. 마커는 끝난 것으로 표시돼요")
                }
                Spacer()
                Button("마커 삭제", role: .destructive) {
                    memoFocused = false
                    model.deleteMark(mark.id)
                }
                .buttonStyle(TextButtonStyle(size: 11.5))
                .help("이 마커 삭제 (Delete). ⌘Z로 되돌려요")
            }
        }
    }

    private func sync() {
        editingID = mark.id; note = mark.note
        way = mark.chain != nil || model.cardCandidate(for: mark.id) != nil ? .cards : .ai
        listenFirst = Self.opensToCompare(model, mark)
        moreOpen = false
    }

    private func commitNote() {
        guard editingID == mark.id, note != mark.note else { return }
        let n = note
        model.updateMark(mark.id) { $0.note = n }
    }
}

/// 직접 고치기: the processing cards, in their fixed order. A switch or a released slider makes the
/// "이펙트 수정본" again (it replaces the previous one and keeps its number).
private struct CardsSection: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var dragging: [String: Double] = [:]   // slider values while held

    var body: some View {
        let cards = model.cards(for: mark)
        let rendering = model.renderingMarkID == mark.id
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("켠 이펙트로 이 구간을 수정해 바로 들어 봐요.").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                Spacer()
                if rendering {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("만드는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                } else {
                    // both can show: cards copied by 모두 마커 추가 (or opened from a draft) are not made yet
                    HStack(spacing: 10) {
                        if mark.chain != nil {
                            Button("기본값") { model.resetCards(mark.id) }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                                .help("이 마커의 유형과 강도에 맞는 기본 이펙트로 되돌려요")
                        }
                        if model.cardCandidate(for: mark.id) == nil, cards.contains(where: { $0.on }) {
                            Button("수정본 만들기") { model.scheduleRender(mark.id) }
                                .buttonStyle(OutlineButtonStyle())
                                .help("켜진 이펙트로 수정본을 만들어 비교 듣기에 넣어요")
                        }
                    }
                    .fixedSize()
                }
            }
            let parts = model.fixableStems
            if !parts.isEmpty {
                let target = Binding(get: { mark.stem ?? "" }, set: { model.setMarkStem(mark.id, $0.isEmpty ? nil : $0) })
                let items = [("", String(localized: "곡 전체"))] + parts.map { ($0.part, $0.shown) }
                // with many stems the switch would run past the panel: a menu then
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text("수정 대상").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        Segmented(items: items, selection: target, compact: true).fixedSize()
                    }
                    HStack(spacing: 8) {
                        Text("수정 대상").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        Picker("", selection: target) {
                            ForEach(items, id: \.0) { Text($0.1).tag($0.0) }
                        }
                        .labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
                    }
                }
                .help("스템을 고르면 그 스템에서만 수정해요. 예: 보컬의 ㅅ만 줄이고 하이햇은 그대로")
                if let fit = model.cardCandidate(for: mark.id)?.stem, fit.part == mark.stem, let why = fit.shownWhy {
                    Text(why).font(.system(size: 11)).foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HarmonicsRow(model: model, mark: mark)
            if mark.kind != .noise {
                Text("멜로디·박자·엔딩 문제는 이펙트로 고치기 어려워요. AI에게 맡겨 보세요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(Array(cards.enumerated()), id: \.element.id) { i, c in
                    if i > 0 { RowDivider() }
                    if let kind = CardKind(rawValue: c.kind) { row(kind, c) }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(Theme.line), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            if let c = model.cardCandidate(for: mark.id), let k = model.key(of: c) {
                Text("이펙트 수정본은 위의 비교 듣기에 있어요 (\(k) 키). 설정을 바꾸면 바로 다시 만들어요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if mark.band == nil, mark.kind == .noise {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("스펙트로그램에 네모를 그려 대역 마커를 만들면 그 대역만 수정해요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.showSpectrum {
                        Button("스펙트로그램 켜기") { model.showSpectrum = true }
                            .buttonStyle(TextButtonStyle(size: 11))
                            .help("주파수별로 소리를 보여 줘요. 그 위에서 네모를 드래그해 대역 마커를 만들어요 (⌘2)")
                    }
                }
            }
        }
    }

    private func row(_ kind: CardKind, _ c: ChainCard) -> some View {
        let value = dragging[c.kind] ?? c.amount
        // on one instrument only some cards work; the others wait, untouched, for 곡 전체
        let wholeOnly = mark.stem != nil && !AppModel.stemCards.contains(kind)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(get: { c.on }, set: { model.setCard(mark.id, kind, on: $0) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                Text(kind.label).font(.system(size: 12.5, weight: c.on && !wholeOnly ? .semibold : .regular))
                    .foregroundStyle(Color(c.on && !wholeOnly ? Theme.ink : Theme.sub))
                Text(wholeOnly ? String(localized: "곡 전체에서만 사용") : kind.hint(band: mark.band != nil))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .disabled(wholeOnly)
            if c.on && !wholeOnly {
                HStack(spacing: 8) {
                    Text("강도").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    Slider(value: Binding(get: { value }, set: { dragging[c.kind] = $0 }), in: 0...1) { editing in
                        if !editing, let v = dragging[c.kind] {
                            dragging[c.kind] = nil
                            model.setCard(mark.id, kind, amount: v)
                        }
                    }
                    .controlSize(.small)
                    .tint(Color(Theme.ink))
                    Text("\(Int((value * 100).rounded()))").font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Color(Theme.sub)).frame(width: 24, alignment: .trailing)
                }
                .padding(.leading, 40)
                if kind == .attenuate {
                    AttenuateReference(model: model, mark: mark, card: c).padding(.leading, 40)
                }
                if kind == .tonal, mark.band == nil, let left = model.cardCandidate(for: mark.id)?.tones?.left.first {
                    let hz = String(Int(left.hz.rounded()))            // no digit grouping: "5215", not "5,215"
                    Text(left.why == "partial"
                         ? String(localized: "\(hz)Hz는 노래 배음일 수 있어 남겼어요. 그 높이에 네모를 그려 새 마커를 만들고 고정음 제거를 켜면 깎아요.")
                         : String(localized: "\(hz)Hz는 노래 배음인지 알 수 없어 남겼어요. 그 높이에 네모를 그려 새 마커를 만들고 고정음 제거를 켜면 깎아요."))
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 40)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(c.on ? String(localized: "\(kind.label), 켜짐") : String(localized: "\(kind.label), 꺼짐"))
    }
}

/// 배음 제한: keep every effect (but 클릭 제거 and 고정음 제거, which are held to their spot already) on the note's
/// partials or between them. 배음만 needs the pitch (a picked note or the vocal's measured pitch).
private struct HarmonicsRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark

    var body: some View {
        let partials = model.partialsAvailable(mark)
        var items = [("", String(localized: "없음"))]
        if partials || mark.harmonics == "partials" { items.append(("partials", String(localized: "배음만"))) }
        items.append(("gaps", String(localized: "배음 사이")))
        let mode = Binding(get: { mark.harmonics ?? "" }, set: { model.setHarmonics(mark.id, $0.isEmpty ? nil : $0) })
        return HStack(spacing: 8) {
            Text("배음 제한").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            Segmented(items: items, selection: mode, compact: true).fixedSize()
        }
        .help(partials
              ? String(localized: "배음만: 그 음의 배음만 고쳐요. 배음 사이: 배음은 두고 그 사이의 숨·잡음만 고쳐요. 클릭·고정음 제거는 그대로예요")
              : String(localized: "배음 사이: 배음은 두고 그 사이의 숨·잡음만 고쳐요 (음표가 없으면 약한 바닥 소리만). 배음만은 음표에서 고른 음이나 보컬 음표가 있을 때 써요"))
    }
}

/// 기준만큼 줄이기의 기준: 앞뒤 (needs a band) or 다른 반복, with the repetitions to listen to and pick.
private struct AttenuateReference: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let card: ChainCard

    var body: some View {
        let ref = card.ref ?? "near"
        VStack(alignment: .leading, spacing: 5) {
            let picker = Segmented(items: [("near", String(localized: "앞뒤")), ("repeat", String(localized: "다른 반복"))],
                                   selection: Binding(get: { ref }, set: { model.setCardReference(mark.id, $0) }), compact: true)
            // a long label (English) goes above the switch instead of being squeezed beside it
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("기준").font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).fixedSize()
                    picker.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("기준").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    picker.fixedSize()
                }
            }
            .help("앞뒤: 마커 바로 앞뒤의 소리와 견줘요 (대역이 있어야 해요). 다른 반복: 같은 가사를 다시 부르는 곳과 견줘요")
            if ref == "near" {
                if mark.band == nil {
                    Text("앞뒤 기준은 대역이 있어야 해요. 스펙트로그램에 네모를 그려 대역 마커를 새로 만들거나 다른 반복을 기준으로 삼아요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if model.searchingDonorsMarkID == mark.id {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("다른 반복 찾는 중…").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                }
            } else if let search = model.donorSearch(for: mark) {
                if search.donors.isEmpty {
                    Text("같은 가사를 다시 부르는 곳이 없어요. 앞뒤 기준을 써 주세요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    let current = model.donorOffset(for: mark)
                    VStack(spacing: 0) {
                        ForEach(Array(search.donors.enumerated()), id: \.element.id) { i, d in
                            if i > 0 { RowDivider() }
                            DonorRow(model: model, mark: mark, d: d,
                                     current: current.map { abs($0 - d.offset) < 0.06 } ?? false)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(Theme.line), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    if card.offset == nil {
                        // the engine picks only an unflagged repetition that lines up well (donors.pick); the list
                        // is sorted that way, so it holds the pick if there is one (an older candidate's auto pick may
                        // be from before the mark moved, Codex)
                        let auto = search.donors.contains { !$0.isFlagged && ($0.score ?? 0) >= Donor.minAutoScore }
                        Text(auto ? String(localized: "처음엔 가장 잘 맞는 곳을 저절로 써요. 들어 보고 바꿀 수 있어요.")
                                  : String(localized: "저절로 쓸 만한 곳이 없어요. 들어 보고 하나를 골라 주세요."))
                            .font(.system(size: 11)).foregroundStyle(Color(auto ? Theme.sub : Theme.accentText))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Button("다른 반복 찾기") { model.findDonors(mark.id) }
                    .buttonStyle(TextButtonStyle(size: 11))
                    .disabled(model.searchingDonorsMarkID != nil)
                    .help("마커를 옮겼거나 대역을 바꿨으면 다시 찾아요")
            }
        }
    }
}

private struct DonorRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let d: Donor
    let current: Bool

    var body: some View {
        let heard = model.isHearing(d.start, d.end)
        HStack(spacing: 8) {
            PlayGlyph(playing: false)
                .fill(Color(heard ? Theme.ink : Theme.sub))
                .frame(width: 8, height: 8)
                .frame(width: 10, height: 15)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.donorLabel(d)).font(.system(size: 12, weight: heard || current ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).lineLimit(1)
                if let note = note {
                    Text(note).font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if current {
                Text("지금 기준").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(Theme.ink))
            } else {
                Button("기준으로") { model.useDonor(mark.id, d) }
                    .buttonStyle(TextButtonStyle(size: 11))
                    .help("이 반복과 견줘서 튀는 만큼만 줄여요")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { model.listenAt(d.start, d.end) }
        .help("클릭하면 이 반복을 원본에서 반복 재생")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.donorLabel(d))
    }

    private var note: String? {
        let flags = d.flags ?? []
        if flags.contains("key") { return String(localized: "조가 다를 수 있어요") }
        if flags.contains("level") { return String(localized: "편곡이 달라 보여요") }
        if flags.contains("timing") { return String(localized: "박자가 조금 어긋나요") }
        if flags.contains("same") { return String(localized: "같은 소리가 있을 수 있어요") }
        return nil
    }
}

/// 스템: the song split into instruments (Suno's stems, brought in by an AI). Solo / mute / notes live in the
/// timeline's gutter (notes / solo / mute icons); this section explains them, or offers the split when there are none.
private struct StemsSection: View {
    @ObservedObject var model: AppModel
    @State private var opened: Bool?

    var body: some View {
        let parts = model.stems?.present ?? []
        let open = opened ?? false
        VStack(alignment: .leading, spacing: 8) {
            DisclosureHeader(title: String(localized: "스템"), open: open) { opened = !open } summary: {
                Text(parts.isEmpty ? String(localized: "없음") : String(localized: "\(parts.count)개"))
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            }
            if open {
                if parts.isEmpty {
                    Text("곡을 보컬·반주나 악기별로 나눠 따로 듣고, 한 악기에서만 수정할 수 있어요. 나누기는 Suno에서 하므로 AI에 요청해야 하고 크레딧이 들어요.")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("보컬·반주 (10크레딧)") { model.copyStemsRequest(mode: "two") }
                            .buttonStyle(OutlineButtonStyle())
                            .help("AI에 보낼 요청문을 복사해요. AI가 크레딧을 쓰기 전에 다시 확인해요")
                        Button("12트랙 (50크레딧)") { model.copyStemsRequest(mode: "twelve") }
                            .buttonStyle(OutlineButtonStyle())
                            .help("보컬, 코러스, 드럼, 베이스, 기타, 건반 등 12트랙으로 나누는 요청문을 복사해요")
                    }
                    Text("누르면 AI에 보낼 요청문이 복사돼요. 크레딧은 AI가 다시 물어본 뒤에 써요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("타임라인 왼쪽, 스템마다 있는 버튼")
                            .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.ink))
                        Legend(symbol: "headphones", text: String(localized: "솔로: 이 스템만 듣기 (여러 개 켜면 켠 것끼리)"))
                        Legend(symbol: "speaker.slash.fill", text: String(localized: "뮤트: 이 스템 소리 끄기"))
                        Legend(symbol: "music.note", text: String(localized: "음표: 이 스템의 음을 피아노 롤로 보기"))
                        Text("Suno가 새로 만든 스템이라 원곡과 똑같지는 않아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들어요. 흐린 이름은 듣기 전용이에요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        if let t = model.noteTrack {
                            Text(t.source == "suno"
                                 ? String(localized: "\(t.shown) 음표: Suno가 MIDI로 옮긴 것이라 실제 소리보다 조금 이르거나 늦을 수 있어요. 클릭하면 선택, 더블클릭하면 마커 추가.")
                                 : String(localized: "\(t.shown) 음표: 소리에서 잰 음높이예요. 가는 선은 실제로 부른 음높이. 클릭하면 선택, 더블클릭하면 마커 추가."))
                                .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }
}

/// 완성본: the fixed versions chosen on the markers put together into one song (by the engine), then the
/// song-wide pass and loudness. Listen to it like a fixed version, then export a folder for release.
private struct MasterSection: View {
    @ObservedObject var model: AppModel
    @State private var opened: Bool?

    var body: some View {
        let chosen = model.chosenFixes
        let stale = model.masterOutOfDate
        // folded until opened (a screenshot run can open it with AFTERTAKE_MASTER=1)
        let open = opened ?? Self.debugOpen
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                DisclosureHeader(title: String(localized: "완성본"), open: open) { opened = !open } summary: {
                    // out of date is a next step, not a problem: ink with a dot, not red
                    if stale {
                        StatusText(self.summary(chosen.count, stale), .needsYou, fixed: false)
                    } else {
                        Text(self.summary(chosen.count, stale)).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                    }
                }
                Spacer()
                if model.masterWork != nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(model.masterWork == .exporting ? "내보내는 중…" : model.masterWork == .codec ? "코덱 미리듣기 만드는 중…" : "만드는 중…")
                            .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                }
            }
            if open { details(chosen, stale) }
        }
    }

    static let debugOpen = AppModel.debugRun && ProcessInfo.processInfo.environment["AFTERTAKE_MASTER"] == "1"

    private func summary(_ n: Int, _ stale: Bool) -> String {
        if let m = model.master {
            if stale { return String(localized: "선택이나 설정이 바뀌었어요") }
            return "\(Fmt.clock(m.duration)) · \(Self.lufs(m.loudness.after.i))"
        }
        return n == 0 ? String(localized: "선택한 수정본 없음") : String(localized: "선택한 수정본 \(n)개")
    }

    static func lufs(_ v: Double?) -> String { v.map { String(format: "%.1f LUFS", $0) } ?? "– LUFS" }
    static func tp(_ v: Double?) -> String { v.map { String(format: "%.1f dBTP", $0) } ?? "– dBTP" }

    @ViewBuilder private func details(_ chosen: [(number: Int, mark: Mark, candidate: Candidate?)], _ stale: Bool) -> some View {
        Text("마커마다 선택한 수정본을 한 곡으로 합친 뒤, 아래의 곡 전체 처리와 음량을 적용해요.")
            .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            .fixedSize(horizontal: false, vertical: true)
        if chosen.isEmpty {
            Text("선택한 수정본이 없어요. 원본에 곡 전체 처리와 음량만 적용해요.")
                .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Card {
                ForEach(Array(chosen.enumerated()), id: \.element.mark.id) { i, f in
                    if i > 0 { RowDivider() }
                    HStack(alignment: .top, spacing: 10) {
                        NumberPin(number: f.number, done: false, color: Theme.kind(f.mark.kind))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.describe(f.mark)).font(.system(size: 12.5)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                            Text(f.candidate.map { model.title(of: $0) } ?? String(localized: "삭제된 수정본"))
                                .font(.system(size: 11)).foregroundStyle(Color(f.candidate == nil ? Theme.accentText : Theme.sub))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Chevron().stroke(Color(Theme.sub).opacity(0.8), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 9)
                            .frame(height: 16)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .rowState(heard: false)
                    .contentShape(Rectangle())
                    .onTapGesture { model.selectMark(f.mark.id) }
                    .help("클릭하면 이 마커를 열어요")
                }
            }
        }
        let notes = notes(stale)
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(notes, id: \.self) { t in
                    Text(t).font(.system(size: 11)).foregroundStyle(Color(Theme.ink))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }

        VStack(alignment: .leading, spacing: 2) {
            Text("곡 전체 처리").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
            switchRow(String(localized: "노이즈 줄이기"), String(localized: "afftdn 18dB · 수정한 곳에도 한 번 더 걸려요"),
                      on: model.masterSettings.denoise) { v in model.setMaster { $0.denoise = v } }
            switchRow(String(localized: "고역 부드럽게"), String(localized: "7.5kHz 위 −4.5dB"),
                      on: model.masterSettings.soften) { v in model.setMaster { $0.soften = v } }
            Text("음량").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink)).padding(.top, 4)
            switchRow(String(format: String(localized: "%@로 맞추기"), Self.lufs(model.masterSettings.target)),
                      String(format: String(localized: "최대 %@ · 리미터 없이 크기만 바꿔요"), Self.tp(model.masterSettings.ceiling)),
                      on: model.masterSettings.loudness) { v in model.setMaster { $0.loudness = v } }
        }

        HStack(spacing: 10) {
            let make = Button(model.master == nil ? String(localized: "완성본 만들기") : String(localized: "다시 만들기")) { model.buildMaster() }
            Group {
                if model.master == nil || stale { make.buttonStyle(PrimaryButtonStyle()) } else { make.buttonStyle(OutlineButtonStyle()) }
            }
            .disabled(model.masterWork != nil)
            .help("선택한 수정본을 합치고 곡 전체 처리와 음량을 적용해 한 곡으로 만들어요. 원본과 수정본은 그대로예요")
            Button("내보내기…") { Panels.exportMaster(model) }
                .buttonStyle(OutlineButtonStyle())
                .disabled(model.masterWork != nil)
                .help("고른 폴더 안에 새 폴더(곡 이름-날짜)를 만들어 WAV(24비트), 가사(TXT, LRC, TTML), 만든 과정을 넣어요")
        }

        if let m = model.master {
            let heard = model.activeSlot == Player.masterSlot
            Card {
                HStack(spacing: 10) {
                    PlayGlyph(playing: heard && model.isPlaying)
                        .fill(Color(heard ? Theme.ink : Theme.sub))
                        .frame(width: 9, height: 9)
                        .frame(width: 18, height: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("완성본").font(.system(size: 12.5, weight: heard ? .semibold : .regular)).foregroundStyle(Color(Theme.ink))
                        Text(verbatim: "\(Fmt.clock(m.duration)) · \(Self.lufs(m.loudness.after.i)) · \(String(localized: "최대")) \(Self.tp(m.loudness.after.tp))")
                            .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.sub))
                    }
                    Spacer(minLength: 6)
                    if heard && model.isPlaying { Text("재생 중").font(.system(size: 11)).foregroundStyle(Color(Theme.sub)) }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .rowState(heard: heard)
                .contentShape(Rectangle())
                .onTapGesture { model.masterRowTapped() }
                .help("클릭하면 완성본을 들어요. ` 키로 원본과 바꿔 들어요")
            }
            if stale {
                Text("지금 선택이나 설정과 달라요. 다시 만들면 바뀌어요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.ink))
            }
            if m.loudness.on, m.loudness.stopped_by_peak {
                Text(String(format: String(localized: "피크가 %@에 닿아 %@에서 멈췄어요. 리미터는 쓰지 않아요."),
                            Self.tp(m.loudness.ceiling), Self.lufs(m.loudness.after.i)))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if heard {
                HStack(spacing: 8) {
                    Text(model.loudnessMatch ? String(localized: "원본 크기에 맞춰 들려주는 중이에요") : String(localized: "실제 크기로 듣는 중이에요"))
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    Button(model.loudnessMatch ? String(localized: "실제 크기로") : String(localized: "원본 크기에 맞추기")) {
                        model.loudnessMatch.toggle()
                    }
                    .buttonStyle(TextButtonStyle(size: 11))
                    .help("음량 맞춰 비교하기(보기 메뉴)를 켜고 꺼요. 켜면 크기 차이 없이 소리만 비교해요")
                }
            }
        }
        if model.master != nil {
            Hairline()
            CodecBlock(model: model, stale: stale)
        }
        if let e = model.lastExport {
            HStack(spacing: 8) {
                Text("내보낸 곳: \(e.lastPathComponent)").font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([e]) }
                    .buttonStyle(TextButtonStyle(size: 11))
            }
        }
    }

    /// The engine's notes about this 완성본, in words (unchosen markers are counted from what is open now).
    private func notes(_ stale: Bool) -> [String] {
        var out: [String] = []
        let unchosen = model.unchosenMarks
        if !unchosen.isEmpty {
            out.append(String(localized: "수정본이 있지만 선택하지 않은 마커 \(Self.list(unchosen)): 원본 그대로 들어가요"))
        }
        guard let m = model.master, !stale else { return out }
        for w in m.warnings {
            let ms = Self.list(w.marks)
            switch w.key {
            case "missing": out.append(String(localized: "마커 \(ms)에서 선택한 수정본이 지워져서 빠졌어요"))
            case "melody": out.append(String(localized: "마커 \(ms)의 수정본은 멜로디가 바뀌었을 수 있어요"))
            case "base" where w.marks.count == 2:
                out.append(String(localized: "마커 \(String(w.marks[0]))의 수정본은 마커 \(String(w.marks[1]))에서 고르지 않은 수정본 위에 만들어졌어요. 그 수정본은 들어가지 않아요"))
            case "loose": out.append(String(localized: "마커 \(ms)의 수정본은 마커 없는 수정본 위에 만들어졌어요. 그 곡 전체 처리는 들어가지 않아요"))
            case "remade": out.append(String(localized: "마커 \(ms)의 수정본이 바탕으로 쓴 수정본이 지워졌거나 다시 만들어졌어요. 다시 만들어 주세요"))
            case "overlap":
                out.append(String(localized: "마커 \(ms)의 수정이 같은 곳(\(Fmt.time(w.at?.first ?? 0)))을 바꿔요. 둘 다 들어가요"))
            case "combined":
                out.append(String(localized: "수정본을 합친 곳(\(Fmt.time(w.at?.first ?? 0)))에서 멜로디가 바뀌었을 수 있어요"))
            default: break
            }
        }
        return out
    }

    static func list(_ ns: [Int]) -> String { ns.map(String.init).joined(separator: ", ") }

    private func switchRow(_ name: String, _ hint: String, on: Bool, set: @escaping (Bool) -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle("", isOn: Binding(get: { on }, set: set))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                .disabled(model.masterWork != nil)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 12.5, weight: on ? .semibold : .regular))
                    .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
                Text(hint).font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(on ? String(localized: "\(name), 켜짐") : String(localized: "\(name), 꺼짐"))
    }
}

extension CodecFile {
    /// The left-out versions, by why: no encoder on this Mac, a decode that came back short, or a failure.
    var skippedLines: [String] {
        let skipped = self.skipped ?? []
        func names(_ match: (String) -> Bool) -> String {
            skipped.filter { match($0.why) }.map { Self.service($0.preset) }.joined(separator: ", ")
        }
        var out: [String] = []
        let none = names { $0 == "encoder" }, short = names { $0 == "short" }, off = names { $0 == "misaligned" }
        let failed = names { !["encoder", "short", "misaligned"].contains($0) }
        if !none.isEmpty { out.append(String(format: String(localized: "이 Mac에서 만들 수 없는 것: %@"), none)) }
        if !short.isEmpty { out.append(String(format: String(localized: "소리가 짧게 돌아와 뺀 것: %@"), short)) }
        if !off.isEmpty { out.append(String(format: String(localized: "시간을 맞출 수 없어 뺀 것: %@"), off)) }
        if !failed.isEmpty { out.append(String(format: String(localized: "압축하다 실패한 것: %@"), failed)) }
        return out
    }

    static func service(_ preset: String) -> String {
        switch preset {
        case "apple": return "Apple Music"
        case "youtube": return "YouTube"
        case "spotify": return "Spotify"
        default: return preset
        }
    }
}

/// 코덱 미리듣기, in the 완성본 panel: the 완성본 through the codecs streaming services use (made by the engine),
/// a row each to hear against the 완성본 at the same spot, with how high each decode's peaks go.
private struct CodecBlock: View {
    @ObservedObject var model: AppModel
    let stale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("코덱 미리듣기").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                Spacer()
                if model.masterWork == .codec {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("만드는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                } else {
                    let make = Button(model.codec == nil ? String(localized: "만들기") : String(localized: "다시 만들기")) {
                        model.buildCodec()
                    }
                    Group {
                        if model.codec == nil && !stale { make.buttonStyle(PrimaryButtonStyle()) } else { make.buttonStyle(OutlineButtonStyle()) }
                    }
                    .disabled(model.masterWork != nil)
                    .help("완성본을 AAC, Opus, Vorbis로 압축했다 풀어요. 몇 초 걸리고, 완성본은 그대로예요")
                }
            }
            Text("음원 사이트의 압축과 비슷한 설정으로 만든 소리예요. 완성본과 같은 자리에서 바꿔 들어요.")
                .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
            if let c = model.codec {
                Card {
                    ForEach(Array(c.versions.enumerated()), id: \.element.id) { i, v in
                        if i > 0 { RowDivider() }
                        row(v, masterTP: c.master_tp)
                    }
                }
                if let slot = model.codecPair, model.activeSlot == slot || model.activeSlot == Player.masterSlot {
                    Text("` 키로 완성본과 바꿔 들어요. R 키는 둘의 차이예요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                // why each left-out one is missing: no encoder here, a decode that came back short, or a failure
                ForEach(c.skippedLines, id: \.self) { line in
                    Text(line).font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }


    private func row(_ v: CodecFile.Version, masterTP: Double?) -> some View {
        let slot = model.codecSlot(of: v)
        let heard = slot != nil && model.activeSlot == slot
        let removed = heard && model.hearingRemoved
        let name = AppModel.codecName(v)
        return HStack(alignment: .top, spacing: 10) {
            PlayGlyph(playing: heard && model.isPlaying)
                .fill(Color(heard ? Theme.ink : Theme.sub))
                .frame(width: 9, height: 9)
                .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(AppModel.codecName(v)).font(.system(size: 12.5, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink))
                detail(v, masterTP: masterTP)
            }
            Spacer(minLength: 6)
            if heard && model.isPlaying {
                Text(removed ? String(localized: "차이 듣는 중") : String(localized: "재생 중"))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { heard && !removed ? model.togglePlay() : model.listenCodec(v) }
        .help(help(v))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(heard ? (removed ? String(localized: "\(name), 차이 듣는 중") : String(localized: "\(name), 재생 중")) : name)
    }

    @ViewBuilder private func detail(_ v: CodecFile.Version, masterTP: Double?) -> some View {
        let tp = MasterSection.tp(v.tp)
        VStack(alignment: .leading, spacing: 2) {
            if let t = v.tp, let m = masterTP {
                Text(String(format: String(localized: "최대 %@ · 완성본보다 %@"), tp, String(format: "%+.1f dB", t - m)))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.sub))
            } else {
                Text(verbatim: "\(String(localized: "최대")) \(tp)")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.sub))
            }
            if v.overs.count > 0 {
                // samples past full scale: a 16-bit decode clips them there
                HStack(spacing: 8) {
                    Text(String(format: String(localized: "0 dBFS를 넘는 곳 %d곳"), v.overs.count))
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.accentText))
                    ForEach(Array(v.overs.places.prefix(3).enumerated()), id: \.offset) { _, p in
                        Button(Fmt.time(p.first ?? 0)) { model.listenCodec(v, around: p) }
                            .buttonStyle(TextButtonStyle(size: 11, accent: true))
                            .help("이곳을 이 압축본으로 반복해 들어요")
                    }
                }
            } else if let t = v.tp, t >= 0 {
                // under full scale in every sample, but between them it can still clip on playback
                Text("재생 환경에 따라 소리가 잘릴 수 있어요")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.accentText))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func help(_ v: CodecFile.Version) -> String {
        switch v.preset {
        case "apple":
            guard v.encoder == "aac" else { return String(localized: "Apple Music처럼 Apple의 AAC 인코더로 256kbps 압축했어요") }
            let tried = v.tried ?? []
            if tried.isEmpty {
                return String(localized: "Apple Music처럼 AAC 256kbps로 압축했어요. 이 Mac에 Apple 인코더가 없어 FFmpeg 인코더를 썼어요")
            }
            // only a run that failed is "could not compress"; one that came back short or off the clock is not
            return tried.contains { $0.why == "failed" }
                ? String(localized: "Apple Music처럼 AAC 256kbps로 압축했어요. Apple 인코더가 이 곡을 압축하지 못해 FFmpeg 인코더를 썼어요")
                : String(localized: "Apple Music처럼 AAC 256kbps로 압축했어요. Apple 인코더로 만든 소리를 쓸 수 없어 FFmpeg 인코더를 썼어요")
        case "youtube": return String(localized: "YouTube·YouTube Music의 보통 음질과 비슷해요(Opus 128kbps)")
        case "spotify": return String(localized: "Spotify 앱의 보통 음질과 비슷해요(Vorbis 96kbps). 높음이나 무손실은 이보다 깨끗해요")
        default: return ""
        }
    }
}

/// One gutter button explained: its icon in a key-like box, as drawn on the timeline, and what it does.
private struct Legend: View {
    let symbol: String
    let text: String
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                .frame(width: 22, height: 16)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(Theme.sub).opacity(0.55), lineWidth: 1))
            Text(text).font(.system(size: 11.5)).foregroundStyle(Color(Theme.ink))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 곡 점검: problems common in AI songs, measured over the whole song. Findings are suggestions: 듣기 (tap the
/// row), 짚기 (becomes a mark with the proposed band and cards, rendered right away) or 아니에요.
private struct CheckupSection: View {
    @ObservedObject var model: AppModel
    @State private var opened: Bool?
    @State private var all = false
    @State private var justFinished = false

    var body: some View {
        let list = model.shownFindings
        let places = list.filter(\.isPlace), notes = list.filter { !$0.isPlace }
        // open before there are markers, while a checkup runs and right after it; folded otherwise (the user's
        // own choice wins)
        let open = opened ?? (model.marks.isEmpty || model.checkingUp || justFinished)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                DisclosureHeader(title: String(localized: "곡 점검"), open: open) { opened = !open } summary: {
                    if model.checkingUp {
                        EmptyView()
                    } else if model.checkup == nil {
                        Text("아직 안 함").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    } else if list.isEmpty {
                        // nothing found, or everything found already handled (a marker made, or 제외)
                        StatusText((model.checkup?.findings.isEmpty ?? true) ? String(localized: "문제 없음") : String(localized: "모두 확인함"), .kept)
                    } else {
                        Text("\(list.count)개").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    }
                }
                Spacer()
                if model.checkingUp {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("점검 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                } else if model.checkup != nil {
                    Button("다시 점검") { model.runCheckup() }
                        .buttonStyle(TextButtonStyle())
                        .help("곡을 수정한 뒤 다시 분석해요. 제외한 항목은 다시 나오지 않아요")
                }
            }
            if open {
                if model.checkup == nil {
                    Text("AI 곡에서 흔한 문제를 곡 전체에서 찾아요. 치찰음, 공진음, 반복 구간 간 음량 차이, 클리핑, 갑작스러운 엔딩 등.")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.checkingUp {
                        Button("점검 시작") { model.runCheckup() }
                            .buttonStyle(OutlineButtonStyle())
                            .help("곡 전체를 분석해요. 소리는 바꾸지 않고, 찾은 곳을 들어 보고 정할 수 있게 보여 줘요")
                    }
                } else {
                    if places.isEmpty && notes.isEmpty {
                        Text("찾은 문제가 없어요. 그래도 거슬리는 곳이 있으면 마커를 추가하세요.")
                            .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !places.isEmpty {
                        Card {
                            ForEach(Array((all ? places : Array(places.prefix(5))).enumerated()), id: \.element.id) { i, f in
                                if i > 0 { RowDivider() }
                                FindingRow(model: model, f: f)
                            }
                        }
                        if places.count > 5 {
                            Button(all ? String(localized: "접기") : String(localized: "\(places.count - 5)곳 더 보기")) { all.toggle() }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                        }
                    }
                    ForEach(notes) { f in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.shownTitle).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color(Theme.ink))
                                Text(f.shownDetail).font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 6)
                            Button("확인") { model.dismissFinding(f) }.buttonStyle(TextButtonStyle(size: 11.5))
                        }
                    }
                    if let checks = model.checkup?.checks {
                        Text("점검 항목: \(checks.filter(\.ran).map { Names.check($0.check, fallback: $0.name) }.joined(separator: ", "))")
                            .font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .onChange(of: model.checkingUp) { was, now in if was && !now { justFinished = true } }
    }
}

private struct FindingRow: View {
    @ObservedObject var model: AppModel
    let f: Finding

    var body: some View {
        let heard = f.start.map { s in model.isHearing(s, min(f.end ?? s, s + 6)) } ?? false
        HStack(alignment: .top, spacing: 10) {
            PlayGlyph(playing: false)
                .fill(Color(heard ? Theme.ink : Theme.sub))
                .frame(width: 9, height: 9)
                .frame(width: 12, height: 17)
            VStack(alignment: .leading, spacing: 3) {
                Text(f.shownTitle).font(.system(size: 13, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "\(Fmt.time(f.start ?? 0)) · \(f.shownDetail)")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button("+ 마커") { model.acceptFinding(f) }
                        .buttonStyle(OutlineButtonStyle())
                        .help(f.chain == nil ? String(localized: "이 곳에 마커 추가. 수정은 AI 요청이나 직접 수정으로")
                                             : String(localized: "이 곳에 마커를 추가하고, 맞는 이펙트로 수정본을 바로 만들어요"))
                    Button("제외") { model.dismissFinding(f) }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                        .help("문제가 아니에요. 목록에서 제외")
                }
                .padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { model.listenFinding(f) }
        .help("클릭하면 이 위치에서 원본 재생")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(f.shownTitle)
    }
}

/// 비슷한 곳 찾기: the engine looks for the same sound elsewhere; each place is a suggestion to hear, then
/// 짚기 (make it a mark like this one) or 아니에요 (drop it).
private struct SimilarSection: View {
    @ObservedObject var model: AppModel
    let mark: Mark

    @State private var opened = false

    var body: some View {
        content.onAppear { opened = model.search(for: mark.id) != nil }
    }

    @ViewBuilder private var content: some View {
        let search = model.search(for: mark.id)
        let list = model.suggestions(for: mark.id)
        let searching = model.searchingMarkID == mark.id
        let tooLong = mark.end - mark.start > AppModel.similarMaxLength && !model.toneSearch(mark)
        let open = opened || searching
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Button { opened.toggle() } label: {
                    HStack(spacing: 6) {
                        Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 7, height: 9)
                            .rotationEffect(.degrees(open ? 90 : 0))
                        Text("비슷한 곳 찾기").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                        if !list.isEmpty {
                            Text("\(list.count)").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(searching)
                .help("같은 소리가 곡의 다른 곳에도 있는지 찾아요")
                Spacer()
                if !open {
                    EmptyView()
                } else if searching {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("찾는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                } else if !tooLong, search == nil {
                    Button("곡 전체에서 찾기") { model.findSimilar(mark.id) }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(model.searchingMarkID != nil)
                        .help("이 소리와 비슷하게 튀는 곳을 곡 전체에서 찾아요. 찾은 곳은 들어 보고 마커를 추가해요")
                } else if !tooLong {
                    Button("다시 찾기") { model.findSimilar(mark.id) }
                        .buttonStyle(TextButtonStyle())
                        .disabled(model.searchingMarkID != nil)
                        .help("마커를 옮겼으면 다시 찾아요. 제외한 곳은 다시 나오지 않아요")
                }
            }
            if !open {
                EmptyView()
            } else if tooLong {
                Text("1초보다 짧은 마커만 찾을 수 있어요.")
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            } else if let search {
                if search.isTone, let hz = search.tone_hz {
                    Text("같은 높이(\(String(Int(hz.rounded())))Hz)가 튀는 곳이에요. 추가한 마커에는 이 높이의 대역과 같은 이펙트가 들어가요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                } else if let t = search.template, t.count == 2 {
                    HStack(spacing: 6) {
                        Text("기준 소리: \(Fmt.time(t[0], ms: true))").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        Button(model.isHearing(t[0], t[1]) ? String(localized: "재생 중") : String(localized: "듣기")) { model.listenAt(t[0], t[1]) }
                            .buttonStyle(TextButtonStyle(size: 11))
                            .help("엔진이 기준으로 쓴 소리예요. 마커한 소리와 다르면 마커를 그 소리에 맞게 옮기고 다시 찾아요")
                    }
                }
                if list.isEmpty {
                    Text(search.suggestions.isEmpty ? String(localized: "비슷한 곳이 없어요.") : String(localized: "찾은 곳을 모두 확인했어요."))
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, s in
                            if i > 0 { RowDivider() }
                            SuggestionRow(model: model, markID: mark.id, s: s)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(Theme.line), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    HStack(alignment: .firstTextBaseline) {
                        Text("ㅅ·ㅊ 발음이나 심벌처럼 비슷하게 튀는 다른 소리도 섞여 있을 수 있어요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if list.count > 1 {
                            Button("모두 마커 추가") { model.acceptAllSuggestions(from: mark.id) }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                                .help("남은 \(list.count)곳 모두 이 마커처럼 마커 추가")
                        }
                    }
                }
                if !model.lastAcceptedAll.isEmpty {
                    Button("방금 추가한 마커 \(model.lastAcceptedAll.count)개 되돌리기") { model.undoAcceptAll() }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                }
            } else {
                Text("같은 소리가 다른 곳에도 있으면 곡 전체에서 찾아 줘요.")
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct SuggestionRow: View {
    @ObservedObject var model: AppModel
    let markID: String
    let s: Suggestion

    var body: some View {
        let heard = model.isHearing(s.start, s.end)
        HStack(spacing: 10) {
            PlayGlyph(playing: false)
                .fill(Color(heard ? Theme.ink : Theme.sub))
                .frame(width: 9, height: 9)
                .frame(width: 12, height: 17)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.describe(s.start, s.end)).font(.system(size: 12.5, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).lineLimit(1)
                Text(heard && model.isPlaying ? String(localized: "재생 중 · \(Fmt.time(s.start))") : Fmt.time(s.start))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
            Spacer(minLength: 6)
            Button("제외") { model.dismissSuggestion(s) }
                .buttonStyle(TextButtonStyle(size: 11.5))
                .fixedSize()
                .help("같은 소리가 아니에요. 목록에서 제외")
            Button("+ 마커") { model.acceptSuggestion(s, from: markID) }
                .buttonStyle(OutlineButtonStyle())
                .fixedSize()
                .help("이 곳에도 같은 마커 추가")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { model.listenAt(s.start, s.end) }
        .help("클릭하면 이 위치에서 원본 반복 재생")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.describe(s.start, s.end))
    }
}

/// Two ways to ask: put the spot on the request list (an AI reads it with get_requests when the user tells it
/// "요청한 곳 고쳐 줘"), or copy a sentence to paste. Nothing is sent from here, and the words say so.
private struct AskClaude: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let hasFixes: Bool
    let resolved: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if resolved {
                Text("선택을 취소하면 다시 요청할 수 있어요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            } else if mark.requested == nil {
                // the explanation comes before the button, so it is read first
                Text("여기서 AI에 바로 보내지는 않아요. 목록에 추가한 뒤 연결한 AI에 \"요청한 곳 고쳐 줘\"라고 말하면 수정본을 만들어 줘요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                LabeledRow("요청 강도") {
                    Segmented(items: MarkAmount.allCases.map { ($0, $0.label) },
                              selection: Binding(get: { mark.amount }, set: { v in model.updateMark(mark.id) { $0.amount = v } }),
                              compact: true)
                }
                .help("AI가 얼마나 강하게 수정할지")
                HStack(spacing: 8) {
                    let add = Button("요청 목록에 추가") { model.request(mark.id) }
                    // once there are fixes, choosing is the next step: asking again is a plain button
                    Group {
                        if hasFixes { add.buttonStyle(OutlineButtonStyle()) } else { add.buttonStyle(PrimaryButtonStyle()) }
                    }
                    .help("이 마커를 요청 목록에 올려요. 연결한 AI(Claude Code, Codex 등)에 \"요청한 곳 고쳐 줘\"라고 하면 목록을 가져가 수정해요")
                    Button("요청문 복사") { model.copyRequest(mark) }
                        .buttonStyle(OutlineButtonStyle())
                        .help("AI 대화창에 붙여 넣을 요청문 복사")
                }
            } else {
                let waiting = model.answers(to: mark) == 0
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    StatusText(waiting ? String(localized: "요청 대기") : String(localized: "요청 목록에 있어요"), .waiting)
                    Spacer()
                    Button("요청문 복사") { model.copyRequest(mark) }.buttonStyle(TextButtonStyle(size: 11.5))
                    Button("목록에서 빼기") { model.cancelRequest(mark.id) }.buttonStyle(TextButtonStyle(size: 11.5))
                }
                if waiting {
                    Text("연결한 AI에 \"요청한 곳 고쳐 줘\"라고 말하면 수정본이 비교 듣기에 생겨요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// A heading inside the open marker, with a hairline above, so its groups read apart.
private struct SectionTitle: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }
    var body: some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
    }
}

private struct Hairline: View {
    var body: some View { Rectangle().fill(Color(Theme.line)).frame(height: 1).padding(.vertical, 2) }
}

private struct LabeledRow<Content: View>: View {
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

/// One sound at a spot: the original (no members), a fixed version, or one recipe at several strengths.
/// Clicking the row plays it there (the heard row gets the ink bar). Choosing is a separate button that only the
/// heard row shows: 이걸로 선택, or 원본 유지 on the original. Before 2026-11-22 every row had its own 선택, which
/// looked like every other box in the panel. The heard row also holds 차이 듣기 (what the fix took out: voice or
/// drums in there mean it was too strong), 보관 and the strength switch, so the rows at rest are one line each.
private struct ListenRow: View {
    @ObservedObject var model: AppModel
    let members: [Candidate]
    let markID: String?
    let chosenID: String?
    let choose: ((Candidate?) -> Void)?
    /// A row in the folded 보관 list: 꺼내기 instead of choosing.
    var shelved = false

    /// The member shown: the one playing, else the chosen one, else 보통, else the first.
    private var current: Candidate? {
        members.first { model.activeSlot != 0 && model.playSlot(of: $0) == model.activeSlot }
            ?? members.first { $0.id == chosenID }
            ?? members.first { $0.strengthLevel == .normal }
            ?? members.first
    }

    var body: some View {
        let c = current
        let tap = c.map { model.playSlot(of: $0) } ?? 0       // nil: no number key and not loaded yet
        let loading = c.map { model.spareLoadingID == $0.id } ?? false
        // a fixed version without a key loads when its row is clicked; a key whose read failed reads again on a click
        let ready = !loading && (tap.map { $0 == 0 || model.loadedSlots.contains($0) || !model.isReading($0) } ?? true)
        // the original row is heard only at this marker: a preview of another spot (비슷한 곳, a reference) also
        // plays the original, with its own selection (Codex)
        let heard = (tap.map { model.activeSlot == $0 } ?? false) && (c != nil || model.selection == nil)
        let playing = heard && model.isPlaying
        let removed = heard && c != nil && model.hearingRemoved
        let chosenMember = members.first { $0.id == chosenID }
        let rc = AppModel.rowChoice(members: members.map(\.id), shown: c?.id, chosenID: chosenID)
        let chosen = rc.holds, isChoice = rc.isChoice
        let group = members.count > 1
        // a strength group names its strength in the switch while heard, in the title once one is chosen
        let title = c.map { !group || (!heard && chosenMember != nil) ? model.title(of: $0) : $0.shownLabel } ?? String(localized: "원본")
        HStack(alignment: .top, spacing: 10) {
            // the number key that plays this row, or ▶ for one without a key: a button, so the keyboard (Tab) and
            // VoiceOver can play a row too; a click anywhere on the row does the same
            Button { if ready { model.listen(to: c, at: markID) } } label: {
                Group {
                    if let key = model.rowKey(c, at: markID) {
                        KeyCap(key: "\(key)", color: Color(heard ? Theme.ink : Theme.sub))
                    } else {
                        PlayGlyph(playing: false).fill(Color(heard ? Theme.ink : Theme.sub)).frame(width: 9, height: 9)
                    }
                }
                .frame(minWidth: 18, minHeight: 17)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "듣기: \(title)"))
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 13, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(shelved && !heard ? Theme.sub : Theme.ink)).lineLimit(3)
                if playing {   // under the title, so the actions below keep the row's width
                    Text(removed ? String(localized: "차이 듣는 중") : String(localized: "재생 중"))
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                }
                if group, let c { strengths(c, heard: heard, chosenMember: chosenMember) }
                if heard { actions(c, removed: removed, chosen: isChoice) }
                if let c, c.melodyChanged {
                    Text(Self.melodyWarning(c))
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                        .help("바뀐 구간에서 원본과 음높이를 비교하니 달라요. 이 수정본은 음이 바뀌었을 수 있어요")
                }
            }
            Spacer(minLength: 6)
            Group {
                if !ready {
                    ProgressView().controlSize(.small)
                } else if shelved {
                    Button("꺼내기") { model.unarchive(members) }
                        .buttonStyle(OutlineButtonStyle())
                        .help("보관함에서 비교 듣기 목록으로 돌려놔요")
                } else if choose != nil, isChoice {
                    let tint = c == nil ? Theme.sub : Theme.fixed
                    HStack(spacing: 4) {
                        CheckGlyph().stroke(Color(tint), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                            .frame(width: 9, height: 9)
                        Text(c == nil ? String(localized: "원본 유지") : String(localized: "선택됨"))
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(tint))
                    }
                    .fixedSize()
                }
            }
            .frame(minHeight: 17)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(chosen && choose != nil ? Color(c == nil ? Theme.sub : Theme.fixed).opacity(0.08) : Color.clear)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { if ready { model.listen(to: c, at: markID) } }
        .contextMenu {
            if !shelved, c != nil, chosenMember == nil { Button("보관") { model.archive(members) } }
            if shelved { Button("꺼내기") { model.unarchive(members) } }
        }
        .help(help(c))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibility(title, playing: playing, removed: removed, chosen: isChoice, original: c == nil))
        .accessibilityAddTraits(heard ? .isSelected : [])   // the heard row, also while paused
        .accessibilityAction(named: Text("듣기")) { if ready { model.listen(to: c, at: markID) } }
    }

    /// 약하게 | 보통 | 세게 on the heard row (keys included when they fit); a quiet count on the others.
    @ViewBuilder private func strengths(_ c: Candidate, heard: Bool, chosenMember: Candidate?) -> some View {
        if heard {
            let items = members.map { ($0.id, $0.strengthLevel?.label ?? $0.shownLabel) }
            let pick = Binding(get: { c.id }, set: { id in
                if let m = members.first(where: { $0.id == id }) { model.listen(to: m, at: markID, removed: nil) }
            })
            // with the key caps when they fit; a narrow panel keeps the words whole and drops the caps
            ViewThatFits(in: .horizontal) {
                Segmented(items: items, selection: pick, compact: true,
                          keys: Dictionary(uniqueKeysWithValues: members.compactMap { m in model.key(of: m).map { (m.id, "\($0)") } }))
                    .fixedSize()
                Segmented(items: items, selection: pick, compact: true)
            }
            .help("강도만 바꿔 들어요. 숫자 키로도 골라요. 차이를 듣는 중이면 차이로 계속 들어요")
            if let other = chosenMember, other.id != c.id {
                Text("선택됨: \(other.strengthLevel?.label ?? other.shownLabel)")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
        } else if chosenMember == nil {
            Text("강도 \(members.count)가지").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
        }
    }

    /// What the heard row offers: choosing it, 차이 듣기, 보관, and opening its effects.
    @ViewBuilder private func actions(_ c: Candidate?, removed: Bool, chosen: Bool) -> some View {
        let canShelve = !shelved && c != nil && !members.contains { $0.id == chosenID }
        let pick: ((Candidate?) -> Void)? = chosen ? nil : choose
        if pick != nil || c != nil {
            // one line when it fits; else the choice, then the links; else one under another
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    choiceButton(c, pick: pick)
                    linkButtons(c, removed: removed, canShelve: canShelve)
                }
                VStack(alignment: .leading, spacing: 8) {
                    choiceButton(c, pick: pick)
                    HStack(spacing: 12) { linkButtons(c, removed: removed, canShelve: canShelve) }
                }
                VStack(alignment: .leading, spacing: 8) {
                    choiceButton(c, pick: pick)
                    linkButtons(c, removed: removed, canShelve: canShelve)
                }
            }
            .padding(.top, 2)
        }
        if let c {
            if removed {
                Text("목소리나 악기가 들리면 너무 강하게 수정한 거예요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !c.melodyChanged, !c.soundRemoved.isEmpty {
                Text(Self.removedNote(c))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                    .help("음은 그대로이고 원본에 있던 소리가 빠졌어요. 지우려던 소리면 괜찮아요. 차이 듣기로 무엇이 빠졌는지 들어 보세요")
            }
            if !shelved, c.chain != nil, c.cards != true, c.mark_id != nil {
                Button("이펙트로 열기") { model.openCards(from: c) }
                    .buttonStyle(TextButtonStyle(size: 11.5))
                    .help("이 수정본을 만든 이펙트 설정을 직접 수정으로 불러와요. 강도를 바꿔 다시 만들 수 있어요")
            }
        }
    }

    @ViewBuilder private func choiceButton(_ c: Candidate?, pick: ((Candidate?) -> Void)?) -> some View {
        if let pick {
            Button(c == nil ? String(localized: "원본 유지") : String(localized: "이걸로 선택")) { pick(c) }
                .buttonStyle(OutlineButtonStyle())
                .fixedSize()
                .help(c == nil ? String(localized: "수정하지 않고 원본 유지") : String(localized: "이 수정본으로 선택"))
        }
    }

    @ViewBuilder private func linkButtons(_ c: Candidate?, removed: Bool, canShelve: Bool) -> some View {
        if let c {
            Button(removed ? String(localized: "수정본 듣기") : String(localized: "차이 듣기")) {
                model.listen(to: c, at: markID, removed: !removed)
            }
            .buttonStyle(TextButtonStyle(size: 11.5))
            .fixedSize()
            .help(removed ? String(localized: "수정본으로 돌아가기 (R)") : String(localized: "원본과 이 수정본의 차이만 들어요. 목소리나 악기가 들리면 너무 강하게 수정한 거예요 (R)"))
            if canShelve {
                Button("보관") { model.archive(members) }
                    .buttonStyle(TextButtonStyle(size: 11.5))
                    .fixedSize()
                    .help("안 쓸 수정본을 접어 둬요. 번호와 숫자 키는 그대로예요")
            }
        }
    }

    private func accessibility(_ title: String, playing: Bool, removed: Bool, chosen: Bool, original: Bool) -> String {
        var parts = [title]
        if playing { parts.append(removed ? String(localized: "차이 듣는 중") : String(localized: "재생 중")) }
        if chosen && choose != nil { parts.append(original ? String(localized: "원본 유지") : String(localized: "선택됨")) }
        return parts.joined(separator: ", ")
    }

    static func melodyWarning(_ c: Candidate) -> String {
        let spans = (c.melody?.differs ?? []).filter { $0.count == 2 }
        guard let first = spans.first else { return String(localized: "멜로디가 바뀌었을 수 있어요") }
        let more = spans.count > 1 ? String(localized: " 외 \(spans.count - 1)곳") : ""
        return String(localized: "멜로디가 바뀌었을 수 있어요 (\(Fmt.time(first[0]))–\(Fmt.time(first[1]))\(more))")
    }

    /// Notes kept, but a pitched sound of the original went (often the very thing the fix was for).
    static func removedNote(_ c: Candidate) -> String {
        let spans = c.soundRemoved
        guard let first = spans.first else { return "" }
        let more = spans.count > 1 ? String(localized: " 외 \(spans.count - 1)곳") : ""
        return String(localized: "원본에 있던 소리가 빠졌어요 (\(Fmt.time(first[0]))–\(Fmt.time(first[1]))\(more)). 차이 듣기로 확인하세요")
    }

    private func help(_ c: Candidate?) -> String {
        var parts: [String] = []
        if let n = c?.shownNote, !n.isEmpty { parts.append(n) }
        if let key = model.rowKey(c, at: markID) {
            parts.append(key == 0 ? String(localized: "0 키로 재생") : String(localized: "\(key) 키로 재생"))
        } else {
            parts.append(String(localized: "숫자 키 없음: 줄을 눌러 들어요"))
        }
        return parts.joined(separator: "\n")
    }
}

/// 보관한 수정본: folded under the list. Each row still plays when clicked, and 꺼내기 brings it back.
private struct ShelfRows: View {
    @ObservedObject var model: AppModel
    let shelved: [Candidate]
    let markID: String?
    @State private var open = false

    var body: some View {
        let items = AppModel.listenItems(shelved)
        VStack(spacing: 0) {
            HStack {
                DisclosureHeader(title: String(localized: "보관한 수정본 \(items.count)개"), open: open, size: 11.5) {
                    withAnimation(.easeOut(duration: 0.15)) { open.toggle() }
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .help("안 쓰기로 한 수정본이에요. 눌러서 펼치면 다시 들을 수 있어요")
            if open {
                ForEach(items) { item in
                    RowDivider()
                    ListenRow(model: model, members: item.members, markID: markID, chosenID: nil, choose: nil, shelved: true)
                }
            }
        }
    }
}
