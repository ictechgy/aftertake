import AVFoundation
import XCTest
@testable import AfterTake

final class VocalRetakeTests: XCTestCase {
    private let mark = Mark(id: "phrase", start: 2.25, end: 2.75, kind: .other, note: "Chorus",
                            amount: .normal, keep: [], status: "open", created: "", updated: "")
    private var split: StemsFile {
        StemsFile(parts: [
            StemPart(part: "vocals", name: "Lead", file: "stems/vocals-demo.wav", fix: true, pitch_ok: true),
            StemPart(part: "instrumental", name: "Music", file: "stems/instrumental-demo.wav", fix: true, pitch_ok: true)
        ], source: .init(provider: "local-mlx", mode: "vocals", model: "kim-melband-roformer",
                         weights_license: "MIT", sample_locked: true, residual_rms_db: -137))
    }

    private func song(rate: Int = 48_000) throws -> SongVocalRetake {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = parent.appendingPathComponent("song", isDirectory: true)
        try fm.createDirectory(at: root.appendingPathComponent("stems"), withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: parent) }
        let files = ProjectFiles(root: root)
        let meta = ProjectMeta(title: "Example", slug: "song", audio: "audio.wav", sample_rate: rate,
                               channels: 2, duration: 4, schema_version: 1)
        var other = mark
        other.id = "earlier"; other.start = 0.1; other.end = 0.2
        XCTAssertTrue(files.write(meta, "project.json"))
        XCTAssertTrue(files.write(MarksFile(marks: [other, mark]), "marks.json"))
        XCTAssertTrue(files.write(split, "stems.json"))
        for (path, l, r) in [("audio.wav", 0.375, 0.125), ("stems/vocals-demo.wav", 0.25, 0.25),
                             ("stems/instrumental-demo.wav", 0.125, -0.125)] {
            var audio = [Float](repeating: Float(l), count: 8 * rate)
            for i in stride(from: 1, to: audio.count, by: 2) { audio[i] = Float(r) }
            try WAV.write24(files.url(path), interleaved: audio, channels: 2, sampleRate: rate)
        }
        let gate = try XCTUnwrap(SongVocalRetake.Split(split, audioHash: nil))
        return try SongVocalRetake(project: root, meta: meta, mark: mark, split: gate)
    }

    func testGateRequiresBothLockedLocalPartsAndCurrentAudio() {
        typealias Split = SongVocalRetake.Split
        XCTAssertEqual(Split(split, audioHash: nil)?.instrumental, "instrumental-demo.wav")
        XCTAssertNil(Split(nil, audioHash: nil))
        XCTAssertEqual(SongVocalRetake.splitHint, "깨끗하게 목소리만 갈아 끼우려면 먼저 로컬 보컬 분리가 필요해요")
        var file = split
        file.source?.provider = "suno"
        XCTAssertNil(Split(file, audioHash: nil))
        file = split
        file.source?.sample_locked = false
        XCTAssertNil(Split(file, audioHash: nil))
        file = split
        file.parts[1].pitch_ok = false
        XCTAssertNil(Split(file, audioHash: nil))
        file = split
        file.parts[0].stale = true
        XCTAssertNil(Split(file, audioHash: nil))
        file = split
        file.source?.model = "htdemucs"
        XCTAssertNil(Split(file, audioHash: nil))
        file = split
        file.source?.weights_license = "non-commercial"
        XCTAssertNil(Split(file, audioHash: nil))
        file = split
        file.audio_sha256 = "old"
        XCTAssertNil(Split(file, audioHash: "current"))
        file = split
        file.parts[0].file = "stems/../audio.wav"
        XCTAssertNil(Split(file, audioHash: nil))
    }

    /// The engine's ONNX Runtime backend (Windows, a Mac without MLX) writes `local-onnx` for the same Kim
    /// MelBand RoFormer checkpoint: a project split there opens here with the same direct re-sing gate.
    func testGateAcceptsTheOnnxSplitOfTheSameCheckpointOnTheSameTerms() {
        typealias Split = SongVocalRetake.Split
        var onnx = split
        onnx.source?.provider = "local-onnx"
        onnx.source?.weights_license = "MIT (KimberleyJSN)"
        XCTAssertEqual(Split(onnx, audioHash: nil)?.instrumental, "instrumental-demo.wav")
        XCTAssertEqual(Split(onnx, audioHash: nil)?.vocals, "vocals-demo.wav")
        var file = onnx
        file.source?.weights_license = "CC-BY-NC-SA-4.0"
        XCTAssertNil(Split(file, audioHash: nil))
        file = onnx
        file.source?.weights_license = "Research / MUSDB18 (#327)"
        XCTAssertNil(Split(file, audioHash: nil))
        file = onnx
        file.source?.sample_locked = false
        XCTAssertNil(Split(file, audioHash: nil))
        file = onnx
        file.source?.sample_locked = nil
        XCTAssertNil(Split(file, audioHash: nil))
        file = onnx
        file.source?.residual_rms_db = -60
        XCTAssertNil(Split(file, audioHash: nil))
        file = onnx
        file.source?.model = "kim-melband-roformer-onnx"
        XCTAssertNil(Split(file, audioHash: nil))
        file = onnx
        file.source?.provider = "local-cuda"
        XCTAssertNil(Split(file, audioHash: nil))
        file = onnx
        file.audio_sha256 = "old"
        XCTAssertNil(Split(file, audioHash: "current"))
    }

    func testCountInAndWindowEdges() throws {
        var edge = mark
        edge.start = 0.25; edge.end = 3.75
        let bounds = try SongVocalRetake.Window(mark: edge, duration: 4)
        XCTAssertEqual(bounds.frames, 0..<192_000)
        XCTAssertEqual(bounds.target, 12_000..<180_000)
        edge.end = edge.start
        XCTAssertThrowsError(try SongVocalRetake.Window(mark: edge, duration: 4))

        let session = try song(rate: 44_100)
        let recorder = try session.recorder(rate: 48_000, passes: 2, latencyMS: 0, monitor: true, automaticDrain: false)
        let mixer = BeatMixer()
        mixer.install(session.snapshot(session.backing, bpm: 120))
        mixer.setLoop(0..<recorder.passFrames)
        mixer.setCaptureInput(recorder.input)
        defer { mixer.setCaptureInput(nil) }
        mixer.play(countInBars: 1, recording: true)
        var left = [Float](repeating: 0, count: 96_000), right = left
        mixer.render(96_000, &left, &right, hostTime: 10)
        XCTAssertFalse(recorder.started)
        XCTAssertEqual(mixer.renderFrame, 0)
        XCTAssertGreaterThan(left.max() ?? 0, 0.1)
        mixer.render(4096, &left, &right, hostTime: 2_000_000_010)
        XCTAssertTrue(recorder.started)
        XCTAssertEqual(mixer.renderFrame, 4096)
        XCTAssertGreaterThan(left[3000], 0)
        XCTAssertLessThan(right[3000], 0)
        XCTAssertEqual(session.backing.frames, 168_000)
    }

    func testLoopCaptureSwipeAndCrossfadedStereoMix() throws {
        let session = try song()
        XCTAssertEqual(session.window.frames, 12_000..<180_000)
        XCTAssertEqual(session.window.target, 96_000..<120_000)
        let n = session.window.frames.count
        let delay = 480
        var samples = [Float](repeating: 0, count: delay)
        samples += [Float](repeating: 0.0625, count: n)
        samples += [Float](repeating: -0.0625, count: n)
        samples[delay + 99_000] = 0.5
        let takes = try session.inject(samples, passes: 2, latencyMS: 10)
        XCTAssertEqual(takes.count, 2)
        guard takes.count == 2 else { return }
        var clip = session.emptyClip
        clip.takes = takes
        clip.active_take_id = takes[0].id
        let solo = try session.render(clip, solo: takes[0])
        XCTAssertEqual(solo.data[99_000], 0.5, accuracy: 1e-6)
        XCTAssertEqual(solo.data[99_000 + delay], 0.0625, accuracy: 1e-6)
        var nudged = clip
        nudged.takes?[0].latency_comp_ms = 11
        let earlier = try session.render(nudged)
        XCTAssertEqual(earlier.data[2 * (99_000 - 48)], 0.625, accuracy: 1e-6)
        clip.comp = clip.swiping(takes[1], fileStart: 2.41, fileEnd: 2.21)
        let part = try XCTUnwrap(clip.comp?.first)
        XCTAssertEqual(part.start_s, 2.2, accuracy: 1e-8)
        XCTAssertEqual(part.end_s, 2.4, accuracy: 1e-8)
        XCTAssertEqual(part.take_id, takes[1].id)
        let mix = try session.render(clip)
        XCTAssertEqual(mix.frames, n)
        XCTAssertEqual(mix.channels, 2)
        for i in [0, 95_999, 96_000, 119_999, 120_000, n - 1] {
            XCTAssertEqual(mix.data[i * 2], 0.375, accuracy: 1e-6)
            XCTAssertEqual(mix.data[i * 2 + 1], 0.125, accuracy: 1e-6)
        }
        XCTAssertEqual(mix.data[2 * 96_240], 0.28125, accuracy: 1e-5)
        XCTAssertEqual(mix.data[2 * 99_000], 0.625, accuracy: 1e-6)
        XCTAssertEqual(mix.data[2 * 110_000], 0.0625, accuracy: 1e-6)
        XCTAssertEqual(mix.data[2 * 110_000 + 1], -0.1875, accuracy: 1e-6)
        for seam in [96_000, 105_600, 115_200, 120_000] {
            let jumps = (seam - 500...seam + 500).map { i in abs(mix.data[2 * i] - mix.data[2 * i - 2]) }
            XCTAssertLessThan(jumps.max() ?? 1, 0.001)
        }
        clip.gain_db = 30
        let louder = try session.render(clip)
        XCTAssertEqual(louder.data[2 * 110_000], 0.125 - 0.0625 * powf(10, 0.6), accuracy: 1e-5)
        XCTAssertEqual(louder.data[0], mix.data[0])
        XCTAssertTrue(try session.inject([Float](repeating: 0, count: n / 2), passes: 1, latencyMS: 0).isEmpty)
    }

    @MainActor
    func testDiscardRemovesOnlyTheSessionDirectory() throws {
        var stage: URL!
        var project: URL!
        do {
            let session = try song()
            stage = session.root
            project = session.project
            let deck = VocalRetakeDeck(session, bpm: nil)
            deck.clip.takes = try session.inject([Float](repeating: 0.1, count: session.window.frames.count * 2),
                                                 passes: 2, latencyMS: 0)
            let first = try XCTUnwrap(deck.takes.first)
            let second = try XCTUnwrap(deck.takes.last)
            deck.clip.active_take_id = first.id
            deck.clip.comp = deck.clip.swiping(first, fileStart: 2.1, fileEnd: 2.2)
            deck.delete(first)
            XCTAssertEqual(deck.clip.activeTake?.id, second.id)
            XCTAssertEqual(deck.clip.comp, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: stage.appendingPathComponent(first.file).path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: stage.appendingPathComponent(second.file).path))
            _ = try session.export(deck.clip)
            deck.close()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent("audio.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("recordings").path))
    }

    @MainActor
    func testEngineReturnsNumberedCandidateAndReloadsOriginalMarker() throws {
        let session = try song(rate: 44_100)
        let root = session.project
        let previous = ProcessInfo.processInfo.environment["AFTERTAKE_PROJECTS"]
        setenv("AFTERTAKE_PROJECTS", root.deletingLastPathComponent().path, 1)
        defer {
            if let previous { setenv("AFTERTAKE_PROJECTS", previous, 1) }
            else { unsetenv("AFTERTAKE_PROJECTS") }
        }
        let files = ProjectFiles(root: root)
        let original = try Data(contentsOf: files.url("audio.wav"))
        let legacy = Data("""
        {"schema_version":1,"tempo":120,"swing":0.5,"key":{"root":0,"mode":"major"},
        "tracks":[{"id":"kick","name":"Kick","sound":"kick","gain_db":0,"pan":0}],
        "sections":[{"id":"a","name":"One","bars":1,"pattern":{"bars":1,"hits":{}},"chords":[null],"mute":[]}],
        "keys":{"sound":"ep","rhythm":"comp","gain_db":0},"bass":{"sound":"808","rhythm":"kick","gain_db":0},
        "humanize":false,"seed":7,"updated":"old"}
        """.utf8)
        try legacy.write(to: files.url("beat.json"))
        let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("engine")
        let model = AppModel(engineDirectory: engine)
        model.open(root)
        defer { model.closeProject() }
        model.selectMark("earlier")
        var clip = session.emptyClip
        clip.takes = try session.inject([Float](repeating: 0.0625, count: session.window.frames.count), passes: 1, latencyMS: 0)
        let file = try session.export(clip)
        let audio = try AVAudioFile(forReading: file)
        XCTAssertEqual(audio.processingFormat.sampleRate, 48_000)
        XCTAssertEqual(audio.length, Int64(session.window.frames.count))
        audio.close()
        var done = false
        model.registerVocalRetake(session, wav: file, autoplay: false) { error in
            XCTAssertNil(error)
            done = true
        }
        let until = Date().addingTimeInterval(20)
        while (!done || model.activeSlot != 1 || !model.loadedSlots.contains(0)) && Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        XCTAssertTrue(done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: files.url("candidates.json"))) as? [String: Any])
        XCTAssertEqual(json["schema_version"] as? Int, 1)
        XCTAssertEqual(json["numbering"] as? [String: Int], ["phrase": 1])
        XCTAssertEqual(model.candidates.count, 1)
        let item = try XCTUnwrap(model.candidates.first)
        XCTAssertEqual(item.mark_id, mark.id)
        XCTAssertEqual(item.region, [0.25, 3.75])
        XCTAssertNotNil(item.seams)
        XCTAssertEqual(model.selectedMarkID, mark.id)
        XCTAssertNil(model.selectedMark?.chosen_candidate_id)
        XCTAssertEqual(model.activeSlot, 1)
        XCTAssertEqual(model.candidate(slot: model.activeSlot)?.id, item.id)
        model.pressDigit(0)
        XCTAssertEqual(model.activeSlot, 0)
        model.pressDigit(1)
        XCTAssertEqual(model.activeSlot, 1)
        let fixed = try XCTUnwrap(model.player?.source(1))
        XCTAssertEqual(fixed.frames, 4 * 44_100)
        XCTAssertEqual(fixed.sample(90_000, 0), 0.375, accuracy: 1e-6)
        XCTAssertEqual(fixed.sample(110_000, 0), 0.1875, accuracy: 1e-5)
        XCTAssertEqual(fixed.sample(130_000, 0), 0.375, accuracy: 1e-6)
        XCTAssertEqual(try Data(contentsOf: files.url("audio.wav")), original)
        XCTAssertEqual(try Data(contentsOf: files.url("beat.json")), legacy)
        XCTAssertEqual(BeatModel.hash(try JSONDecoder().decode(BeatDocument.self, from: legacy)), "159074523662")
    }
}
