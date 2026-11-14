import SwiftUI

/// One window: a top bar, the timeline, and on the right the marked spots.
/// Flow: listen → 짚기 → ask Claude (in the app, or by pasting a sentence) → listen at the spot → 고르기.
struct ContentView: View {
    @ObservedObject var model: AppModel
    @AppStorage("introSeen") private var introSeen = false
    @AppStorage("abHintSeen") private var abHintSeen = false

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model, clock: model.clock)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            HStack(spacing: 0) {
                TimelineRepresentable(model: model)
                    .frame(minWidth: 520, minHeight: 300)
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
                    Bubble(text: String(localized: "고친 소리가 생겼어요. 여기서 원본과 바꿔 들어 보세요 (` 키).")) { abHintSeen = true }
                        .fixedSize()
                        .offset(x: g[anchor].minX, y: g[anchor].maxY + 8)
                }
            }
        }
        .background(Color(Theme.bg))
        .overlay { if model.root == nil { EmptyProject(model: model) } }
        .onChange(of: model.marks.count) { _, n in if n > 0 { introSeen = true } }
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
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1)
                .frame(maxWidth: 240, alignment: .leading)

            Button { model.togglePlay() } label: {
                PlayGlyph(playing: model.isPlaying)
                    .fill(Color(Theme.bg))
                    .frame(width: 13, height: 13)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color(Theme.ink)))
            }
            .buttonStyle(.plain)
            .help(model.isPlaying ? String(localized: "멈추기 (Space)") : String(localized: "재생 (Space)"))
            .accessibilityLabel(model.isPlaying ? String(localized: "멈추기") : String(localized: "재생"))

            Text(Fmt.time(clock.time))
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(Color(Theme.ink))
                .frame(width: 58, alignment: .leading)

            // what is heard right now: the original or a fixed version (` key flips, digits pick)
            HStack(spacing: 8) {
                Text("지금").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                if model.candidates.isEmpty {
                    Text("원본").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                        .help("고친 소리가 생기면 여기서 원본과 바꿔 들어요")
                } else {
                    Segmented(items: [(0, String(localized: "원본")), (1, model.fixedLabel)],
                              selection: Binding(get: { model.activeSlot == 0 ? 0 : 1 },
                                                 set: { v in if (v == 0) != (model.activeSlot == 0) { model.toggleAB() } }),
                              compact: true)
                    .frame(maxWidth: 320, alignment: .leading)
                    .help("원본과 고친 소리를 바꿔 들어요 (` 키). 숫자 키 0–9로도 골라 들어요")
                    .anchorPreference(key: ABSwitchAnchor.self, value: .bounds) { $0 }
                    .onChange(of: model.activeSlot) { _, _ in if !AppModel.debugRun { abHintSeen = true } }
                }
                if let band = model.bandSolo ? model.soloBand : nil {
                    Text("\(Fmt.band(band))만").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                }
                if let listening = model.stemListening {
                    Text(listening).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    Button("모두 듣기") { model.hearAllStems() }
                        .buttonStyle(TextButtonStyle(size: 11.5, ink: true))
                        .help("모든 악기를 다시 함께 들어요")
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 12) {
                Button("전체") { model.zoom(.fit) }.help("곡 전체 보기 (F)")
                Button("−") { model.zoom(.zoomOut) }.help("멀리 보기 (−)")
                Button("+") { model.zoom(.zoomIn) }.help("가까이 보기 (+)")
            }
            .buttonStyle(TextButtonStyle())

            Button("반복") { model.looping.toggle() }
                .buttonStyle(OutlineButtonStyle(on: model.looping))
                .help("고른 구간이나 짚은 곳을 계속 반복해요 (L)")

            Button("짚기") { model.addMark() }
                .buttonStyle(PrimaryButtonStyle())
                .help("지금 위치(또는 끌어서 고른 구간)를 이상한 곳으로 짚어요 (M)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(Theme.bg))
    }
}

