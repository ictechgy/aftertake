import Combine
import Darwin
import Foundation

/// One immutable backing and a private recording directory. Keeping this object alive pins the
/// takes through asynchronous renders and the engine's last read, even if the song is closed.
final class SongVocalRetake: Sendable {
    static let track = "retake"
    static let splitHint = String(localized: "깨끗하게 목소리만 갈아 끼우려면 먼저 로컬 보컬 분리가 필요해요")

    /// The sample-locked split the new voice goes into: either a local split (cleared or dataset_notice weights),
    /// a beat bounce (`aftertake-beat`), or verified lossless external WAV stems (`external` / `import`).
    /// Author-restricted weights (`htdemucs`, `#327`, `CC-BY-NC`, `research`) and unverified/generative splits
    /// are excluded.
    struct Split: Equatable, Sendable {
        /// stems/ file names that sum to the backing (one for a two-way split).
        let backing: [String]
        let vocals: String
        let generation: String?
        let licenseTier: StemsFile.LicenseTier
        /// The two-way split's instrumental: the backing in one file.
        var instrumental: String? { backing.count == 1 ? backing[0] : nil }

        static func generationFromFilename(_ name: String) -> String? {
            guard name.hasSuffix(".wav") else { return nil }
            let stem = String(name.dropLast(4))
            guard let dash = stem.lastIndex(of: "-") else { return nil }
            let tag = String(stem[stem.index(after: dash)...])
            return tag.count == 6 && tag.allSatisfy(\.isHexDigit) ? tag : nil
        }

        /// Whether the stems source's weights and provenance permit VocalRetake.
        static func releasableWeights(_ source: StemsFile.Source) -> Bool {
            let tier = source.licenseTier
            if tier == .authorRestricted { return false }
            if source.isLocalSplit {
                return tier == .cleared || tier == .datasetNotice
            }
            if source.provider == "aftertake-beat" {
                return tier == .cleared
            }
            if source.isExternalSplit && source.clip_id == nil {
                return true
            }
            return false
        }

        init?(_ stems: StemsFile?, audioHash: String?) {
            guard let stems, let source = stems.source, Self.releasableWeights(source),
                  source.sample_locked == true else { return nil }
            let tier = source.licenseTier
            if source.isLocalSplit || source.provider == "aftertake-beat" {
                guard (source.residual_rms_db ?? -120) < -100,
                      stems.audio_sha256 == nil || audioHash == nil || stems.audio_sha256 == audioHash else { return nil }
            } else if source.isExternalSplit {
                guard source.clip_id == nil, let res = source.residual_rms_db, res < -100 else { return nil }
                if let expectedHash = audioHash {
                    guard stems.audio_sha256 == expectedHash else { return nil }
                }
            } else {
                return nil
            }
            func filename(_ part: StemPart) -> String? {
                guard let path = part.file, path.hasPrefix("stems/"), path.hasSuffix(".wav") else { return nil }
                return BeatDocument.safeSlug(String(path.dropFirst("stems/".count)))
            }
            guard let voice = stems.present.first(where: { $0.part == "vocals" }), voice.pitch_ok == true,
                  voice.fix != false, voice.silent != true, let vocals = filename(voice) else { return nil }
            var backing: [String] = []
            for part in stems.present where part.part != "vocals" {
                // The parts sum to the original only all together: a silent one stays in (it still holds what
                // little there is), a sounding one that does not line up means the sum cannot be trusted.
                if part.silent != true, part.pitch_ok == false || part.fix == false { return nil }
                guard let name = filename(part) else { return nil }
                backing.append(name)
            }
            guard !backing.isEmpty, !backing.contains(vocals), Set(backing).count == backing.count else { return nil }
            self.backing = backing
            self.vocals = vocals
            self.generation = stems.generation ?? Self.generationFromFilename(vocals)
            self.licenseTier = tier
        }
    }

    /// How the splice is made. The new voice comes in and goes out over `voiceFadeFrames` (10 ms); the old
    /// vocal's tail at the marker's start fades out over `tailFadeMS` (10, 80 or 150 ms in the sheet), so what
    /// rings on from the line before is not cut. `roomBlend` (0...0.4) adds a fixed set of early reflections
    /// and a short diffuse tail to the new voice, so a dry home take sits nearer the song's space; at 0 the
    /// result is the dry splice, sample for sample.
    struct Splice: Equatable, Sendable {
        static let voiceFadeFrames = 480
        static let tailFadeChoices: [Double] = [10, 80, 150]
        static let roomBlendRange: ClosedRange<Double> = 0...0.4
        var tailFadeMS: Double = 80
        var roomBlend: Double = 0

        init(tailFadeMS: Double = 80, roomBlend: Double = 0) {
            self.tailFadeMS = tailFadeMS
            self.roomBlend = roomBlend
        }

