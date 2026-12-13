import AfterTakeCore
import AppKit
import SwiftUI

/// 쉽게 다듬기 (2026-12-13): the song screen for someone who has never used an audio tool (the people the app is
/// for: adults new to Suno). They are asked for two things only: to notice a sound that bothers them, and to say
/// whether the fixed version is better. Finding the place, naming the treatment and setting its strength are the
/// app's. The song, its markers and fixed versions are the detailed side's own, so the switch loses nothing.
/// Its look is the app's plain one, a size up: text from 14.5 pt, buttons 36 pt tall.
enum Easy {
    static let body: CGFloat = 14.5
    static let button: CGFloat = 36
    static let bigButton: CGFloat = 44
    static let paneWidth: CGFloat = 392
}

/// The easy side's buttons, three kinds only: `primary` (ink), `plain` (outlined) and `quiet` (a small text
/// button). `big`: the page's deciding buttons.
struct EasyButtonStyle: ButtonStyle {
    enum Kind { case primary, plain, quiet }
    var kind: Kind = .plain
    var wide = false
    var big = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: big ? 12 : 10, style: .continuous)
        let ink: Color = switch kind {
        case .primary: Color(Theme.primaryInk)
        case .quiet: Color(Theme.textButton)
        case .plain: Color(Theme.ink)
        }
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.72) {
            configuration.label
                .font(.system(size: big ? 15.5 : 14.5, weight: kind == .quiet ? .medium : .semibold))
                .foregroundStyle(ink)
                .lineLimit(1)
                .padding(.horizontal, kind == .quiet ? 8 : big ? 18 : 14)
                .frame(maxWidth: wide ? .infinity : nil)
                .frame(height: big ? Easy.bigButton : Easy.button)
                .background {
                    switch kind {
                    case .primary: shape.fill(Color(Theme.ink))
                    case .plain: shape.fill(Color(Theme.lane))
                    case .quiet: shape.fill(Color.clear)
                    }
                }
                .overlay { if kind == .plain { shape.strokeBorder(Color(Theme.edge), lineWidth: 1) } }
                .contentShape(Rectangle())
        }
        .opacity(enabled ? 1 : 0.4)
    }
}

/// A two- or three-way switch in the easy side's size: the grey groove with a white cell. `wide`: across the pane.
struct EasySwitch<T: Hashable>: View {
    let items: [(T, String)]
    @Binding var selection: T
    var wide = false
    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.0) { value, label in
                let on = value == selection
                Button { selection = value } label: {
                    Text(label)
                        .font(.system(size: 14.5, weight: on ? .semibold : .medium))
                        .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: wide ? .infinity : nil)
                        .frame(height: 34)
                        .background(SegmentCell(on: on, radius: 9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .studioWell(radius: 12)
        .fixedSize(horizontal: !wide, vertical: true)
    }
}

/// A grey group of rows, parted by a line that starts at the rows' text.
struct EasyGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(Theme.well)))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct EasyRowLine: View {
    var body: some View { Rectangle().fill(Color(Theme.groupLine)).frame(height: 1) }
}

/// The two sides of the song screen as two cards to choose from (the first-time question and 설정). They are not a
/// switch in the bar: the user found the screen changing under a press there strange (2026-12-13), and which side
/// one works on is a choice made once, not a view flipped while working.
struct SideCards: View {
    @ObservedObject var model: AppModel
    /// The first-time question has no side chosen yet: neither card is marked.
    var marksCurrent = true
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            card(easy: true, title: String(localized: "쉽게 다듬기"),
                 text: String(localized: "처음이라면 이쪽이에요. 앱이 거슬릴 만한 곳을 찾아 주고, 버튼 몇 개로 고쳐요."))
            card(easy: false, title: String(localized: "자세히 고치기"),
                 text: String(localized: "파형과 스펙트로그램을 보며 직접 고치거나 AI에게 맡겨요. 모든 도구가 있어요."))
        }
        .fixedSize(horizontal: false, vertical: true)   // both cards as tall as the taller one, no taller
    }

    private func card(easy: Bool, title: String, text: String) -> some View {
        let on = marksCurrent && model.songEasy == easy
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button { model.chooseSide(easy: easy) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 19, weight: .bold)).foregroundStyle(Color(Theme.ink))
                    Spacer(minLength: 0)
                    if marksCurrent {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(Color(on ? Theme.ink : Theme.edge))
                            .accessibilityHidden(true)
                    }
                }
                Text(text).font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub))
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !marksCurrent {
                    // the first-time question: the card says it is the thing to press
                    Text("이 화면으로 시작")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(Color(easy ? Theme.primaryInk : Theme.ink))
                        .padding(.horizontal, 16)
                        .frame(height: Easy.bigButton)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(easy ? Theme.ink : Theme.lane)))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(Theme.edge).opacity(easy ? 0 : 1), lineWidth: 1))
                        .padding(.top, 10)
                        .accessibilityHidden(true)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(shape.fill(Color(Theme.surface)))
            .overlay(shape.strokeBorder(Color(on ? Theme.ink : Theme.edge), lineWidth: on ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(text)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The first time the app opens: which side to work on, asked once, before anything else is on screen.
struct SideChooser: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            VStack(alignment: .leading, spacing: 0) {
                Text("AfterTake").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                Text("어떤 화면으로 시작할까요?").font(.system(size: 26, weight: .bold)).foregroundStyle(Color(Theme.ink))
                    .padding(.top, 4)
                SideCards(model: model, marksCurrent: false).padding(.top, 22)
                Text("나중에 설정(⌘,)에서 바꿀 수 있어요. 어느 쪽에서 하든 마커와 수정본은 같아요.")
                    .font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 16)
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, 28)
            Spacer(minLength: 20)
        }
        // the window's least size is asked of its content at no width at all, where wrapping text is one letter wide
        // and thousands of points tall: without a floor of its own this screen pushed the window past the display
        .frame(minWidth: 960, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
        .background(Color(Theme.canvas))
    }
}

