import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BeatRecordingBar: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var model: AppModel
    @State private var showImport = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                beat.toggleRecording()
                beat.giveKeysBack()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: beat.recordingBusy ? "stop.fill" : "circle.fill")
                        .foregroundStyle(Color(Theme.accentText))
                    Text(beat.recordingBusy ? String(localized: "녹음 정지")
                         : beat.midiArmedTrackID != nil ? String(localized: "MIDI 녹음") : String(localized: "녹음"))
                }
            }
            .buttonStyle(OutlineButtonStyle(on: beat.recordingBusy))
            .disabled(beat.unreadable || beat.isPreviewingProposal || beat.recordingState == .saving || beat.bridgingSong)
            .help(String(localized: "녹음 시작 또는 정지 (R)"))

            Picker("카운트인", selection: $beat.countInBars) {
                Text("꺼짐").tag(0)
                Text("1마디").tag(1)
                Text("2마디").tag(2)
            }
            .pickerStyle(.menu)
            .fixedSize()
            .disabled(beat.recordingBusy)
            .onChange(of: beat.countInBars) { _, _ in beat.giveKeysBack() }

            Button {
                beat.metronome.toggle()
                beat.giveKeysBack()
            } label: {
                Label("메트로놈", systemImage: "metronome")
            }
            .buttonStyle(OutlineButtonStyle(on: beat.metronome))
            .accessibilityAddTraits(beat.metronome ? .isSelected : [])

            Button {
                beat.inputMonitor.toggle()
                beat.giveKeysBack()
            } label: {
                Label("입력 모니터", systemImage: "headphones")
            }
            .buttonStyle(OutlineButtonStyle(on: beat.inputMonitor))
            .accessibilityAddTraits(beat.inputMonitor ? .isSelected : [])

            if beat.recordingBusy {
                BeatRecordingBadge(meters: beat.meters, state: beat.midiRecordWhenReady ? .preparing : beat.recordingState)
            }
            Spacer(minLength: 6)
            Button("곡에서 오디오 가져오기") { showImport = true }
                .buttonStyle(OutlineButtonStyle())
                .disabled(beat.recordingBusy || beat.importingAudio || beat.isPreviewingProposal || beat.unreadable)
            if beat.linkedSongURL != nil {
                Menu {
                    Button("새 Song으로 다시 만들기") { model.openBeatAsSong(beat, rebounce: true) }
                        .disabled(beat.isPreviewingProposal || beat.unreadable)
                } label: {
                    Label("곡 다듬기", systemImage: "arrow.left.arrow.right")
                } primaryAction: {
                    model.openLinkedSong(for: beat)
                }
                .buttonStyle(OutlineButtonStyle(on: true))
                .disabled(beat.recordingBusy || beat.bridgingSong)
            } else {
                Button("곡 다듬기로 열기") { model.openBeatAsSong(beat) }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(beat.recordingBusy || beat.bridgingSong || beat.isPreviewingProposal || beat.unreadable)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .sheet(isPresented: $showImport, onDismiss: { beat.giveKeysBack() }) {
            BeatSongImportView(model: model, beat: beat)
        }
    }
}

private struct BeatRecordingBadge: View {
    @ObservedObject var meters: BeatMeters
    let state: BeatRecordingState

    var body: some View {
        Group {
            if state == .preparing { Text("녹음 준비 중…") }
            else if state == .saving { Text("녹음 저장 중…") }
            else if meters.recording.countingIn { Text("카운트인") }
            else { Text("테이크 \(meters.recording.pass) · \(meters.recording.seconds, specifier: "%.1f")초") }
        }
        .monospacedDigit()
        .foregroundStyle(Color(Theme.accentText))
        .lineLimit(1)
    }
}

struct BeatAudioTrackControls: View {
    @ObservedObject var beat: BeatModel
    let track: AudioTrack
    var compact = false

