import SwiftUI

/// One window: a top bar, the timeline, and on the right the marked spots.
/// Flow: listen → 짚기 → ask Claude (in the app, or by pasting a sentence) → listen at the spot → 고르기.
struct ContentView: View {
    @ObservedObject var model: AppModel
    @AppStorage("introSeen") private var introSeen = false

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
        .background(Color(Theme.bg))
        .overlay { if model.root == nil { EmptyProject(model: model) } }
        .onChange(of: model.marks.count) { _, n in if n > 0 { introSeen = true } }
    }
}

// MARK: top bar

private struct TopBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var clock: PlayClock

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
            .help(model.isPlaying ? "멈추기 (Space)" : "재생 (Space)")
            .accessibilityLabel(model.isPlaying ? "멈추기" : "재생")

            Text(Fmt.time(clock.time))
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(Color(Theme.ink))
                .frame(width: 58, alignment: .leading)

            // what is heard right now; a click flips between the original and the last fixed version
            Button { model.toggleAB() } label: {
                HStack(spacing: 6) {
                    Text("듣는 소리").foregroundStyle(Color(Theme.sub))
                    Text(model.heardLabel)
                        .fontWeight(model.activeSlot == 0 ? .regular : .semibold)
                        .lineLimit(1)
                }
            }
            .buttonStyle(OutlineButtonStyle(on: model.activeSlot != 0))
            .frame(maxWidth: 300, alignment: .leading)
            .disabled(model.candidates.isEmpty)
            .help("누르면 원본과 마지막에 들은 고친 소리를 오가요 (` 키)")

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
                        ForEach(Array(loose.enumerated()), id: \.element.id) { i, c in
                            if i > 0 { RowDivider() }
                            ListenRow(model: model, title: c.label, candidate: c, markID: nil, chosen: false, choose: nil)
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
                Text(mark.kind.label).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            }
            Spacer(minLength: 6)
            Text(Self.label(state))
                .font(.system(size: 11.5, weight: state == .chosen || state == .keptOriginal ? .semibold : .regular))
                .foregroundStyle(Color(state == .chosen || state == .keptOriginal ? Theme.ink : Theme.sub))
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { model.selectMark(selected ? nil : mark.id) }
        .help(selected ? "다시 누르면 닫혀요" : "")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    static func label(_ s: AppModel.MarkState) -> String {
        switch s {
        case .fresh: return "부탁 전"
        case .requested: return "부탁했어요"
        case .fixes(let n): return "고친 소리 \(n)개"
        case .chosen: return "골랐어요"
        case .keptOriginal: return "원본 그대로"
        }
    }
}