/// 설정… (⌘,).
/// 설정… on the screen itself (the owner, 2026-12-13: "설정이 화면에서도 열 수 있었음 좋겠어"): the same window
/// as ⌘,. The side (쉽게 다듬기 / 자세히 고치기) is chosen there, so it has to be findable without the menu bar.
struct SettingsButton: View {
    /// The word (the easy side's bar) or a gear (the detailed bar, the start screen).
    var words = false
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if words {
            Button("설정") { openSettings() }
                .buttonStyle(EasyButtonStyle(kind: .quiet))
                .help("설정을 열어요. 쉽게 다듬기와 자세히 고치기를 여기서 바꿔요 (⌘,)")
        } else {
            IconButton(symbol: "gearshape", help: String(localized: "설정 (⌘,)")) { openSettings() }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("노래 화면").font(.system(size: 17, weight: .bold)).foregroundStyle(Color(Theme.ink))
            SideCards(model: model).padding(.top, 12)
            Text("바꾸면 열려 있는 노래 화면이 바로 바뀌어요. 마커와 수정본은 그대로예요.")
                .font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true).padding(.top, 14)
        }
        .padding(24)
        .frame(width: 640)
        .background(Color(Theme.canvas))
    }
}

private struct EasyClock: View {
    @ObservedObject var clock: PlayClock
    let duration: Double
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(Fmt.clock(clock.time)).font(Theme.digits(20, weight: .bold)).foregroundStyle(Color(Theme.ink))
            Text(verbatim: "/ \(Fmt.clock(duration))").font(Theme.digits(14)).foregroundStyle(Color(Theme.sub))
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// The way out of a song, at the left end of both sides' bars: the start screen, with the recent songs on it.
struct SongListButton: View {
    @ObservedObject var model: AppModel
    var size: CGFloat = 14
    var body: some View {
        Button { model.closeProject() } label: {
            HStack(spacing: 5) {
                Chevron().stroke(Color(Theme.textButton), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    .frame(width: 5, height: 9).rotationEffect(.degrees(180))
                Text("곡 목록").font(.system(size: size, weight: .medium)).foregroundStyle(Color(Theme.textButton)).lineLimit(1)
            }
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("이 곡을 닫고 곡 목록으로 가요. 작업은 그대로 남아요")
        .accessibilityLabel(String(localized: "곡 목록"))
    }
}

/// The easy side's bar: the way back, what is open, play, where the song is, the one way to mark a place, and
/// saving the result.
struct EasyTopBar: View {
    @ObservedObject var model: AppModel
    @State private var helpShown = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(title: true, help: true)
            bar(title: false, help: true)
            bar(title: false, help: false)
        }
        .padding(.horizontal, 20)
        .frame(height: 64)
        .studioBar()
        .sheet(isPresented: $helpShown) { EasyHelpSheet { helpShown = false } }
    }