/// The one first-run hint the design guide allows (3.7): shown once, gone on any click.
private struct Intro: View {
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("듣다가 이상한 곳에서 짚기를 누르세요.")
            Text("소리를 끌어서 구간으로 짚을 수도 있어요.")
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
private struct Toast: View {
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
            Text("다듬을 곡이 없어요").font(.system(size: 20, weight: .semibold))
            Text("곡 폴더를 고르면 사본으로 열어요. 원래 폴더는 그대로예요.")
                .font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
            HStack(spacing: 10) {
                Button("곡 가져오기") { Panels.importSong(model) }.buttonStyle(PrimaryButtonStyle())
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

private struct MarksPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                CheckupSection(model: model)
                StemsSection(model: model)
                HStack(alignment: .firstTextBaseline) {
                    Text("짚은 곳").font(.system(size: 15, weight: .semibold))
                    if !model.marks.isEmpty {
                        Text("\(model.marks.count)").font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
                    }
                }
                .padding(.top, 2)

                if model.marks.isEmpty {
                    Text("짚기를 누르면 여기 남아요.")
                        .font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
                } else {
                    // the selected spot opens right under its row
                    Card {
                        ForEach(Array(model.marks.enumerated()), id: \.element.id) { i, m in
                            if i > 0 { RowDivider() }
                            MarkRow(model: model, mark: m, number: i + 1)
                            if m.id == model.selectedMarkID { MarkDetail(model: model, mark: m) }
                        }
                    }
                }

                let loose = model.candidates(for: nil)
                if !loose.isEmpty {
                    Text("따로 만든 고친 소리").font(.system(size: 13, weight: .semibold)).padding(.top, 6)
                    Card {
                        ForEach(Array(AppModel.listenItems(loose).enumerated()), id: \.element.id) { i, item in
                            if i > 0 { RowDivider() }
                            ListenRow(model: model, members: item.members, markID: nil, chosenID: nil, choose: nil)
                        }
                    }
                }
            }
            .padding(16)
        }
        .background(Color(Theme.panel))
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
    var body: some View {
        Text("\(number)")
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(Circle().fill(Color(done ? Theme.sub : Theme.accent)))
    }
}

private struct MarkRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let number: Int

    var body: some View {
        let selected = mark.id == model.selectedMarkID
        let state = model.state(of: mark)
        HStack(spacing: 10) {
            NumberPin(number: number, done: mark.status == "resolved")
            VStack(alignment: .leading, spacing: 2) {
                Text(model.describe(mark)).font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(Color(Theme.kind(mark.kind))).frame(width: 6, height: 6)
                    Text(mark.kind.label).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                }
            }
            Spacer(minLength: 6)
            Text(Self.label(state))
                .font(.system(size: 11.5, weight: state == .chosen || state == .keptOriginal ? .semibold : .regular))
                .foregroundStyle(Color(state == .chosen ? Theme.fixed : state == .keptOriginal ? Theme.ink : Theme.sub))
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { model.selectMark(selected ? nil : mark.id) }
        .help(selected ? String(localized: "다시 누르면 닫혀요") : "")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    static func label(_ s: AppModel.MarkState) -> String {
        switch s {
        case .fresh: return String(localized: "부탁 전")
        case .requested: return String(localized: "부탁했어요")
        case .fixes(let n): return String(localized: "고친 소리 \(n)개")
        case .chosen: return String(localized: "골랐어요")
        case .keptOriginal: return String(localized: "원본 그대로")
        }
    }
}