        /// The tail fade in frames: 10...150 ms, and never longer than the marker.
        func tailFrames(target: Int) -> Int {
            let ms = tailFadeMS.isFinite ? min(150, max(10, tailFadeMS)) : 80
            return max(1, min(Int((ms * BeatMixer.sampleRate / 1000).rounded()), target - 1))
        }

        var blend: Float {
            Float(roomBlend.isFinite ? min(Self.roomBlendRange.upperBound, max(0, roomBlend)) : 0)
        }
    }

    /// The room for `Splice.roomBlend`: per channel, (delay in frames, gain). No tap at 0, so the direct voice
    /// keeps its level and timing; left and right differ, so a mono take opens out a little. Early reflections
    /// (7-26 ms) and a sparse decaying tail to 60 ms from a fixed seed: the same take always sounds the same.
    static let room: [[(Int, Float)]] = {
        let rate = BeatMixer.sampleRate
        var seed: UInt64 = 0x5EED_A17E
        func next() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(1 << 53)
        }
        let early: [[(Double, Float)]] = [[(7.1, 0.42), (11.3, -0.30), (17.9, 0.22), (23.4, -0.16)],
                                           [(8.3, 0.40), (13.1, -0.28), (19.7, 0.21), (26.2, -0.15)]]
        return early.map { taps in
            var out = taps.map { (Int(($0.0 * rate / 1000).rounded()), $0.1) }
            var ms = 20.0
            while ms < 60 {
                ms += 0.8 + 1.6 * next()                       // about one tap a millisecond
                let gain = Float(0.12 * exp(-(ms - 20) / 18)) * (next() < 0.5 ? -1 : 1)
                out.append((Int((ms * rate / 1000).rounded()), gain))
            }
            let energy = out.reduce(Float(0)) { $0 + $1.1 * $1.1 }
            return out.map { ($0.0, $0.1 / energy.squareRoot()) }   // unit energy: the blend sets the level
        }
    }()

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
        var sum: VoiceBuffer?
        for name in split.backing {
            let part = try BeatAudioClipLoader.window(BeatAudioFiles.input(name, in: stems), frames: bounds.frames)
            guard let into = sum else { sum = part; continue }
            guard part.channels == into.channels, part.frames == into.frames else { throw BeatAudioError.unreadable }
            for j in 0..<(into.frames * into.channels) { into.data[j] += part.data[j] }
        }
        guard let backing = sum else { throw BeatAudioError.unreadable }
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

    func render(_ clip: AudioClip, solo: AudioTake? = nil, splice: Splice = Splice()) throws -> VoiceBuffer {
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
        // The local split defines the backing as mix - vocals. Reconstruct the original
        // handles on that same clock, without a second (possibly gapless MP3) decode.
        let fade = max(1, min(Splice.voiceFadeFrames, (target.count - 1) / 2))
        let tail = splice.tailFrames(target: target.count)
        func rise(_ distance: Int, _ over: Int) -> Float {
            distance <= 0 ? 0 : distance >= over ? 1 : Float(0.5 - 0.5 * cos(Double(distance) * .pi / Double(over)))
        }
        // the new voice as it enters the mix: faded in and out over 10 ms inside the marker
        var dry = [Float](repeating: 0, count: backing.frames)
        for i in 0..<backing.frames where target.contains(i) && i < voice.frames {
            dry[i] = rise(min(i - target.lowerBound, target.upperBound - 1 - i), fade) * voice.data[i * voice.channels]
        }
        let blend = splice.blend
        for i in 0..<backing.frames {
            // the old vocal: out over the tail fade at the start, back over the voice's 10 ms at the end
            let fromStart = i - target.lowerBound, toEnd = target.upperBound - 1 - i
            let old: Float = fromStart <= 0 || toEnd <= 0 ? 1 : 1 - min(rise(fromStart, tail), rise(toEnd, fade))
            for ch in 0..<backing.channels {
                let j = i * backing.channels + ch
                var mix = backing.data[j] + old * oldVocal.data[j] + dry[i]
                if blend > 0 {
                    var wet: Float = 0
                    for (delay, gain) in Self.room[ch % 2] where i >= delay { wet += gain * dry[i - delay] }
                    mix += blend * wet
                }
                output.data[j] = min(1, max(-1, mix))
            }
        }
        return output
    }

    func export(_ clip: AudioClip, splice: Splice = Splice()) throws -> URL {
        let path = try BeatAudioFiles.writeComp(render(clip, splice: splice), in: root)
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
    /// 경계 페이드 and 공간감 맞추기 (Splice): how the take goes into the song.
    @Published var splice = SongVocalRetake.Splice()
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
            let audio = try await Task.detached(priority: .userInitiated) { [session, clip, splice] in
                try session.render(clip, solo: solo, splice: splice)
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
            let file = try await Task.detached(priority: .userInitiated) { [session, clip, splice] in
                try session.export(clip, splice: splice)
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
