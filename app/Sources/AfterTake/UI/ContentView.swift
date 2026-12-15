import SwiftUI
import UniformTypeIdentifiers

/// Resolve every item before choosing the route. Finder may complete the callbacks out of order.
@MainActor
extension AppModel {
    func resolveDrop(_ providers: [NSItemProvider], audio: (([URL]) -> Void)? = nil) -> Bool {
        let type = UTType.fileURL.identifier
        let items = providers.filter { $0.hasItemConformingToTypeIdentifier(type) }
        guard !items.isEmpty else { return false }
        let origin = root
        let group = DispatchGroup()
        var results = [URL?](repeating: nil, count: items.count)
        for (index, provider) in items.enumerated() {
            group.enter()
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    ?? (item as? String).flatMap { URL(string: $0) }
                DispatchQueue.main.async {
                    if let url, url.isFileURL { results[index] = url }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self, self.root == origin else { return }
            let urls = results.compactMap { $0 }
            guard urls.count == items.count else {
                self.presentError(title: String(localized: "가져올 수 없는 파일이에요"),
                                  summary: String(localized: "일부 파일의 경로를 읽지 못했어요. 다시 놓아 주세요."))
                return
            }
            if let audio, urls.allSatisfy({ Self.supportedAudioExtensions.contains($0.pathExtension.lowercased()) }) {
                audio(urls)
            } else {
                self.handleDroppedURLs(urls)
            }
        }
        return true
    }
}

/// One window: a top bar, the timeline, and on the right the marked spots.
/// Flow: listen → 짚기 → ask Claude (in the app, or by pasting a sentence) → listen at the spot → 고르기.
struct ContentView: View {
    @ObservedObject var model: AppModel
    @AppStorage("introSeen") private var introSeen = false
    @AppStorage("abHintSeen") private var abHintSeen = false
    @Environment(\.undoManager) private var undoManager
    @State private var isDropTargeted = false
    /// false in a narrow window, where the top bar has dropped its 고친 곡 저장…: the panel then keeps its own in
    /// sight under an open marker too
    @State private var barHasSave = true

    var body: some View {
        if model.askSide {
            SideChooser(model: model)
        } else {
            workbench
        }
    }

    private var workbench: some View {
        VStack(spacing: 0) {
            IncomingProjectBanner(model: model)
            GlobalActivityBanner(model: model)
            if model.root != nil, let err = model.activeError {
                GlobalErrorBanner(model: model, error: err)
            }
            if let beat = model.beat {
                BeatView(model: model, beat: beat)
                    .id(ObjectIdentifier(beat))
            } else {
                songBody
            }
        }
        .overlay(alignment: .bottomLeading) {
            Toast(text: model.toastText, serial: model.statusSerial)
        }
        .overlay {
            if isDropTargeted {
                DropTargetOverlay(beat: model.beat != nil)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
        .sheet(isPresented: $model.showSetupGuide) {
            SetupGuideSheet(model: model)
        }
        .sheet(isPresented: $model.showReleaseChecklist) {
            ReleaseChecklistSheet(model: model)
        }
        .sheet(isPresented: $model.showSaveSheet) {
            SaveSongSheet(model: model)
        }
        .sheet(isPresented: $model.showShortcuts) {
            ShortcutsSheet(model: model)
        }
        .sheet(isPresented: $model.showLinkSheet) {
            LinkSheet(model: model)
        }
        .sheet(isPresented: $model.showingImportStemsSheet) {
            ImportStemsSheet(model: model)
        }
        .sheet(isPresented: $model.showNoticesSheet) {
            TermsAndNoticesSheet(model: model)
        }
        .sheet(item: $model.vocalRetakeMark) { mark in
            VocalRetakeSheet(model: model, mark: mark)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        model.resolveDrop(providers)
    }

    private var songBody: some View {
        VStack(spacing: 0) {
            // 쉽게 다듬기 | 자세히 고치기: the same song and timeline; the bar and the side panel are the side's own
            if model.songEasy {
                EasyTopBar(model: model)
            } else {
                TopBar(model: model)
                    .onPreferenceChange(BarHasSave.self) { barHasSave = $0 }
            }
            HStack(spacing: 0) {
                TimelineRepresentable(model: model)
                    .frame(minWidth: 480, minHeight: 300)
                    .overlay(alignment: .topLeading) {
                        // over the solo / mute buttons: one click hears the whole song again
                        if model.stemListening != nil, !(model.stems?.present.isEmpty ?? true) {
                            Button("솔로·뮤트 해제") { model.hearAllStems() }
                                .buttonStyle(TextButtonStyle(size: 11))
                                .help(model.stemListening ?? "")
                                .padding(.leading, 122).padding(.top, 3)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if !introSeen, !model.songEasy, model.root != nil, model.marks.isEmpty { Intro { introSeen = true } }
                    }
                Rectangle().fill(Color(Theme.line)).frame(width: 1)
                if model.songEasy {
                    EasyPanel(model: model)
                        .frame(width: Easy.paneWidth)
                } else {
                    MarksPanel(model: model, barHasSave: barHasSave)
                        .frame(width: 344)
                }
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

private struct SongTimeLabel: View {
    @ObservedObject var clock: PlayClock
    var body: some View {
        Text(Fmt.time(clock.time))
            .font(Theme.digits(18, weight: .bold))
            .foregroundStyle(Color(Theme.ink))
            .frame(width: 66, alignment: .leading)
    }
}

/// The control bar (2026-12-12): the song's name, the transport, one readout (the time, what is heard, the range
/// worked on), 구간 반복 and the level, then the tools. The transport and the readout keep their place whether a
/// marker is open or not; at an open marker the 원본 | 수정본 switch is on the timeline, over its fixed versions.
private struct TopBar: View {
    @ObservedObject var model: AppModel
    @AppStorage("abHintSeen") private var abHintSeen = false

    /// The bar at one level of detail. A narrower window drops, in turn: the speed's four buttons for a menu, the
    /// shortcut letters and the zoom icons, the level and what-is-heard, then the song's name, 구간 반복's word and
    /// the second 고친 곡 저장… (the panel has one, and ⌘S).
    fileprivate struct Detail {
        var speedMenu = false, keys = true, zoom = true, meter = true, heard = true, title = true, save = true
        var loopWord = true, compactPill = false
        static let levels: [Detail] = [
            Detail(),
            Detail(speedMenu: true, compactPill: true),
            // the key hints go before the zoom buttons: with the 원본 | 완성본 switch in the bar a 1440-pt window
            // has no room for both, and the hints are also in the buttons' help
            Detail(speedMenu: true, keys: false, compactPill: true),
            Detail(speedMenu: true, keys: false, zoom: false, compactPill: true),
            Detail(speedMenu: true, keys: false, zoom: false, meter: false, heard: false, compactPill: true),
            Detail(speedMenu: true, keys: false, zoom: false, meter: false, heard: false, title: false, save: false,
                   loopWord: false, compactPill: true),
        ]
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Detail.levels.indices, id: \.self) { bar(Detail.levels[$0]) }
        }
        .padding(.horizontal, 16)
        .frame(height: 54)
        .studioBar()
    }

    private func bar(_ d: Detail) -> some View {
        // the timeline's fold row holds the switch while a marker's fixed versions are open
        let lanes = model.selectedMark != nil && model.compareFix != nil
        return HStack(spacing: 10) {
            // left: the way back to the song list, and what is open
            SongListButton(model: model, size: 12.5)
            if d.title {
                Text(model.title)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                    .frame(maxWidth: 150, alignment: .leading)
            }

            HStack(spacing: 4) {
                IconButton(symbol: "backward.end.fill", help: String(localized: "처음으로 (Home)")) { model.goToStart() }
                Button { model.togglePlay() } label: {
                    PlayGlyph(playing: model.isPlaying)
                        .fill(Color(Theme.primaryInk))
                        .frame(width: 12, height: 12)
                        .frame(width: 40, height: 30)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.ink)))
                }
                .buttonStyle(.plain)
                .help(model.isPlaying ? String(localized: "일시정지 (Space)") : String(localized: "재생 (Space)"))
                .accessibilityLabel(model.isPlaying ? String(localized: "일시정지") : String(localized: "재생"))
            }

            Readout(model: model, heardCell: d.heard)

            Button { model.looping.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "repeat").font(.system(size: 12, weight: .bold))
                    if d.loopWord { Text("구간 반복").lineLimit(1) }
                    if d.keys { KeyHint(key: "L", ink: model.looping ? Theme.ink : Theme.sub) }
                }
            }
            .buttonStyle(ToggleButtonStyle(on: model.looping))
            .help(model.looping ? String(localized: "구간 반복 끄기 (L)") : String(localized: "선택한 구간이나 마커를 반복 재생 (L)"))
            .accessibilityLabel(model.looping ? String(localized: "구간 반복, 켜짐") : String(localized: "구간 반복, 꺼짐"))
            .fixedSize()

            if d.meter { LevelMeter(model: model, clock: model.clock) }

            // the 완성본, a codec preview or a fixed version without a marker against the original (` flips them).
            // At an open marker this switch is on the timeline, over that marker's fixed versions.
            if !lanes {
                if let c = model.codecPair, let v = model.codecVersion(slot: c) {
                    // 코덱 미리듣기: the 완성본 against one codec version (` flips them; 0 and 1–9 leave the pair)
                    Segmented(items: [(0, String(localized: "완성본")),
                                      (1, model.activeSlot == c ? model.activeLabel : AppModel.codecName(v))],
                              selection: Binding(get: { model.activeSlot == Player.masterSlot ? 0 : 1 },
                                                 set: { s in if (s == 0) != (model.activeSlot == Player.masterSlot) { model.toggleAB() } }),
                              compact: true)
                    .frame(maxWidth: 220, alignment: .leading)
                    .help("완성본과 코덱 미리듣기 전환 (` 키). 0은 원본, 1–9는 열린 마커의 수정본으로 가요")
                } else if model.master != nil || model.activeSlot != 0 || model.candidates.contains(where: { $0.mark_id == nil }) {
                    Segmented(items: [(0, String(localized: "원본")), (1, model.fixedLabel)],
                              selection: Binding(get: { model.activeSlot == 0 ? 0 : 1 },
                                                 set: { v in if (v == 0) != (model.activeSlot == 0) { model.toggleAB() } }),
                              compact: true, keys: d.keys ? [0: "0"] : [:], tints: [1: Theme.candidate])
                    .frame(maxWidth: 220, alignment: .leading)
                    .help("원본과 수정본 전환 (` 키). 마커를 열면 그 마커의 수정본이 타임라인에 줄로 놓이고, 숫자 키로 골라 들어요")
                    .anchorPreference(key: ABSwitchAnchor.self, value: .bounds) { $0 }
                    .onChange(of: model.activeSlot) { _, _ in if !AppModel.debugRun { abHintSeen = true } }
                }
            }
            if d.heard, let band = model.bandSolo ? model.soloBand : nil {
                Text("\(Fmt.band(band))만").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
            }

            Spacer(minLength: 4)

            if model.linkedBeatURL != nil {
                Button {
                    model.openLinkedBeat()
                } label: {
                    Label("비트 편곡", systemImage: "arrow.left.arrow.right")
                }
                .buttonStyle(OutlineButtonStyle())
            }

            controls(d)
        }
        .preference(key: BarHasSave.self, value: d.save)
    }
}

/// Whether the top bar, at the width it has, still shows 고친 곡 저장… (ViewThatFits draws one level only).
private struct BarHasSave: PreferenceKey {
    static var defaultValue = true
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value && nextValue() }
}

/// The bar's one readout, as plain text on the bar: the time and the song's length, what is heard, and the
/// range being worked on (the open marker's, a selection's, the loop's). Its width never changes, so the transport
/// beside it stays put.
private struct Readout: View {
    @ObservedObject var model: AppModel
    /// 듣는 중; a narrow window leaves it out (the timeline's lanes show it too).
    var heardCell = true

    var body: some View {
        HStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                SongTimeLabel(clock: model.clock)
                Text(verbatim: "/ \(Fmt.clock(model.duration))").font(Theme.digits(12)).foregroundStyle(Color(Theme.sub))
                    .lineLimit(1).frame(width: 50, alignment: .leading)
            }
            .padding(.leading, 6).padding(.trailing, 2)
            if heardCell {
                cell(String(localized: "듣는 중"), heard.0, color: heard.1).frame(width: 106, alignment: .leading)
            }
            cell(range.0, range.1, color: Theme.ink, loop: model.looping && model.loopRange != nil)
                .frame(width: 136, alignment: .leading)
        }
        .frame(height: 34)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    /// What is heard: the original, a marker's fixed version by its number, what that one took out, or the 완성본.
    private var heard: (String, NSColor) {
        guard model.activeSlot != 0 else { return (String(localized: "원본"), Theme.ink) }
        let removed = model.hearingRemoved
        if let c = model.candidate(slot: model.activeSlot), c.mark_id == model.selectedMarkID, let n = model.number(of: c) {
            return (removed ? String(localized: "차이: 수정본 \(n)") : String(localized: "수정본 \(n)"), removed ? Theme.diff : Theme.heardText)
        }
        return (model.activeLabel, removed ? Theme.diff : Theme.heardText)
    }