/// The open spot: what is wrong, how hard to fix it, the user's note, asking Claude, and listening.
private struct MarkDetail: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var note = ""
    @State private var editingID = ""

    enum FixWay: Hashable { case ai, cards }
    @State private var way: FixWay = .ai

    var body: some View {
        let fixes = model.candidates(for: mark.id)
        VStack(alignment: .leading, spacing: 12) {
            LabeledRow("문제") {
                Segmented(items: MarkKind.allCases.map { ($0, $0.label) },
                          selection: Binding(get: { mark.kind }, set: { model.setKind(mark.id, $0) }), compact: true)
            }
            if let p = mark.pitch, let part = mark.pitch_part {
                LabeledRow("음") {
                    HStack(spacing: 10) {
                        Text(verbatim: "\(model.melody?.track(part)?.shown ?? Names.part(part, fallback: part)) \(MelodyTrack.name(p))")
                            .font(.system(size: 12.5)).foregroundStyle(Color(Theme.ink))
                        if model.notePart != part, model.melody?.track(part) != nil {
                            Button("음표 보기") { model.toggleNotes(part) }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                        }
                    }
                }
            }
            if let band = mark.band {
                LabeledRow("주파수") {
                    HStack(spacing: 10) {
                        Text(Fmt.band(band)).font(.system(size: 12.5)).foregroundStyle(Color(Theme.ink))
                        let solo = model.bandSolo && model.soloBand == band
                        Button(solo ? String(localized: "모두 듣기") : String(localized: "이 높이만 듣기")) { model.toggleBandSolo() }
                            .buttonStyle(TextButtonStyle(size: 11.5, ink: true))
                            .help(solo ? String(localized: "모든 소리를 다시 들어요 (B)") : String(localized: "짚은 높이(주파수 대역)만 남기고 들어요. 고친 소리를 들을 때도 그대로예요 (B)"))
                        Button("지우기") { model.clearBand(mark.id) }
                            .buttonStyle(TextButtonStyle(size: 11.5))
                            .help("높이 없이 이 시간 전체를 짚은 것으로 돼요")
                    }
                }
            }

            // the one hand-drawn touch: the user's own note, on a slip of paper
            ZStack(alignment: .topLeading) {
                if note.isEmpty {
                    Text("어떻게 이상한지 메모").font(Theme.hand(16)).foregroundStyle(Color(Theme.paperInk).opacity(0.4))
                        .padding(.horizontal, 4).padding(.top, 1)
                }
                TextField("", text: $note, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Theme.hand(16))
                    .foregroundStyle(Color(Theme.paperInk))
                    .lineLimit(1...5)
                    .onChange(of: note) { _, _ in commitNote() }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(Theme.paper))
            .rotationEffect(.degrees(-0.8))
            .padding(.vertical, 1)

            if let chosen = model.chosenLabel(mark) {
                // undo lives here too, so it still works if the chosen sound was removed or failed to load
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("골랐어요").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.fixed))
                    Text(chosen).font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                    Spacer()
                    Button("다시 고르기") { model.reopen(mark.id) }.buttonStyle(TextButtonStyle())
                }
            }

            // two ways to get a fixed version, one shown at a time
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("고치기").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Segmented(items: [(FixWay.ai, String(localized: "AI에게 부탁")), (FixWay.cards, String(localized: "카드로 고치기"))], selection: $way, compact: true)
                }
                switch way {
                case .ai:
                    LabeledRow("얼마나") {
                        Segmented(items: MarkAmount.allCases.map { ($0, $0.label) },
                                  selection: Binding(get: { mark.amount }, set: { v in model.updateMark(mark.id) { $0.amount = v } }),
                                  compact: true)
                    }
                    .help("AI가 얼마나 세게 고칠지")
                    if model.chosenLabel(mark) == nil { AskClaude(model: model, mark: mark) }
                case .cards:
                    CardsSection(model: model, mark: mark)
                }
            }

            Text("들어 보기").font(.system(size: 13, weight: .semibold)).padding(.top, 2)
            VStack(spacing: 0) {
                ListenRow(model: model, members: [], markID: mark.id, chosenID: mark.chosen_candidate_id,
                          choose: { model.choose($0, for: mark.id) })
                ForEach(AppModel.listenItems(fixes)) { item in
                    RowDivider()
                    ListenRow(model: model, members: item.members, markID: mark.id, chosenID: mark.chosen_candidate_id,
                              choose: { model.choose($0, for: mark.id) })
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(Theme.line), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            if fixes.isEmpty {
                Text("고친 소리가 생기면 여기서 원본과 번갈아 듣고, 마음에 드는 쪽을 골라요.")
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }

            SimilarSection(model: model, mark: mark).id(mark.id)

            HStack {
                Spacer()
                Button("이 짚은 곳 지우기") { model.deleteMark(mark.id) }
                    .buttonStyle(TextButtonStyle())
                    .help("이 짚은 곳을 지워요 (Delete)")
            }
        }
        .padding(.horizontal, 12).padding(.top, 2).padding(.bottom, 12)
        .onAppear { sync() }
        .onChange(of: mark.id) { _, _ in sync() }
        .onChange(of: mark.chain) { _, chain in if chain != nil { way = .cards } }
    }

    private func sync() {
        editingID = mark.id; note = mark.note
        way = mark.chain != nil || model.cardCandidate(for: mark.id) != nil ? .cards : .ai
    }

    private func commitNote() {
        guard editingID == mark.id, note != mark.note else { return }
        let n = note
        model.updateMark(mark.id) { $0.note = n }
    }
}

