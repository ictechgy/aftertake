import AppKit
import CoreMIDI
import SwiftUI

/// The beat screen's control bar (2026-12-12), one for 쉽게 만들기 and 자세히 고치기, in the look of the song
/// screen's bar: the beat's name, the mode switch, the transport, one readout (time, 구간, 마디, 빠르기, 키), 구간
/// 반복, in 자세히 고치기 메트로놈 and 녹음, then the level and the two exports. A narrower window drops detail in
/// steps, as the song's bar does. The readout, the level and the key hint are copies of ContentView's private ones.
struct BeatBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var beat: BeatModel
    @State private var showTempoKey = false
    @State private var showMIDI = false
    @State private var showImport = false

    /// The bar at one level of detail. A narrower window drops, in turn: the connection pill's long wording, the
    /// shortcut letters, MIDI 내보내기 (the ⋯ menu has it), the words on 메트로놈 and 녹음, the beat's name, the
    /// level, the readout's 빠르기 and 키 (the ⋯ menu opens them), then 구간 반복's word.
    fileprivate struct Detail {
        var title = true, tempoKey = true, words = true, loopWord = true, keys = true, meter = true
        var midiButton = true, compactPill = false, showSettings = true, showPill = true
        static let levels: [Detail] = [
            Detail(),
            Detail(compactPill: true),
            Detail(keys: false, compactPill: true),
            Detail(keys: false, midiButton: false, compactPill: true),
            Detail(words: false, keys: false, midiButton: false, compactPill: true),
            Detail(title: false, words: false, keys: false, midiButton: false, compactPill: true),
            Detail(title: false, words: false, keys: false, meter: false, midiButton: false, compactPill: true),
            Detail(title: false, tempoKey: false, words: false, keys: false, meter: false, midiButton: false,
                   compactPill: true),
            Detail(title: false, tempoKey: false, words: false, loopWord: false, keys: false, meter: false,
                   midiButton: false, compactPill: true),
            Detail(title: false, tempoKey: false, words: false, loopWord: false, keys: false, meter: false,
                   midiButton: false, compactPill: true, showSettings: false, showPill: false),
        ]
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Detail.levels.indices, id: \.self) { bar(Detail.levels[$0]) }
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .studioBar()
        .sheet(isPresented: $showImport, onDismiss: { beat.giveKeysBack() }) {
            BeatSongImportView(model: model, beat: beat)
        }
        .onChange(of: showMIDI) { _, active in
            beat.midiConfigurationOpen = active
            if active { beat.releaseMIDITyping() } else { beat.giveKeysBack() }
        }
        .onChange(of: showTempoKey) { _, shown in if !shown { beat.giveKeysBack() } }
        .onDisappear { beat.midiConfigurationOpen = false }
    }

    private var locked: Bool { beat.exporting || beat.exportingMIDI || beat.exportingStems || beat.unreadable || beat.isPreviewingProposal }

    private func bar(_ d: Detail) -> some View {
        let detailed = beat.detailedMode
        let leaveBusy = beat.recordingBusy || beat.bridgingSong || beat.exporting || beat.exportingMIDI || beat.exportingStems
        return HStack(spacing: 10) {
            SongListButton(model: model, size: 12.5)
                .disabled(leaveBusy)
                .opacity(leaveBusy ? 0.35 : 1)
            if d.title {
                Rectangle()
                    .fill(Color(Theme.edge))
                    .frame(width: 1, height: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(beat.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    Text("비트").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: 150, alignment: .leading)
            }

            BeatModeSwitch(beat: beat).disabled(beat.recordingBusy).fixedSize()

            HStack(spacing: 6) {
                IconButton(symbol: "backward.end.fill", help: String(localized: "처음으로 (Home)"), filled: true) { beat.goToStart() }
                Button { beat.togglePlay() } label: {
                    PlayGlyph(playing: beat.playing)
                        .fill(Color(Theme.primaryInk))
                        .frame(width: 12, height: 12)
                        .frame(width: 34, height: 30)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(Theme.ink)))
                }
                .buttonStyle(.plain)
                .help(beat.playing ? String(localized: "일시정지 (Space)") : String(localized: "재생 (Space)"))
                .accessibilityLabel(beat.playing ? String(localized: "일시정지") : String(localized: "재생"))
            }

            BeatReadout(beat: beat, clock: beat.clock, tempoKey: d.tempoKey,
                        edit: detailed && !beat.isPreviewingProposal ? { showTempoKey = true } : nil)
                .popover(isPresented: $showTempoKey, arrowEdge: .bottom) { BeatTempoKeyEditor(beat: beat) }

            Button { beat.toggleLoop() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "repeat").font(.system(size: 12, weight: .bold))
                    if d.loopWord { Text("구간 반복").lineLimit(1) }
                    if d.keys { BeatKeyHint(key: "L", ink: beat.looping ? Theme.ink : Theme.sub) }
                }
            }
            .buttonStyle(ToggleButtonStyle(on: beat.looping))
            .help(beat.looping ? String(localized: "구간 반복 끄기 (L)") : String(localized: "고른 구간만 되풀이해서 들어요 (L)"))
            .accessibilityLabel(beat.looping ? String(localized: "구간 반복, 켜짐") : String(localized: "구간 반복, 꺼짐"))
            .fixedSize()

            if detailed {
                Button {
                    beat.metronome.toggle()
                    beat.giveKeysBack()
                } label: {
                    HStack(spacing: 6) {
                        if !d.words { Image(systemName: "metronome").font(.system(size: 12, weight: .semibold)) }
                        if d.words { Text("메트로놈").lineLimit(1) }
                    }
                }
                .buttonStyle(ToggleButtonStyle(on: beat.metronome))
                .help(String(localized: "메트로놈"))
                .accessibilityLabel(String(localized: "메트로놈"))
                .accessibilityAddTraits(beat.metronome ? .isSelected : [])
                .fixedSize()

                Button {
                    beat.toggleRecording()
                    beat.giveKeysBack()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: beat.recordingBusy ? "stop.fill" : "circle.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(beat.recordingBusy ? Color.white : Color(Theme.accent))
                        if d.words {
                            Text(beat.recordingBusy ? String(localized: "녹음 정지")
                                 : beat.midiArmedTrackID != nil ? String(localized: "MIDI 녹음") : String(localized: "녹음"))
                                .lineLimit(1)
                        }
                        if d.keys { BeatKeyHint(key: "R", ink: beat.recordingBusy ? .white : Theme.sub) }
                    }
                }
                .buttonStyle(ToggleButtonStyle(on: beat.recordingBusy, tint: Theme.accent, onInk: .white))
                .disabled(beat.unreadable || beat.isPreviewingProposal || beat.recordingState == .saving || beat.bridgingSong)
                .help(String(localized: "녹음 시작 또는 정지 (R)"))
                .accessibilityLabel(beat.recordingBusy ? String(localized: "녹음 정지") : String(localized: "녹음"))
                .fixedSize()
            }

            Spacer(minLength: 4)

            if beat.recordingBusy {
                BeatRecordingBadge(meters: beat.meters, state: beat.midiRecordWhenReady ? .preparing : beat.recordingState)
                    .fixedSize()
            }
            if d.meter { BeatLevelMeter(meters: beat.meters) }

            HStack(spacing: 8) {
                if detailed {
                    IconButton(symbol: "arrow.uturn.backward", help: String(localized: "방금 바꾼 것을 되돌려요 (⌘Z)")) { beat.undo() }
                        .disabled(!beat.canUndo)
                        .opacity(beat.canUndo ? 1 : 0.35)
                }
                if detailed || !d.midiButton || !d.tempoKey || !d.showSettings || !d.showPill || (beat.currentExportURL ?? beat.lastExport) != nil {
                    more(d)
                }
                if d.midiButton { BeatMIDIExportButton(beat: beat) }
                let saveLabel = beat.exporting ? String(localized: "만드는 중…")
                    : (beat.isCurrentExported ? String(localized: "반주 파일 준비됨") : String(localized: "반주 파일 만들기"))
                let saveBtn = Button { beat.exportBase() } label: { Text(saveLabel).lineLimit(1) }
                Group {
                    if beat.isCurrentExported && !beat.exporting { saveBtn.buttonStyle(OutlineButtonStyle(tall: true)) }
                    else { saveBtn.buttonStyle(PrimaryButtonStyle()) }
                }
                .disabled(locked)
                .help(beat.isPreviewingProposal
                      ? String(localized: "AI 제안을 적용하거나 '내 비트'로 돌아간 뒤 만들 수 있어요")
                      : String(localized: "Suno에 넘길 반주 WAV 파일을 만들어요"))
                if d.showSettings { FeedbackTopBarButton(compact: true) { model.showFeedbackSheet = true } }
                if d.showSettings { SettingsButton() }
                if d.showPill { ConnectionStatusPill(model: model, compact: d.compactPill) }
            }
            .fixedSize()
        }
    }

    /// What the bar has no room for, and what is used now and then: 카운트인 and 입력 모니터, 빠르기와 키, a song's
    /// audio, the song screen, the MIDI devices, and the exports.
    private func more(_ d: Detail) -> some View {
        let detailed = beat.detailedMode
        return Menu {
            Button("MIDI 가져오기…") { Panels.importMIDI(model) }
                .disabled(!model.canImportMIDI)
            if detailed {
                Picker("카운트인", selection: $beat.countInBars) {
                    Text("꺼짐").tag(0)
                    Text("1마디").tag(1)
                    Text("2마디").tag(2)
                }
                .disabled(beat.recordingBusy)
                Toggle("입력 모니터", isOn: $beat.inputMonitor)
                Divider()
                Button("빠르기와 키…") { showTempoKey = true }
                    .disabled(beat.isPreviewingProposal)
                Button("MIDI 기기 설정…") { showMIDI = true }
                Divider()
                Button("곡에서 오디오 가져오기…") { showImport = true }
                    .disabled(!model.canImportMIDI || beat.bridgingSong)
                if beat.linkedSongURL != nil {
                    Button("곡 다듬기") { model.openLinkedSong(for: beat) }
                        .disabled(beat.recordingBusy || beat.bridgingSong)
                    Button("새 Song으로 다시 만들기") { model.openBeatAsSong(beat, rebounce: true) }
                        .disabled(beat.recordingBusy || beat.bridgingSong || beat.isPreviewingProposal || beat.unreadable)
                } else {
                    Button("곡 다듬기로 열기") { model.openBeatAsSong(beat) }
                        .disabled(beat.recordingBusy || beat.bridgingSong || beat.isPreviewingProposal || beat.unreadable)
                }
            }
            if !d.midiButton {
                if detailed { Divider() }
                Button(beat.exportingMIDI ? String(localized: "MIDI 만드는 중…") : String(localized: "MIDI 내보내기")) {
                    beat.exportMIDI()
                }
                .disabled(locked)
            }
            if let url = beat.currentExportURL ?? beat.lastExport {
                Divider()
                Button("만든 반주 파일 Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            if !d.showSettings || !d.showPill {
                Divider()
                if !d.showPill {
                    Button(model.mcpStatus.isConnected ? String(localized: "AI 연결됨") : String(localized: "AI 연결")) {
                        model.refreshEnvironmentStatus(force: true)
                        model.showSetupGuide = true
                    }
                }
                if !d.showSettings {
                    Button("설정…") { NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) }
                }
            }
            Divider()
            Button("문의 · 버그 제보…") { model.showFeedbackSheet = true }
            Divider()
            Menu("화면 테마") {
                Picker("화면 테마", selection: $model.appearance) {
                    ForEach(AppModel.AppAppearance.allCases, id: \.self) { mode in
                        Label(mode.menuLabel, systemImage: mode.symbol).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "더 보기"))
        .accessibilityLabel(String(localized: "더 보기"))
        .onChange(of: beat.countInBars) { _, _ in beat.giveKeysBack() }
        .onChange(of: beat.inputMonitor) { _, _ in beat.giveKeysBack() }
        .popover(isPresented: $showMIDI, arrowEdge: .bottom) {
            BeatMIDIConfiguration(beat: beat, midi: beat.midiController)
        }
    }
}

struct BeatModeSwitch: View {
    @ObservedObject var beat: BeatModel
    var body: some View {
        Segmented(items: [(false, String(localized: "쉽게 만들기")), (true, String(localized: "자세히 고치기"))],
                  selection: $beat.detailedMode, compact: true)
    }
}

struct BeatMIDIExportButton: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        Button { beat.exportMIDI() } label: {
            Text(beat.exportingMIDI ? String(localized: "MIDI 만드는 중…") : String(localized: "MIDI 내보내기")).lineLimit(1)
        }
        .buttonStyle(OutlineButtonStyle(tall: true))
        .disabled(beat.exporting || beat.exportingMIDI || beat.exportingStems || beat.unreadable || beat.isPreviewingProposal)
    }
}