    var body: some View {
        let armed = beat.armedAudioTracks.contains(track.id)
        HStack(spacing: 6) {
            Button {
                beat.toggleRecordArm(track.id)
                beat.giveKeysBack()
            } label: {
                Text(verbatim: "R").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color(armed ? Theme.accentText : Theme.ink))
            }
            .buttonStyle(OutlineButtonStyle(on: armed))
            .accessibilityLabel(Text("녹음 대기"))
            .accessibilityAddTraits(armed ? .isSelected : [])
            .help(Text("녹음 대기"))
            if !compact {
                Button {
                    beat.toggleTrackMonitor(track.id)
                    beat.giveKeysBack()
                } label: {
                    Image(systemName: "headphones")
                }
                .buttonStyle(OutlineButtonStyle(on: track.monitor == true))
                .accessibilityLabel(Text("트랙 입력 모니터"))
                .accessibilityAddTraits(track.monitor == true ? .isSelected : [])
                .help(Text("트랙 입력 모니터"))

                let count = max(1, beat.inputChannelCount, (track.input_channel ?? 0) < 128 ? (track.input_channel ?? 0) + 1 : 1)
                Picker("입력 채널", selection: Binding(get: { track.input_channel ?? 0 }, set: { channel in
                    beat.setInputChannel(track.id, channel)
                    beat.giveKeysBack()
                })) {
                    ForEach(0..<count, id: \.self) { i in Text("입력 \(i + 1)").tag(i) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            BeatInputPeak(meters: beat.meters, id: track.id)
                .frame(width: compact ? 22 : 54, height: 6)
        }
        .disabled(beat.unreadable || beat.isPreviewingProposal || beat.recordingBusy)
    }
}

private struct BeatInputPeak: View {
    @ObservedObject var meters: BeatMeters
    let id: String

    var body: some View {
        let peak = min(1, max(0, meters.inputPeaks[id] ?? 0))
        GeometryReader { g in
            Capsule().fill(Color(Theme.groove))
                .overlay(alignment: .leading) {
                    Capsule().fill(Color(peak > 0.95 ? Theme.accentText : Theme.loop))
                        .frame(width: g.size.width * CGFloat(peak.squareRoot()))
                }
        }
        .accessibilityLabel(Text("입력 레벨"))
        .accessibilityValue(peak.formatted(.percent.precision(.fractionLength(0))))
    }
}

struct BeatAudioDrop: ViewModifier {
    let beat: BeatModel
    let trackID: String
    @Binding var targeted: Bool

    func body(content: Content) -> some View {
        content.onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            guard !beat.unreadable, !beat.isPreviewingProposal, !beat.recordingBusy, !beat.importingAudio,
                  let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) })
            else { return false }
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                guard let url, url.isFileURL else { return }
                Task { @MainActor in
                    beat.importAudioFile(url, track: trackID)
                    beat.giveKeysBack()
                }
            }
            return true
        }
    }
}

struct BeatAudioTimelineLane: View {
    @ObservedObject var beat: BeatModel
    let track: AudioTrack
    let barWidth: CGFloat
    let bars: Int
    let height: CGFloat
    @State private var targeted = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 5).fill(Color(targeted ? Theme.groove : Theme.panel))
            Canvas { context, size in
                var ticks = Path()
                for b in stride(from: 0, to: bars, by: 4) {
                    let x = CGFloat(b) * barWidth
                    ticks.move(to: CGPoint(x: x, y: 0))
                    ticks.addLine(to: CGPoint(x: x, y: size.height))
                }
                context.stroke(ticks, with: .color(Color(Theme.edge).opacity(0.6)))
            }
            .allowsHitTesting(false)
            ForEach(beat.activeDoc.effectiveAudioClips.filter { $0.track_id == track.id }) { clip in
                BeatAudioTimelineBlock(beat: beat, clip: clip, tint: Color(BeatColors.named(track.color ?? "cyan")),
                                       barWidth: barWidth, height: height)
                    .offset(x: CGFloat(clip.start_bar) * barWidth)
            }
        }
        .frame(width: CGFloat(bars) * barWidth, height: height)
        .modifier(BeatAudioDrop(beat: beat, trackID: track.id, targeted: $targeted))
    }
}

private struct BeatAudioTimelineBlock: View {
    private enum Edit { case move, left, right }
    private struct DragStart {
        let clip: AudioClip
        let barWidth: CGFloat
        let gesture: Int
    }
    @ObservedObject var beat: BeatModel
    let clip: AudioClip
    let tint: Color
    let barWidth: CGFloat
    let height: CGFloat
    @State private var drag: DragStart?