    private func bar(title: Bool, help: Bool) -> some View {
        let chosen = model.chosenFixes.count, waiting = model.markCounts.toChoose
        return HStack(spacing: 12) {
            SongListButton(model: model)
            if title {
                Text(model.title).font(.system(size: 17, weight: .bold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                    .frame(maxWidth: 240, alignment: .leading)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 4).frame(maxWidth: 28)
            HStack(spacing: 4) {
                Button { model.goToStart() } label: {
                    Image(systemName: "backward.end.fill").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                        .frame(width: 34, height: Easy.button)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("처음으로 (Home)")
                .accessibilityLabel(String(localized: "처음으로"))
                Button { model.togglePlay() } label: {
                    PlayGlyph(playing: model.isPlaying)
                        .fill(Color(Theme.primaryInk))
                        .frame(width: 13, height: 13)
                        .frame(width: 50, height: Easy.button)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.ink)))
                }
                .buttonStyle(.plain)
                .help(model.isPlaying ? String(localized: "일시정지 (Space)") : String(localized: "재생 (Space)"))
                .accessibilityLabel(model.isPlaying ? String(localized: "일시정지") : String(localized: "재생"))
            }
            EasyClock(clock: model.clock, duration: model.duration)
            Spacer(minLength: 4)
            Button { model.performUndo() } label: {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color(Theme.textButton))
                    .frame(width: 32, height: Easy.button)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!model.canUndo)
            .opacity(model.canUndo ? 1 : 0.35)
            .help("방금 작업 되돌리기 (⌘Z)")
            .accessibilityLabel(String(localized: "되돌리기"))
            if help {
                Button("사용법") { helpShown = true }.buttonStyle(EasyButtonStyle(kind: .quiet))
                SettingsButton(words: true)
            }
            Button("고친 곡 저장…") { model.showSaveSheet = true }
                .buttonStyle(EasyButtonStyle(kind: chosen > 0 && waiting == 0 ? .primary : .plain))
                .disabled(model.masterWork != nil)
                .help("고른 수정본을 넣어 새 파일로 저장해요. 원본 파일은 그대로 남아요 (⌘S)")
        }
    }
}

/// 사용법: the whole easy side in four lines.
private struct EasyHelpSheet: View {
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("사용법").font(.system(size: 20, weight: .bold))
                Spacer()
                Button("닫기", action: close).buttonStyle(EasyButtonStyle()).keyboardShortcut(.cancelAction)
            }
            step(1, String(localized: "들어 보기"), String(localized: "재생 버튼을 눌러 곡을 들어요. 그동안 앱도 곡을 훑어서 거슬릴 만한 곳을 오른쪽에 적어 둬요."))
            step(2, String(localized: "거슬리는 곳 알려 주기"), String(localized: "오른쪽 목록에서 고쳐 보기를 누르거나, 파형에서 거슬리는 부분을 마우스로 끌어 표시하세요."))
            step(3, String(localized: "들어 보고 고르기"), String(localized: "원본과 수정본을 번갈아 눌러 들어 보고, 수정본이 나으면 이걸로 선택, 아니면 원본 유지를 누르세요."))
            step(4, String(localized: "저장"), String(localized: "다 골랐으면 고친 곡 저장…을 누르세요. 새 파일이 만들어지고 원본 파일은 그대로 남아요."))
            Text("가사나 발음, 멜로디를 바꾸려면 그 부분을 직접 부르거나 Suno에서 다시 만들어 보세요.")
                .font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
            Text("파형과 모든 도구가 있는 화면은 설정(⌘,)에서 자세히 고치기를 고르면 나와요.")
                .font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
        }
        .padding(26)
        .frame(width: 540)
        .background(Color(Theme.surface))
    }

    private func step(_ n: Int, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(verbatim: "\(n)").font(.system(size: 15, weight: .bold)).foregroundStyle(Color(Theme.ink))
                .frame(width: 28, height: 28)
                .overlay(Circle().strokeBorder(Color(Theme.edge), lineWidth: 1.5))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 17, weight: .bold)).foregroundStyle(Color(Theme.ink))
                Text(text).font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: the side panel

/// The easy side's panel: one heading and one list. No bar of its own, no line under the heading, no bottom bar
/// (고친 곡 저장… is in the top bar): the panel is a page of the same white as the song beside it.
struct EasyPanel: View {
    @ObservedObject var model: AppModel
    @State private var allFindings = false
    static let inset: CGFloat = 22

    var body: some View {
        VStack(spacing: 0) {
            if let m = model.selectedMark {
                back(m)
                EasyMarkPage(model: model, mark: m).id(m.id)
            } else {
                resting
            }
        }
        .background(Color(Theme.panel))
        // the app listens first: a song never checked is checked as it opens (not straight away: the song's own
        // files are still being read)
        .task(id: model.root) {
            try? await Task.sleep(for: .milliseconds(700))
            model.easyOpened()
        }
        .onChange(of: model.root) { _, _ in allFindings = false }
    }

