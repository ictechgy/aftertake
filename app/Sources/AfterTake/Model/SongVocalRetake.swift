import Combine
import Darwin
import Foundation

/// One immutable backing and a private recording directory. Keeping this object alive pins the
/// takes through asynchronous renders and the engine's last read, even if the song is closed.
final class SongVocalRetake: Sendable {
    static let track = "retake"
    static let splitHint = String(localized: "깨끗하게 목소리만 갈아 끼우려면 먼저 로컬 보컬 분리가 필요해요")

    struct Split: Equatable, Sendable {
        let instrumental: String
        let vocals: String

        init?(_ stems: StemsFile?, audioHash: String?) {
            guard let stems, let source = stems.source, source.provider == "local-mlx" || source.provider == "local-onnx",
                  source.model == "kim-melband-roformer", source.mode == nil || source.mode == "vocals",
                  source.weights_license == nil || source.weights_license?.hasPrefix("MIT") == true,
                  source.sample_locked == true, (source.residual_rms_db ?? -120) < -100,
                  stems.audio_sha256 == nil || audioHash == nil || stems.audio_sha256 == audioHash else { return nil }
            func filename(_ name: String) -> String? {
                guard let part = stems.present.first(where: { $0.part == name }), part.pitch_ok == true,
                      part.fix != false, part.silent != true, let path = part.file, path.hasPrefix("stems/"),
                      path.hasSuffix(".wav") else { return nil }
                return BeatDocument.safeSlug(String(path.dropFirst("stems/".count)))
            }
            guard let backing = filename("instrumental"), let voice = filename("vocals"), backing != voice else { return nil }
            instrumental = backing
            vocals = voice
        }
    }

    struct Window: Sendable {
        let frames: Range<Int>     // absolute song frames at 48 kHz
        let target: Range<Int>     // relative to the start of the window
        var offset: Double { Double(frames.lowerBound) / BeatMixer.sampleRate }
        var duration: Double { Double(frames.count) / BeatMixer.sampleRate }

        init(mark: Mark, duration: Double) throws {
            guard duration.isFinite, duration > 0, duration < Double(Int.max / 2) / BeatMixer.sampleRate,
                  mark.start >= 0, mark.end <= duration, mark.end > mark.start, !mark.isPoint else {
                throw BeatAudioError.unreadable
            }
            let frame = BeatAudioClipLoader.frames
            let first = frame(max(0, mark.start - 2))
            frames = first..<frame(min(duration, mark.end + 1))
            target = (frame(mark.start) - first)..<(frame(mark.end) - first)
            guard frames.count <= BeatAudioClipLoader.maxFrames, target.count > 2 else { throw BeatAudioError.tooLarge }
        }
    }

    let mark: Mark
    let project: URL
    let meta: ProjectMeta
    let split: Split
    let window: Window
    let root: URL
    let backing: VoiceBuffer
    private let oldVocal: VoiceBuffer
    let loader = BeatAudioClipLoader()