    var body: some View {
        let width = max(8, CGFloat(clip.length_bars) * barWidth)
        let shape = RoundedRectangle(cornerRadius: 5)
        let locked = beat.isPreviewingProposal || beat.recordingBusy || beat.unreadable
        let framesPerBar = 240 / beat.activeDoc.tempo * BeatAudioClipLoader.sampleRate
        HStack(spacing: 0) {
            edge(left: true, width: min(7, width / 4))
            ZStack(alignment: .topLeading) {
                if width > 36 {
                    HStack(spacing: 4) {
                        Text(clip.name ?? String(localized: "오디오 클립")).lineLimit(1)
                        Spacer(minLength: 0)
                        if let takes = clip.takes, !takes.isEmpty, width > 90 {
                            Button("\(takes.count) 테이크") { openEditor() }
                                .font(.system(size: 10, weight: .semibold))
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 3)
                    .font(.system(size: 10, weight: .medium))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(clipDrag(.move))
            .onTapGesture(count: 2, perform: openEditor)
            .onTapGesture { beat.selectedAudioClipID = clip.id; beat.giveKeysBack() }
            edge(left: false, width: min(7, width / 4))
        }
        .frame(width: width, height: height - 2)
        .background(alignment: .leading) {
            if let peaks = beat.audioClipPeaks[clip.id] {
                BeatAudioWaveform(peaks: peaks, tint: tint)
                    .frame(width: min(width, CGFloat(Double(peaks.frames) / framesPerBar) * barWidth))
                    .padding(.top, width > 36 ? 11 : 1)
            }
        }
        .background(shape.fill(tint.opacity(clip.muted == true ? 0.08 : 0.21)))
        .overlay(shape.strokeBorder(tint.opacity(beat.selectedAudioClipID == clip.id ? 1 : 0.5)))
        .clipShape(shape)
        .contextMenu {
            Button("오디오 클립 편집", action: openEditor)
            Button(clip.muted == true ? String(localized: "뮤트 해제") : String(localized: "뮤트")) {
                beat.editAudioClip(clip.id, action: String(localized: "채널 뮤트 바꾸기")) { $0.muted = clip.muted == true ? nil : true }
                beat.giveKeysBack()
            }
            Button("오디오 클립 삭제", role: .destructive) { beat.deleteAudioClip(clip.id); beat.giveKeysBack() }
        }
        .disabled(locked)
        .help(Text("오디오 클립 편집"))
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: Text("오디오 클립 편집")) { openEditor() }
    }

    private func edge(left: Bool, width: CGFloat) -> some View {
        Rectangle().fill(tint.opacity(0.24))
            .frame(width: width)
            .contentShape(Rectangle())
            .highPriorityGesture(clipDrag(left ? .left : .right))
            .help(left ? Text("클립 시작 자르기") : Text("클립 끝 자르기"))
    }

    private func openEditor() {
        beat.selectedAudioClipID = clip.id
        beat.compClipID = clip.id
    }

    private func clipDrag(_ edit: Edit) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                guard !beat.recordingBusy, !beat.isPreviewingProposal else { return }
                if drag == nil {
                    drag = DragStart(clip: clip, barWidth: barWidth, gesture: beat.beginGesture())
                    beat.selectedAudioClipID = clip.id
                }
                guard let drag else { return }
                let change = Double(value.translation.width / drag.barWidth)
                let old = drag.clip
                let barSeconds = 240 / beat.doc.tempo
                beat.editAudioClip(clip.id, action: edit == .move ? String(localized: "오디오 클립 옮기기")
                                    : String(localized: "오디오 클립 자르기"), gesture: drag.gesture) { clip in
                    switch edit {
                    case .move: clip.start_bar = max(0, old.start_bar + change)
                    case .left:
                        let offset = old.offset_s ?? 0
                        let cut = max(max(-old.start_bar, -offset / barSeconds), min(old.length_bars - 0.01, change))
                        clip.start_bar = old.start_bar + cut
                        clip.length_bars = old.length_bars - cut
                        clip.offset_s = max(0, offset + cut * barSeconds)
                    case .right: clip.length_bars = max(0.01, old.length_bars + change)
                    }
                }
            }
            .onEnded { _ in
                drag = nil
                beat.endGesture()
                beat.giveKeysBack()
            }
    }
}