/// The open spot: what is wrong, how hard to fix it, the user's note, asking Claude, and listening.
private struct MarkDetail: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var note = ""
    @State private var editingID = ""

    var body: some View {
        let fixes = model.candidates(for: mark.id)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                LabeledRow("문제") {
                    Segmented(items: MarkKind.allCases.map { ($0, $0.label) },
                              selection: Binding(get: { mark.kind }, set: { model.setKind(mark.id, $0) }), compact: true)
                }
                LabeledRow("고칠 세기") {
                    Segmented(items: MarkAmount.allCases.map { ($0, $0.label) },
                              selection: Binding(get: { mark.amount }, set: { v in model.updateMark(mark.id) { $0.amount = v } }),
                              compact: true)
                }
                .help("Claude가 얼마나 세게 고칠지")
            }

            // the one hand-drawn touch: the user's own note, on a slip of paper
            ZStack(alignment: .topLeading) {
                if note.isEmpty {
                    Text("메모").font(Theme.hand(16)).foregroundStyle(Color(Theme.paperInk).opacity(0.4))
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
                    Text("골랐어요").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    Text(chosen).font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                    Spacer()
                    Button("다시 고르기") { model.reopen(mark.id) }.buttonStyle(TextButtonStyle())
                }
            } else {
                AskClaude(model: model, mark: mark)
            }

            Text("들어 보기").font(.system(size: 13, weight: .semibold)).padding(.top, 2)
            VStack(spacing: 0) {
                ListenRow(model: model, title: "원본", candidate: nil, markID: mark.id,
                          chosen: mark.chosen_candidate_id == "original", choose: { model.choose(nil, for: mark.id) })
                ForEach(fixes) { c in
                    RowDivider()
                    ListenRow(model: model, title: c.label, candidate: c, markID: mark.id,
                              chosen: mark.chosen_candidate_id == c.id, choose: { model.choose(c, for: mark.id) })
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(Theme.line), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))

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
    }

    private func sync() { editingID = mark.id; note = mark.note }

    private func commitNote() {
        guard editingID == mark.id, note != mark.note else { return }
        let n = note
        model.updateMark(mark.id) { $0.note = n }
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
                        .help("이 짚은 곳을 부탁 목록에 올려요. Claude Code에 \"부탁한 곳 고쳐 줘\"라고 하면 읽어 가요")
                    Button("보낼 말 복사") { model.copyRequest(mark) }
                        .buttonStyle(OutlineButtonStyle())
                        .help("Claude Code에 붙여 넣을 문장을 복사해요")
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("부탁했어요").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    Spacer()
                    Button("보낼 말 복사") { model.copyRequest(mark) }.buttonStyle(TextButtonStyle())
                    Button("부탁 취소") { model.cancelRequest(mark.id) }.buttonStyle(TextButtonStyle())
                }
                if model.answers(to: mark) == 0 {
                    Text("Claude Code에 \"부탁한 곳 고쳐 줘\"라고 하면 고친 소리가 아래에 생겨요.")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct LabeledRow<Content: View>: View {
    let label: String
    @ViewBuilder var content: Content
    init(_ label: String, @ViewBuilder content: () -> Content) { self.label = label; self.content = content() }
    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 12)).foregroundStyle(Color(Theme.sub)).frame(width: 52, alignment: .leading)
            content
        }
    }
}

/// One sound at a spot. Clicking the row plays it there (the playing row is shaded and says 듣는 중);
/// 고르기 on the right is the separate decision, and 골랐어요 clicked again undoes it.
private struct ListenRow: View {
    @ObservedObject var model: AppModel
    let title: String
    let candidate: Candidate?
    let markID: String?
    let chosen: Bool
    let choose: (() -> Void)?

    var body: some View {
        let slot = candidate?.slot ?? 0
        let playable = candidate == nil || candidate?.slot != nil   // past 9 fixed versions there is no key to play it on
        let ready = playable && (candidate == nil || model.loadedSlots.contains(slot))
        let heard = playable && model.activeSlot == slot
        HStack(spacing: 10) {
            PlayGlyph(playing: false)
                .fill(Color(heard ? Theme.ink : Theme.sub).opacity(heard ? 1 : 0.55))
                .frame(width: 9, height: 9)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).lineLimit(2)
                if heard { Text("듣는 중").font(.system(size: 11)).foregroundStyle(Color(Theme.sub)) }
            }
            Spacer(minLength: 6)
            if !playable {
                Text("들을 자리 없음").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            } else if !ready {
                ProgressView().controlSize(.small)
            } else if chosen, let id = markID {
                Button { model.reopen(id) } label: {
                    Text("골랐어요").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                }
                .buttonStyle(.plain)
                .help("다시 누르면 고르기를 취소해요")
            } else if let choose {
                Button("고르기", action: choose)
                    .buttonStyle(OutlineButtonStyle())
                    .help(candidate == nil ? "고치지 않고 원본 그대로 둬요" : "이 소리로 정해요")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(heard ? Color(Theme.panel) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { if ready || !playable { model.listen(to: candidate, at: markID) } }
        .help(help(slot: slot))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(heard ? "\(title), 듣는 중" : title)
    }

    private func help(slot: Int) -> String {
        var parts: [String] = []
        if let n = candidate?.note, !n.isEmpty { parts.append(n) }
        parts.append(slot == 0 ? "0 키로도 들을 수 있어요" : "\(slot) 키로도 들을 수 있어요")
        return parts.joined(separator: "\n")
    }
}