    private var range: (String, String) {
        guard let (n, r) = model.readoutRange else { return (String(localized: "구간"), "—") }
        let name = n.map { String(localized: "마커 \($0)") } ?? String(localized: "구간")
        let point = r.upperBound - r.lowerBound < 0.005
        return (name, point ? Fmt.cs(r.lowerBound) : "\(Fmt.cs(r.lowerBound))–\(Fmt.cs(r.upperBound))")
    }

    private func cell(_ label: String, _ value: String, color: NSColor, loop: Bool = false) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                    if loop {
                        Image(systemName: "repeat").font(.system(size: 8.5, weight: .bold)).foregroundStyle(Color(Theme.cycle))
                    }
                }
                Text(value).font(Theme.digits(12.5, weight: .semibold)).foregroundStyle(Color(color)).lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
        }
    }
}

/// The level of what is playing, left and right: read from the sound at the playhead (the next few hundredths of
/// a second), so it stands still while paused.
private struct LevelMeter: View {
    @ObservedObject var model: AppModel
    @ObservedObject var clock: PlayClock
    private static let width: CGFloat = 58

    var body: some View {
        let levels = model.isPlaying ? model.levels(at: clock.time) : [0, 0]
        VStack(alignment: .leading, spacing: 4) {
            ForEach(0..<2, id: \.self) { c in
                HStack(spacing: 5) {
                    Text(verbatim: c == 0 ? "L" : "R").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                        .frame(width: 8)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2).fill(Color(Theme.hairline)).frame(width: Self.width, height: 5)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(levels[c] > 0.97 ? Theme.accent : levels[c] > 0.85 ? Theme.caution : Theme.candidate))
                            .frame(width: Self.width * levels[c], height: 5)
                    }
                }
            }
        }
        .fixedSize()
        .help("재생 중인 소리의 좌우 레벨")
        .accessibilityHidden(true)
    }
}

/// The round play key: ink, lit from above, sitting in the transport's well.
struct TransportKnob: View {
    var color: NSColor = Theme.ink
    var body: some View {
        Circle().fill(Color(color))
            .overlay(Circle().fill(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0)], startPoint: .top,
                                                  endPoint: .center)))
            .shadow(color: Color(Theme.shadow), radius: 2, y: 1)
    }
}

extension TopBar {
    @ViewBuilder fileprivate func controls(_ d: Detail) -> some View {
        let keys = d.keys, zoom = d.zoom
        HStack(spacing: 8) {
            Group {
                if d.speedMenu {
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
            IconButton(symbol: "arrow.uturn.backward", help: String(localized: "방금 작업 되돌리기 (⌘Z)")) { model.performUndo() }
                .disabled(!model.canUndo)
                .opacity(model.canUndo ? 1 : 0.35)
            Button { model.addMark() } label: {
                HStack(spacing: 6) {
                    Text("마커 추가").lineLimit(1)
                    if keys { KeyHint(key: "M") }
                }
            }
            .buttonStyle(OutlineButtonStyle(tall: true))
            .help("재생 위치나 선택한 구간에 마커 추가 (M)")
            // the same sheet as the panel's 고친 곡 저장… (⌘S), within reach of the transport
            if d.save {
                Button { model.showSaveSheet = true } label: { Text("고친 곡 저장…").lineLimit(1) }
                    .buttonStyle(OutlineButtonStyle(tall: true))
                    .help("지금까지 고른 수정본과 곡 다듬기를 합쳐 파일로 저장해요 (⌘S)")
                    .disabled(model.masterWork != nil)
            }
            IconButton(symbol: "questionmark.circle", help: String(localized: "단축키 보기 (⌘/)")) { model.showShortcuts = true }
            SettingsButton()
            Button { model.showLinkSheet = true } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "iphone")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                        .frame(width: 28, height: 26)
                    if model.linkRunning {
                        LED(color: Theme.candidate, on: true).offset(x: 2, y: -2)
                    }
                }
            }
            .buttonStyle(.plain)
            .help(model.linkRunning
                  ? String(localized: "iPhone 연결됨 (포트 \(model.linkPort))")
                  : String(localized: "iPhone 연결 (AfterTake Link)"))
            .accessibilityLabel(String(localized: "iPhone 연결"))
            ConnectionStatusPill(model: model, compact: d.compactPill)
        }
        .fixedSize()
    }
}

/// A shortcut letter inside a button, in the colour of what is written on it.
private struct KeyHint: View {
    let key: String
    var ink: NSColor = Theme.sub
    var body: some View {
        let c = Color(ink)
        Text(verbatim: key)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(c.opacity(0.9))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(c.opacity(0.55), lineWidth: 1))
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    /// On a grey button face (the transport's 처음으로) instead of bare.
    var filled = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color(Theme.ink))
                .frame(width: filled ? 30 : 28, height: filled ? 30 : 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(filled ? Color(Theme.button) : Color(Theme.ink).opacity(hover && enabled ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The one first-run hint the design guide allows (3.7): shown once, gone on any click.
private struct Intro: View {
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("듣다가 거슬리는 구간을 드래그하거나 멈춘 뒤 마커 추가(M)를 누르세요.")
            Text("드래그한 범위로 구간 마커가 바로 만들어져요.")
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 12).padding(.vertical, 9)
        .studioHUD()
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
            .padding(.horizontal, 12).padding(.vertical, 9)
            .studioHUD()
            .onTapGesture(perform: dismiss)
            .zIndex(10)
    }
}

/// A status line that shows for a few seconds at the bottom left of the window.
struct Toast: View {
    let text: String
    var serial: Int = 0
    @State private var shown = ""

    private struct Trigger: Equatable {
        let text: String
        let serial: Int
    }

    var body: some View {
        Group {
            if !shown.isEmpty {
                Text(shown)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .studioHUD(radius: 9)
                    .padding(12)
                    .transition(.opacity)
            }
        }
        .task(id: Trigger(text: text, serial: serial)) {
            withAnimation(.easeOut(duration: 0.15)) { shown = text }
            guard !text.isEmpty else { return }
            try? await Task.sleep(for: .seconds(3))
            withAnimation(.easeIn(duration: 0.3)) { shown = "" }
        }
        .allowsHitTesting(false)
    }
}

private struct DropTargetOverlay: View {
    let beat: Bool

    var body: some View {
        ZStack {
            Color(Theme.canvas).opacity(0.86)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(Theme.loop).opacity(0.06))
                .padding(18)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                .foregroundStyle(Color(Theme.loop).opacity(0.8))
                .padding(18)
            VStack(spacing: 8) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(Color(Theme.loop))
                Text("여기에 놓으면 사본으로 가져와요")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text(beat ? String(localized: "MIDI 파일이나 폴더를 놓으면 클립과 드럼을 추가해요.")
                     : String(localized: "오디오, 스템, MIDI 파일이나 Suno ZIP, 곡 폴더를 놓아 주세요."))
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
            }
        }
        .allowsHitTesting(false)
    }
}

struct ConnectionStatusPill: View {
    @ObservedObject var model: AppModel
    var compact: Bool = false

    var body: some View {
        Button {
            model.refreshEnvironmentStatus(force: true)
            model.showSetupGuide = true
        } label: {
            HStack(spacing: 6) {
                LED(color: dotColor, on: !model.engineReady || model.mcpStatus.isConnected)
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(textColor))
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(helpText)
        .accessibilityLabel(label)
    }

    private var dotColor: NSColor {
        if !model.engineReady { return Theme.accentText }
        return model.mcpStatus.isConnected ? Theme.fixed : Theme.sub
    }

    private var textColor: NSColor {
        !model.engineReady ? Theme.accentText : Theme.ink
    }

    private var label: String {
        if !model.engineReady {
            return compact ? String(localized: "엔진") : String(localized: "엔진 설정 필요")
        }
        switch model.mcpStatus {
        case .connected:
            return String(localized: "AI 연결됨")
        case .seenBefore:
            return compact ? String(localized: "AI 대기") : String(localized: "AI 재연결 필요")
        case .notConnected:
            return compact ? String(localized: "AI 연결") : String(localized: "AI 미연결 · 연결 방법")
        }
    }

    private var helpText: String {
        if !model.engineReady {
            return String(localized: "오디오 처리와 곡 가져오기에 필요한 uv 엔진 설정을 확인해요")
        }
        switch model.mcpStatus {
        case .connected:
            return String(localized: "AI 도구(Claude Code, Codex 등)가 최근에 연결됐어요. 클릭해서 상태를 확인해요")
        case .seenBefore:
            return String(localized: "이전에 AI가 연결됐어요. 새 창에서 쓰려면 AI 세션을 다시 열거나 상태를 확인해요")
        case .notConnected:
            return String(localized: "AI를 연결하지 않아도 직접 수정은 바로 쓸 수 있어요. 클릭하면 연결 방법을 보여 줘요")
        }
    }
}

private struct GlobalActivityBanner: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let job = model.activeJobs.last {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    if let detail = job.detail, !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if job.cancellable {
                    Button("취소") { model.cancelJob(job.id) }
                        .buttonStyle(OutlineButtonStyle())
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(alignment: .leading) { Rectangle().fill(Color(Theme.loop)).frame(width: 3) }
            .studioBar()
        }
    }
}

private struct GlobalErrorBanner: View {
    @ObservedObject var model: AppModel
    let error: AppModel.AppError

    var body: some View {
        ErrorCardView(model: model, error: error)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Color(Theme.canvas))
            .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.hairline)).frame(height: 1) }
    }
}

private struct ErrorCardView: View {
    @ObservedObject var model: AppModel
    let error: AppModel.AppError
    @State private var showDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(Theme.accentText))
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(error.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    // a line limit, not fixedSize: this banner sits above the window's minimum-size frame, so a
                    // text that must show whole is measured at no width (one letter a line) and the window's
                    // minimum height grew past the screen (1440 × 2227 for a one-line error)
                    Text(error.summary)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(4)
                }
                Spacer(minLength: 8)
                Button("닫기") { model.dismissError() }
                    .buttonStyle(TextButtonStyle(size: 11.5))
            }
            if !error.actions.isEmpty || error.detail != nil {
                HStack(spacing: 8) {
                    ForEach(error.actions) { action in
                        if action.primary {
                            Button(action.label) { model.performErrorAction(action) }
                                .buttonStyle(PrimaryButtonStyle())
                        } else {
                            Button(action.label) { model.performErrorAction(action) }
                                .buttonStyle(OutlineButtonStyle())
                        }
                    }
                    Spacer(minLength: 4)
                    if error.detail != nil {
                        Button(showDetail ? String(localized: "자세히 접기") : String(localized: "자세히")) {
                            showDetail.toggle()
                        }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                    }
                }
            }
            if showDetail, let detail = error.detail {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView {
                        Text(verbatim: detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color(Theme.ink))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 96)
                    .padding(8)
                    .studioWell(radius: 7)
                    Button("로그 복사") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(detail, forType: .string)
                        model.status = String(localized: "오류 내용을 복사했어요")
                    }
                    .buttonStyle(TextButtonStyle(size: 11))
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous).fill(Color(Theme.accent).opacity(0.06)))
        .studioCard(radius: Theme.Radius.tile)
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous)
            .strokeBorder(Color(Theme.accent).opacity(0.5), lineWidth: 1))
    }
}