private struct BeatAudioWaveform: View {
    let peaks: Peaks?
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let middle = size.height / 2
            var line = Path()
            line.move(to: CGPoint(x: 0, y: middle))
            line.addLine(to: CGPoint(x: size.width, y: middle))
            context.stroke(line, with: .color(tint.opacity(0.3)))
            guard let peaks, !peaks.mins.isEmpty, size.width > 0 else { return }
            let columns = max(1, min(peaks.mins.count, Int(size.width)))
            let scale = max(peaks.top, 0.03)
            for column in 0..<columns {
                let first = column * peaks.mins.count / columns
                let last = (column + 1) * peaks.mins.count / columns
                let lo = peaks.mins[first..<last].min() ?? 0
                let hi = peaks.maxs[first..<last].max() ?? 0
                let x = (CGFloat(column) + 0.5) * size.width / CGFloat(columns)
                line.move(to: CGPoint(x: x, y: middle - CGFloat(hi / scale) * middle))
                line.addLine(to: CGPoint(x: x, y: middle - CGFloat(lo / scale) * middle))
            }
            context.stroke(line, with: .color(tint.opacity(0.85)), lineWidth: 0.8)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct BeatAudioCompView: View {
    @ObservedObject var beat: BeatModel
    let clipID: String
    @Environment(\.dismiss) private var dismiss
    @State private var peaks: [String: Peaks] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(beat.doc.audioClip(clipID)?.name ?? String(localized: "오디오 클립"))
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Button("되돌리기") { beat.undo() }.disabled(!beat.canUndo)
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let clip = beat.doc.audioClip(clipID) {
                HStack {
                    fadeControl(clip, left: true)
                    fadeControl(clip, left: false)
                }
                if let takes = clip.takes, !takes.isEmpty {
                    Text("테이크 파형을 쓸어 컴프에 넣어요").font(.subheadline).foregroundStyle(Color(Theme.sub))
                    let duration = max(0.01, takes.map(\.duration_s).max() ?? 0)
                    ScrollView {
                        LazyVStack(spacing: 7) {
                            ForEach(Array(takes.enumerated()), id: \.element.id) { index, take in
                                takeRow(clip, take: take, number: index + 1, duration: duration)
                            }
                        }
                    }
                    .frame(minHeight: 75, maxHeight: 340)
                    HStack {
                        if clip.comp?.isEmpty == false {
                            Button("컴프 지우기") {
                                beat.editAudioClip(clip.id, action: String(localized: "컴프 지우기")) { $0.comp = nil }
                            }
                        }
                        Spacer()
                        Button("컴프 확정(병합)") { beat.mergeComp(clip.id) }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(beat.importingAudio)
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 680)
        .task(id: beat.doc.audioClip(clipID)?.takes?.map(\.file) ?? []) {
            let takes = beat.doc.audioClip(clipID)?.takes ?? []
            let root = beat.root
            let reading = await Task.detached(priority: .utility) {
                Dictionary(takes.compactMap { take in
                    (try? BeatAudioClipLoader.shared.load(take.file, in: root)).map { (take.id, $0.peaks) }
                }, uniquingKeysWith: { first, _ in first })
            }.value
            if !Task.isCancelled { peaks = reading }
        }
    }

    private func fadeControl(_ clip: AudioClip, left: Bool) -> some View {
        BeatAudioFadeSlider(beat: beat, clip: clip, left: left)
    }

    private func takeRow(_ clip: AudioClip, take: AudioTake, number: Int, duration: Double) -> some View {
        let active = clip.activeTake?.id == take.id
        return HStack(spacing: 8) {
            Button {
                beat.selectTake(clip: clip.id, take: take)
            } label: {
                Label(take.name ?? String(localized: "테이크 \(number)"), systemImage: active ? "waveform.circle.fill" : "play.circle")
                    .lineLimit(1)
            }
            .buttonStyle(OutlineButtonStyle(on: active))
            .help(Text("테이크 듣기 및 선택"))
            .frame(width: 132, alignment: .leading)
            BeatCompTakeWave(beat: beat, clip: clip, take: take, peaks: peaks[take.id], duration: duration)
            Button(role: .destructive) {
                beat.deleteTake(clip: clip.id, take: take.id)
            } label: { Image(systemName: "trash") }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("테이크 삭제"))
            .help(Text("테이크 삭제"))
        }
    }
}

private struct BeatAudioFadeSlider: View {
    let beat: BeatModel
    let clip: AudioClip
    let left: Bool
    @State private var gesture: Int?