/// The bar's one readout, cut into the bar like a display (the song bar's, for a beat): the time and the beat's
/// length, the section and the bar under the play line, the tempo and the key. Its width never changes. In 자세히
/// 고치기 the tempo and the key open their editor.
private struct BeatReadout: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    var tempoKey = true
    /// Opens the tempo and key editor; nil where they are only read (쉽게 만들기, an AI proposal being heard).
    let edit: (() -> Void)?

    var body: some View {
        let d = beat.activeDoc
        let bar = d.totalBars > 0 ? min(max(0, clock.bar), d.totalBars - 1) : 0
        let name = d.locate(bar: bar).map { d.sections[$0.section].name } ?? "—"
        HStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: Fmt.clock(clock.seconds))
                    .font(Theme.digits(18, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                    .frame(width: 46, alignment: .leading)
                Text(verbatim: "/ \(Fmt.clock(beat.totalSeconds))").font(Theme.digits(12)).foregroundStyle(Color(Theme.sub))
                    .lineLimit(1).frame(width: 42, alignment: .leading)
            }
            .padding(.leading, 12).padding(.trailing, 6)
            cell(String(localized: "구간"), name).frame(width: 62, alignment: .leading)
            cell(String(localized: "마디"), d.totalBars > 0 ? "\(bar + 1)" : "—").frame(width: 42, alignment: .leading)
            if tempoKey {
                let cells = HStack(spacing: 0) {
                    cell(String(localized: "빠르기"), "\(BeatFmt.tempo(d.tempo)) BPM").frame(width: 76, alignment: .leading)
                    cell(String(localized: "키"), BeatFmt.key(d.key)).frame(width: 66, alignment: .leading)
                }
                if let edit {
                    Button(action: edit) { cells.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .help(String(localized: "빠르기와 키를 바꿔요"))
                } else {
                    cells
                }
            }
        }
        .frame(height: 34)
        .fixedSize()
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(Theme.well)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1)
            .allowsHitTesting(false))
        .accessibilityElement(children: .combine)
    }

    private func cell(_ label: String, _ value: String) -> some View {
        HStack(spacing: 0) {
            Rectangle().fill(Color(Theme.hairline)).frame(width: 1)
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                Text(value).font(Theme.digits(12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
        }
    }
}

enum BeatFmt {
    static func tempo(_ t: Double) -> String { t == t.rounded() ? String(Int(t)) : String(format: "%.1f", t) }

    static func key(_ key: BeatKey) -> String {
        let note = Chord.noteName(key.root, flats: key.prefersFlats)
        return key.isMinor ? String(localized: "\(note) 단조") : String(localized: "\(note) 장조")
    }

    /// "−6.0", with a real minus sign.
    static func db(_ value: Double, digits: Int = 1) -> String {
        let text = String(format: "%.*f", digits, abs(value))
        return value < 0 && Double(text) != 0 ? "−" + text : text
    }

    /// 가운데, 왼쪽 10, 오른쪽 25: a pan of −1 ... 1 in hundredths.
    static func pan(_ pan: Double) -> String {
        let n = Int((abs(pan) * 100).rounded())
        if n == 0 { return String(localized: "가운데") }
        return pan < 0 ? String(localized: "왼쪽 \(n)") : String(localized: "오른쪽 \(n)")
    }

    /// 21초, 1분 5초: a length said the way it is spoken.
    static func duration(_ seconds: Double) -> String {
        let s = max(1, Int(seconds.rounded()))
        if s >= 60 {
            let m = s / 60, r = s % 60
            return r == 0 ? String(localized: "\(m)분") : String(localized: "\(m)분 \(r)초")
        }
        return String(localized: "\(s)초")
    }
}

/// 빠르기 and 키, exact: the tempo as a number (typed, or a step at a time, or tapped) and the key with 장조 / 단조.
private struct BeatTempoKeyEditor: View {
    @ObservedObject var beat: BeatModel
    @State private var tempoText = ""
    @State private var tempoDirty = false
    @State private var lastTempoCancel = 0
    @FocusState private var tempoFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                Text("빠르기").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                HStack(spacing: 6) {
                    Button { beat.setTempo(beat.activeDoc.tempo - 1) } label: {
                        Image(systemName: "minus").font(.system(size: 10.5, weight: .semibold)).frame(width: 14, height: 14)
                    }
                    .buttonStyle(OutlineButtonStyle()).help(String(localized: "1 느리게"))
                    TextField("", text: $tempoText)
                        .textFieldStyle(.plain)
                        .font(Theme.digits(13, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                        .multilineTextAlignment(.center)
                        .padding(.vertical, 5)
                        .frame(width: 58)
                        .studioField(focused: tempoFocused, radius: 6)
                        .focused($tempoFocused)
                        .onSubmit {
                            commitTempo()
                            beat.giveKeysBack()
                        }
                        .onChange(of: tempoText) { _, newValue in
                            if tempoFocused && !beat.isPreviewingProposal && newValue != BeatFmt.tempo(beat.activeDoc.tempo) {
                                tempoDirty = true
                            }
                        }
                        .onChange(of: tempoFocused) { _, focused in
                            if !focused { commitTempo() }
                        }
                        .onChange(of: beat.tempoCancel) { _, _ in
                            lastTempoCancel = beat.tempoCancel
                            tempoDirty = false
                            tempoText = BeatFmt.tempo(beat.activeDoc.tempo)
                        }
                        .onChange(of: beat.keysBack) { _, _ in
                            commitTempo()
                        }
                    Button { beat.setTempo(beat.activeDoc.tempo + 1) } label: {
                        Image(systemName: "plus").font(.system(size: 10.5, weight: .semibold)).frame(width: 14, height: 14)
                    }
                    .buttonStyle(OutlineButtonStyle()).help(String(localized: "1 빠르게"))
                    Text(verbatim: "BPM").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    Spacer(minLength: 6)
                    Button("두드려 맞추기") { beat.tapTempo() }
                        .buttonStyle(OutlineButtonStyle())
                        .help(String(localized: "박자에 맞춰 여러 번 누르면 빠르기를 맞춰 줘요"))
                }
                Text("1분에 몇 박인지예요. 힙합은 보통 80–95, 발라드 60–75, 댄스 115–128이에요")
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Rectangle().fill(Color(Theme.hairline)).frame(height: 1)
            VStack(alignment: .leading, spacing: 7) {
                Text("키").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                HStack(spacing: 8) {
                    Menu {
                        ForEach(0..<12, id: \.self) { r in
                            Button(Chord.noteName(r, flats: BeatKey(root: r, mode: beat.activeDoc.key.mode).prefersFlats)) {
                                beat.setKey(root: r, minor: beat.activeDoc.key.isMinor)
                            }
                        }
                    } label: {
                        Text(verbatim: Chord.noteName(beat.activeDoc.key.root, flats: beat.activeDoc.key.prefersFlats))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.button)))
                    .help(String(localized: "키를 바꾸면 코드도 같이 옮겨져요"))
                    Segmented(items: [(false, String(localized: "장조")), (true, String(localized: "단조"))],
                              selection: Binding(get: { beat.activeDoc.key.isMinor },
                                                 set: { beat.setKey(root: beat.activeDoc.key.root, minor: $0) }),
                              compact: true)
                        .help(String(localized: "장조는 밝게, 단조는 어둡게 들려요. 바꾸면 고를 수 있는 코드 진행이 바뀌어요"))
                }
            }
        }
        .padding(16)
        .frame(width: 330)
        .disabled(beat.isPreviewingProposal)
        .onAppear {
            tempoText = BeatFmt.tempo(beat.activeDoc.tempo)
            tempoDirty = false
            lastTempoCancel = beat.tempoCancel
        }
        .onDisappear { commitTempo() }
        .onChange(of: beat.activeDoc.tempo) { _, t in
            tempoText = BeatFmt.tempo(t)
            tempoDirty = false
        }
    }

    private func commitTempo() {
        if beat.tempoCancel != lastTempoCancel {
            lastTempoCancel = beat.tempoCancel
            tempoDirty = false
            tempoText = BeatFmt.tempo(beat.activeDoc.tempo)
            return
        }
        guard tempoDirty, !beat.isPreviewingProposal else {
            tempoDirty = false
            tempoText = BeatFmt.tempo(beat.activeDoc.tempo)
            return
        }
        tempoDirty = false
        if let v = Double(tempoText) {
            beat.setTempo(v)
        }
        tempoText = BeatFmt.tempo(beat.activeDoc.tempo)
    }
}