private struct SetupGuideSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    enum AITool: String, CaseIterable, Identifiable {
        case claude, codex, antigravity, grok, opencode
        var id: String { rawValue }
        var name: String {
            switch self {
            case .claude: return "Claude Code"
            case .codex: return "Codex"
            case .antigravity: return "Antigravity"
            case .grok: return "Grok"
            case .opencode: return "OpenCode"
            }
        }
    }

    @State private var tool: AITool = .claude

    private var uvCmd: String { model.engineUVPath ?? "uv" }
    private var enginePath: String { Paths.engineDir.path }

    private var registerCommand: String {
        let uv = uvCmd.contains(" ") ? "\"\(uvCmd)\"" : uvCmd
        let eng = enginePath.contains(" ") ? "\"\(enginePath)\"" : enginePath
        switch tool {
        case .claude:
            return "claude mcp add -s user aftertake -- \(uv) run --project \(eng) aftertake-engine mcp"
        case .codex:
            return "codex mcp add aftertake -- \(uv) run --project \(eng) aftertake-engine mcp"
        case .antigravity:
            return "agy mcp add aftertake \(uv) run --project \(eng) aftertake-engine mcp"
        case .grok:
            return "grok mcp add -s user aftertake -- \(uv) run --project \(eng) aftertake-engine mcp"
        case .opencode:
            return "opencode mcp add --global aftertake -- \(uv) run --project \(eng) aftertake-engine mcp"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("엔진 및 AI 연결 안내")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("상태 다시 확인") { model.refreshEnvironmentStatus(force: true) }
                    .buttonStyle(OutlineButtonStyle())
            }

            // 1. Engine check
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    LED(color: model.engineReady ? Theme.fixed : Theme.accent, on: true, size: 8)
                    Text(model.engineUVPath != nil && !model.engineReady ? String(localized: "오디오 처리 엔진 (engine 폴더)") : String(localized: "오디오 처리 엔진 (uv)"))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer()
                    Text(model.engineReady ? String(localized: "준비됨") : String(localized: "설정 필요"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(model.engineReady ? Theme.fixed : Theme.accentText))
                }
                if model.engineReady {
                    if let p = model.engineUVPath {
                        Text(verbatim: p)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else if model.engineUVPath != nil {
                    // uv is there and the engine folder is not: installing uv again would change nothing
                    Text("앱이 engine 폴더를 찾지 못했어요. AfterTake.app을 받은 폴더 밖으로 옮겼다면 원래 자리(build 폴더)에 두고 다시 열어 주세요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: enginePath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                } else {
                    Text("터미널에서 아래 명령으로 uv를 설치한 뒤 '상태 다시 확인'을 눌러 주세요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                    HStack {
                        Text(verbatim: "curl -LsSf https://astral.sh/uv/install.sh | sh")
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                        Button("복사") { copy("curl -LsSf https://astral.sh/uv/install.sh | sh") }
                            .buttonStyle(OutlineButtonStyle())
                    }
                    .padding(8)
                    .studioWell(radius: 7)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioCard()

            // 2. AI MCP setup
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    LED(color: Theme.fixed, on: model.mcpStatus.isConnected, size: 8)
                    Text("AI 도구 연결 (선택 사항)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer()
                    Text(mcpSummaryLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(model.mcpStatus.isConnected ? Theme.fixed : Theme.sub))
                }
                Text("AI를 연결하지 않아도 앱 안의 '직접 수정'과 스템 분리·완성본 만들기는 모두 바로 쓸 수 있어요. AI를 연결하면 대화로 다듬고, 비트에서 Suno로 곡을 뽑을 수 있어요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)

                if model.beat != nil, model.mcpStatus.profile == "core" {
                    Text("지금 AI가 'core' 프로파일로 연결돼 있어 비트 도구(get_beat · propose_beat)는 빠져 있어요. 기본(full) 프로파일로 등록하면 모두 쓸 수 있어요.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Segmented(items: AITool.allCases.map { ($0, $0.name) }, selection: $tool, compact: true)

                HStack(spacing: 8) {
                    Text(verbatim: registerCommand)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(Theme.ink))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("명령 복사") { copy(registerCommand) }
                        .buttonStyle(OutlineButtonStyle())
                }
                .padding(9)
                .studioWell(radius: 7)

                if tool == .codex {
                    Text("Codex를 쓸 때는 ~/.codex/config.toml의 [mcp_servers.aftertake] 아래에 tool_timeout_sec = 600을 넣어 두면 큰 곡 가져오기가 시간 초과로 끊기지 않아요.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("1. 터미널에 위 명령을 한 번 붙여넣어 등록하세요.")
                    Text("2. 이미 열어 둔 AI 창이 있다면 닫았다가 다시 여세요 (새로 열어야 연결돼요).")
                    Text("3. AI에게 \"AfterTake 프로젝트 목록 보여 줘\"라고 말하면 연결 상태가 초록색으로 바뀌어요.")
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Color(Theme.sub))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioCard()

            HStack {
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(20)
        .frame(width: 580)
        .background(Color(Theme.bg))
    }

    private var mcpSummaryLabel: String {
        switch model.mcpStatus {
        case .connected(let d, _):
            return String(localized: "연결됨 (\(Self.relativeTime(d)))")
        case .seenBefore(let d, _):
            return String(localized: "이전 기록 (\(Self.relativeTime(d)))")
        case .notConnected:
            return String(localized: "아직 연결 안 됨")
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        model.status = String(localized: "명령을 복사했어요")
    }

    private static func relativeTime(_ date: Date) -> String {
        let mins = max(0, Int(Date().timeIntervalSince(date) / 60))
        if mins < 1 { return String(localized: "방금") }
        if mins < 60 { return String(localized: "\(mins)분 전") }
        let hrs = mins / 60
        return String(localized: "\(hrs)시간 전")
    }
}

private struct EmptyProject: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                AppGlyph(size: 22)
                Text("AfterTake")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                SettingsButton()
                ConnectionStatusPill(model: model)
            }
            .padding(.horizontal, 20).padding(.vertical, 11)
            .studioBar()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(alignment: .center, spacing: 16) {
                        AppGlyph(size: 58)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("무엇을 시작할까요?")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundStyle(Color(Theme.ink))
                            Text("노래 파일을 불러와 거슬리는 부분을 다듬거나, 새 반주를 만들어 Suno로 곡을 뽑을 수 있어요.")
                                .font(.system(size: 13.5))
                                .foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 6)

                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 14) {
                            songCard
                            beatCard
                        }
                        VStack(spacing: 12) {
                            songCard
                            beatCard
                        }
                    }

                    if !model.projectList.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Text("최근 작업")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Color(Theme.sub))
                                Spacer()
                                Button("다른 프로젝트 열기…") { Panels.openProject(model) }
                                    .buttonStyle(TextButtonStyle(size: 12))
                            }
                            VStack(spacing: 0) {
                                ForEach(Array(model.projectList.prefix(4).enumerated()), id: \.element.path) { i, url in
                                    if i > 0 { RowDivider() }
                                    RecentRow(name: url.lastPathComponent) { model.open(url) }
                                }
                            }
                            .studioCard()
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                        }
                    } else {
                        Button("기존 프로젝트 열기…") { Panels.openProject(model) }
                            .buttonStyle(TextButtonStyle(size: 12.5))
                    }

                    if let err = model.activeError {
                        ErrorCardView(model: model, error: err)
                    }
                }
                .padding(28)
                .frame(maxWidth: 740, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(Theme.canvas))
    }

    private var songCard: some View {
        StartCard(symbol: "waveform", tint: Theme.wave,
                  title: String(localized: "노래 다듬기"),
                  text: String(localized: "Suno에서 받은 .mp3·.wav·ZIP이나 곡 폴더를 창에 끌어다 놓거나 고르세요. 원본은 그대로 두고 사본으로 작업해요.")) {
            Button("노래 파일 가져오기…") { Panels.importSong(model) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(model.isImportingOrCreating)
        }
    }

    private var beatCard: some View {
        StartCard(symbol: "square.grid.3x3.fill", tint: Theme.candidate,
                  title: String(localized: "새 반주(비트) 만들기"),
                  text: String(localized: "스타일을 들어 보고 골라 반주를 만든 뒤 AI(Suno)로 노래를 뽑을 수 있어요.")) {
            Button("새 비트 만들기…") { Panels.newBeat(model) }
                .buttonStyle(OutlineButtonStyle())
                .disabled(model.isImportingOrCreating)
        }
    }
}

/// The app's mark, drawn: a layered rounded tile in the song's blue with a waveform on it.
private struct AppGlyph: View {
    let size: CGFloat
    var body: some View {
        let r = size * 0.27
        ZStack {
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .fill(Color(Theme.wave).opacity(0.16))
                .frame(width: size, height: size)
                .rotationEffect(.degrees(-8))
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .fill(LinearGradient(colors: [Color(Theme.wave), Color(Theme.loop)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: r, style: .continuous)
                    .fill(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0)], startPoint: .top, endPoint: .center)))
                .frame(width: size * 0.9, height: size * 0.9)
                .shadow(color: Color(Theme.wave).opacity(size > 30 ? 0.35 : 0), radius: size * 0.14, y: size * 0.05)
            Image(systemName: "waveform")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// One of the two ways in on the empty window: a tinted icon badge, what it is for, and its one button.
private struct StartCard<Action: View>: View {
    let symbol: String
    let tint: NSColor
    let title: String
    let text: String
    @ViewBuilder var action: Action

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(tint))
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(tint).opacity(0.13)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color(tint).opacity(0.3), lineWidth: 1))
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            action
        }
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 186, alignment: .leading)
        .studioCard(radius: 14)
    }
}