    init(project: URL, meta: ProjectMeta, mark: Mark, split: Split) throws {
        let bounds = try Window(mark: mark, duration: meta.duration)
        let dir = try BeatAudioFiles.directory(project)
        defer { Darwin.close(dir) }
        let stems = try BeatAudioFiles.childDirectory("stems", in: dir)
        defer { Darwin.close(stems) }
        let backing = try BeatAudioClipLoader.window(BeatAudioFiles.input(split.instrumental, in: stems), frames: bounds.frames)
        let vocals = try BeatAudioClipLoader.window(BeatAudioFiles.input(split.vocals, in: stems), frames: bounds.frames)
        guard backing.channels == meta.channels, vocals.channels == backing.channels else { throw BeatAudioError.unreadable }
        self.backing = backing
        oldVocal = vocals
        self.mark = mark
        self.project = project
        self.meta = meta
        self.split = split
        window = bounds
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AfterTake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var emptyClip: AudioClip {
        // One second per unit avoids quantizing a song marker to beat bars.
        AudioClip(id: Self.track, track_id: Self.track, start_bar: 0, length_bars: window.duration, takes: [])
    }

    func snapshot(_ sound: VoiceBuffer, bpm: Double) -> BeatSnapshot {
        let tempo = bpm.isFinite && (20...400).contains(bpm) ? bpm : 120
        return BeatSnapshot(id: 1, events: [], voices: [], lengthFrames: sound.frames,
                            stepFrames: BeatMixer.sampleRate * 15 / tempo, sectionStarts: [0, sound.frames],
                            rowCount: 1, rowIDs: [Self.track], audio: [(Self.track, 0, 0, sound)])
    }

    func recorder(rate: Double, passes: Int, latencyMS: Double, monitor: Bool, automaticDrain: Bool = true) throws -> BeatRecorder {
        let input = BeatInputSelection(id: Self.track, channel: 0, records: true, monitors: monitor)
        return try BeatRecorder(root: root, selections: [input], rate: rate, passFrames: window.frames.count,
                                passes: passes, latencyMS: latencyMS, automaticDrain: automaticDrain)
    }

    /// A stop during a later pass must not replace a complete take with a silent tail.
    func finishedTakes(_ result: BeatRecorder.Result) -> [AudioTake] {
        (result.takes[Self.track] ?? []).filter { take in
            let enough = BeatAudioClipLoader.frames(take.duration_s - take.latencySeconds) >= window.target.upperBound
            if !enough { BeatAudioFiles.removeRecording(take.file, in: root) }
            return enough
        }
    }

    /// Continuous mono input including the device delay and the last pass's latency tail.
    func inject(_ samples: [Float], passes: Int, latencyMS: Double, rate: Double = BeatMixer.sampleRate) throws -> [AudioTake] {
        let session = try recorder(rate: rate, passes: passes, latencyMS: latencyMS, monitor: false, automaticDrain: false)
        for first in stride(from: 0, to: samples.count, by: 4096) {
            session.inject(interleaved: Array(samples[first..<min(samples.count, first + 4096)]))
        }
        let result = try session.finish()
        if let fault = result.fault { throw fault }
        return finishedTakes(result)
    }

    func render(_ clip: AudioClip, solo: AudioTake? = nil) throws -> VoiceBuffer {
        var edits = clip
        if let solo {
            edits.active_take_id = solo.id
            edits.comp = nil
        }
        edits.gain_db = min(12, max(-12, edits.gain_db ?? 0))
        guard let voice = try loader.flatten(edits, secondsPerBar: 1, in: root) else { throw BeatAudioError.unreadable }
        if solo != nil { return voice }
        let output = VoiceBuffer(frames: backing.frames, channels: backing.channels)
        let target = window.target
        // The local split defines the instrumental as mix - vocals. Reconstruct the original
        // handles on that same clock, without a second (possibly gapless MP3) decode.
        let fade = max(1, min(480, (target.count - 1) / 2))
        for i in 0..<backing.frames {
            let distance = min(i - target.lowerBound, target.upperBound - 1 - i)
            let amount: Float = distance <= 0 ? 0 : distance >= fade ? 1 :
                Float(0.5 - 0.5 * cos(Double(distance) * .pi / Double(fade)))
            let new = i < voice.frames ? voice.data[i * voice.channels] : 0
            for ch in 0..<backing.channels {
                let j = i * backing.channels + ch
                let mix = backing.data[j] + (1 - amount) * oldVocal.data[j] + amount * new
                output.data[j] = min(1, max(-1, mix))
            }
        }
        return output
    }

    func export(_ clip: AudioClip) throws -> URL {
        let path = try BeatAudioFiles.writeComp(render(clip), in: root)
        return root.appendingPathComponent(path)
    }
}

/// The sheet owns its transport. Nothing is installed in the song player until the engine
/// publishes a complete candidate. The Beat mixer starts the input clock after the last click.
@MainActor
final class VocalRetakeDeck: ObservableObject {
    enum State { case idle, preparing, recording, saving, rendering, playing, registering }
    @Published private(set) var state = State.idle
    @Published private(set) var reading = BeatRecordingReading()
    @Published private(set) var peak: Float = 0
    @Published private(set) var peaks: [String: Peaks] = [:]
    @Published var clip: AudioClip
    @Published var countIn = 1
    @Published var looping = false
    @Published var monitor = false
    @Published var message: String?
    let session: SongVocalRetake
    let bpm: Double
    private var player: BeatPlayer?
    private var recorder: BeatRecorder?
    private var closed = false

    init(_ session: SongVocalRetake, bpm: Double?) {
        self.session = session
        self.bpm = bpm ?? 120
        clip = session.emptyClip
    }

    var takes: [AudioTake] { clip.takes ?? [] }

