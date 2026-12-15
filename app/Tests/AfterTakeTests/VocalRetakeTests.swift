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

    private func song(rate: Int = 48_000, stems: StemsFile? = nil,
                      wavs: [(String, Double, Double)] = [("stems/vocals-demo.wav", 0.25, 0.25),
                                                          ("stems/instrumental-demo.wav", 0.125, -0.125)]) throws -> SongVocalRetake {
        let stems = stems ?? split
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
        XCTAssertTrue(files.write(stems, "stems.json"))
        for (path, l, r) in [("audio.wav", 0.375, 0.125)] + wavs {
            var audio = [Float](repeating: Float(l), count: 8 * rate)
            for i in stride(from: 1, to: audio.count, by: 2) { audio[i] = Float(r) }
            try WAV.write24(files.url(path), interleaved: audio, channels: 2, sampleRate: rate)
        }
        let gate = try XCTUnwrap(SongVocalRetake.Split(stems, audioHash: nil))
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
        file.source?.weights_license = "Research / MUSDB18 (#327)"
        XCTAssertNil(Split(file, audioHash: nil))
        file = split
        file.source?.weights_license = "non-commercial"
        XCTAssertNil(Split(file, audioHash: nil))
        file = split
        file.source?.model = "some-later-vocal-model"                       // future cleared local vocal model
        file.source?.mode = nil
        file.source?.commercial_safe = true
        XCTAssertEqual(Split(file, audioHash: nil)?.backing, ["instrumental-demo.wav"])
        file.source?.commercial_safe = nil                                  // unverified unknown local model is refused
        XCTAssertNil(Split(file, audioHash: nil))
        file = split
        file.audio_sha256 = "old"
        XCTAssertNil(Split(file, audioHash: "current"))
        file = split
        file.parts[0].file = "stems/../audio.wav"
        XCTAssertNil(Split(file, audioHash: nil))
    }

    /// Both Kim (`dataset_notice`) and hybrid Kim+SCNet (`dataset_notice`) qualify for direct Vocal Retake
    /// when sample-locked, recording `.datasetNotice`; author-restricted (`htdemucs`, `#327`, `CC-BY-NC`,
    /// `research`) and unverified unknown models are rejected.
    func testGateReadsTheLicenceAndAMissingOneOnlyPassesForKim() {
        typealias Split = SongVocalRetake.Split
        var hybrid = split
        hybrid.parts = [
            StemPart(part: "vocals", name: "Lead", file: "stems/vocals-demo.wav", fix: true, pitch_ok: true),
            StemPart(part: "drums", name: "Drums", file: "stems/drums-demo.wav", fix: true, pitch_ok: true),
            StemPart(part: "bass", name: "Bass", file: "stems/bass-demo.wav", fix: true, pitch_ok: true),
            StemPart(part: "other", name: "Other", file: "stems/other-demo.wav", fix: true, pitch_ok: true),
        ]
        hybrid.source = .init(provider: "local-onnx", mode: "4stems", model: "kim-melband-roformer+scnet-large",
                              weights_license: "MIT (KimberleyJSN #18) / MUSDB18+MoisesDB (#3) + MIT/MUSDB18-HQ (SCNet#35)",
                              license_tier: "dataset_notice", commercial_safe: false, sample_locked: true,
                              residual_rms_db: -160)
        XCTAssertTrue(hybrid.source!.isResearchWeights)
        let hybridSplit = Split(hybrid, audioHash: nil)
        XCTAssertEqual(hybridSplit?.backing, ["drums-demo.wav", "bass-demo.wav", "other-demo.wav"])
        XCTAssertEqual(hybridSplit?.licenseTier, .datasetNotice)

        var mit = hybrid
        mit.source?.license_tier = "cleared"
        mit.source?.weights_license = "MIT"
        mit.source?.commercial_safe = true
        XCTAssertEqual(Split(mit, audioHash: nil)?.licenseTier, .cleared)

        for license in [nil, "", "  "] as [String?] {
            var kim = split
            kim.source?.weights_license = license
            let kimSplit = Split(kim, audioHash: nil)
            XCTAssertEqual(kimSplit?.instrumental, "instrumental-demo.wav", "Kim, licence \(license ?? "nil")")
            XCTAssertEqual(kimSplit?.licenseTier, .datasetNotice)
            var file = kim
            file.source?.model = "htdemucs"
            XCTAssertNil(Split(file, audioHash: nil), "Demucs with no licence")
            file.source?.model = nil
            XCTAssertNil(Split(file, audioHash: nil), "no model, no licence")
        }
    }

    func testGateAcceptsVerifiedLosslessExternalAndBeatStems() {
        typealias Split = SongVocalRetake.Split
        var ext = split
        ext.generation = "ab12cd"
        ext.audio_sha256 = "hash-song"
        ext.parts = [
            StemPart(part: "vocals", name: "보컬", file: "stems/vocals-ab12cd.wav", fix: true, pitch_ok: true),
            StemPart(part: "instrumental", name: "반주", file: "stems/instrumental-ab12cd.wav", fix: true, pitch_ok: true),
        ]
        ext.source = .init(provider: "external", mode: "vocals", license_tier: "cleared", commercial_safe: true,
                           tool: "Logic Pro", sample_locked: true, remainder_folded: false, residual_rms_db: -140.0)
        let clearedSplit = Split(ext, audioHash: "hash-song")
        XCTAssertEqual(clearedSplit?.licenseTier, .cleared)
        XCTAssertEqual(clearedSplit?.generation, "ab12cd")

        // Unverified external sample-locked lossless WAV also unlocks retake if hash & residual verify
        ext.source?.license_tier = "unverified"
        ext.source?.commercial_safe = false
        XCTAssertEqual(Split(ext, audioHash: "hash-song")?.licenseTier, .unverified)

        // Mismatched hash, missing residual, clip_id (generative), or author_restricted are rejected
        XCTAssertNil(Split(ext, audioHash: "wrong-hash"))
        var noRes = ext; noRes.source?.residual_rms_db = nil
        XCTAssertNil(Split(noRes, audioHash: "hash-song"))
        var clip = ext; clip.source?.clip_id = "suno-1"
        XCTAssertNil(Split(clip, audioHash: "hash-song"))
        var restricted = ext; restricted.source?.license_tier = "author_restricted"
        XCTAssertNil(Split(restricted, audioHash: "hash-song"))
        var badRes = ext; badRes.source?.residual_rms_db = -80.0
        XCTAssertNil(Split(badRes, audioHash: "hash-song"))

        // aftertake-beat sample-locked stems qualify
        var beat = ext
        beat.source = .init(provider: "aftertake-beat", sample_locked: true, residual_rms_db: -150.0)
        XCTAssertEqual(Split(beat, audioHash: "hash-song")?.licenseTier, .cleared)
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
        XCTAssertEqual(Split(file, audioHash: nil)?.vocals, "vocals-demo.wav")
        file = onnx
        file.source?.provider = "local-cuda"
        XCTAssertNil(Split(file, audioHash: nil))
        file = onnx
        file.audio_sha256 = "old"
        XCTAssertNil(Split(file, audioHash: "current"))
    }

    /// A split into more parts: everything but the vocals plays under the new voice, silent parts included (the
    /// parts add up to the original only all together); a sounding part that does not line up closes the gate.
    func testMultiStemSplitSumsEveryOtherPartUnderTheNewVoice() throws {
        typealias Split = SongVocalRetake.Split
        let four = StemsFile(parts: [
            StemPart(part: "vocals", name: "Lead", file: "stems/vocals-demo.wav", fix: true, pitch_ok: true),
            StemPart(part: "drums", name: "Drums", file: "stems/drums-demo.wav", fix: true, pitch_ok: true),
            StemPart(part: "bass", name: "Bass", file: "stems/bass-demo.wav", fix: true, pitch_ok: true),
            StemPart(part: "other", name: "Other", file: "stems/other-demo.wav", silent: true, fix: false, pitch_ok: false)
        ], source: .init(provider: "local-onnx", mode: "4stems", model: "a-future-mit-model",
                         weights_license: "MIT", commercial_safe: true,
                         sample_locked: true, residual_rms_db: -140))
        let gate = try XCTUnwrap(Split(four, audioHash: nil))
        XCTAssertEqual(gate.backing, ["drums-demo.wav", "bass-demo.wav", "other-demo.wav"])
        XCTAssertNil(gate.instrumental)
        var loose = four
        loose.parts[1].pitch_ok = false                                       // sounding, not lined up
        XCTAssertNil(Split(loose, audioHash: nil))
        loose = four
        loose.source?.weights_license = "Research / MUSDB18 (#327)"
        XCTAssertNil(Split(loose, audioHash: nil))
        loose = four
        loose.parts = [four.parts[0]]                                         // nothing to play under it
        XCTAssertNil(Split(loose, audioHash: nil))

        let session = try song(stems: four, wavs: [("stems/vocals-demo.wav", 0.25, 0.25),
                                                    ("stems/drums-demo.wav", 0.0625, -0.0625),
                                                    ("stems/bass-demo.wav", 0.03125, -0.03125),
                                                    ("stems/other-demo.wav", 0.03125, -0.03125)])
        XCTAssertEqual(session.backing.data[0], 0.125, accuracy: 1e-6)        // 0.0625 + 0.03125 + 0.03125
        XCTAssertEqual(session.backing.data[1], -0.125, accuracy: 1e-6)
        let clip = session.emptyClip
        var sung = clip
        sung.takes = try session.inject([Float](repeating: 0.0625, count: session.window.frames.count), passes: 1, latencyMS: 0)
        sung.active_take_id = sung.takes?.first?.id
        let mix = try session.render(sung)
        XCTAssertEqual(mix.data[0], 0.375, accuracy: 1e-6)                    // the original before the marker
        XCTAssertEqual(mix.data[2 * 110_000], 0.125 + 0.0625, accuracy: 1e-6)  // backing + new voice inside
    }

    /// The old vocal's tail at the marker's start fades over 경계 페이드 (80 ms unless chosen); the new voice still
    /// comes in over 10 ms, and the old vocal comes back over 10 ms at the end.
    func testTailFadeIsSeparateFromTheNewVoicesFadeIn() throws {
        typealias Splice = SongVocalRetake.Splice
        XCTAssertEqual(Splice().tailFadeMS, 80)
        XCTAssertEqual(Splice.tailFadeChoices, [10, 80, 150])
        XCTAssertEqual(Splice(tailFadeMS: 80).tailFrames(target: 24_000), 3840)
        XCTAssertEqual(Splice(tailFadeMS: 1000).tailFrames(target: 24_000), 7200)     // at most 150 ms
        XCTAssertEqual(Splice(tailFadeMS: 1).tailFrames(target: 24_000), 480)         // at least 10 ms
        XCTAssertEqual(Splice(tailFadeMS: .nan).tailFrames(target: 24_000), 3840)
        XCTAssertEqual(Splice(tailFadeMS: 150).tailFrames(target: 1000), 999)        // never past the marker

        let session = try song()
        var clip = session.emptyClip
        clip.takes = try session.inject([Float](repeating: 0.0625, count: session.window.frames.count), passes: 1, latencyMS: 0)
        clip.active_take_id = clip.takes?.first?.id
        let short = try session.render(clip, splice: Splice(tailFadeMS: 10))
        XCTAssertEqual(short.data[2 * 96_240], 0.28125, accuracy: 1e-5)               // as before: both over 10 ms
        let long = try session.render(clip)
        let old = 1 - Float(0.5 - 0.5 * cos(240 * Double.pi / 3840))
        XCTAssertEqual(long.data[2 * 96_240], 0.125 + old * 0.25 + 0.5 * 0.0625, accuracy: 1e-5)
        XCTAssertEqual(long.data[2 * 96_480], 0.125 + (1 - Float(0.5 - 0.5 * cos(480 * Double.pi / 3840))) * 0.25 + 0.0625,
                       accuracy: 1e-5)                                                 // new voice in, old still fading
        XCTAssertEqual(long.data[2 * 99_840], 0.125 + 0.0625, accuracy: 1e-6)          // 80 ms on: only the new voice
        for i in [119_700, 119_999, 120_000, 120_500] {                                 // the end: 10 ms, as before
            XCTAssertEqual(long.data[2 * i], short.data[2 * i], accuracy: 1e-7)
        }
        for seam in [96_000, 99_840, 120_000] {
            let jumps = (seam - 500...seam + 500).map { i in abs(long.data[2 * i] - long.data[2 * i - 2]) }
            XCTAssertLessThan(jumps.max() ?? 1, 0.001)
        }
    }

    /// 공간감 맞추기: at 0 the dry splice, sample for sample; above it, a fixed room on the new voice only (nothing
    /// before the marker changes, the two sides differ, the same take renders the same).
    func testRoomBlendIsOffAtZeroAndADeterministicStereoRoomAboveIt() throws {
        typealias Splice = SongVocalRetake.Splice
        for taps in SongVocalRetake.room {
            XCTAssertFalse(taps.contains { $0.0 <= 0 })                              // no direct tap
            XCTAssertEqual(taps.reduce(Float(0)) { $0 + $1.1 * $1.1 }, 1, accuracy: 1e-5)
            XCTAssertLessThanOrEqual(taps.map { $0.0 }.max() ?? 0, Int(0.061 * BeatMixer.sampleRate))
        }
        XCTAssertNotEqual(SongVocalRetake.room[0].map { $0.0 }, SongVocalRetake.room[1].map { $0.0 })
        XCTAssertEqual(Splice(roomBlend: 2).blend, 0.4)
        XCTAssertEqual(Splice(roomBlend: -1).blend, 0)

        let session = try song()
        var clip = session.emptyClip
        var voice = [Float](repeating: 0, count: session.window.frames.count)
        for i in voice.indices { voice[i] = 0.05 * Float(sin(Double(i) * 0.05)) }
        clip.takes = try session.inject(voice, passes: 1, latencyMS: 0)
        clip.active_take_id = clip.takes?.first?.id
        let dry = try session.render(clip, splice: Splice(roomBlend: 0))
        let plain = try session.render(clip)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: dry.data, count: dry.frames * 2)),
                       Array(UnsafeBufferPointer(start: plain.data, count: plain.frames * 2)))
        let room = try session.render(clip, splice: Splice(roomBlend: 0.3))
        let again = try session.render(clip, splice: Splice(roomBlend: 0.3))
        XCTAssertEqual(Array(UnsafeBufferPointer(start: room.data, count: room.frames * 2)),
                       Array(UnsafeBufferPointer(start: again.data, count: again.frames * 2)))
        let first = (0..<room.frames * 2).first { room.data[$0] != dry.data[$0] } ?? .max
        XCTAssertGreaterThanOrEqual(first / 2, session.window.target.lowerBound + 300)   // the earliest reflection, 7 ms in
        let inside = 108_000
        XCTAssertNotEqual(room.data[2 * inside] - dry.data[2 * inside], room.data[2 * inside + 1] - dry.data[2 * inside + 1])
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
        let tenMS = SongVocalRetake.Splice(tailFadeMS: 10)                    // the old vocal out over 10 ms too
        let earlier = try session.render(nudged, splice: tenMS)
        XCTAssertEqual(earlier.data[2 * (99_000 - 48)], 0.625, accuracy: 1e-6)
        clip.comp = clip.swiping(takes[1], fileStart: 2.41, fileEnd: 2.21)
        let part = try XCTUnwrap(clip.comp?.first)
        XCTAssertEqual(part.start_s, 2.2, accuracy: 1e-8)
        XCTAssertEqual(part.end_s, 2.4, accuracy: 1e-8)
        XCTAssertEqual(part.take_id, takes[1].id)
        let mix = try session.render(clip, splice: tenMS)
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
        let louder = try session.render(clip, splice: tenMS)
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