/// The level of what the beat's mixer is putting out, left and right: the master's measured peaks (−48 ... 0 dBFS
/// across the bar), so it rests at nothing while the beat is stopped.
private struct BeatLevelMeter: View {
    @ObservedObject var meters: BeatMeters
    private static let width: CGFloat = 58

    var body: some View {
        let master = meters.snapshot.master
        let peaks = [master.peakL, master.peakR]
        VStack(alignment: .leading, spacing: 4) {
            ForEach(0..<2, id: \.self) { c in
                let peak = peaks[c]
                let db = 20 * log10(max(0.0001, peak))
                let level = CGFloat(min(1, max(0, (db + 48) / 48)))
                HStack(spacing: 5) {
                    Text(verbatim: c == 0 ? "L" : "R").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                        .frame(width: 8)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2).fill(Color(Theme.hairline)).frame(width: Self.width, height: 5)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(peak > 0.97 ? Theme.accent : peak > 0.85 ? Theme.caution : Theme.candidate))
                            .frame(width: Self.width * level, height: 5)
                    }
                }
            }
        }
        .fixedSize()
        .help("재생 중인 소리의 좌우 레벨")
        .accessibilityHidden(true)
    }
}

/// A shortcut letter inside a button, in the colour of what is written on it.
struct BeatKeyHint: View {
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

/// 솔로 or 뮤트 as a word on a track's header or a mixer strip: a grey key, filled when on.
struct BeatWordToggle: View {
    let title: String
    let on: Bool
    var tint: NSColor = Theme.ink
    var onInk: NSColor = Theme.primaryInk
    var size: CGFloat = 11.5
    /// On a selected row or strip, whose ground is the button's own grey: the face is the lane's colour instead.
    var onSelected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: size, weight: on ? .bold : .medium))
                .foregroundStyle(Color(on ? onInk : Theme.ink))
                .lineLimit(1)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(on ? tint : onSelected ? Theme.lane : Theme.button)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// 되돌리기, at the foot of the side panel.