    private func back(_ m: Mark) -> some View {
        HStack(spacing: 8) {
            Button { model.selectMark(nil) } label: {
                HStack(spacing: 5) {
                    Chevron().stroke(Color(Theme.textButton), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .frame(width: 5, height: 9).rotationEffect(.degrees(180))
                    Text("거슬릴 만한 곳").font(.system(size: 14, weight: .medium)).foregroundStyle(Color(Theme.textButton))
                }
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("목록으로 돌아가요 (Esc)")
            .accessibilityLabel(String(localized: "목록으로"))
            Spacer(minLength: 6)
            Text("마커 \(model.number(of: m))").font(.system(size: 13.5)).foregroundStyle(Color(Theme.sub))
        }
        .lineLimit(1)
        .padding(.horizontal, Self.inset).padding(.top, 14)
    }

    private var resting: some View {
        // what waits on the person first: markers still to decide, then the places the app found (they can be heard,
        // most of them fixed); then what is only told about the whole song; last, what is finished
        let all = model.shownFindings
        let places = all.filter(\.isPlace), notes = all.filter { !$0.isPlace }
        let shown = allFindings ? places : Array(places.prefix(4))
        let waiting = model.marks.filter { !EasyMarkPage.stateText(model, $0).done }
        let done = model.marks.filter { EasyMarkPage.stateText(model, $0).done }
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("거슬릴 만한 곳").font(.system(size: 20, weight: .bold)).foregroundStyle(Color(Theme.ink))
                        .accessibilityAddTraits(.isHeader)
                    intro(found: places.count, waiting: waiting.count).padding(.top, 6)
                    if !waiting.isEmpty || !shown.isEmpty {
                        EasyGroup {
                            ForEach(Array(waiting.enumerated()), id: \.element.id) { i, m in
                                if i > 0 { EasyRowLine() }
                                EasyMarkRow(model: model, mark: m)
                            }
                            ForEach(Array(shown.enumerated()), id: \.element.id) { i, f in
                                if i > 0 || !waiting.isEmpty { EasyRowLine() }
                                EasyFindingRow(model: model, f: f)
                            }
                        }
                        .padding(.top, 18)
                    }
                    if places.count > shown.count {
                        Button("\(places.count - shown.count)곳 더 보기") { allFindings = true }
                            .buttonStyle(EasyButtonStyle(kind: .quiet))
                            .padding(.top, 6)
                    }
                    ForEach(notes) { f in
                        EasyGroup { EasySongNote(model: model, f: f) }.padding(.top, 12)
                    }
                    // how a place of one's own is added (there is no button for it): said once, in the list or,
                    // when the list is empty, in the line under the heading
                    if model.checkingUp || model.checkup == nil || !waiting.isEmpty || !places.isEmpty {
                        Text("다른 곳이 거슬리면 파형에서 그 부분을 끌어 표시하세요.")
                            .font(.system(size: 13.5)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 16).padding(.leading, 4)
                    }
                    if !done.isEmpty {
                        HStack {
                            Text("끝난 곳").font(.system(size: 13.5)).foregroundStyle(Color(Theme.sub))
                            Spacer()
                            Button("발매 전 점검표…") { model.showReleaseChecklist = true }
                                .buttonStyle(TextButtonStyle(size: 13.5))
                        }
                        .padding(.top, 24).padding(.leading, 4)
                        EasyGroup {
                            ForEach(Array(done.enumerated()), id: \.element.id) { i, m in
                                if i > 0 { EasyRowLine() }
                                EasyMarkRow(model: model, mark: m)
                            }
                        }
                        .padding(.top, 8)
                    }
                }
                .padding(.horizontal, Self.inset).padding(.top, 22).padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            EasyDeletedBar(model: model)
        }
    }