    var body: some View {
        let title = left ? String(localized: "페이드 인") : String(localized: "페이드 아웃")
        let value = left ? clip.fade_in_ms : clip.fade_out_ms
        HStack {
            Text(title).lineLimit(1)
            Slider(value: Binding(get: { value ?? 2 }, set: { ms in
                beat.editAudioClip(clip.id, action: title, gesture: gesture) {
                    if left { $0.fade_in_ms = ms } else { $0.fade_out_ms = ms }
                }
            }), in: 0...5000, step: 1, onEditingChanged: { editing in
                if editing { gesture = beat.beginGesture() }
                else { gesture = nil; beat.endGesture() }
            })
            .accessibilityLabel(Text(title))
            Text(verbatim: "\(Int(value ?? 2)) ms").monospacedDigit().frame(width: 56, alignment: .trailing)
        }
        .font(.system(size: 12))
    }
}

private struct BeatCompTakeWave: View {
    let beat: BeatModel
    let clip: AudioClip
    let take: AudioTake
    let peaks: Peaks?
    let duration: Double
    @GestureState private var swipe: (from: CGFloat, to: CGFloat)?

    var body: some View {
        GeometryReader { g in
            let width = g.size.width
            let takeWidth = min(width, width * take.duration_s / duration)
            let firstSelectable = min(takeWidth, width * max(0, take.latencySeconds) / duration)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 5).fill(Color(Theme.panel))
                BeatAudioWaveform(peaks: peaks, tint: Color(Theme.loop))
                    .frame(width: takeWidth)
                ForEach((clip.comp ?? []).filter { $0.take_id == take.id }) { part in
                    let a = max(0, width * (part.start_s + take.latencySeconds) / duration)
                    let b = min(takeWidth, width * (part.end_s + take.latencySeconds) / duration)
                    Rectangle().fill(Color(Theme.loop).opacity(0.24))
                        .frame(width: max(0, b - a))
                        .offset(x: a)
                }
                if let swipe {
                    let a = max(firstSelectable, min(swipe.from, swipe.to))
                    let b = min(takeWidth, max(swipe.from, swipe.to))
                    Rectangle().fill(Color(Theme.loop).opacity(0.4)).frame(width: max(0, b - a)).offset(x: a)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3)
                .updating($swipe) { value, state, _ in state = (value.startLocation.x, value.location.x) }
                .onEnded { value in
                    guard width > 0 else { return }
                    beat.swipeComp(clip: clip.id, take: take, fileStart: Double(value.startLocation.x / width) * duration,
                                   fileEnd: Double(value.location.x / width) * duration)
                })
            .onTapGesture { beat.selectTake(clip: clip.id, take: take) }
        }
        .frame(height: 43)
    }
}

private struct BeatSongImportView: View {
    let model: AppModel
    @ObservedObject var beat: BeatModel
    @Environment(\.dismiss) private var dismiss
    @State private var songs: [BeatSongBridge.Song] = []
    @State private var sources: [BeatSongBridge.Source] = []
    @State private var songID: String = ""
    @State private var sourceID: String = ""
    @State private var trackID: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("곡에서 오디오 가져오기").font(.headline)
            if songs.isEmpty {
                Text("같은 폴더에 가져올 곡이 없어요").foregroundStyle(Color(Theme.sub))
            } else {
                Picker("곡", selection: $songID) {
                    ForEach(songs) { Text($0.title).tag($0.id) }
                }
                Picker("오디오", selection: $sourceID) {
                    ForEach(sources) { Text($0.name).tag($0.id) }
                }
                Picker("오디오 트랙", selection: $trackID) {
                    if beat.canAddAudioTrack { Text("새 오디오 트랙").tag("") }
                    ForEach(beat.doc.effectiveAudioTracks) { Text($0.name).tag($0.id) }
                }
            }
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                Button("가져오기") {
                    if let song = songs.first(where: { $0.id == songID }),
                       let source = sources.first(where: { $0.id == sourceID }) {
                        model.importSongAudio(song, source: source, into: beat, track: trackID.isEmpty ? nil : trackID)
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(songs.isEmpty || sources.isEmpty || (trackID.isEmpty && !beat.canAddAudioTrack))
            }
        }
        .padding(22)
        .frame(width: 420)
        .task {
            let root = beat.root
            songs = await Task.detached(priority: .utility) { BeatSongBridge.songs(beside: root) }.value
            songID = songs.first?.id ?? ""
            trackID = beat.canAddAudioTrack ? "" : (beat.doc.effectiveAudioTracks.first?.id ?? "")
        }
        .task(id: songID) {
            guard let song = songs.first(where: { $0.id == songID }) else { return }
            let next = await Task.detached(priority: .utility) { BeatSongBridge.sources(in: song.url) }.value
            guard !Task.isCancelled else { return }
            sources = next
            sourceID = next.first?.id ?? ""
        }
    }
}