struct BeatUndoBar: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        Button { beat.undo() } label: {
            HStack(spacing: 8) {
                Text("되돌리기").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                Text(verbatim: "⌘Z").font(.system(size: 12, weight: .medium)).foregroundStyle(Color(Theme.sub))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.button)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!beat.canUndo)
        .opacity(beat.canUndo ? 1 : 0.45)
        .help(String(localized: "방금 바꾼 것을 되돌려요 (⌘Z)"))
        .padding(.horizontal, 14).padding(.vertical, 12)
        .overlay(alignment: .top) { Rectangle().fill(Color(Theme.hairline)).frame(height: 1) }
    }
}

/// 트랙 추가: an audio track, an instrument track, or one more drum row.
struct BeatAddTrackMenu: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        Menu {
            Button {
                beat.addAudioTrack()
                beat.detailedMode = true
                beat.editorTab = .tracks
                beat.giveKeysBack()
            } label: { Label("오디오 트랙 추가", systemImage: "plus") }
            .disabled(!beat.canAddAudioTrack)
            Divider()
            Section("악기 트랙 추가") {
                ForEach(BeatVoices.builtInInstrumentSounds, id: \.self) { sid in
                    Button(BeatVoices.soundName(sid)) { beat.addInstrumentTrack(sound: sid, createStarterClip: true) }
                }
                Divider()
                ForEach(BeatVoices.dlsInstrumentSounds, id: \.self) { sid in
                    Button(BeatVoices.soundName(sid)) { beat.addInstrumentTrack(sound: sid, createStarterClip: true) }
                }
            }
            Section("드럼 트랙 추가") {
                ForEach(BeatVoices.drumSounds, id: \.id) { item in
                    Button(BeatVoices.drumName(item.id)) { beat.addDrumTrack(sound: item.id) }
                }
            }
        } label: {
            Text("트랙 추가").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.ink))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(Theme.button)))
        .disabled(beat.isPreviewingProposal)
        .help(String(localized: "멜로디 악기 트랙이나 새 드럼 줄을 추가해요"))
    }
}