/// A recent project: its name in a row that lights under the pointer.
private struct RecentRow: View {
    let name: String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: "music.note")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(Theme.sub))
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.well)))
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .font(.system(size: 13))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Chevron().stroke(Color(Theme.sub).opacity(0.8), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 6, height: 9)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .rowState(heard: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: right panel

/// The right panel, one job at a time (2026-12-13, after the owner's "뭐가 많아서 뭐가 뭔지 모르겠다"): at rest the
/// marker list, grouped by where each marker stands, with the song's three tools (곡 점검, 스템, 완성본) as one
/// line each at the bottom; a tool's line opens it as a page; an open marker is a page too, with the list folded
/// into the heading (‹ back, "1 / 6" that opens the whole list, ∧ ∨). On 12-12 the list stayed in view over an
/// open marker and the three tools were folds under it: the panel then showed three jobs at once.
private struct MarksPanel: View {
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

/// The markers, grouped by where each stands: 고를 것 (fixed versions wait for a choice), 요청 대기 (asked, not
/// answered yet), 새 마커, 끝남. A row is a marker's flag, as on the timeline's marker lane, its name and its time.
private struct MarkList: View {
    @ObservedObject var model: AppModel
    /// After a row was picked (the heading's popover closes itself).
    var picked: (() -> Void)?
    @AccessibilityFocusState private var rowFocus: String?

    init(model: AppModel, picked: (() -> Void)? = nil) {
        _model = ObservedObject(wrappedValue: model)
        self.picked = picked
    }

    private static let rowHeight: CGFloat = 28, headHeight: CGFloat = 27

    private struct Row: Identifiable {
        let number: Int
        let mark: Mark
        var id: String { mark.id }
    }
    private struct Group: Identifiable {
        let id: Int
        let title: String
        let rows: [Row]
    }

    private var groups: [Group] {
        var choose: [Row] = [], waiting: [Row] = [], fresh: [Row] = [], done: [Row] = []
        for (i, m) in model.marks.enumerated() {
            let row = Row(number: i + 1, mark: m)
            switch model.state(of: m) {
            case .fixes, .chosenMissing: choose.append(row)
            case .requested: waiting.append(row)
            case .fresh: fresh.append(row)
            case .chosen, .keptOriginal: done.append(row)
            }
        }
        return [Group(id: 0, title: String(localized: "고를 것 \(choose.count)"), rows: choose),
                Group(id: 1, title: String(localized: "요청 대기 \(waiting.count)"), rows: waiting),
                Group(id: 2, title: String(localized: "새 마커 \(fresh.count)"), rows: fresh),
                Group(id: 3, title: String(localized: "끝남 \(done.count)"), rows: done)].filter { !$0.rows.isEmpty }
    }

    /// How tall the whole list is (the let-down list over an open marker takes this, up to a limit).
    static func height(_ model: AppModel) -> CGFloat {
        var kinds = Set<Int>()
        for m in model.marks {
            switch model.state(of: m) {
            case .fixes, .chosenMissing: kinds.insert(0)
            case .requested: kinds.insert(1)
            case .fresh: kinds.insert(2)
            case .chosen, .keptOriginal: kinds.insert(3)
            }
        }
        return 8 + CGFloat(kinds.count) * headHeight + CGFloat(model.marks.count) * rowHeight
    }

    var body: some View {
        let groups = groups
        if model.marks.isEmpty {
            Text("거슬리는 구간을 타임라인에서 드래그하거나 멈춘 뒤 마커 추가(M)를 누르면 여기에 쌓여요.")
                .font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
        } else {
            rows(groups)
        }
    }

    private func rows(_ groups: [Group]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(groups) { g in
                Text(g.title).font(Theme.digits(11.5, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                    .padding(.horizontal, 14).padding(.top, 8)
                    .frame(height: Self.headHeight, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                ForEach(g.rows) { r in
                    MarkRow(model: model, mark: r.mark, number: r.number, selected: r.mark.id == model.selectedMarkID) {
                        model.selectMark(r.mark.id)
                        picked?()
                    }
                    .frame(height: Self.rowHeight)
                    .id("row-" + r.mark.id)   // the 완성본 rows are keyed by the marker's id too
                    .accessibilityFocused($rowFocus, equals: r.mark.id)
                }
            }
        }
        .padding(.bottom, 8)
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
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .studioHUD()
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
                    Spacer(minLength: 8)
                    Button { model.undoDelete() } label: {
                        Text("되돌리기").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(Theme.hudInk))
                            // a button face, not an underline (no underlined text buttons, 2026-12-12)
                            .padding(.horizontal, 9).frame(height: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.hudInk).opacity(0.14)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // once AI marks came in after the delete, ⌘Z takes them back first: no ⌘Z promise then
                    .help(d.commandZ ? String(localized: "⌘Z로도 되돌려요") : "")
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .studioHUD()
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
            .studioCard()
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

private struct RowDivider: View {
    var body: some View { Rectangle().fill(Color(Theme.line)).frame(height: 1).padding(.leading, 14) }
}

/// A marker's chip as on the timeline's marker lane: the red edge while it waits on the user (a wash of the red
/// with fixed versions to choose among), grey once finished.
private struct NumberPin: View {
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
private struct AITag: View {
    let size: CGFloat
    var body: some View {
        Text(verbatim: "AI").font(.system(size: size, weight: .medium)).foregroundStyle(Color(Theme.sub))
            .lineLimit(1).fixedSize()
            .help("AI가 추가한 마커예요")
    }
}

/// One line of the marker list: the flag, the marker's name, and where it is.
private struct MarkRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let number: Int
    var selected = false
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        let state = model.state(of: mark)
        let done = model.isFinished(mark)
        let memo = AppModel.memoTitle(mark)
        let hollow: Bool = { if case .fixes = state { return false }; return true }()
        Button(action: open) {
            HStack(spacing: 9) {
                NumberPin(number: number, done: done, hollow: hollow)
                // the user's own words tell markers apart better than the nearest lyric (8 of 9 said 「방은」 중간)
                Text(memo ?? model.describe(mark)).font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(done && !selected ? Theme.sub : Theme.ink))
                    .lineLimit(1).truncationMode(.tail)
                if mark.source == "ai" { AITag(size: 11) }
                Spacer(minLength: 6)
                Text(verbatim: Fmt.cs(mark.start)).font(Theme.digits(11.5)).foregroundStyle(Color(Theme.sub))
                    .lineLimit(1).fixedSize()
                // what it waits for or how it ended, in its own column so the times line up
                Group {
                    if case .fixes = state {
                        Text("수정본 \(model.shownCandidates(for: mark.id).count)개").font(Theme.digits(11.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                    } else if case .chosenMissing = state {
                        Text("지워짐").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.accentText))
                    } else if case .chosen = state {
                        Text("선택됨").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.heardText))
                    } else if case .keptOriginal = state {
                        Text("원본 유지").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    }
                }
                .lineLimit(1).minimumScaleFactor(0.85)
                .frame(width: 74, alignment: .trailing)   // "Original kept" in English needs 74
            }
            .padding(.horizontal, 14)
            .frame(maxHeight: .infinity)
            .background(Color(selected ? Theme.selected : Theme.ink).opacity(selected ? 1 : hover ? 0.05 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(memo != nil ? "\(mark.kind.label), \(model.describe(mark))" : mark.kind.label)
        .accessibilityLabel(String(localized: "마커 \(number), \(mark.kind.label), \(memo ?? model.describe(mark)), \(Fmt.cs(mark.start))")
                            + (mark.source == "ai" ? ", AI" : ""))
        .accessibilityValue(Self.label(state))
        .accessibilityHint(String(localized: "열기"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    static func range(_ m: Mark) -> String {
        m.isPoint ? Fmt.cs(m.start) : "\(Fmt.cs(m.start))–\(Fmt.cs(m.end))"
    }

    /// What a marker waits for, plainly (no box). Nothing for a new one, so the markers whose fixes wait on the
    /// user (수정본 N개) stand out.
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

/// 이걸로 선택 | 원본 유지 | 보관 for the open marker, pinned under its page: in reach however many fixed versions
/// or however long a memo it has, and always in the same places (a number key changes what plays, never what a
/// button under the pointer does. Codex 18차). The same order as on the iPhone. 이걸로 선택 takes the fixed version
/// being heard, 원본 유지 leaves the spot as it is, 보관 puts the heard one away. The filled one is the one that
/// takes what plays now.
private struct DecisionBar: View {
    @ObservedObject var model: AppModel
    let mark: Mark

    var body: some View {
        let heard: Candidate? = model.activeSlot == 0 ? nil
            : model.candidate(slot: model.activeSlot).flatMap { $0.mark_id == mark.id ? $0 : nil }
        let chosenID = mark.chosen_candidate_id
        let isChoice = heard != nil && heard?.id == chosenID
        let shelved = model.archivedCandidates(for: mark.id)
        VStack(spacing: 0) {
            Rectangle().fill(Color(Theme.line2)).frame(height: 1)
            HStack(spacing: 7) {
                if heard != nil, !isChoice {
                    Button { model.choose(heard, for: mark.id) } label: { Text("이걸로 선택").lineLimit(1).frame(maxWidth: .infinity) }
                        .buttonStyle(PrimaryButtonStyle())
                        .help(String(localized: "이 수정본으로 선택"))
                } else {
                    Button {} label: { Text("이걸로 선택").lineLimit(1).frame(maxWidth: .infinity) }
                        .buttonStyle(OutlineButtonStyle(tall: true))
                        .disabled(true)
                        .help(isChoice ? String(localized: "지금 듣는 수정본이 선택돼 있어요") : String(localized: "수정본을 듣는 동안 그 수정본을 골라요"))
                }
                if heard == nil, chosenID == nil {
                    Button { model.choose(nil, for: mark.id) } label: { Text("원본 유지").lineLimit(1) }
                        .buttonStyle(PrimaryButtonStyle())
                        .help(String(localized: "수정하지 않고 원본 유지"))
                } else {
                    Button { model.choose(nil, for: mark.id) } label: { Text("원본 유지").lineLimit(1) }
                        .buttonStyle(OutlineButtonStyle(tall: true))
                        .disabled(chosenID == "original")
                        .help(String(localized: "수정하지 않고 원본 유지"))
                }
                Button { if let c = heard { model.archive([c]) } } label: { Text("보관").lineLimit(1) }
                    .buttonStyle(OutlineButtonStyle(tall: true))
                    .disabled(heard == nil || isChoice || shelved.contains { $0.id == heard?.id })
                    .help("안 쓸 수정본을 접어 둬요. 번호와 숫자 키는 그대로예요")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .background(Color(Theme.panel))
    }
}

private struct SaveFooterBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(subtitle)
                        .font(.system(size: 11.5, weight: model.staleChosenMarkNumbers.isEmpty ? .regular : .medium))
                        .foregroundStyle(Color(model.staleChosenMarkNumbers.isEmpty ? Theme.sub : Theme.accentText))
                        .lineLimit(1)
                    if let e = model.lastExport {
                        Text("최근 저장: \(e.lastPathComponent)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if model.masterWork != nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("처리 중…").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    }
                } else {
                    // the next thing to do is the one black button: choosing while markers wait, saving after
                    let choosing = model.markCounts.toChoose > 0
                    Button { model.showSaveSheet = true } label: {
                        HStack(spacing: 5) {
                            Text("고친 곡 저장…").lineLimit(1)
                            KeyHint(key: "⌘S", ink: choosing ? Theme.sub : Theme.primaryInk)
                        }
                        .fixedSize()   // the line beside it gives way, not the button (English is wider)
                    }
                    .buttonStyle(SaveButtonStyle(primary: !choosing))
                    .help("지금까지 고른 수정본과 곡 다듬기를 합쳐 파일로 저장해요 (⌘S)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .studioBar(edge: .top)
        }
    }

    private var subtitle: String {
        if !model.staleChosenMarkNumbers.isEmpty {
            return String(localized: "마커 \(MasterSection.list(model.staleChosenMarkNumbers)) 위치 변경됨, 다시 만들기 필요")
        }
        let n = model.chosenFixes.count
        if n > 0 { return String(localized: "고른 수정 \(n)곳 적용해 저장") }
        return String(localized: "원곡 다듬기, 파일로 저장")
    }
}

/// 고친 곡 저장… in the panel's footer: black once nothing waits for a choice, a grey button until then.
private struct SaveButtonStyle: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View {
        if primary {
            PrimaryButtonStyle().makeBody(configuration: configuration)
        } else {
            OutlineButtonStyle(tall: true).makeBody(configuration: configuration)
        }
    }
}

private struct SaveSongSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showChecklist = false
    @State private var saveFolder: URL = Panels.defaultExportParent()
    @State private var exportFormat: String? = nil
    @State private var includeReaper = false

    private enum LoudnessChoice: Hashable { case streaming, louder, original }

    private var loudnessChoice: LoudnessChoice {
        if !model.masterSettings.loudness { return .original }
        return model.masterSettings.target > -12.5 ? .louder : .streaming
    }

    var body: some View {
        let chosen = model.chosenFixes
        let staleNums = model.staleChosenMarkNumbers
        let unchosen = model.unchosenMarks
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("고친 곡 저장하기")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("발매 전 점검표…") { showChecklist = true }
                    .buttonStyle(TextButtonStyle())
                    .sheet(isPresented: $showChecklist) { ReleaseChecklistSheet(model: model) }
                Button("닫기") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }

            Text(chosen.isEmpty
                 ? String(localized: "원곡에 아래 전체 다듬기와 음량을 적용해 새 파일로 저장해요. 원본 프로젝트는 바뀌지 않아요.")
                 : String(localized: "마커에서 고른 수정 \(chosen.count)곳을 원곡과 자연스럽게 합친 뒤 새 파일로 저장해요. 원본 프로젝트는 바뀌지 않아요."))
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)

            if !staleNums.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.accentText))
                    Text("마커 \(MasterSection.list(staleNums))의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 해당 마커에서 ‘다시 만들기’를 누른 뒤 저장하는 것을 권장해요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.ink))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.accent).opacity(0.09)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.3), lineWidth: 1))
            }

            if !unchosen.isEmpty {
                // left out of the file: in the colour of 고를 것, not of a footnote
                Text("수정본을 아직 고르지 않은 마커(\(MasterSection.list(unchosen)))는 원본 그대로 저장돼요.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(Theme.accentText))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Card {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("음량 크기")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Segmented(
                            items: [
                                (LoudnessChoice.streaming, String(localized: "음원 사이트 표준")),
                                (LoudnessChoice.louder, String(localized: "조금 크게")),
                                (LoudnessChoice.original, String(localized: "원곡 크기 유지")),
                            ],
                            selection: Binding(
                                get: { loudnessChoice },
                                set: { v in
                                    model.setMaster {
                                        switch v {
                                        case .streaming: $0.loudness = true; $0.target = -14.0
                                        case .louder: $0.loudness = true; $0.target = -11.0
                                        case .original: $0.loudness = false
                                        }
                                    }
                                }
                            ),
                            compact: true
                        )
                        Text(loudnessHint)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(Theme.sub))
                    }

                    RowDivider()

                    HStack(spacing: 16) {
                        Toggle("전체 배경 잡음 줄이기", isOn: Binding(get: { model.masterSettings.denoise }, set: { v in model.setMaster { $0.denoise = v } }))
                        Toggle("날 선 고음·기계음 다듬기", isOn: Binding(get: { model.masterSettings.polish }, set: { v in model.setMaster { $0.polish = v } }))
                    }
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text("파일 형식")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Segmented(
                        items: [
                            ("", String(localized: "고음질 WAV (24비트)")),
                            ("alac", String(localized: "Apple 무손실 (ALAC)")),
                            ("aac", String(localized: "공유용 (AAC-256)")),
                        ],
                        selection: Binding(
                            get: { exportFormat ?? "" },
                            set: { exportFormat = $0.isEmpty ? nil : $0 }
                        ),
                        compact: true
                    )
                    Toggle("REAPER 프로젝트 파일(.rpp)도 함께 저장", isOn: $includeReaper)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))

                    RowDivider()

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("저장 위치: \(saveFolder.lastPathComponent)")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color(Theme.ink))
                            Text(verbatim: saveFolder.path)
                                .font(.system(size: 10.5))
                                .foregroundStyle(Color(Theme.sub))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        Button("폴더 바꾸기…") {
                            if let url = Panels.pickExportParent(initial: saveFolder) { saveFolder = url }
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                    Text("고른 폴더 안에 새 폴더(\(model.title)-날짜)를 만들어 오디오, 가사, 작업 기록을 함께 저장해요.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let e = model.lastExport {
                HStack(spacing: 8) {
                    Text("최근 저장된 폴더: \(e.lastPathComponent)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                    Button("Finder에서 열기") { NSWorkspace.shared.activateFileViewerSelecting([e]) }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                }
            }

            HStack {
                Button("앱 안에서 먼저 들어보기") {
                    model.buildMaster()
                    dismiss()
                }
                .buttonStyle(OutlineButtonStyle())
                .disabled(model.masterWork != nil)
                Spacer()
                Button("취소") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                Button("이 폴더에 저장") {
                    model.exportMaster(to: saveFolder, exportDAW: includeReaper ? "reaper" : nil, exportFormat: exportFormat)
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(model.masterWork != nil)
            }
        }
        .padding(20)
        .frame(width: 500)
        .background(Color(Theme.bg))
    }

    private var loudnessHint: String {
        switch loudnessChoice {
        case .streaming: return String(localized: "YouTube·Spotify·Apple Music에 알맞은 크기(-14 LUFS)로 맞춰요")
        case .louder: return String(localized: "소리를 조금 더 또렷하고 크게(-11 LUFS) 키워요")
        case .original: return String(localized: "음량 크기는 건드리지 않고 원래 볼륨 그대로 저장해요")
        }
    }
}

private struct ShortcutsSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private struct Item { let key: String; let title: String; let detail: String }

    private var sections: [(String, [Item])] {
        [
            (String(localized: "재생과 탐색"), [
                Item(key: "Space", title: String(localized: "재생 / 일시정지"), detail: String(localized: "지금 커서 위치에서 듣거나 멈춰요")),
                Item(key: "Home", title: String(localized: "처음으로"), detail: String(localized: "곡의 맨 앞(0:00)으로 이동해요")),
                Item(key: "L", title: String(localized: "구간 반복"), detail: String(localized: "고른 구간이나 열린 마커를 계속 반복해 들어요")),
                Item(key: "[ / ]", title: String(localized: "속도 조절"), detail: String(localized: "음높이는 그대로 두고 느리게 또는 원래 속도로 들어요")),
                Item(key: "F / + / −", title: String(localized: "타임라인 확대·축소"), detail: String(localized: "전체 보기(F)와 확대(+)/축소(−)")),
            ]),
            (String(localized: "마커 찍고 비교하기"), [
                Item(key: "M", title: String(localized: "마커 추가"), detail: String(localized: "드래그한 구간이나 커서 위치에 새 마커를 만들어요")),
                Item(key: "`", title: String(localized: "원본 ↔ 수정본 비교"), detail: String(localized: "원본과 수정본(또는 완성본)을 즉시 바꿔 들어요")),
                Item(key: "0 / 1–9", title: String(localized: "바로 골라 듣기"), detail: String(localized: "0은 원본, 1–9는 열린 마커의 수정본 번호를 바로 재생해요")),
                Item(key: "R", title: String(localized: "바뀐 소리만 듣기"), detail: String(localized: "수정본에서 빠지거나 바뀐 부분의 차이만 들어요")),
                Item(key: "B", title: String(localized: "선택한 주파수 대역만 듣기"), detail: String(localized: "스펙트로그램에서 고른 주파수 대역만 남기고 들어요")),
                Item(key: "⌘1", title: String(localized: "수정본 줄 접기/펼치기"), detail: String(localized: "열린 마커의 수정본을 모두 보거나, 비교하는 것 하나만 남겨요")),
                Item(key: "⌘2", title: String(localized: "스펙트로그램 켜기/끄기"), detail: String(localized: "주파수 그림을 열어 대역을 드래그할 수 있어요")),
                Item(key: "⌘3", title: String(localized: "음표 줄 접기/펼치기"), detail: String(localized: "악기의 음표를 피아노 롤로 보거나 한 줄로 접어요")),
                Item(key: "⌘4", title: String(localized: "스템 줄 접기/펼치기"), detail: String(localized: "악기별 줄을 보거나 한 줄로 접어요. 접어도 솔로와 뮤트는 그대로예요")),
            ]),
            (String(localized: "정리와 저장"), [
                Item(key: "↑ / ↓", title: String(localized: "이전·다음 마커"), detail: String(localized: "마커 목록을 순서대로 옮겨 다녀요")),
                Item(key: "← / →", title: String(localized: "마커 위치 미세 이동"), detail: String(localized: "선택한 마커 위치를 조금씩 앞뒤로 옮겨요")),
                Item(key: "⌘Z", title: String(localized: "되돌리기"), detail: String(localized: "마커 삭제·이동·유형·이펙트·점검 제외 등을 되돌려요")),
                Item(key: "Esc", title: String(localized: "닫기 / 선택 해제"), detail: String(localized: "메모 입력 끝내기, 열린 마커 닫기, 선택 지우기")),
                Item(key: "⌘S", title: String(localized: "고친 곡 저장…"), detail: String(localized: "형식과 폴더를 골라 완성본을 저장해요")),
                Item(key: "⌘/", title: String(localized: "단축키 창 열기"), detail: String(localized: "언제든 이 단축키 안내를 다시 열어요")),
            ]),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("단축키 안내")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(OutlineButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(sections, id: \.0) { title, items in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(title)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color(Theme.ink))
                            Card {
                                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                                    if idx > 0 { RowDivider() }
                                    HStack(spacing: 12) {
                                        Text(verbatim: item.key)
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(Color(Theme.ink))
                                            .padding(.horizontal, 7).padding(.vertical, 3)
                                            .frame(minWidth: 74)
                                            .studioTile(on: false, radius: 6)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(item.title)
                                                .font(.system(size: 12.5, weight: .medium))
                                                .foregroundStyle(Color(Theme.ink))
                                            Text(item.detail)
                                                .font(.system(size: 11))
                                                .foregroundStyle(Color(Theme.sub))
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                }
                            }
                        }
                    }
                }
            }
            .frame(height: 440)
        }
        .padding(20)
        .frame(width: 520)
        .background(Color(Theme.bg))
    }
}