    @ViewBuilder private func intro(found: Int, waiting: Int) -> some View {
        if model.checkingUp {
            HStack(alignment: .top, spacing: 10) {
                ProgressView().controlSize(.small).padding(.top, 2)
                Text("앱이 곡을 먼저 들어 보고 있어요. 1분쯤 걸려요. 그동안 곡을 들어 보세요.")
                    .font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
            }
        } else if model.checkup == nil {
            VStack(alignment: .leading, spacing: 12) {
                Text("앱이 곡을 먼저 들어 보고 거슬릴 만한 곳을 찾아 줘요.")
                    .font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
                Button("곡 점검 시작") { model.runCheckup() }.buttonStyle(EasyButtonStyle(kind: .primary))
            }
        } else if waiting > 0 {
            // a marker waits on the person: that comes before what the app found
            Text("고를 곳이 \(waiting)곳 남았어요")
                .font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
        } else if found == 0 {
            Text("곡을 들어 보세요. 거슬리는 곳이 있으면 파형에서 그 부분을 끌어 표시하세요.")
                .font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("\(found)곳을 찾았어요. 먼저 들어 보세요.")
                .font(.system(size: Easy.body)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The dot before a place that waits on the person (the marker's red), or nothing for one that is finished.
private struct EasyDot: View {
    var body: some View {
        Circle().fill(Color(Theme.markTone)).frame(width: 8, height: 8).accessibilityHidden(true)
    }
}

/// One place the app found, in the words of someone who hears it.
private struct EasyFindingRow: View {
    @ObservedObject var model: AppModel
    let f: Finding

    var body: some View {
        let text = AppModel.easyText(f)
        let title = text?.title ?? f.shownTitle
        let heard = f.start.map { s in model.isHearing(s, min(f.end ?? s, s + 6)) } ?? false
        HStack(alignment: .top, spacing: 10) {
            EasyDot().padding(.top, 7)
            VStack(alignment: .leading, spacing: 3) {
                Text(String(localized: "\(Fmt.clock(f.start ?? 0))쯤 \(title)"))
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Text(text?.detail ?? f.shownDetail)
                    .font(.system(size: 14)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                if !AppModel.easyFixable(f) {
                    Text("앱이 바로 고쳐 주지는 못하는 곳이에요.")
                        .font(.system(size: 14)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button(heard && model.isPlaying ? String(localized: "듣는 중") : String(localized: "들어 보기")) { model.listenFinding(f) }
                        .buttonStyle(EasyButtonStyle())
                        .help("이 자리의 원본을 되풀이해 들려줘요")
                    if AppModel.easyFixable(f) {
                        Button("고쳐 보기") { model.easyAccept(f) }
                            .buttonStyle(EasyButtonStyle(kind: .primary))
                            .help("이 자리에 마커를 붙이고 수정본을 만들어 들려줘요")
                    }
                    Button("괜찮아요") { model.dismissFinding(f) }
                        .buttonStyle(EasyButtonStyle(kind: .quiet))
                        .help("문제로 보지 않고 목록에서 숨겨요")
                }
                .padding(.top, 10)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

/// Something told about the whole song (no place to hear, nothing to fix here).
private struct EasySongNote: View {
    @ObservedObject var model: AppModel
    let f: Finding
    var body: some View {
        let text = AppModel.easyText(f)
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(text?.title ?? f.shownTitle)
                    .font(.system(size: 15.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Text(text?.detail ?? f.shownDetail)
                    .font(.system(size: 14)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button("괜찮아요") { model.dismissFinding(f) }
                .buttonStyle(EasyButtonStyle(kind: .quiet))
                .padding(.top, -8).padding(.trailing, -8)
                .help("문제로 보지 않고 목록에서 숨겨요")
        }
        .padding(16)
        .accessibilityElement(children: .contain)
    }
}

/// A marker in the easy list: where and what it is, and where it stands.
private struct EasyMarkRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark

    var body: some View {
        let state = EasyMarkPage.stateText(model, mark)
        // a marker with no note of its own is named by its place: the time once, not twice
        let name = AppModel.memoTitle(mark) ?? (mark.anchor != nil ? model.describe(mark) : nil)
        let at = String(localized: "\(Fmt.clock(mark.start))쯤")
        Button { model.easyOpen(mark.id) } label: {
            HStack(spacing: 10) {
                if !state.done { EasyDot() }
                Text(name.map { String(localized: "\(Fmt.clock(mark.start))쯤 \($0)") } ?? at)
                    .font(.system(size: state.done ? 15.5 : 16, weight: .semibold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                Spacer(minLength: 6)
                Text(state.text).font(.system(size: 14, weight: state.done ? .regular : .semibold))
                    .foregroundStyle(Color(state.done ? Theme.sub : Theme.ink))
                    .lineLimit(1).layoutPriority(1)
                Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 5, height: 9)
            }
            .padding(.horizontal, 16)
            .frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "마커 \(model.number(of: mark)), \(model.markName(mark)), \(state.text)"))
    }
}

/// 마커 삭제됨, with 되돌리기 (the detailed side's bar in the easy side's size).
private struct EasyDeletedBar: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if let d = model.deletedMark {
            HStack(spacing: 10) {
                Text("마커 \(d.number) 삭제됨").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(Theme.hudInk))
                Spacer(minLength: 8)
                Button { model.undoDelete() } label: {
                    Text("되돌리기").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(Theme.hudInk))
                        .padding(.horizontal, 12).frame(height: 34)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.hudInk).opacity(0.14)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .studioHUD(radius: 12)
            .padding(.horizontal, 14).padding(.bottom, 14)
        }
    }
}

// MARK: one marker

/// An open marker on the easy side. One of four pages, by what the marker has: nothing yet (which sound is it?),
/// a fixed version being made, fixed versions to hear against the original, or a note that it is Suno's to redo.
struct EasyMarkPage: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    /// 다른 소리였어요: the sounds again, over a marker that already has its fixed version.
    @State private var repick = false
    /// The last render for this marker ended with nothing made.
    @State private var failed = false

    /// What a marker's row says, and whether it is finished.
    static func stateText(_ model: AppModel, _ m: Mark) -> (text: String, done: Bool, kept: Bool) {
        switch model.state(of: m) {
        case .chosen: return (String(localized: "선택됨"), true, false)
        case .keptOriginal: return (String(localized: "원본 유지"), true, true)
        case .fixes, .chosenMissing: return (String(localized: "고를 것"), false, false)
        case .requested: return (String(localized: "요청 대기"), false, false)
        case .fresh:
            if model.easyOutside(m) != nil { return (String(localized: "Suno에서 고칠 것"), true, true) }
            if making(model, m) { return (String(localized: "만드는 중…"), false, false) }
            return (String(localized: "소리 고르기"), false, false)
        }
    }

    /// Its own fixed version is on the way: being rendered, or its cards are on and nothing has come of them yet.
    static func making(_ model: AppModel, _ m: Mark) -> Bool {
        if model.renderingMarkID == m.id { return true }
        return model.cardCandidate(for: m.id) == nil && (m.chain?.contains(where: \.isActive) ?? false)
    }

    var body: some View {
        let fixes = model.shownCandidates(for: mark.id)
        let resolved = mark.status == "resolved"
        Group {
            if repick {
                ask(again: true)
            } else if !fixes.isEmpty || resolved {
                compare(fixes, resolved: resolved)
            } else if let out = model.easyOutside(mark) {
                outside(out)
            } else if Self.making(model, mark), !failed {
                makingPage
            } else {
                ask(again: false)
            }
        }
        .onChange(of: model.renderingMarkID) { old, new in
            // a render for this marker just ended: with nothing to show for it, back to the sounds with a word
            if old == mark.id, new != mark.id { failed = model.cardCandidate(for: mark.id) == nil }
        }
        .onChange(of: fixes.map(\.id)) { _, _ in repick = false }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 20, weight: .bold)).foregroundStyle(Color(Theme.ink))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String, color: NSColor = Theme.sub) -> some View {
        Text(text).font(.system(size: Easy.body)).foregroundStyle(Color(color)).fixedSize(horizontal: false, vertical: true)
    }

    /// A page: what scrolls, over the buttons that decide.
    private func page<C: View, F: View>(@ViewBuilder _ content: () -> C, @ViewBuilder footer: () -> F) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) { content() }
                    .padding(.horizontal, EasyPanel.inset).padding(.top, 10).padding(.bottom, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) { footer() }
                .padding(.horizontal, EasyPanel.inset).padding(.top, 10).padding(.bottom, 20)
        }
    }

    // MARK: which sound

    private func ask(again: Bool) -> some View {
        page {
            title(String(localized: "어떤 소리가 거슬리나요?"))
            note(failed ? String(localized: "수정본을 만들지 못했어요. 다른 소리로 다시 해 보세요.")
                        : String(localized: "\(Fmt.clock(mark.start))쯤부터 \(Self.seconds(mark))초를 되풀이해 들려주고 있어요. 가장 비슷한 것을 누르세요."),
                 color: failed ? Theme.accentText : Theme.sub)
                .padding(.top, 6)
            VocalRetakeButton(model: model, mark: mark).padding(.top, 12)
            EasyGroup {
                ForEach(Array(EasySound.allCases.enumerated()), id: \.element.id) { i, sound in
                    if i > 0 { EasyRowLine().padding(.leading, 16) }
                    Button {
                        failed = false
                        repick = false
                        model.easyFix(mark.id, sound)
                    } label: {
                        HStack(spacing: 8) {
                            Text(sound.label).font(.system(size: 15.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                            Spacer(minLength: 6)
                            if sound.outside {
                                Text("다시 부르기").font(.system(size: 13.5)).foregroundStyle(Color(Theme.sub))
                            } else if sound == .unsure {
                                Text("앱이 골라서 들려줘요").font(.system(size: 13.5)).foregroundStyle(Color(Theme.sub))
                            }
                            Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                                .frame(width: 5, height: 9)
                        }
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .frame(height: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 16)
        } footer: {
            if again {
                Button("그대로 두기") { repick = false }.buttonStyle(EasyButtonStyle())
                Spacer(minLength: 0)
            } else {
                Button("조금 앞부터") { model.easyNudge(mark.id, earlier: true) }
                    .buttonStyle(EasyButtonStyle())
                    .disabled(mark.start < 0.02)
                    .help("되풀이하는 자리를 2초 앞으로 옮겨요")
                Button("더 길게") { model.easyNudge(mark.id, earlier: false) }
                    .buttonStyle(EasyButtonStyle())
                    .disabled(mark.start < 0.02)
                    .help("3초 더 앞에서부터 들려줘요")
                Spacer(minLength: 0)
                Button("마커 삭제") { model.deleteMark(mark.id) }.buttonStyle(EasyButtonStyle(kind: .quiet))
            }
        }
    }

    private static func seconds(_ m: Mark) -> String {
        let d = m.end - m.start
        return d >= 1 ? String(Int(d.rounded())) : String(format: "%.1f", d)
    }

    // MARK: being made

    private var makingPage: some View {
        page {
            title(String(localized: "수정본을 만들고 있어요"))
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                note(String(localized: "몇 초 걸려요. 다 되면 바로 들려줘요."))
            }
            .padding(.top, 10)
        } footer: {
            Spacer(minLength: 0)
        }
    }

    // MARK: hear and choose

    private func compare(_ fixes: [Candidate], resolved: Bool) -> some View {
        let own = model.cardCandidate(for: mark.id)
        let heard: Candidate? = model.activeSlot == 0 ? nil
            : model.candidate(slot: model.activeSlot).flatMap { $0.mark_id == mark.id ? $0 : nil }
        let chosenID = mark.chosen_candidate_id
        let rendering = model.renderingMarkID == mark.id
        let made = own != nil && fixes.count == 1 ? model.easyCard(of: mark).map(EasySound.made) : nil
        return page {
            title(made ?? String(localized: "들어 보고 고르기"))
            note(String(localized: "같은 자리를 되풀이해 들려줘요. 눌러서 바꿔 들어 보세요.")).padding(.top, 6)
            // 원본 | 수정본: the one grey groove, the sound being heard in its white cell
            Group {
                if fixes.count <= 1 {
                    HStack(spacing: 2) {
                        cell(nil, name: String(localized: "원본"), heard: heard == nil, chosen: chosenID == "original")
                        if let c = fixes.first {
                            cell(c, name: String(localized: "수정본"), heard: heard?.id == c.id, chosen: chosenID == c.id,
                                 pending: pending(c, rendering: rendering))
                        }
                    }
                } else {
                    VStack(spacing: 2) {
                        cell(nil, name: String(localized: "원본"), heard: heard == nil, chosen: chosenID == "original", row: true)
                        ForEach(fixes) { c in
                            cell(c, name: String(localized: "수정본 \(model.number(of: c) ?? 0)"), heard: heard?.id == c.id, chosen: chosenID == c.id,
                                 pending: pending(c, rendering: rendering), row: true)
                        }
                    }
                }
            }
            .padding(3)
            .studioWell(radius: 12)
            .padding(.top, 18)
            VocalRetakeButton(model: model, mark: mark).padding(.top, 14)
            if own != nil, model.easyCard(of: mark) != .pitch {
                Text("줄이는 정도").font(.system(size: 13.5)).foregroundStyle(Color(Theme.sub))
                    .padding(.top, 22).padding(.leading, 4)
                EasySwitch(items: [(MarkAmount.soft, String(localized: "약하게")), (.normal, String(localized: "알맞게")), (.hard, String(localized: "세게"))],
                           selection: Binding(get: { mark.amount }, set: { model.setEasyLevel(mark.id, $0) }), wide: true)
                    .padding(.top, 8)
                note(String(localized: "세게 할수록 거슬리는 소리는 줄지만 목소리가 조금 먹먹해질 수 있어요. 차이가 안 들리면 원본 유지를 고르세요."))
                    .padding(.top, 14)
            }
            if resolved {
                EasyGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(chosenID == "original" ? String(localized: "이 곳은 원본 그대로 두기로 했어요.") : String(localized: "이 곳은 수정본으로 정했어요."))
                            .font(.system(size: 15.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                        Text("고르기만 해서는 파일이 바뀌지 않아요. 다 고른 뒤 고친 곡 저장…을 누르면 새 파일이 만들어져요.")
                            .font(.system(size: 14)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button("목록으로") { model.selectMark(nil) }.buttonStyle(EasyButtonStyle(kind: .primary))
                            Button("선택 취소") { model.reopen(mark.id) }.buttonStyle(EasyButtonStyle(kind: .quiet))
                        }
                        .padding(.top, 4)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 20)
            }
            if own != nil {
                Button("다른 소리였어요") { repick = true }
                    .buttonStyle(EasyButtonStyle(kind: .quiet))
                    .padding(.top, 10).padding(.leading, -6)
                    .help("소리를 다시 골라 수정본을 새로 만들어요")
            }
        } footer: {
            if let h = heard, h.id == chosenID {
                // the one being heard is the one already chosen: say so (a large button that cannot be pressed
                // only looks broken)
                HStack(spacing: 7) {
                    CheckGlyph().stroke(Color(Theme.ink), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .frame(width: 11, height: 11)
                    Text("선택됨").font(.system(size: 15.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                }
                .frame(maxWidth: .infinity).frame(height: Easy.bigButton)
                .accessibilityElement(children: .combine)
            } else {
                Button { if let c = heard { model.choose(c, for: mark.id) } } label: { Text("이걸로 선택").frame(maxWidth: .infinity) }
                    .buttonStyle(EasyButtonStyle(kind: heard != nil ? .primary : .plain, wide: true, big: true))
                    .disabled(heard == nil)
                    .help(heard == nil ? String(localized: "수정본을 듣는 동안 그 수정본을 골라요") : String(localized: "지금 듣는 수정본으로 정해요"))
            }
            Button("원본 유지") { model.choose(nil, for: mark.id) }
                .buttonStyle(EasyButtonStyle(kind: heard == nil && chosenID == nil ? .primary : .plain, big: true))
                .disabled(chosenID == "original")
                .help("고치지 않고 원본 그대로 둬요")
        }
    }

    /// The marker's own fix is being made again (the level changed), or its sound is still being read in: the
    /// original plays meanwhile and the new sound takes over by itself, so the cell says to wait.
    private func pending(_ c: Candidate, rendering: Bool) -> Bool {
        guard c.id == model.cardCandidate(for: mark.id)?.id else { return false }
        if rendering { return true }
        guard let s = model.playSlot(of: c) else { return false }
        return !model.loadedSlots.contains(s)
    }

    /// One sound to hear, as a cell of the groove: pressing it plays it at this place. `row`: one of several fixed
    /// versions, stacked (the name left, its state right).
    private func cell(_ c: Candidate?, name: String, heard: Bool, chosen: Bool, pending: Bool = false, row: Bool = false) -> some View {
        let state = pending ? String(localized: "준비하는 중…")
            : heard ? (model.isPlaying ? String(localized: "듣는 중") : String(localized: "멈춤"))
            : chosen ? String(localized: "선택됨") : String(localized: "눌러서 듣기")
        let nameText = Text(name).font(.system(size: row ? 15.5 : 17, weight: .semibold)).foregroundStyle(Color(heard ? Theme.ink : Theme.sub))
        let stateText = Text(state).font(.system(size: 13.5, weight: heard ? .medium : .regular)).foregroundStyle(Color(heard ? Theme.ink : Theme.sub))
        return Button { model.listen(to: c, at: mark.id) } label: {
            Group {
                if row {
                    HStack(spacing: 8) { nameText; Spacer(minLength: 6); stateText }.padding(.horizontal, 14).frame(height: 48)
                } else {
                    VStack(spacing: 5) { nameText; stateText }.frame(maxWidth: .infinity).frame(height: 78)
                }
            }
            .lineLimit(1)
            .background(SegmentCell(on: heard, radius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue(chosen ? String(localized: "선택됨") : heard ? String(localized: "듣는 중") : "")
    }

    // MARK: Suno's to redo

    private func outside(_ sound: EasySound) -> some View {
        // the time, and the lyric there when the song has lyrics: what the person needs to find the spot in Suno
        let memo = mark.anchor == nil
            ? String(localized: "\(Fmt.clock(mark.start))쯤: \(sound.label)")
            : String(localized: "\(Fmt.clock(mark.start))쯤, \(model.describe(mark)): \(sound.label)")
        return page {
            title(String(localized: "직접 부르거나 Suno에서 다시 만들 수 있어요"))
            VocalRetakeButton(model: model, mark: mark).padding(.top, 12)
            EasyGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Suno에 가져갈 메모").font(.system(size: 13.5)).foregroundStyle(Color(Theme.sub))
                    Text(memo).font(.system(size: 15.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, 16)
            Button("메모 복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(memo, forType: .string)
                model.status = String(localized: "메모를 복사했어요")
            }
            .buttonStyle(EasyButtonStyle())
            .padding(.top, 10)
            note(String(localized: "Suno에서 이 곡을 열어 그 부분만 다시 만들면 돼요. 다시 만들면 다른 부분도 조금 달라질 수 있고 Suno 크레딧이 들어요. 다시 만든 곡은 여기로 가져와 이어서 다듬을 수 있어요."))
                .padding(.top, 16)
        } footer: {
            Button("다른 소리였어요") { model.updateMark(mark.id) { $0.kind = .noise; $0.note = "" } }
                .buttonStyle(EasyButtonStyle())
            Spacer(minLength: 0)
            Button("마커 삭제") { model.deleteMark(mark.id) }.buttonStyle(EasyButtonStyle(kind: .quiet))
        }
    }
}
