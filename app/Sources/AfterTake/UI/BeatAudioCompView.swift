import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// While recording: 준비 중, 카운트인, or the take and its seconds (the control bar shows it beside 녹음).
struct BeatRecordingBadge: View {
    @ObservedObject var meters: BeatMeters
    let state: BeatRecordingState

    var body: some View {
        Group {
            if state == .preparing { Text("녹음 준비 중…") }
            else if state == .saving { Text("녹음 저장 중…") }
            else if meters.recording.countingIn { Text("카운트인") }
            else { Text("테이크 \(meters.recording.pass), \(meters.recording.seconds, specifier: "%.1f")초") }
        }
        .font(Theme.digits(11.5, weight: .semibold))
        .foregroundStyle(Color(Theme.accentText))
        .lineLimit(1)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(Color(Theme.accent).opacity(0.13)))
        .overlay(Capsule().strokeBorder(Color(Theme.accent).opacity(0.4), lineWidth: 1))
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
                Text(verbatim: "R").font(.system(size: 11, weight: .bold, design: .rounded))
                    .frame(width: 24, height: 20)
            }
            .buttonStyle(LEDButtonStyle(on: armed, color: Theme.accent))
            .accessibilityLabel(Text("녹음 대기"))
            .accessibilityAddTraits(armed ? .isSelected : [])
            .help(Text("녹음 대기"))
            if !compact {
                Button {
                    beat.toggleTrackMonitor(track.id)
                    beat.giveKeysBack()
                } label: {
                    Image(systemName: "headphones").font(.system(size: 10.5, weight: .medium))
                        .frame(width: 24, height: 20)
                }
                .buttonStyle(LEDButtonStyle(on: track.monitor == true, color: Theme.candidate))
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
            // the input level, where there is room for it (a track's header in the timeline has none)
            if !compact {
                BeatInputPeak(meters: beat.meters, id: track.id)
                    .frame(width: 54, height: 6)
            }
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
            Capsule().fill(Color(Theme.well))
                .overlay(alignment: .leading) {
                    Capsule().fill(Color(peak > 0.95 ? Theme.accent : peak > 0.7 ? Theme.caution : Theme.candidate))
                        .frame(width: g.size.width * CGFloat(peak.squareRoot()))
                }
        }
        .accessibilityLabel(Text("입력 레벨"))
        .accessibilityValue(peak.formatted(.percent.precision(.fractionLength(0))))
    }
}

struct BeatAudioDrop: ViewModifier {
    @EnvironmentObject private var model: AppModel
    let beat: BeatModel
    let trackID: String
    @Binding var targeted: Bool

    func body(content: Content) -> some View {
        content.onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            guard !beat.unreadable, !beat.isPreviewingProposal, !beat.recordingBusy, !beat.importingAudio
            else { return false }
            return model.resolveDrop(providers) { urls in
                beat.importAudioFiles(urls, track: trackID)
                beat.giveKeysBack()
            }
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
            Rectangle().strokeBorder(Color(Theme.loop).opacity(targeted ? 1 : 0), lineWidth: 1.5)
            ForEach(beat.activeDoc.effectiveAudioClips.filter { $0.track_id == track.id }) { clip in
                BeatAudioTimelineBlock(beat: beat, clip: clip, tint: Color(Theme.dim), barWidth: barWidth, height: height - 4)
                    .offset(x: CGFloat(clip.start_bar) * barWidth + 1.5, y: 3)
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
        let width = max(8, CGFloat(clip.length_bars) * barWidth - 3)
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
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
                    .foregroundStyle(Color(Theme.soft))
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
        .background(shape.fill(Color(Theme.dimFill)))
        .overlay(shape.strokeBorder(Color(beat.selectedAudioClipID == clip.id ? Theme.ink : Theme.dimEdge),
                                    lineWidth: beat.selectedAudioClipID == clip.id ? 1.5 : 1))
        .opacity(clip.muted == true ? 0.6 : 1)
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
        Rectangle().fill(tint.opacity(0.18))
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
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                Spacer()
                Button("되돌리기") { beat.undo() }.buttonStyle(OutlineButtonStyle()).disabled(!beat.canUndo)
                Button("닫기") { dismiss() }.buttonStyle(OutlineButtonStyle()).keyboardShortcut(.cancelAction)
            }
            if let clip = beat.doc.audioClip(clipID) {
                HStack {
                    fadeControl(clip, left: true)
                    fadeControl(clip, left: false)
                }
                if let takes = clip.takes, !takes.isEmpty {
                    Text("테이크 파형을 쓸어 컴프에 넣어요").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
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
                            .buttonStyle(OutlineButtonStyle())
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
        .background(Color(Theme.canvas))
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
            CompTakeWave(clip: clip, take: take, peaks: peaks[take.id], duration: duration,
                         select: { beat.selectTake(clip: clip.id, take: take) },
                         commit: { beat.swipeComp(clip: clip.id, take: take, fileStart: $0, fileEnd: $1) })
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

struct CompTakeWave: View {
    let clip: AudioClip
    let take: AudioTake
    let peaks: Peaks?
    let duration: Double
    /// The song deck aligns all lanes to the compensated timeline and marks the punch range.
    var target: Range<Double>? = nil
    let select: () -> Void
    let commit: (Double, Double) -> Void
    @GestureState private var swipe: (from: CGFloat, to: CGFloat)?

    var body: some View {
        GeometryReader { g in
            let width = g.size.width
            let shift = target == nil ? 0 : take.latencySeconds
            let delay = take.latencySeconds - shift
            let takeWidth = width * take.duration_s / duration
            let firstSelectable = width * max(0, delay, target?.lowerBound ?? 0) / duration
            let lastSelectable = width * min(duration, take.duration_s - shift, target?.upperBound ?? duration) / duration
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.well))
                BeatAudioWaveform(peaks: peaks, tint: Color(Theme.wave))
                    .frame(width: takeWidth)
                    .offset(x: -width * shift / duration)
                if let target {
                    ForEach([target.lowerBound, target.upperBound], id: \.self) { edge in
                        Rectangle().fill(Color(Theme.markTone)).frame(width: 1)
                            .offset(x: min(width - 1, width * edge / duration))
                    }
                }
                ForEach((clip.comp ?? []).filter { $0.take_id == take.id }) { part in
                    let a = max(0, width * (part.start_s + delay) / duration)
                    let b = min(lastSelectable, width * (part.end_s + delay) / duration)
                    Rectangle().fill(Color(Theme.candidate).opacity(0.26))
                        .overlay(alignment: .leading) { Rectangle().fill(Color(Theme.candidate)).frame(width: 1.5) }
                        .overlay(alignment: .trailing) { Rectangle().fill(Color(Theme.candidate)).frame(width: 1.5) }
                        .frame(width: max(0, b - a))
                        .offset(x: a)
                }
                if let swipe {
                    let a = max(firstSelectable, min(swipe.from, swipe.to))
                    let b = min(lastSelectable, max(swipe.from, swipe.to))
                    Rectangle().fill(Color(Theme.loop).opacity(0.32))
                        .overlay(Rectangle().strokeBorder(Color(Theme.loop), lineWidth: 1))
                        .frame(width: max(0, b - a)).offset(x: a)
                }
            }
            .frame(width: width, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3)
                .updating($swipe) { value, state, _ in state = (value.startLocation.x, value.location.x) }
                .onEnded { value in
                    guard width > 0 else { return }
                    func fileTime(_ x: CGFloat) -> Double {
                        Double(min(lastSelectable, max(firstSelectable, x)) / width) * duration + shift
                    }
                    commit(fileTime(value.startLocation.x), fileTime(value.location.x))
                })
            .onTapGesture(perform: select)
        }
        .frame(height: 43)
    }
}