/// The open marker, under the list: its name, what it is (유형, 위치, 구간, the memo), then what is being heard and
/// the choice (이걸로 선택 / 원본 유지 / 보관), then making more fixed versions. Comparing is on the timeline (a lane
/// per fixed version, the one 원본 | 수정본 switch over them), so the panel no longer lists the sounds again.
private struct MarkDetail: View {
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

/// 직접 고치기: the processing cards, in their fixed order. A switch or a released slider makes the
/// "이펙트 수정본" again (it replaces the previous one and keeps its number).
private struct CardsSection: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var dragging: [String: Double] = [:]   // slider values while held
    @State private var confirmingPitchSplit = false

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
                        if model.cardCandidate(for: mark.id) == nil, cards.contains(where: \.isActive) {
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
                // a note on a local stem can be moved with 음정/박자; anything else is the AI's
                Text(pitchBlocked(.pitch) == nil
                     ? String(localized: "음정/박자 카드로 이 스템의 한 음을 옮길 수 있어요. 그 밖의 멜로디·박자·엔딩 문제는 AI에게 맡겨 보세요.")
                     : String(localized: "멜로디·박자·엔딩 문제는 이펙트로 고치기 어려워요. AI에게 맡겨 보세요."))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(Array(cards.enumerated()), id: \.element.id) { i, c in
                    if i > 0 { RowDivider() }
                    if let kind = CardKind(rawValue: c.kind) { row(kind, c) }
                }
            }
            .studioCard(radius: Theme.Radius.tile, shadow: false)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous))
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

    /// Why 음정/박자 cannot be used on this marker (nil: it can): it moves one note of a local stem, so it needs a
    /// 수정 대상 stem that adds up to the original, and it does not mix with 배음 제한. Other cards: nil.
    private func pitchBlocked(_ kind: CardKind) -> String? {
        guard kind == .pitch else { return nil }
        guard let s = mark.stem else { return String(localized: "로컬 스템에서만 사용") }
        guard model.stemPitchable(s) else { return String(localized: "로컬 스템 분리 후 사용") }
        if mark.harmonics != nil { return String(localized: "배음 제한과 함께 쓸 수 없음") }
        return nil
    }

    private func row(_ kind: CardKind, _ c: ChainCard) -> some View {
        let value = dragging[c.kind] ?? c.amount
        // on one instrument only some cards work; the others wait, untouched, for 곡 전체
        let wholeOnly = mark.stem != nil && !AppModel.stemCards.contains(kind)
        let blocked = pitchBlocked(kind)
        let off = wholeOnly || blocked != nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Toggle("", isOn: Binding(get: { c.on }, set: { model.setCard(mark.id, kind, on: $0) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                VStack(alignment: .leading, spacing: 1) {
                    Text(kind.label).font(.system(size: 12.5, weight: c.on && !off ? .semibold : .regular))
                        .foregroundStyle(Color(c.on && !off ? Theme.ink : Theme.sub))
                        .lineLimit(1)
                    Text(wholeOnly ? String(localized: "곡 전체에서만 사용") : blocked ?? kind.hint(band: mark.band != nil))
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
            }
            .disabled(off)
            if kind == .pitch, blocked != nil {
                pitchRecoveryAction
                    .padding(.leading, 40)
            }
            if c.on && !off {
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
                if kind == .pitch { pitchMoves(c).padding(.leading, 40) }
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

    @ViewBuilder private var pitchRecoveryAction: some View {
        Group {
            if mark.stem == nil {
                if let localStem = model.fixableStems.first(where: { model.stemPitchable($0.part) }) {
                    Button("\(localStem.shown) 대상으로 바꾸기") { model.setMarkStem(mark.id, localStem.part) }
                        .buttonStyle(TextButtonStyle(size: 11))
                } else {
                    Button(model.splittingStems ? String(localized: "로컬 스템 나누는 중…") : String(localized: "로컬 보컬 분리 (MIT · 무료)")) {
                        splitForPitch()
                    }
                    .buttonStyle(TextButtonStyle(size: 11))
                    .disabled(model.splittingStems)
                }
            } else if let s = mark.stem, !model.stemPitchable(s) {
                Button(model.splittingStems ? String(localized: "로컬 스템 나누는 중…") : String(localized: "로컬 보컬 분리로 바꾸기 (데이터셋 안내)")) {
                    splitForPitch()
                }
                .buttonStyle(TextButtonStyle(size: 11))
                .disabled(model.splittingStems)
            }
        }
        .confirmationDialog(
            model.localSplitReplacesKeptStems
                ? String(localized: "지금 스템을 로컬 보컬 분리로 바꿀까요?")
                : String(localized: "로컬 보컬 분리를 시작할까요?"),
            isPresented: $confirmingPitchSplit,
            titleVisibility: .visible
        ) {
            Button("안내 확인하고 분리") { model.separateLocalStems(mode: "vocals", acceptResearchWeights: true) }
            Button("이용 안내 · 모델 고지 보기…") { model.showNoticesSheet = true }
            Button("취소", role: .cancel) {}
        } message: {
            if model.localSplitReplacesKeptStems {
                Text("Kim MelBand RoFormer(2026-04-22 MIT 재라이선스)는 학습 데이터에 MUSDB18·MoisesDB(비상업·연구용)가 포함돼 발매 전 확인이 필요해요. 모델 가중치는 제3자 저장소(Hugging Face)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 지금 스템(\(stemsProvenance(model.stems?.source)) \(model.stems?.present.count ?? 0)개)은 보관해 두어 ‘이전 스템 되돌리기’로 되돌릴 수 있어요.")
            } else {
                Text("Kim MelBand RoFormer(2026-04-22 MIT 재라이선스)는 학습 데이터에 MUSDB18·MoisesDB(비상업·연구용)가 포함돼 상업 발매 전 확인이 필요해요. 모델 가중치는 제3자 저장소(Hugging Face)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 또는 DAW에서 뽑은 무손실 WAV 스템을 가져와 쓸 수도 있어요.")
            }
        }
    }

    /// The pitch card's own split: confirms dataset-notice consent (and notes backup when replacing kept stems).
    private func splitForPitch() {
        confirmingPitchSplit = true
    }

    /// 음정/박자's move: how far the note goes in pitch (cents, ±200) and in time (ms, ±120). A marker that keeps
    /// its timing leaves the time alone.
    @ViewBuilder private func pitchMoves(_ c: ChainCard) -> some View {
        let cents = dragging["pitch.cents"] ?? c.cents ?? 0
        let shift = dragging["pitch.shift"] ?? c.shift_ms ?? 0
        let keepsTiming = mark.keep.contains("timing")
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("음높이").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                Slider(value: Binding(get: { cents }, set: { dragging["pitch.cents"] = $0.rounded() }), in: -200...200) { editing in
                    if !editing, let v = dragging["pitch.cents"] {
                        dragging["pitch.cents"] = nil
                        model.setCard(mark.id, .pitch, cents: v)
                    }
                }
                .controlSize(.small)
                .tint(Color(Theme.ink))
                Text(ChainCard.centsText(cents)).font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Color(Theme.sub)).frame(width: 44, alignment: .trailing)
            }
            .help("반음 = 100센트. 음이 낮으면 +로, 높으면 −로 옮겨요")
            HStack(spacing: 8) {
                Text("박자").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                Slider(value: Binding(get: { shift }, set: { dragging["pitch.shift"] = $0.rounded() }), in: -120...120) { editing in
                    if !editing, let v = dragging["pitch.shift"] {
                        dragging["pitch.shift"] = nil
                        model.setCard(mark.id, .pitch, shiftMs: v)
                    }
                }
                .controlSize(.small)
                .tint(Color(Theme.ink))
                .disabled(keepsTiming)
                Text(ChainCard.shiftText(shift)).font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Color(Theme.sub)).frame(width: 44, alignment: .trailing)
            }
            .help(keepsTiming ? String(localized: "이 마커는 박자를 지켜요. 음높이만 옮겨요")
                              : String(localized: "음이 늦으면 −로 당기고, 이르면 +로 밀어요"))
            Toggle(String(localized: "목소리 톤 유지 (포먼트)"),
                   isOn: Binding(get: { c.formant ?? true }, set: { model.setCard(mark.id, .pitch, formant: $0) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))
                .foregroundStyle(Color(Theme.sub))
                .help("음높이를 바꿔도 원래 목소리의 음색과 성도 톤을 그대로 지켜요")
            if keepsTiming {
                Text("박자 유지 마커라 박자는 옮기지 않아요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            } else if abs(cents) < 1e-6 && abs(shift) < 1e-6 {
                Text("음높이나 박자를 옮기면 수정본을 만들어요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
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
                    .studioCard(radius: 8, fill: Theme.elevated, shadow: false)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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

private struct SendSongToBeatView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var original = false
    @State private var midi = false

    var body: some View {
        let count = model.stems?.present.count ?? 0
        VStack(alignment: .leading, spacing: 16) {
            Text("비트로 전부 보내기").font(.headline)
            Text("스템 \(count)개를 새 비트의 첫 마디에 맞춰요. 박자 분석이 있으면 그 빠르기를 써요.")
                .foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                Toggle(count == 0 ? String(localized: "원본 오디오") : String(localized: "원본 오디오도 넣기 (처음에는 음소거)"),
                       isOn: $original)
                Toggle("MIDI도 편집할 수 있게 넣기", isOn: $midi)
            }
            .toggleStyle(.checkbox)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).studioCard()
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.buttonStyle(TextButtonStyle())
                Button("비트로 보내기") {
                    model.sendSongToBeat(original: original, midi: midi)
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canImportMIDI || model.analyzingBeats || count == 0 && !original)
            }
        }
        .padding(22).frame(width: 420)
        .background(Color(Theme.canvas))
        .onAppear { original = count == 0 }
    }
}

/// Where the stems came from, as the stems section names them: a local split, verified external stems,
/// a song made from a beat, or Suno's.
fileprivate func stemsProvenance(_ source: StemsFile.Source?) -> String {
    guard let source else { return String(localized: "Suno 스템") }
    let tier = source.licenseTier
    if source.provider == "aftertake-beat" {
        return tier.requiresReview ? String(localized: "비트에서 만든 스템 (연구용 가중치)") : String(localized: "비트에서 만든 스템")
    }
    if source.isExternalSplit && source.clip_id == nil {
        if source.sample_locked == true {
            if tier == .cleared {
                return source.tool ?? String(localized: "외부 스템 (확인됨)")
            }
            return String(localized: "외부 스템 (샘플 동기화)")
        }
        return source.tool ?? String(localized: "외부 스템")
    }
    guard source.isLocalSplit || source.sample_locked == true else { return String(localized: "Suno 스템") }
    switch tier {
    case .authorRestricted: return String(localized: "로컬 분리 (연구용 가중치)")
    case .datasetNotice: return String(localized: "로컬 분리 (데이터셋 안내 · MIT)")
    case .cleared: return String(localized: "로컬 분리 (MIT)")
    case .unverified: return String(localized: "로컬 분리")
    }
}

fileprivate func stemsProvenanceDetail(_ source: StemsFile.Source?) -> String {
    guard let source else { return "" }
    if source.isExternalSplit && source.clip_id == nil {
        var parts: [String] = []
        if let tool = source.tool, !tool.isEmpty {
            parts.append(String(localized: "도구: \(tool)"))
        }
        parts.append(source.licenseTier == .cleared
                     ? String(localized: "상업 사용 확인됨")
                     : String(localized: "상업 사용 미확인"))
        if source.sample_locked == true {
            parts.append(String(localized: "무손실 샘플 동기화 검증됨"))
        }
        if let terms = source.terms_url, !terms.isEmpty {
            parts.append(terms)
        }
        return parts.joined(separator: " · ")
    }
    return source.weights_license.map { String(localized: "모델 가중치 라이선스: \($0)") } ?? ""
}

/// The kept set, for 이전 스템 되돌리기: where it came from and how many parts.
fileprivate func backupLabel(_ backup: StemsFile.Backup) -> String {
    let count = backup.part_count ?? 0
    switch backup.provider {
    case "local-mlx"?, "local-onnx"?:
        switch backup.licenseTier {
        case .authorRestricted: return String(localized: "로컬 분리 \(count)개 (연구용 가중치)")
        case .datasetNotice: return String(localized: "로컬 분리 \(count)개 (데이터셋 안내)")
        case .cleared, .unverified: return String(localized: "로컬 분리 \(count)개")
        }
    case "aftertake-beat"?:
        return String(localized: "비트에서 만든 스템 \(count)개")
    case "suno"?:
        return String(localized: "Suno 스템 \(count)개")
    default:
        return String(localized: "가져온 스템 \(count)개")
    }
}

/// 스템: the song split into instruments (a free local split here, or Suno's stems brought in by an AI). Solo /
/// mute / notes live in the timeline's gutter (notes / solo / mute icons); this section explains them, or offers
/// the split when there are none.
private struct StemsSection: View {
    @ObservedObject var model: AppModel
    @State private var sending = false
    @State private var helpShown = false
    @State private var askingResearch = false
    @State private var confirmingLocalVocals = false
    @State private var confirmingRestore = false

    var body: some View {
        let parts = model.stems?.present ?? []
        let open = true   // a page of the right panel (2026-12-13): nothing to fold
        VStack(alignment: .leading, spacing: 8) {
            DisclosureHeader(title: String(localized: "스템"), open: open, folds: false) {} summary: {
                Text(parts.isEmpty ? String(localized: "없음") : String(localized: "\(parts.count)개"))
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                Spacer()
                Button("스템 가져오기…") { Panels.importStems(model) }
                    .buttonStyle(TextButtonStyle(size: 11.5))
                    .disabled(!model.canImportMIDI)
            }
            if open {
                Button("비트로 전부 보내기…") { sending = true }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(!model.canImportMIDI || model.analyzingBeats)
                    .sheet(isPresented: $sending) { SendSongToBeatView(model: model) }
                if model.splittingStems {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("로컬에서 스템 나누는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                }
                if parts.isEmpty {
                    Text("곡을 보컬·반주나 악기별로 나눠 따로 듣고, 한 악기에서만 수정할 수 있어요. 이 Mac에서 무료로 나누거나, Suno에 AI로 요청해 나눌 수 있어요(크레딧이 들어요).")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { localButtons }
                        VStack(alignment: .leading, spacing: 6) { localButtons }
                    }
                    qualityPicker
                    fourStemModelPicker
                    Button("외부 무손실 WAV 가져오기…") { Panels.importStems(model, sampleLocked: true) }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(!model.canImportMIDI)
                        .help("Logic Pro·Moises·LALAL.AI 등에서 만든 무손실 WAV 스템을 합산·지연 검증해 가져와요")
                    Text("로컬로 나눈 스템(데이터셋 안내 확인 필요)이나 검증된 외부 무손실 WAV는 합치면 원곡과 같아서, 음정/박자 카드로 한 음을 옮길 수 있어요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("보컬·반주 (10크레딧)") { model.copyStemsRequest(mode: "two") }
                            .buttonStyle(OutlineButtonStyle())
                            .help("AI에 보낼 요청문을 복사해요. AI가 크레딧을 쓰기 전에 다시 확인해요")
                        Button("12트랙 (50크레딧)") { model.copyStemsRequest(mode: "twelve") }
                            .buttonStyle(OutlineButtonStyle())
                            .help("보컬, 코러스, 드럼, 베이스, 기타, 건반 등 12트랙으로 나누는 요청문을 복사해요")
                    }
                    Text("Suno 버튼을 누르면 AI에 보낼 요청문이 복사돼요. 크레딧은 AI가 다시 물어본 뒤에 써요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    midiButton
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(provenance).font(.system(size: 11, weight: .medium)).foregroundStyle(Color(Theme.ink))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .studioWell(radius: 5)
                                .help(stemsProvenanceDetail(model.stems?.source))
                            Spacer(minLength: 4)
                            midiButton
                            // what the stem buttons do and what these stems are good for: read once, so behind ?
                            IconButton(symbol: helpShown ? "questionmark.circle.fill" : "questionmark.circle",
                                       help: String(localized: "스템 버튼 설명")) {
                                withAnimation(.easeOut(duration: 0.15)) { helpShown.toggle() }
                            }
                        }
                        Text("타임라인 왼쪽의 스템 줄에서 솔로, 뮤트, 음표 버튼으로 다뤄요.")
                            .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        if helpShown {
                        Legend(symbol: "headphones", text: String(localized: "솔로: 이 스템만 듣기 (여러 개 켜면 켠 것끼리)"))
                        Legend(symbol: "speaker.slash.fill", text: String(localized: "뮤트: 이 스템 소리 끄기"))
                        Legend(symbol: "music.note", text: String(localized: "음표: 이 스템의 음을 피아노 롤로 보기"))
                        Text(model.stems?.source?.provider == "aftertake-beat"
                             ? String(localized: "비트의 트랙을 그대로 내보낸 스템이라 합치면 원곡과 같아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들고, 음정/박자 카드로 한 음을 옮길 수 있어요. 흐린 이름은 듣기 전용이에요.")
                             : isLocal
                             ? String(localized: "원곡과 샘플 단위로 일치하는 스템이라 합치면 원곡과 같아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들고, 음정/박자 카드로 한 음을 옮길 수 있어요. 흐린 이름은 듣기 전용이에요.")
                             : String(localized: "외부에서 새로 만든 스템이라 원곡과 똑같지는 않아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들어요. 흐린 이름은 듣기 전용이에요."))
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
                        if !isLocal || isResearch {
                            VStack(alignment: .leading, spacing: 4) {
                                Button("로컬 보컬 분리로 바꾸기 (데이터셋 안내)") { confirmingLocalVocals = true }
                                    .buttonStyle(OutlineButtonStyle())
                                    .disabled(model.splittingStems)
                                    .help("이 Mac에서 보컬과 반주를 다시 나눠요. Kim MelBand RoFormer(MIT)는 학습에 MUSDB18·MoisesDB가 포함돼 먼저 안내를 확인해요")
                                Text("음정/박자 편집이나 직접 다시 부르기가 필요하면 이 Mac에서 다시 나누거나 무손실 외부 WAV를 가져와 쓸 수 있어요. 지금 스템은 보관해 두어 되돌릴 수 있어요.")
                                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                                    .fixedSize(horizontal: false, vertical: true)
                                qualityPicker
                            }
                            .padding(.top, 4)
                        } else {
                            Button("로컬 4스템으로 바꾸기 (데이터셋·연구용 안내)") { askingResearch = true }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                                .disabled(model.splittingStems)
                                .help("보컬·드럼·베이스·그 밖 4개 스템으로 다시 나눠요. 연구용·비상업 학습 데이터 조건이 있어 먼저 안내를 확인해요")
                                .padding(.top, 4)
                            qualityPicker
                            fourStemModelPicker
                        }
                        if let backup = model.stems?.backup {
                            Button("이전 스템 되돌리기 (\(backupLabel(backup)))") { confirmingRestore = true }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                                .disabled(model.splittingStems)
                                .help("로컬 분리 전에 보관해 둔 스템으로 되돌려요")
                                .padding(.top, 2)
                        }
                    }
                }
            }
        }
        .confirmationDialog(String(localized: "로컬 보컬 분리 (Kim · 데이터셋 안내)"), isPresented: $confirmingLocalVocals, titleVisibility: .visible) {
            Button("안내 확인하고 분리") { model.separateLocalStems(mode: "vocals", acceptResearchWeights: true) }
            Button("이용 안내 · 모델 고지 보기…") { model.showNoticesSheet = true }
            Button("취소", role: .cancel) {}
        } message: {
            if parts.isEmpty {
                Text("Kim MelBand RoFormer 가중치는 2026-04-22에 MIT로 재라이선스되었으나, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 약 1,400곡 학습을 밝혔어요. 모델 가중치는 제3자 저장소(Hugging Face, 약 435 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 발매곡은 필요 시 DAW/상용 도구의 무손실 WAV 스템 가져오기를 사용하세요.")
            } else {
                Text("지금 쓰던 스템(\(provenance))을 이 Mac에서 나눈 보컬·반주로 바꿔요. Kim MelBand RoFormer(MIT)는 학습에 MUSDB18·MoisesDB가 포함돼 발매 전 확인이 필요해요. 모델 가중치는 제3자 저장소(Hugging Face)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 지금 스템은 보관해 두어 ‘이전 스템 되돌리기’로 되돌릴 수 있어요.")
            }
        }
        .confirmationDialog(String(localized: "이전 스템으로 되돌리기"), isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("이전 스템으로 되돌리기") { model.restorePreviousStems() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("지금 스템(\(provenance))을 지우고 보관해 둔 \(model.stems?.backup.map(backupLabel) ?? "")으로 되돌려요. 원곡, 마커, 이미 만든 수정본은 그대로 남아요.")
        }
        .confirmationDialog(String(localized: "연구용·데이터셋 안내 확인 후 4스템 나누기"), isPresented: $askingResearch, titleVisibility: .visible) {
            Button("동의하고 나누기") { model.separateLocalStems(mode: "4stems", acceptResearchWeights: true) }
            Button("이용 안내 · 모델 고지 보기…") { model.showNoticesSheet = true }
            Button("취소", role: .cancel) {}
        } message: {
            Text(fourStemNoticeText)
        }
    }

    private var fourStemNoticeText: String {
        switch model.stemFourModel {
        case "subroformer":
            return String(localized: "SubRoformer(arXiv:2611.08130 · 48 kHz 네이티브)는 MIT 가중치이지만, MUSDB18-HQ 100곡과 내부 500곡이 학습 데이터에 포함되어 있어요. 제3자 저장소(Hugging Face, 약 207 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.")
        case "scnet":
            return String(localized: "SCNet Base ONNX는 MIT 가중치(starrytong/SCNet#35)이지만 MUSDB18-HQ(교육·비상업 데이터셋)로만 학습되었어요. 제3자 저장소(Hugging Face, 약 13 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.")
        case "hybrid":
            return String(localized: "Kim + SCNet-large 하이브리드는 MIT 가중치이지만 학습 데이터에 연구용·비상업용 음원(MUSDB18·MoisesDB·MUSDB18-HQ)이 포함되어 있어요. 제3자 저장소(Hugging Face, 약 480 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.")
        default:
            return String(localized: "HTDemucs(보컬·드럼·베이스·그 밖)는 코드만 MIT이고 가중치는 연구·과학 목적 전용(#327, MUSDB18)이에요. 제3자 저장소(Hugging Face, 약 160 MB)에서 사용자 선택으로 내려받으며, 상업 음원 발매용으로는 권장하지 않습니다.")
        }
    }

    private var isLocal: Bool { model.stems?.source?.isLocalSplit == true || model.stems?.source?.sample_locked == true }

    private var isResearch: Bool { isLocal && model.stems?.source?.isResearchWeights == true }

    private var provenance: String { stemsProvenance(model.stems?.source) }

    /// 4스템 모델 선택 (SubRoformer 48k / SCNet Base / Hybrid / HTDemucs).
    private var fourStemModelPicker: some View {
        HStack(spacing: 8) {
            Text("4스템 모델").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            Picker("4스템 모델", selection: $model.stemFourModel) {
                Text("SubRoformer 48k (고품질 · 207 MB)").tag("subroformer")
                Text("SCNet Base (빠름 · 13 MB)").tag("scnet")
                Text("Kim + SCNet-large (하이브리드)").tag("hybrid")
                Text("HTDemucs (연구 전용)").tag("htdemucs")
            }
            .pickerStyle(.menu).labelsHidden().fixedSize()
            .disabled(model.splittingStems)
            .help("SubRoformer는 48 kHz 네이티브 최고 품질(207 MB), SCNet Base는 초경량 빠른 4스템(13 MB), HTDemucs는 연구·과학 목적 전용 모델이에요")
        }
    }

    /// 품질: 빠르게 or 정밀하게, for every local split from here (AppModel.stemQuality).
    private var qualityPicker: some View {
        HStack(spacing: 8) {
            Text("품질").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            Picker("품질", selection: $model.stemQuality) {
                Text("빠르게").tag("fast")
                Text("정밀하게").tag("precise")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .disabled(model.splittingStems)
            .help("정밀하게는 곡을 더 촘촘히 겹쳐 나눠 경계가 매끄럽지만, 시간이 두 배쯤 걸려요")
        }
    }

    @ViewBuilder private var localButtons: some View {
        Button("로컬 보컬 분리 (데이터셋 안내)") { confirmingLocalVocals = true }
            .buttonStyle(OutlineButtonStyle())
            .disabled(model.splittingStems)
            .help("이 Mac에서 보컬과 반주로 나눠요. Kim(MIT) 가중치는 학습에 MUSDB18·MoisesDB가 포함돼 먼저 안내를 확인해요")
        Button("로컬 4스템 (데이터셋·연구용 안내)") { askingResearch = true }
            .buttonStyle(OutlineButtonStyle())
            .disabled(model.splittingStems)
            .help("보컬·드럼·베이스·그 밖으로 나눠요. 연구용·비상업 데이터셋 조건이 있어 먼저 안내를 확인해요")
    }

    private var midiButton: some View {
        Button("MIDI 가져오기…") { Panels.importMIDI(model) }
            .buttonStyle(TextButtonStyle(size: 11.5))
            .disabled(!model.canImportMIDI)
            .help("악기별 .mid 폴더(Suno MIDI)나 다트랙 .mid로 음표를 만들어요. NeuralNote v2는 가중치가 CC-BY-NC-4.0(비상업용)이라 앱 밖에서 만든 MIDI를 가져와요")
    }
}

private struct ImportStemsSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var selectedURLs: [URL] = []
    @State private var sampleLocked = false
    @State private var tool = ""
    @State private var termsURL = ""
    @State private var commercialCleared = false

    private let quickTools = ["Logic Pro", "Moises", "LALAL.AI"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("외부 스템 가져오기")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }

            Text("DAW나 상용 스템 분리 도구에서 내보낸 스템 파일·폴더 또는 Suno ZIP을 지금 곡에 가져와요. 함께 있는 MIDI 파일(.mid)도 자동으로 가져와요.")
                .font(.system(size: 12))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(selectedURLs.isEmpty
                                 ? String(localized: "선택한 파일·폴더가 없어요")
                                 : String(localized: "선택한 항목 \(selectedURLs.count)개"))
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color(Theme.ink))
                            if !selectedURLs.isEmpty {
                                Text(verbatim: selectedURLs.prefix(4).map(\.lastPathComponent).joined(separator: ", ")
                                     + (selectedURLs.count > 4 ? " …" : ""))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(Theme.sub))
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("파일·폴더 고르기…") {
                            if let urls = Panels.pickStemsURLs() { selectedURLs = urls }
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("무손실 샘플 동기화 WAV로 검증", isOn: $sampleLocked)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12.5, weight: .medium))
                    Text("무손실 WAV 스템이 원곡과 샘플 단위로 합산되면 로컬 ML 가중치 없이도 음정/박자 수정과 직접 다시 부르기를 바로 쓸 수 있어요.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)

                    RowDivider()

                    VStack(alignment: .leading, spacing: 4) {
                        Text("분리 도구 / DAW (선택)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                        TextField("예: Logic Pro, Moises, LALAL.AI", text: $tool)
                            .textFieldStyle(.roundedBorder)
                        HStack(spacing: 6) {
                            ForEach(quickTools, id: \.self) { name in
                                Button(name) { tool = name }
                                    .buttonStyle(OutlineButtonStyle())
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("이용 약관 URL (선택)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                        TextField("https://...", text: $termsURL)
                            .textFieldStyle(.roundedBorder)
                    }

                    Toggle("상업 사용 조건이 확인된 외부 스템으로 표시", isOn: $commercialCleared)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                    Text("상업 발매 시 권리 확인 기록을 stems.json과 발매 전 점검표에 함께 남깁니다.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button("취소") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                Button("가져오기") {
                    model.importSong(
                        selectedURLs,
                        mode: .stems,
                        stemOptions: AppModel.StemImportOptions(
                            sampleLocked: sampleLocked,
                            tool: tool,
                            termsURL: termsURL,
                            commercialCleared: commercialCleared
                        )
                    )
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(selectedURLs.isEmpty || !model.canImportMIDI)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(Color(Theme.bg))
        .onAppear { sampleLocked = model.importStemsPresetSampleLocked }
    }
}

struct TermsAndNoticesSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    enum Tab: Hashable { case terms, notices, license }
    @State private var tab: Tab = .terms

    private var noticesText: String {
        Paths.loadNoticeText("THIRD_PARTY_NOTICES.md")
            ?? String(localized: "THIRD_PARTY_NOTICES.md 파일을 찾지 못했어요. 배포 패키지의 안내 문서를 확인해 주세요.")
    }

    private var licenseText: String {
        Paths.loadNoticeText("LICENSE")
            ?? String(localized: "LICENSE 파일을 찾지 못했어요. AfterTake는 MIT 라이선스로 배포됩니다.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("이용 안내 · 라이선스 및 모델 고지")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }

            Segmented(
                items: [
                    (Tab.terms, String(localized: "이용 안내 · 면책")),
                    (Tab.notices, String(localized: "오픈소스 · 서드파티 고지")),
                    (Tab.license, String(localized: "AfterTake 라이선스")),
                ],
                selection: $tab,
                compact: true
            )

            Group {
                switch tab {
                case .terms: termsView
                case .notices: rawTextView(noticesText, fileName: "THIRD_PARTY_NOTICES.md")
                case .license: rawTextView(licenseText, fileName: "LICENSE")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(20)
        .frame(width: 680, height: 560)
        .background(Color(Theme.bg))
    }

    private var termsView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. 소프트웨어 라이선스 및 무보증(AS IS)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("AfterTake 앱과 오디오 엔진은 MIT 라이선스 오픈소스로 제공되며, 법령이 허용하는 범위 내에서 어떠한 명시적·묵시적 보증 없이 현 상태 그대로(AS IS) 제공됩니다.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("2. AI 모델 온디맨드 다운로드 고지")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("AfterTake 설치 파일 안에는 AI 모델 가중치가 들어 있지 않습니다. 로컬 AI 기능을 처음 실행할 때 제3자 저장소(Hugging Face 등)에서 SHA-256 검증을 거쳐 사용자 캐시 폴더(~/Library/Caches/AfterTake/models/)로 직접 내려받습니다.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)

                        RowDivider()

                        VStack(alignment: .leading, spacing: 4) {
                            Text("• Kim MelBand RoFormer (보컬 분리 · 약 435 MB MLX / 464 MB ONNX): 가중치는 2026-04-22 MIT 재라이선스(#18)이나, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔습니다(#3). 최초 실행 전 동의가 필요합니다.")
                            Text("• SubRoformer 48k (4스템 고품질 · 약 207 MB MLX / ONNX): 코드·가중치 MIT(arXiv:2611.08130)이나 MUSDB18-HQ 100곡과 내부 500곡 학습 데이터 조건 안내 동의가 필요합니다.")
                            Text("• SCNet Base / SCNet-large (4스템 · 약 13 MB / 45 MB): 가중치는 MIT(#35)이나 MUSDB18-HQ(교육·비상업 데이터셋)로 학습되었습니다.")
                            Text("• HTDemucs / HTDemucs-6s (macOS 4·6스템 · 약 160 MB / 105 MB): 코드는 MIT이나 가중치는 연구·과학 목적 전용(#327, sigsep#87)입니다. 상업 음원 제작에는 권장하지 않습니다.")
                            Text("• 기타 온디맨드 모델: RMVPE(MIT · 약 177 MB), Basic Pitch(Apache-2.0 · 약 0.23 MB), Beat This!(MIT · 약 182 MB), LAION CLAP(Apache-2.0 · 약 590 MB) — 해당 분석/검색 기능 실행 시 자동 다운로드됩니다.")
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 12) {
                            Link("Kim 모델 카드", destination: URL(string: "https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx")!)
                            Link("Kim #3 공지", destination: URL(string: "https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3")!)
                            Link("SubRoformer 카드", destination: URL(string: "https://huggingface.co/archimickey/SubRoformer")!)
                            Link("SCNet Base 카드", destination: URL(string: "https://huggingface.co/audiojs/scnet")!)
                            Link("SCNet #35", destination: URL(string: "https://github.com/starrytong/SCNet/issues/35")!)
                            Link("Demucs #327", destination: URL(string: "https://github.com/facebookresearch/demucs/issues/327")!)
                        }
                        .font(.system(size: 11.5))
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("3. 사용자 책임 및 상업 발매 안내")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("원곡·스템·가사·MIDI의 저작권, 외부 AI 서비스 약관, 다운로드한 모델 가중치의 이용 조건 준수 및 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 음원 발매용으로는 DAW나 상용 스템 도구에서 만든 무손실 WAV 스템(‘외부 무손실 WAV 가져오기…’) 사용을 권장합니다.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.bottom, 4)
        }
    }

    private func rawTextView(_ bodyText: String, fileName: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let url = Paths.noticeFileURL(fileName) {
                HStack {
                    Text(verbatim: url.lastPathComponent)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                    Spacer()
                    Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(OutlineButtonStyle())
                }
            }
            Card {
                ScrollView {
                    Text(verbatim: bodyText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color(Theme.ink))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
        }
    }
}

/// 완성본: the fixed versions chosen on the markers put together into one song (by the engine), then the
/// song-wide pass and loudness. Listen to it like a fixed version, then export a folder for release.
private struct MasterSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let chosen = model.chosenFixes
        let stale = model.masterOutOfDate
        // a page of the right panel (a screenshot run opens the panel on it with AFTERTAKE_MASTER=1)
        let open = true
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                DisclosureHeader(title: String(localized: "완성본"), open: open, folds: false) {} summary: {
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
            if open {
                Button("발매 전 점검표…") { model.showReleaseChecklist = true }
                    .buttonStyle(TextButtonStyle())
                details(chosen, stale)
            }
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
            Text("곡 전체 다듬기").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
            switchRow(String(localized: "전체 배경 잡음 정리"), String(localized: "곡 전체에 깔린 미세한 잡음을 줄여요 · 수정한 곳에도 한 번 더 적용돼요"),
                      on: model.masterSettings.denoise) { v in model.setMaster { $0.denoise = v } }
            switchRow(String(localized: "날카로운 고음 부드럽게"), String(localized: "7.5kHz 위 자극적인 고음을 살짝 낮춰 귀를 편하게 해요"),
                      on: model.masterSettings.soften) { v in model.setMaster { $0.soften = v } }
            switchRow(String(localized: "차가운 쇠맛·기계음 다듬기"), String(localized: "곡 전체의 날 선 고역과 스테레오 지글거림을 부드럽게 정돈해요"),
                      on: model.masterSettings.polish) { v in model.setMaster { $0.polish = v } }
            Text("전체 음량 맞추기").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink)).padding(.top, 4)
            let lm = model.masterSettings.normalized().loudness_mode
            let modeSubtitle: String = switch lm {
            case "loudnorm_dynamic":
                String(format: String(localized: "음원·방송 표준 방식 · 최고 %@를 넘지 않게 맞춰요"), Self.tp(model.masterSettings.ceiling))
            case "true_peak_limit":
                String(format: String(localized: "자연스럽게 크기 키움 · 최고 %@에서 찢어지지 않게 막아줘요"), Self.tp(model.masterSettings.ceiling))
            default:
                String(format: String(localized: "원곡 느낌 그대로 크기만 맞춤 · 최고 %@"), Self.tp(model.masterSettings.ceiling))
            }
            switchRow(String(format: String(localized: "목표 음량 %@로 맞추기"), Self.lufs(model.masterSettings.target)),
                      modeSubtitle,
                      on: model.masterSettings.loudness) { v in model.setMaster { $0.loudness = v } }
            if model.masterSettings.loudness { loudnessMode(lm).padding(.leading, 40) }
        }

        HStack(spacing: 8) {
            let make = Button(model.master == nil ? String(localized: "미리듣기 만들기") : String(localized: "다시 만들기")) { model.buildMaster() }
            Group {
                if model.master == nil || stale { make.buttonStyle(PrimaryButtonStyle()) } else { make.buttonStyle(OutlineButtonStyle()) }
            }
            .disabled(model.masterWork != nil)
            .help("선택한 수정본을 합치고 곡 전체 다듬기와 음량을 적용해 여기서 먼저 들어 봐요. 원본은 그대로예요")
            Button("고친 곡 저장…") { model.showSaveSheet = true }
                .buttonStyle(OutlineButtonStyle())
                .disabled(model.masterWork != nil)
                .help("원하는 형식과 폴더를 골라 완성한 곡을 파일로 저장해요 (⌘S)")
            Menu {
                Button("WAV로 바로 내보내기…") { Panels.exportMaster(model) }
                Button("REAPER 프로젝트 (.rpp)로 내보내기…") { Panels.exportMaster(model, exportDAW: "reaper") }
                Divider()
                Button("Apple 무손실 (ALAC .m4a)…") { Panels.exportMaster(model, exportFormat: "alac") }
                Button("Apple AAC-256 (.m4a)…") { Panels.exportMaster(model, exportFormat: "aac") }
            } label: {
                HStack(spacing: 3) {
                    Text("다른 형식")
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(Color(Theme.ink))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(model.masterWork != nil)
            .help("WAV, Apple 무손실(ALAC), AAC-256 또는 REAPER 프로젝트(.rpp)로 바로 내보내요")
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
            let usedDynamic = m.loudness.effective_mode == "loudnorm_dynamic"
            let usedLimited = m.loudness.effective_mode == "true_peak_limit"
            if m.loudness.on, let line = Self.loudnessLine(m.loudness) {
                Text(line).font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if m.loudness.on, m.loudness.mode == "loudnorm_dynamic", m.loudness.effective_mode == "gain" {
                Text("다이내믹으로 맞추지 못해 음량 맞춤(리미터 없음)으로 만들었어요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.accentText))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if m.loudness.on, (usedDynamic || usedLimited), m.loudness.target_met == false {
                Text(String(format: String(localized: "목표 음량에 닿지 못하고 %@로 만들었어요."), Self.lufs(m.loudness.after.i)))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            } else if m.loudness.on, !usedDynamic, !usedLimited, m.loudness.stopped_by_peak {
                Text(String(format: String(localized: "피크가 %@에 닿아 %@에서 멈췄어요. 리미터는 쓰지 않아요."),
                            Self.tp(m.loudness.ceiling), Self.lufs(m.loudness.after.i)))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let diag = m.diagnostics {
                if let low = diag.low_corr, low < 0 {
                    Text(String(format: String(localized: "저역(120Hz↓) 스테레오 위상이 반대(상관계수 %.2f)예요 — 모노 기기에서 힘이 빠질 수 있어요."), low))
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let clips = diag.clip_runs, clips > 0 {
                    Text(String(format: String(localized: "파형이 연속으로 깎인 클리핑 구간이 %lld곳 있어요."), clips))
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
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
        if !model.staleChosenMarkNumbers.isEmpty {
            out.append(String(localized: "마커 \(Self.list(model.staleChosenMarkNumbers))의 위치나 설정이 바뀌어 고른 이펙트 수정본을 다시 만들어야 해요"))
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

    static func lu(_ v: Double?) -> String { v.map { String(format: "%.1f LU", $0) } ?? "– LU" }

    /// How a built 완성본's loudness was made, when the engine says: "다이내믹 (2-pass EBU R128) · LRA 9.1 → 7.0 LU".
    static func loudnessLine(_ l: MasterFile.Loudness) -> String? {
        guard let mode = l.effective_mode else { return nil }
        let name: String = switch mode {
        case "loudnorm_dynamic": String(localized: "다이내믹 (2-pass EBU R128)")
        case "true_peak_limit": String(localized: "투명 리미터 (트루피크)")
        default: String(localized: "음량 맞춤 (리미터 없음)")
        }
        var parts = [name]
        if mode == "true_peak_limit", let gr = l.max_gr_db {
            parts.append(String(format: String(localized: "최대 감쇠 −%.1f dB"), gr))
        }
        if l.lra_before != nil || l.lra_after != nil {
            parts.append("LRA \(lu(l.lra_before)) → \(lu(l.lra_after))")
        }
        return parts.joined(separator: " · ")
    }

    /// 음량 방식: plain gain (no limiter), 4x lookahead true-peak limiter, or EBU R128 loudnorm dynamic 2-pass.
    @ViewBuilder private func loudnessMode(_ lm: String) -> some View {
        let items = [("gain", String(localized: "크기만 조절")),
                     ("true_peak_limit", String(localized: "피크 넘침 방지")),
                     ("loudnorm_dynamic", String(localized: "스트리밍 표준"))]
        let dynamic = lm == "loudnorm_dynamic"
        let mode = Binding(get: { lm },
                           set: { v in model.setMaster { $0.loudness_mode = v } })
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                Segmented(items: items, selection: mode, compact: true).fixedSize()
                Picker("", selection: mode) {
                    ForEach(items, id: \.0) { Text($0.1).tag($0.0) }
                }
                .labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
            }
            .disabled(model.masterWork != nil)
            .help("음량 맞춤: 크기만 바꿔요(리미터 없음). 투명 리미터: 4배 트루피크 룩어헤드로 구간 펌핑 없이 목표 음량을 맞춰요. 다이내믹: FFmpeg loudnorm을 두 번 돌려 LRA까지 맞춰요")
            if dynamic {
                let lra = model.masterSettings.normalized().lra
                Stepper(value: Binding(get: { lra }, set: { v in model.setMaster { $0.lra = (min(20, max(1, v)) * 10).rounded() / 10 } }),
                        in: 1...20, step: 1) {
                    Text(String(format: String(localized: "음량 범위(LRA) %@"), Self.lu(lra)))
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.sub))
                }
                .controlSize(.small)
                .disabled(model.masterWork != nil)
                .help("작을수록 조용한 곳과 큰 곳의 차이를 줄여요. 기본 11 LU")
            }
        }
    }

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
            Text("Apple Music, YouTube, Spotify처럼 음원 사이트에서 압축해 재생해도 소리가 찢어지지 않는지 미리 들어 봐요.")
                .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
            if let c = model.codec {
                Card {
                    ForEach(Array(c.versions.enumerated()), id: \.element.id) { i, v in
                        if i > 0 { RowDivider() }
                        row(v, masterTP: c.master_tp)
                    }
                }
                // a ceiling that keeps every decode under full scale: one click, then the 완성본 is made again
                if let s = c.suggested_ceiling, s.isFinite, s < model.masterSettings.ceiling - 0.05 {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Button(String(format: String(localized: "목표 최대치 %@로 낮추기"), MasterSection.tp(s))) {
                            model.setMaster { $0.ceiling = s }
                        }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(model.masterWork != nil)
                        .help("완성본 음량의 최대치를 낮춰 압축본에서 0 dBFS를 넘지 않게 해요. 바꾼 뒤 완성본을 다시 만들어요")
                        Text("압축본의 피크가 목표 최대치를 넘어요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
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
            if let pm = v.peak_margin, pm.isFinite {
                // how far this decode's true peak stays under the 완성본's ceiling (negative: past it)
                Text(String(format: String(localized: "목표 최대치까지 여유 %@"), String(format: "%+.1f dB", pm)))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(pm < 0 ? Theme.accentText : Theme.sub))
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
                .studioWell(radius: 4)
            Text(text).font(.system(size: 11.5)).foregroundStyle(Color(Theme.ink))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 곡 점검: problems common in AI songs, measured over the whole song. Findings are suggestions: 듣기 (tap the
/// row), 짚기 (becomes a mark with the proposed band and cards, rendered right away) or 아니에요.
private struct CheckupSection: View {
    @ObservedObject var model: AppModel
    @State private var all = false

    var body: some View {
        let list = model.shownFindings
        let places = list.filter(\.isPlace), notes = list.filter { !$0.isPlace }
        let open = true   // a page of the right panel (2026-12-13): nothing to fold
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                DisclosureHeader(title: String(localized: "원곡 기준 점검"), open: open, folds: false) {} summary: {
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
                    if !model.dismissedFindings.isEmpty {
                        Button(String(localized: "숨긴 항목 \(model.dismissedFindings.count)곳 다시 보기")) {
                            model.resetDismissedFindings()
                        }
                        .buttonStyle(TextButtonStyle(size: 11))
                        .help("‘괜찮아요’로 넘겼던 원곡 점검 결과를 다시 표시해요")
                    }
                    if let checks = model.checkup?.checks {
                        let ran = checks.filter(\.ran).map { Names.check($0.check, fallback: $0.name) }
                        let skipped = checks.filter { !$0.ran }.map { Names.check($0.check, fallback: $0.name) }
                        if !ran.isEmpty {
                            Text("점검 항목: \(ran.joined(separator: ", "))")
                                .font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !skipped.isEmpty {
                            Text("건너뛴 항목: \(skipped.joined(separator: ", ")) (가사나 박자 정보가 없어 빠졌어요)")
                                .font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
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
                    Button("고쳐 보기") { model.acceptFinding(f) }
                        .buttonStyle(OutlineButtonStyle())
                        .help(f.chain == nil ? String(localized: "이 곳에 마커를 추가해 AI 요청이나 직접 수정으로 다듬어요")
                                             : String(localized: "이 곳에 마커를 추가하고, 맞는 이펙트로 수정본을 바로 만들어요"))
                    Button("괜찮아요") { model.dismissFinding(f) }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                        .help("이 부분은 문제로 보지 않고 목록에서 숨겨요")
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

    /// Asked for from the marker's ••• menu: open, with 곡 전체에서 찾기 in reach.
    var startOpen = false
    @State private var opened = false

    var body: some View {
        content.onAppear { opened = startOpen || model.search(for: mark.id) != nil }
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
                    .studioCard(radius: Theme.Radius.tile, shadow: false)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous))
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
                if !model.hasSeenMCP {
                    HStack(spacing: 6) {
                        LED(color: Theme.sub, on: false, size: 6)
                        Text("아직 AI가 연결되지 않았어요. 바로 고치려면 위의 '직접 수정'을 쓰세요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("연결 방법") { model.showSetupGuide = true }
                            .buttonStyle(TextButtonStyle(size: 11))
                    }
                    .padding(8)
                    .studioWell(radius: 7)
                }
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
                let seenByAI = waiting && model.markRequestSeenByAI(mark)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    StatusText(waiting
                               ? (seenByAI ? String(localized: "AI가 확인했어요") : String(localized: "요청 대기"))
                               : String(localized: "요청 목록에 있어요"),
                               .waiting)
                    Spacer()
                    Button("요청문 복사") { model.copyRequest(mark) }.buttonStyle(TextButtonStyle(size: 11.5))
                    Button("목록에서 빼기") { model.cancelRequest(mark.id) }.buttonStyle(TextButtonStyle(size: 11.5))
                }
                if waiting {
                    Text(seenByAI
                         ? String(localized: "AI가 요청 목록을 읽어 갔어요. 수정본이 만들어지면 위의 비교 듣기에 나타나요.")
                         : String(localized: "연결한 AI에 \"요청한 곳 고쳐 줘\"라고 말하면 수정본이 비교 듣기에 생겨요."))
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("\"요청한 곳 고쳐 줘\" 복사") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(String(localized: "요청한 곳 고쳐 줘"), forType: .string)
                            model.status = String(localized: "명령을 복사했어요. AI 창에 붙여 넣으세요")
                        }
                        .buttonStyle(OutlineButtonStyle())
                        if !model.hasSeenMCP {
                            Button("AI 연결 방법") { model.showSetupGuide = true }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                        }
                    }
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
    /// A row of an open marker's 들어 보고 고르기: 이걸로 선택, 원본 유지 and 보관 are in the bar under the page
    /// (`DecisionBar`), so the heard row offers 차이 듣기 and its notes only.
    var bar = false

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
                // what the fix did, under its name: one line until it is the one heard
                if bar, let n = c?.shownNote, !n.isEmpty {
                    Text(n).font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .lineLimit(heard ? 4 : 1).fixedSize(horizontal: false, vertical: true)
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
        .background(chosen && choose != nil && !bar ? Color(c == nil ? Theme.sub : Theme.fixed).opacity(0.08) : Color.clear)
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
        let canShelve = !bar && !shelved && c != nil && !members.contains { $0.id == chosenID }
        let pick: ((Candidate?) -> Void)? = chosen || bar ? nil : choose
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