    func start() async {
        guard state == .idle, !closed else { return }
        let remaining = BeatDocument.maxTakes - takes.count
        guard remaining > 0 else {
            message = String(localized: "더 녹음하려면 클립이나 테이크를 지워 주세요")
            return
        }
        state = .preparing
        message = nil
        let allowed = await BeatRecorder.permission()
        guard !closed else { return }
        guard allowed else {
            state = .idle
            message = String(localized: "시스템 설정에서 AfterTake의 마이크 접근을 허용해 주세요")
            return
        }
        let transport = BeatPlayer()
        do {
            let format = try transport.inputFormat()
            let latency = BeatRecorder.latencyMS(input: transport.inputLatency, output: transport.outputLatency)
            let recording = try session.recorder(rate: format.sampleRate, passes: looping ? remaining : 1,
                                                  latencyMS: latency, monitor: monitor)
            transport.mixer.install(session.snapshot(session.backing, bpm: bpm))
            if looping { transport.mixer.setLoop(0..<recording.passFrames) }
            transport.mixer.setInputMonitor(monitor)
            transport.inputInterrupted = { [weak self] in self?.stop(interrupted: true) }
            try transport.installInput(recording.input, format: format)
            recorder = recording
            player = transport
            transport.play(countInBars: countIn, recording: true)
            state = .recording
            tick()
        } catch {
            transport.shutDown()
            state = .idle
            message = String(localized: "녹음을 시작하지 못했어요")
        }
    }

    func tick() {
        guard let player else { return }
        if let recorder, state == .recording {
            let frames = recorder.recordedFrames
            peak = recorder.input.peaks[SongVocalRetake.track] ?? 0
            reading = BeatRecordingReading(countingIn: player.mixer.countingIn,
                pass: min(recorder.passes, frames / recorder.passFrames + 1),
                seconds: Double(frames % recorder.passFrames) / BeatMixer.sampleRate)
            if recorder.full || recorder.hasFault { stop() }
        } else if state == .playing {
            if player.mixer.takeEnded() { stop() }
            else { reading.seconds = Double(player.mixer.renderFrame) / BeatMixer.sampleRate }
        }
    }

    func stop(interrupted: Bool = false) {
        player?.shutDown()
        player = nil
        peak = 0
        reading = BeatRecordingReading()
        guard let recorder else { state = .idle; return }
        self.recorder = nil
        state = .saving
        Task {
            do {
                let (new, waveforms, fault) = try await Task.detached(priority: .userInitiated) { [session] in
                    let result = try recorder.finish()
                    let new = session.finishedTakes(result)
                    let waveforms = try new.map { take in
                        (take.id, try session.loader.load(take.file, in: session.root).peaks)
                    }
                    return (new, waveforms, result.fault != nil)
                }.value
                guard !closed else { return }
                if let last = new.last {
                    clip.takes?.append(contentsOf: new)
                    clip.active_take_id = last.id
                    peaks.merge(waveforms) { _, new in new }
                    if fault || interrupted { message = String(localized: "녹음이 중단됐어요. 저장된 테이크는 남겨 두었어요") }
                } else {
                    message = String(localized: "마커 끝까지 불러야 테이크가 남아요.")
                }
            } catch {
                message = String(localized: "녹음을 저장하지 못했어요")
            }
            state = .idle
        }
    }

    func delete(_ take: AudioTake) {
        guard state == .idle else { return }
        clip.takes?.removeAll { $0.id == take.id }
        clip.comp?.removeAll { $0.take_id == take.id }
        if clip.active_take_id == take.id { clip.active_take_id = takes.last?.id }
        peaks[take.id] = nil
        BeatAudioFiles.removeRecording(take.file, in: session.root)
    }

    func preview(_ solo: AudioTake? = nil) async {
        guard state == .idle, !closed else { return }
        if let solo { clip.active_take_id = solo.id }
        message = nil
        state = .rendering
        do {
            let audio = try await Task.detached(priority: .userInitiated) { [session, clip] in
                try session.render(clip, solo: solo)
            }.value
            guard !closed else { return }
            let transport = BeatPlayer()
            transport.mixer.install(session.snapshot(audio, bpm: bpm))
            player = transport
            transport.play()
            state = .playing
        } catch {
            state = .idle
            message = String(localized: "컴프를 병합하지 못했어요")
        }
    }

    func register(in model: AppModel) async {
        guard state == .idle, !takes.isEmpty, !closed else { return }
        state = .registering
        message = nil
        do {
            let file = try await Task.detached(priority: .userInitiated) { [session, clip] in
                try session.export(clip)
            }.value
            guard !closed else { return }
            model.registerVocalRetake(session, wav: file) { [weak self, weak model] error in
                if let error {
                    self?.message = error
                    self?.state = .idle
                } else {
                    model?.vocalRetakeMark = nil
                }
            }
        } catch {
            state = .idle
            message = String(localized: "녹음을 저장하지 못했어요")
        }
    }

    func close() {
        closed = true
        player?.shutDown()
        player = nil
        if let recorder { _ = try? recorder.finish() }
        recorder = nil
    }
}