/// MIDI 기기 설정: the input and the clock output, the track that is played, quantize, the QWERTY keys and the
/// learned controls.
struct BeatMIDIConfiguration: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var midi: BeatMIDIController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("MIDI 입력", selection: $midi.input) {
                Text("끄기").tag(BeatMIDIController.Input.off)
                Text("모든 MIDI 기기").tag(BeatMIDIController.Input.all)
                ForEach(midi.inputs) { Text($0.name).tag(BeatMIDIController.Input.endpoint($0.id)) }
                if case .endpoint(let id) = midi.input, !midi.inputs.contains(where: { $0.id == id }) {
                    Text("연결 끊김").tag(BeatMIDIController.Input.endpoint(id))
                }
            }
            Picker("MIDI 클럭 출력", selection: $midi.output) {
                Text("끄기").tag(MIDIUniqueID?.none)
                ForEach(midi.outputs) { Text($0.name).tag(Optional($0.id)) }
                if let id = midi.output, !midi.outputs.contains(where: { $0.id == id }) {
                    Text("연결 끊김").tag(Optional(id))
                }
            }
            Picker("연주할 트랙", selection: Binding(get: { beat.selectedMIDIRow }, set: { row in
                if let armed = beat.midiArmedTrackID, armed != row { beat.toggleMIDIArm(armed) }
                if beat.editorTab == .pianoRoll, beat.selectedClip?.track_id != row { beat.selectedClipID = nil }
                beat.selectedInstrumentID = row
                beat.refreshMIDITarget()
                beat.giveKeysBack()
            })) {
                ForEach(["keys", "bass"] + beat.doc.effectiveInstruments.map(\.id), id: \.self) {
                    Text(beat.trackName(for: $0)).tag($0)
                }
            }
            .disabled(beat.recordingBusy)
            HStack {
                Picker("입력 퀀타이즈", selection: $beat.midiQuantize) {
                    ForEach(BeatMIDIQuantize.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("MIDI 녹음 방식", selection: $beat.midiRecordMode) {
                    ForEach(BeatMIDIRecordMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
            }
            .disabled(beat.recordingBusy)
            Toggle("QWERTY 건반", isOn: $beat.midiTyping)
                .help(Text("Z부터 M까지 눌러 연주해요."))
            Divider()
            HStack {
                Text("MIDI Learn").font(.headline)
                Spacer()
                if beat.midiLearn != nil {
                    Button("취소") { beat.midiLearn = nil; beat.giveKeysBack() }
                }
            }
            if let active = beat.midiLearn {
                Text("MIDI 컨트롤을 움직여 주세요.")
                    .foregroundStyle(Color(Theme.accentText))
                Text(verbatim: "\(beat.mixerName(active.target)), \(active.parameter.midiLabel)")
                    .foregroundStyle(Color(Theme.sub))
            }
            if let mappings = beat.doc.midi_mappings, !mappings.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(mappings) { mapping in
                            HStack {
                                Text("CC \(mapping.cc)").monospacedDigit()
                                Text(mapping.channel.map { String(localized: "채널 \($0 + 1)") } ?? String(localized: "모든 채널"))
                                Text(beat.mixerName(mapping.target)).lineLimit(1)
                                Text(AutomationParameter(rawValue: mapping.param)?.midiLabel ?? mapping.param).lineLimit(1)
                                Spacer(minLength: 4)
                                Button(role: .destructive) { beat.removeMIDIMapping(mapping.id) } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                                .help(Text("MIDI 매핑 삭제"))
                                .accessibilityLabel(Text("MIDI 매핑 삭제"))
                            }
                        }
                    }
                }
                .frame(maxHeight: 180)
            } else if beat.midiLearn == nil {
                Text("믹서 조절기에서 MIDI Learn을 켜세요.").foregroundStyle(Color(Theme.sub))
            }
        }
        .padding(14)
        .frame(width: 405)
        .onChange(of: midi.input) { _, _ in beat.giveKeysBack() }
        .onChange(of: midi.output) { _, _ in beat.giveKeysBack() }
        .onChange(of: beat.midiTyping) { _, _ in beat.giveKeysBack() }
        .onChange(of: beat.midiQuantize) { _, _ in beat.giveKeysBack() }
        .onChange(of: beat.midiRecordMode) { _, _ in beat.giveKeysBack() }
    }
}

extension AutomationParameter {
    var midiLabel: String {
        switch self {
        case .gain_db: String(localized: "음량")
        case .pan: String(localized: "팬")
        case .room_send: String(localized: "룸 센드")
        case .delay_send: String(localized: "딜레이 센드")
        case .eq_low_db: String(localized: "저음")
        case .eq_mid_db: String(localized: "중음")
        case .eq_high_db: String(localized: "고음")
        case .hp_hz: String(localized: "하이패스 주파수")
        }
    }
}
