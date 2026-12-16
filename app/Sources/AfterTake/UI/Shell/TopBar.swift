import SwiftUI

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
struct TopBar: View {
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
struct BarHasSave: PreferenceKey {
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