/// 직접 고치기: the processing cards, in their fixed order. A switch or a released slider makes the
/// "카드로 고친 소리" again (it replaces the previous one, in the same slot).
private struct CardsSection: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var dragging: [String: Double] = [:]   // slider values while held

    var body: some View {
        let cards = model.cards(for: mark)
        let rendering = model.renderingMarkID == mark.id
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("켠 카드로 이 자리를 고쳐 바로 들어 봐요.").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                Spacer()
                if rendering {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("만드는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                } else if mark.chain != nil {
                    Button("처음대로") { model.resetCards(mark.id) }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                        .help("이 짚은 곳의 문제와 세기에 맞는 처음 카드로 돌려요")
                } else if model.cardCandidate(for: mark.id) == nil, cards.contains(where: { $0.on }) {
                    Button("이대로 만들기") { model.scheduleRender(mark.id) }
                        .buttonStyle(OutlineButtonStyle())
                        .help("켜진 카드로 고친 소리를 만들어 들어 보기에 넣어요")
                }
            }
            let parts = model.fixableStems
            if !parts.isEmpty {
                HStack(spacing: 8) {
                    Text("어느 소리에서").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    Segmented(items: [("", String(localized: "곡 전체"))] + parts.map { ($0.part, $0.shown) },
                              selection: Binding(get: { mark.stem ?? "" },
                                                 set: { model.setMarkStem(mark.id, $0.isEmpty ? nil : $0) }),
                              compact: true)
                }
                .help("한 악기를 고르면 그 악기 소리에서만 고쳐요. 예: 보컬의 ㅅ만 줄이고 하이햇은 그대로")
                if let fit = model.cardCandidate(for: mark.id)?.stem, fit.part == mark.stem, let why = fit.shownWhy {
                    Text(why).font(.system(size: 11)).foregroundStyle(Color(Theme.accent))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if mark.kind != .noise {
                Text("멜로디·박자·끝 문제는 카드로 고치기 어려워요. AI에게 부탁해 보세요.")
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
            if let c = model.cardCandidate(for: mark.id), let slot = c.slot {
                Text("카드로 고친 소리는 아래 들어 보기에 있어요 (\(slot) 키). 바꾸면 그 자리에서 새로 만들어요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if mark.band == nil, mark.kind == .noise {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("소리의 높이(주파수)를 네모로 짚으면 그 높이만 고쳐요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.showSpectrum {
                        Button("주파수 그림 켜기") { model.showSpectrum = true }
                            .buttonStyle(TextButtonStyle(size: 11, ink: true))
                            .help("소리를 높이별로 보여 주는 그림이에요. 그 위에서 네모로 끌어 짚어요 (⌘2)")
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
                Text(wholeOnly ? String(localized: "곡 전체에서만 써요") : kind.hint(band: mark.band != nil))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .disabled(wholeOnly)
            if c.on && !wholeOnly {
                HStack(spacing: 8) {
                    Text("세기").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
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
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(c.on ? String(localized: "\(kind.label), 켜짐") : String(localized: "\(kind.label), 꺼짐"))
    }
}

/// 악기별 소리: the song split into instruments (Suno's stems, brought in by an AI). Listening only:
/// 만 듣기 / 빼기 per part. A fix on one instrument is chosen per mark in its cards.
private struct StemsSection: View {
    @ObservedObject var model: AppModel
    @State private var opened: Bool?

    var body: some View {
        let parts = model.stems?.present ?? []
        let open = opened ?? (model.selectedMarkID == nil && !parts.isEmpty)
        VStack(alignment: .leading, spacing: 8) {
            Button { opened = !open } label: {
                HStack(spacing: 6) {
                    Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: 7, height: 9)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text("악기별 소리").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    if !parts.isEmpty {
                        Text("\(parts.count)").font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                if parts.isEmpty {
                    Text("곡을 보컬, 반주(또는 드럼, 베이스 …)로 나눠 따로 듣고, 한 악기에서만 고칠 수 있어요. 나누기는 Suno가 해서 AI에게 부탁해야 하고 크레딧이 들어요.")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("보컬·반주로 (10)") { model.copyStemsRequest(mode: "two") }
                            .buttonStyle(OutlineButtonStyle())
                            .help("AI에게 보낼 말을 복사해요. Suno 크레딧 10을 써요. AI가 쓰기 전에 다시 물어봐요")
                        Button("12갈래로 (50)") { model.copyStemsRequest(mode: "twelve") }
                            .buttonStyle(TextButtonStyle(size: 12))
                            .help("보컬, 코러스, 드럼, 베이스, 기타, 건반 … 으로 나눠 달라는 말을 복사해요. Suno 크레딧 50")
                    }
                } else {
                    Card {
                        ForEach(Array(parts.enumerated()), id: \.element.id) { i, p in
                            if i > 0 { RowDivider() }
                            row(p)
                        }
                    }
                    Text("Suno가 새로 만든 소리라 원곡과 똑같지 않아요. 만 듣기·빼기는 그 소리로 들려줘요. 한 악기에서 고쳐도 고친 소리는 늘 원곡 위에 만들어요.")
                        .font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    if let t = model.noteTrack {
                        Text(t.source == "suno"
                             ? String(localized: "\(t.shown) 음표는 Suno가 이 소리를 MIDI로 옮긴 거예요. 박자에 맞춰 정리돼서 실제 소리보다 조금 이르거나 늦을 수 있어요. 음표를 누르면 그 음을 고르고, 두 번 누르면 짚어요.")
                             : String(localized: "\(t.shown) 음표는 소리에서 음높이를 재서 만든 거예요. 가는 선이 실제로 부른 음높이예요. 음표를 누르면 그 음을 고르고, 두 번 누르면 짚어요."))
                            .font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func row(_ p: StemPart) -> some View {
        let solo = model.soloStems.contains(p.part), muted = model.mutedStems.contains(p.part)
        return HStack(spacing: 8) {
            Text(p.shown).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color(Theme.ink))
            if !(p.fix ?? false) {
                Text("듣기만").font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                    .help("이 악기 소리는 원곡과 크기 흐름이 잘 맞지 않아서 듣기에만 써요. 고치기는 곡 전체로 해요")
            }
            Spacer(minLength: 6)
            if model.melody?.track(p.part) != nil {
                Button("음표") { model.toggleNotes(p.part) }
                    .buttonStyle(OutlineButtonStyle(on: model.notePart == p.part))
                    .help("\(p.shown)의 음을 타임라인에 피아노 롤로 보여줘요")
            }
            Button("만 듣기") { model.toggleSolo(p.part) }
                .buttonStyle(OutlineButtonStyle(on: solo))
                .help("Suno가 나눈 \(p.shown) 소리만 들어요. 곡 안에서보다 깨끗하거나 다르게 들릴 수 있어요")
            Button("빼기") { model.toggleMute(p.part) }
                .buttonStyle(OutlineButtonStyle(on: muted))
                .help("Suno가 나눈 나머지 소리만 들어요")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .disabled(!model.loadedStems.contains(p.part))
    }
}

/// 곡 점검: problems common in AI songs, measured over the whole song. Findings are suggestions: 듣기 (tap the
/// row), 짚기 (becomes a mark with the proposed band and cards, rendered right away) or 아니에요.
private struct CheckupSection: View {
    @ObservedObject var model: AppModel
    @State private var opened: Bool?
    @State private var all = false

    var body: some View {
        let list = model.shownFindings
        let places = list.filter(\.isPlace), notes = list.filter { !$0.isPlace }
        // folded while a mark is open, so its details stay in view; the user's own choice wins
        let open = opened ?? (model.selectedMarkID == nil && (model.checkup == nil || !list.isEmpty))
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Button { opened = !open } label: {
                    HStack(spacing: 6) {
                        Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 7, height: 9)
                            .rotationEffect(.degrees(open ? 90 : 0))
                        Text("곡 점검").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                        if !list.isEmpty {
                            Text("\(list.count)").font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                if model.checkingUp {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("점검하는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                } else if model.checkup != nil {
                    Button("다시 점검") { model.runCheckup() }
                        .buttonStyle(TextButtonStyle())
                        .help("곡을 고친 뒤 다시 재요. 아니라고 한 것은 다시 나오지 않아요")
                }
            }
            if open {
                if model.checkup == nil {
                    Text("AI 곡에 흔한 문제를 곡 전체에서 찾아 봐요. 따가운 ㅅ·ㅈ·ㅊ, 계속 울리는 소리, 반복 구간끼리 다른 크기, 잘린 소리, 갑자기 끝나는 곳 같은 것들이에요.")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.checkingUp {
                        Button("점검하기") { model.runCheckup() }
                            .buttonStyle(OutlineButtonStyle())
                            .help("곡 전체를 재요. 소리는 바꾸지 않고, 찾은 곳을 들어 보고 정하게 보여 줘요")
                    }
                } else {
                    if places.isEmpty && notes.isEmpty {
                        Text("이 점검으로는 찾지 못했어요. 그래도 귀에 걸리는 곳이 있으면 짚어 주세요.")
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
                            Button(all ? String(localized: "줄여 보기") : String(localized: "\(places.count - 5)곳 더 보기")) { all.toggle() }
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
                            Button("알겠어요") { model.dismissFinding(f) }.buttonStyle(TextButtonStyle(size: 11.5))
                        }
                    }
                    if let checks = model.checkup?.checks {
                        Text("잰 것: \(checks.filter(\.ran).map { Names.check($0.check, fallback: $0.name) }.joined(separator: ", "))")
                            .font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

private struct FindingRow: View {
    @ObservedObject var model: AppModel
    let f: Finding

    var body: some View {
        let heard = f.start.map { s in model.isHearing(s, min(f.end ?? s, s + 6)) } ?? false
        HStack(spacing: 10) {
            PlayGlyph(playing: false)
                .fill(Color(heard ? Theme.ink : Theme.sub).opacity(heard ? 1 : 0.55))
                .frame(width: 9, height: 9)
                .frame(width: 12, height: 17)
            VStack(alignment: .leading, spacing: 2) {
                Text(f.shownTitle).font(.system(size: 12.5, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "\(Fmt.time(f.start ?? 0)) · \(f.shownDetail)")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Button("아니에요") { model.dismissFinding(f) }
                .buttonStyle(TextButtonStyle(size: 11.5))
                .help("문제가 아니에요. 목록에서 빼요")
            Button("짚기") { model.acceptFinding(f) }
                .buttonStyle(OutlineButtonStyle())
                .help(f.chain == nil ? String(localized: "이 곳을 짚어요. 고치는 건 AI에게 부탁하거나 카드로 해요")
                                     : String(localized: "이 곳을 짚고, 맞는 카드로 고친 소리를 바로 만들어요"))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(heard ? Color(Theme.panel) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { model.listenFinding(f) }
        .help("눌러서 원본을 이 자리에서 들어요")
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
        let tooLong = mark.end - mark.start > AppModel.similarMaxLength
        let open = opened || searching
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Button { opened.toggle() } label: {
                    HStack(spacing: 6) {
                        Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 7, height: 9)
                            .rotationEffect(.degrees(open ? 90 : 0))
                        Text("같은 소리 찾기").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                        if !list.isEmpty {
                            Text("\(list.count)").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(searching)
                .help("같은 소리가 곡의 다른 데서도 나는지 찾아요")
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
                        .help("이 소리와 비슷하게 튀는 곳을 곡 전체에서 찾아요. 찾은 곳은 들어 보고 직접 짚어요")
                } else if !tooLong {
                    Button("다시 찾기") { model.findSimilar(mark.id) }
                        .buttonStyle(TextButtonStyle())
                        .disabled(model.searchingMarkID != nil)
                        .help("짚은 곳을 옮겼으면 다시 찾아요. 아니라고 한 곳은 다시 나오지 않아요")
                }
            }
            if !open {
                EmptyView()
            } else if tooLong {
                Text("1초보다 짧게 짚은 소리만 찾을 수 있어요.")
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            } else if let search {
                if let t = search.template, t.count == 2 {
                    HStack(spacing: 6) {
                        Text("이 소리로 찾았어요: \(Fmt.time(t[0], ms: true))").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        Button(model.isHearing(t[0], t[1]) ? String(localized: "듣는 중") : String(localized: "듣기")) { model.listenAt(t[0], t[1]) }
                            .buttonStyle(TextButtonStyle(size: 11, ink: true))
                            .help("엔진이 기준으로 쓴 소리예요. 짚은 소리와 다르면 짚은 곳을 그 소리에 맞게 옮기고 다시 찾아요")
                    }
                }
                if list.isEmpty {
                    Text(search.suggestions.isEmpty ? String(localized: "비슷한 곳을 찾지 못했어요.") : String(localized: "찾은 곳을 모두 확인했어요."))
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
                        Text("ㅅ·ㅊ 발음이나 심벌처럼 비슷하게 튀는 다른 소리도 섞여 있어요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if list.count > 1 {
                            Button("모두 짚기") { model.acceptAllSuggestions(from: mark.id) }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                                .help("남은 \(list.count)곳을 모두 이 짚은 곳처럼 짚어요")
                        }
                    }
                }
                if !model.lastAcceptedAll.isEmpty {
                    Button("방금 짚은 \(model.lastAcceptedAll.count)곳 되돌리기") { model.undoAcceptAll() }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                }
            } else {
                Text("같은 소리가 다른 데서도 나면, 곡 전체에서 찾아 줘요.")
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
                .fill(Color(heard ? Theme.ink : Theme.sub).opacity(heard ? 1 : 0.55))
                .frame(width: 9, height: 9)
                .frame(width: 12, height: 17)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.describe(s.start, s.end)).font(.system(size: 12.5, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).lineLimit(1)
                Text(heard ? String(localized: "듣는 중 · \(Fmt.time(s.start))") : Fmt.time(s.start))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
            Spacer(minLength: 6)
            Button("아니에요") { model.dismissSuggestion(s) }
                .buttonStyle(TextButtonStyle(size: 11.5))
                .help("같은 소리가 아니에요. 목록에서 빼요")
            Button("짚기") { model.acceptSuggestion(s, from: markID) }
                .buttonStyle(OutlineButtonStyle())
                .help("이 곳도 같은 문제로 짚어요")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(heard ? Color(Theme.panel) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { model.listenAt(s.start, s.end) }
        .help("눌러서 원본을 이 자리에서 반복해 들어요")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.describe(s.start, s.end))
    }
}

/// Two ways to ask: flag the spot in the app (Claude reads it with get_requests), or copy a sentence to paste.
private struct AskClaude: View {
    @ObservedObject var model: AppModel
    let mark: Mark

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if mark.requested == nil {
                HStack(spacing: 8) {
                    Button("고쳐 달라고 하기") { model.request(mark.id) }
                        .buttonStyle(PrimaryButtonStyle())
                        .help("이 짚은 곳을 부탁 목록에 올려요. 연결한 AI(Claude Code, Codex 등)에 \"부탁한 곳 고쳐 줘\"라고 하면 읽어 가요")
                    Button("보낼 말 복사") { model.copyRequest(mark) }
                        .buttonStyle(OutlineButtonStyle())
                        .help("AI에 붙여 넣을 문장을 복사해요")
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("부탁했어요").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    Spacer()
                    Button("보낼 말 복사") { model.copyRequest(mark) }.buttonStyle(TextButtonStyle())
                    Button("부탁 취소") { model.cancelRequest(mark.id) }.buttonStyle(TextButtonStyle())
                }
                if model.answers(to: mark) == 0 {
                    Text("연결한 AI에 \"부탁한 곳 고쳐 줘\"라고 하면 고친 소리가 아래에 생겨요.")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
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

/// One sound at a spot: the original (no members), a fixed version, or one recipe at several strengths
/// with a 약하게 | 보통 | 세게 switch. Clicking the row plays it there (the playing row is shaded);
/// 고르기 on the right is the separate decision, and 골랐어요 clicked again undoes it. While a fixed version
/// plays, 뺀 소리 듣기 plays what it took out: voice or drums in there mean the fix was too strong.
private struct ListenRow: View {
    @ObservedObject var model: AppModel
    let members: [Candidate]
    let markID: String?
    let chosenID: String?
    let choose: ((Candidate?) -> Void)?

    /// The member shown: the one playing, else the chosen one, else 보통, else the first.
    private var current: Candidate? {
        members.first { $0.slot != nil && $0.slot == model.activeSlot }
            ?? members.first { $0.id == chosenID }
            ?? members.first { $0.strengthLevel == .normal }
            ?? members.first
    }

    var body: some View {
        let c = current
        let slot = c?.slot ?? 0
        let playable = c == nil || c?.slot != nil   // past 9 fixed versions there is no key to play it on
        let ready = playable && (c == nil || model.loadedSlots.contains(slot))
        let heard = playable && model.activeSlot == slot
        let removed = heard && c != nil && model.hearingRemoved
        let chosen = c == nil ? chosenID == "original" : chosenID == c?.id
        let title = c.map { members.count > 1 ? $0.shownLabel : model.title(of: $0) } ?? String(localized: "원본")
        HStack(alignment: .top, spacing: 10) {
            PlayGlyph(playing: false)
                .fill(Color(heard ? Theme.ink : Theme.sub).opacity(heard ? 1 : 0.55))
                .frame(width: 9, height: 9)
                .frame(width: 12, height: 17)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 13, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).lineLimit(2)
                if members.count > 1, let c {
                    Segmented(items: members.map { ($0.id, $0.strengthLevel?.label ?? $0.shownLabel) },
                              selection: Binding(get: { c.id }, set: { id in
                                  if let m = members.first(where: { $0.id == id }) {
                                      model.listen(to: m, at: markID, removed: nil)
                                  }
                              }), compact: true)
                    .help("세기만 바꿔 들어요. 뺀 소리를 듣는 중이면 그대로 뺀 소리로 바꿔요")
                    if let other = members.first(where: { $0.id == chosenID }), other.id != c.id {
                        Text("골랐어요: \(other.strengthLevel?.label ?? other.shownLabel)")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    }
                }
                if heard, let c {
                    HStack(spacing: 8) {
                        Text(removed ? String(localized: "뺀 소리 듣는 중") : String(localized: "듣는 중")).font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        Button(removed ? String(localized: "고친 소리 듣기") : String(localized: "뺀 소리 듣기")) {
                            model.listen(to: c, at: markID, removed: !removed)
                        }
                        .buttonStyle(TextButtonStyle(size: 11, ink: true))
                        .help(removed ? String(localized: "고친 소리로 돌아가요 (R)") : String(localized: "원본에서 이 고친 소리가 뺀 것만 들어요. 목소리나 악기가 들리면 너무 세게 고친 거예요 (R)"))
                    }
                    if removed {
                        Text("목소리나 악기가 들리면 너무 세게 고친 거예요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if heard {
                    Text("듣는 중").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                }
                if let c, c.chain != nil, c.cards != true, c.mark_id != nil {
                    Button("카드로 열기") { model.openCards(from: c) }
                        .buttonStyle(TextButtonStyle(size: 11, ink: true))
                        .help("이 소리를 만든 카드 설정을 위의 카드로 고치기로 가져와요. 세기를 바꿔 다시 만들 수 있어요")
                }
                if let c, c.melodyChanged {
                    Text(Self.melodyWarning(c))
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Color(Theme.accent))
                        .fixedSize(horizontal: false, vertical: true)
                        .help("바뀐 곳에서 원본과 음높이 그림을 비교했더니 달라요. 이 고친 소리는 음이 바뀌었을 수 있어요")
                }
            }
            Spacer(minLength: 6)
            Group {
                if !playable {
                    Text("들을 자리 없음").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                } else if !ready {
                    ProgressView().controlSize(.small)
                } else if chosen, let id = markID {
                    Button { model.reopen(id) } label: {
                        Text("골랐어요").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.fixed))
                    }
                    .buttonStyle(.plain)
                    .help("다시 누르면 고르기를 취소해요")
                } else if let choose {
                    Button("고르기") { choose(c) }
                        .buttonStyle(OutlineButtonStyle())
                        .help(c == nil ? String(localized: "고치지 않고 원본 그대로 둬요") : String(localized: "이 소리로 정해요"))
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(heard ? Color(Theme.panel) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { if ready || !playable { model.listen(to: c, at: markID) } }
        .help(help(c, slot: slot))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(heard ? (removed ? String(localized: "\(title), 뺀 소리 듣는 중") : String(localized: "\(title), 듣는 중")) : title)
    }

    static func melodyWarning(_ c: Candidate) -> String {
        let spans = (c.melody?.differs ?? []).filter { $0.count == 2 }
        guard let first = spans.first else { return String(localized: "멜로디가 달라졌을 수 있어요") }
        let more = spans.count > 1 ? String(localized: " 외 \(spans.count - 1)곳") : ""
        return String(localized: "멜로디가 달라졌을 수 있어요 (\(Fmt.time(first[0]))–\(Fmt.time(first[1]))\(more))")
    }

    private func help(_ c: Candidate?, slot: Int) -> String {
        var parts: [String] = []
        if let n = c?.shownNote, !n.isEmpty { parts.append(n) }
        parts.append(slot == 0 ? String(localized: "0 키로도 들을 수 있어요") : String(localized: "\(slot) 키로도 들을 수 있어요"))
        return parts.joined(separator: "\n")
    }
}