struct BeatSongImportView: View {
    let model: AppModel
    @ObservedObject var beat: BeatModel
    @Environment(\.dismiss) private var dismiss
    @State private var songs: [BeatSongBridge.Song] = []
    @State private var sources: [BeatSongBridge.Source] = []
    @State private var songID: String = ""
    @State private var selected: Set<String> = []
    @State private var warning: String?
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
                if let warning {
                    Text(warning).foregroundStyle(Color(Theme.markTone)).fixedSize(horizontal: false, vertical: true)
                }
                Text("첫 마디에 맞추고 곡의 박자 분석이 있으면 비트의 빠르기도 바꿔요.")
                    .font(.callout).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(sources) { source in
                            Toggle(isOn: Binding(get: { selected.contains(source.id) }, set: { on in
                                if on { selected.insert(source.id) } else { selected.remove(source.id) }
                            })) {
                                if source.part == nil, selected.contains(where: { !$0.isEmpty }) {
                                    Text("원본 오디오도 넣기 (처음에는 음소거)")
                                } else { Text(source.name) }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .frame(height: min(250, CGFloat(sources.count) * 30 + 24))
                .studioCard()
                Picker("오디오 트랙", selection: $trackID) {
                    if beat.canAddAudioTrack { Text("새 오디오 트랙").tag("") }
                    ForEach(beat.doc.effectiveAudioTracks) { Text($0.name).tag($0.id) }
                }
            }
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.buttonStyle(TextButtonStyle())
                Button("가져오기") {
                    if let song = songs.first(where: { $0.id == songID }) {
                        model.importSongAudio(song, sources: sources.filter { selected.contains($0.id) },
                                              into: beat, track: trackID.isEmpty ? nil : trackID)
                    }
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(songs.isEmpty || selected.isEmpty || (trackID.isEmpty && !beat.canAddAudioTrack))
            }
        }
        .padding(22)
        .frame(width: 420)
        .background(Color(Theme.canvas))
        .task {
            let root = beat.root
            songs = await Task.detached(priority: .utility) { BeatSongBridge.songs(beside: root) }.value
            songID = songs.first?.id ?? ""
            trackID = beat.canAddAudioTrack ? "" : (beat.doc.effectiveAudioTracks.first?.id ?? "")
        }
        .task(id: songID) {
            guard let song = songs.first(where: { $0.id == songID }) else { return }
            sources = []
            selected = []
            warning = nil
            let next = await Task.detached(priority: .utility) { BeatSongBridge.choices(in: song.url) }.value
            guard !Task.isCancelled else { return }
            sources = next.sources
            warning = next.warning
            selected = Set(sources.compactMap(\.part))
            if selected.isEmpty, !sources.isEmpty { selected.insert("") }
        }
    }
}
