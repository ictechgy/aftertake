import AVFoundation
import Darwin
import XCTest
@testable import AfterTake

final class BeatRecordingCompTests: XCTestCase {
    private let rate = 48_000.0
    private let loader = BeatAudioClipLoader()

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func wav(_ signal: [Float], named name: String, in root: URL, rate: Int = 48_000) throws -> String {
        let folder = root.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try WAV.write24(folder.appendingPathComponent(name), interleaved: signal, channels: 1, sampleRate: rate)
        return "recordings/" + name
    }

    private func emptyBeat() -> BeatDocument {
        var beat = BeatDocument.template(.empty, seed: 7)
        beat.tempo = 200
        beat.sections = [BeatSection(id: "one", name: "One", bars: 1,
                                     pattern: DrumPattern(bars: 1, hits: [:]), chords: [nil], mute: ["keys", "bass"])]
        beat.room = nil
        beat.humanize = false
        return beat
    }

    private func render(_ mixer: BeatMixer, _ count: Int) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 0, count: count)
        var right = left
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in mixer.render(count, l.baseAddress!, r.baseAddress!) }
        }
        return (left, right)
    }

    private func maximumStep(_ samples: [Float]) -> Float {
        zip(samples, samples.dropFirst()).reduce(0) { max($0, abs($1.0 - $1.1)) }
    }

    func testSyntheticRingWrapWAVAndLatencyAreFrameAccurate() throws {
        let root = try fixture()
        let level: Float = 0.36
        let latency = BeatRecorder.latencyMS(input: 0.009, output: 0.011, adjustment: -2)
        XCTAssertEqual(latency, 23, accuracy: 1e-10)
        let shift = BeatAudioClipLoader.frames(latency / 1000)
        let trim = 32
        let at = 439
        let pass = 2048
        let recorder = try BeatRecorder(root: root,
                                        selections: [.init(id: "mic", channel: 0, records: true, monitors: false)],
                                        rate: rate, passFrames: pass, passes: 1, latencyMS: latency,
                                        ringCapacity: 256, automaticDrain: false)
        var input = [Float](repeating: 0, count: pass + shift)
        input[shift + trim + at] = level
        for i in stride(from: 0, to: input.count, by: 113) {
            recorder.inject(interleaved: Array(input[i..<min(i + 113, input.count)]))
        }
        XCTAssertTrue(recorder.full)
        XCTAssertFalse(recorder.overrun)
        let result = try recorder.finish()
        let take = try XCTUnwrap(result.takes["mic"]?.only)
        XCTAssertEqual(result.longestPassFrames, pass)
        XCTAssertEqual(take.duration_s, Double(input.count) / rate)
        XCTAssertEqual(take.latency_comp_ms, latency)
        XCTAssertTrue(take.file.hasPrefix("recordings/rec-"))
        let recorded = try AVAudioFile(forReading: root.appendingPathComponent(take.file))
        XCTAssertEqual(recorded.fileFormat.sampleRate, rate)
        XCTAssertEqual(recorded.fileFormat.channelCount, 1)
        XCTAssertEqual(recorded.length, AVAudioFramePosition(input.count))
        let clip = AudioClip(id: "a", track_id: "mic", start_bar: 0, length_bars: Double(pass) / rate,
                             offset_s: Double(trim) / rate, takes: [take], active_take_id: take.id)
        let prepared = try XCTUnwrap(loader.flatten(clip, secondsPerBar: 1, in: root))
        XCTAssertEqual(prepared.frames, pass - trim)
        XCTAssertEqual(prepared.channels, 1)
        XCTAssertEqual(prepared.data[at], level, accuracy: 2e-7)
        XCTAssertEqual(prepared.data[at - 1], 0)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("recordings").path)
        XCTAssertEqual(names, [URL(fileURLWithPath: take.file).lastPathComponent])
    }

    func testLoopPassesKeepTheirOwnFilesAndCompensationTailForEachArmedTrack() throws {
        let root = try fixture()
        let rate = 24_000.0, pass = 24_000, overlap = 240
        let recorder = try BeatRecorder(root: root,
                                        selections: [.init(id: "one", channel: 0, records: true, monitors: false),
                                                     .init(id: "two", channel: 1, records: true, monitors: false)],
                                        rate: rate, passFrames: pass, passes: 3, latencyMS: 5,
                                        ringCapacity: 256, automaticDrain: false)
        let nativePass = pass / 2
        let total = 2 * nativePass + 6600
        for start in stride(from: 0, to: total, by: 193) {
            recorder.inject(interleaved: (start..<min(start + 193, total)).flatMap { frame -> [Float] in
                let level = Float(frame / nativePass + 1) * 0.1
                return [level, -level]
            }, channels: 2)
        }
        let result = try recorder.finish()
        let first = try XCTUnwrap(result.takes["one"])
        let second = try XCTUnwrap(result.takes["two"])
        XCTAssertEqual(first.count, 3)
        XCTAssertEqual(second.count, 3)
        XCTAssertEqual(Set((first + second).map(\.file)).count, 6)
        let take0 = try loader.load(first[0].file, in: root).voice
        let take1 = try loader.load(first[1].file, in: root).voice
        let take2 = try loader.load(first[2].file, in: root).voice
        XCTAssertEqual(take0.frames, pass + overlap)
        XCTAssertEqual(take1.frames, pass + overlap)
        XCTAssertEqual(take0.data[1000], 0.1, accuracy: 2e-5)
        XCTAssertEqual(take0.data[pass + overlap - 1], 0.2, accuracy: 1e-4)
        XCTAssertEqual(take1.data[1000], 0.2, accuracy: 2e-5)
        XCTAssertEqual(take2.data[1000], 0.3, accuracy: 2e-5)
        XCTAssertEqual(try loader.load(second[1].file, in: root).voice.data[1000], -0.2, accuracy: 2e-5)
        XCTAssertEqual(result.longestPassFrames, pass)
    }

    func testRingOverrunLeavesNoPartialTake() throws {
        let root = try fixture()
        let recorder = try BeatRecorder(root: root,
                                        selections: [.init(id: "mic", channel: 0, records: true, monitors: false)],
                                        rate: rate, passFrames: 180, passes: 2, latencyMS: 0,
                                        ringCapacity: 128, automaticDrain: false)
        recorder.inject(interleaved: Array(repeating: 0.25, count: 100))
        recorder.inject(interleaved: Array(repeating: 0.25, count: 140))
        XCTAssertTrue(recorder.overrun)
        XCTAssertThrowsError(try recorder.finish())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("recordings").path), [])
    }

    func testOverrunKeepsFourCompletedLoopPasses() throws {
        let root = try fixture()
        let pass = 1024
        let recorder = try BeatRecorder(root: root, selections: [.init(id: "mic", channel: 0, records: true, monitors: false)],
                                        rate: rate, passFrames: pass, passes: 8, latencyMS: 2,
                                        ringCapacity: 256, automaticDrain: false)
        for loop in 0..<4 {
            for _ in 0..<4 {
                recorder.inject(interleaved: Array(repeating: Float(loop + 1) / 10, count: 256))
            }
        }
        // A short, valid prefix of the next pass seals the previous pass's latency tail.
        recorder.inject(interleaved: Array(repeating: 0.5, count: 101))
        recorder.inject(interleaved: Array(repeating: 0.5, count: 257))
        recorder.inject(interleaved: Array(repeating: 0.9, count: 256))
        XCTAssertEqual(recorder.recordedFrames, 4 * pass + 101)
        let result = try recorder.finish()
        guard case .overrun? = result.fault as? BeatAudioError else { return XCTFail("Expected an overrun") }
        let takes = try XCTUnwrap(result.takes["mic"])
        XCTAssertEqual(takes.count, 4)
        XCTAssertEqual(result.longestPassFrames, pass)
        for (i, take) in takes.enumerated() {
            let voice = try loader.load(take.file, in: root).voice
            XCTAssertEqual(voice.frames, pass + 96)
            XCTAssertEqual(voice.data[128], Float(i + 1) / 10, accuracy: 2e-7)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("recordings").path)
        XCTAssertEqual(Set(names), Set(takes.map { URL(fileURLWithPath: $0.file).lastPathComponent }))
    }

    func testWriteFailureKeepsPreviouslyPublishedPasses() throws {
        guard geteuid() != 0 else { throw XCTSkip("This test needs directory permissions to deny the write") }
        let root = try fixture()
        let pass = 2048
        let recorder = try BeatRecorder(root: root, selections: [.init(id: "mic", channel: 0, records: true, monitors: false)],
                                        rate: rate, passFrames: pass, passes: 4, latencyMS: 0, automaticDrain: false)
        recorder.inject(interleaved: Array(repeating: 0.2, count: 2 * pass))
        let recordings = root.appendingPathComponent("recordings")
        let saved = try FileManager.default.contentsOfDirectory(atPath: recordings.path)
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(chmod(recordings.path, 0o500), 0)
        defer { chmod(recordings.path, 0o700) }
        recorder.inject(interleaved: Array(repeating: 0.1, count: pass))
        XCTAssertTrue(recorder.hasFault)
        XCTAssertFalse(recorder.overrun)
        let result = try recorder.finish()
        XCTAssertNotNil(result.fault)
        XCTAssertEqual(result.takes["mic"]?.count, 2)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: recordings.path)), Set(saved))
    }

    func testStopDropsMicroPassAndKeepsPreviousPassWithItsAvailableLatencyTail() throws {
        let root = try fixture()
        let pass = 24_000
        let recorder = try BeatRecorder(root: root, selections: [.init(id: "mic", channel: 0, records: true, monitors: false)],
                                        rate: rate, passFrames: pass, passes: 4, latencyMS: 5, automaticDrain: false)
        recorder.inject(interleaved: Array(repeating: 0.1, count: pass + 5))
        let result = try recorder.finish()
        XCTAssertNil(result.fault)
        let take = try XCTUnwrap(result.takes["mic"]?.only)
        XCTAssertEqual(take.duration_s, Double(pass + 5) / rate)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("recordings").path).count, 1)
    }

    func testRecorderKeepsHighFrequencyEnergyAndRejectsResamplingImages() throws {
        let root = try fixture()
        for (nativeRate, tone, image) in [(44_100, 15_000.0, 18_900.0), (24_000, 8_000.0, 16_000.0)] {
            let recorder = try BeatRecorder(root: root,
                selections: [.init(id: "mic", channel: 0, records: true, monitors: false)],
                rate: Double(nativeRate), passFrames: Int(rate), passes: 1, latencyMS: 0,
                ringCapacity: 1024, automaticDrain: false)
            let radians = 2 * Double.pi * tone / Double(nativeRate)
            for start in stride(from: 0, to: nativeRate, by: 257) {
                let block = (start..<min(start + 257, nativeRate)).map { i -> Float in
                    if i < nativeRate / 5 { return i == nativeRate / 10 ? 0.9 : 0 }
                    return Float(0.5 * sin(Double(i) * radians))
                }
                recorder.inject(interleaved: block)
            }
            let take = try XCTUnwrap(try recorder.finish().takes["mic"]?.only)
            let voice = try loader.load(take.file, in: root).voice
            XCTAssertEqual(voice.frames, Int(rate))
            let pulse = (0..<8000).max { abs(voice.data[$0]) < abs(voice.data[$1]) }
            XCTAssertEqual(pulse, 4800)
            func magnitude(_ frequency: Double) -> Double {
                let frames = 12_000..<24_000
                var real = 0.0, imag = 0.0
                for i in frames {
                    let phase = Double(i) * 2 * .pi * frequency / rate
                    real += Double(voice.data[i]) * cos(phase)
                    imag += Double(voice.data[i]) * sin(phase)
                }
                return 2 * hypot(real, imag) / Double(frames.count)
            }
            let fundamental = magnitude(tone)
            XCTAssertEqual(fundamental, 0.5, accuracy: 0.015, "\(nativeRate) Hz input")
            XCTAssertLessThan(magnitude(image), fundamental * 0.0032, "\(nativeRate) Hz mirror image")
        }
    }

    func testTwelveThreeMinuteStereoStemsMappedSeekWrapAndOfflineMix() throws {
        let root = try fixture()
        defer { BeatAudioClipLoader.shared.prune(in: root, keeping: []) }
        let recordings = root.appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: false)
        let frames = 180 * Int(rate)
        let header = WAV.headerFloat32(frames: frames, channels: 2, sampleRate: Int(rate))
        let markers = [1024, frames / 2 + 1024, frames - 1024]
        var doc = emptyBeat()
        doc.audio_tracks = (0..<12).map { AudioTrack(id: "stem-\($0)", name: "Stereo \($0)") }
        doc.audio_clips = try doc.effectiveAudioTracks.enumerated().map { i, track in
            let name = track.id + ".wav"
            let url = recordings.appendingPathComponent(name)
            try header.write(to: url)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.truncate(atOffset: UInt64(header.count + frames * 8))
            for marker in markers {
                try file.seek(toOffset: UInt64(header.count + (marker + i) * 8))
                try file.write(contentsOf: [Float(0.25), -0.125].withUnsafeBytes { Data($0) })
            }
            return AudioClip(id: track.id, track_id: track.id, start_bar: 0,
                             length_bars: 180 * doc.tempo / 240, file: "recordings/" + name)
        }
        let snap = BeatScheduler(projectRoot: root).build(doc)
        try snap.validateAudioForExport()
        XCTAssertTrue(snap.warnings.isEmpty, "\(snap.warnings)")
        XCTAssertEqual(snap.renderPlan.audio.count, 12)
        XCTAssertEqual(snap.totalFrames, frames)
        XCTAssertTrue(snap.renderPlan.audio.allSatisfy { $0.voice.frames == frames && $0.voice.channels == 2 })
        let cached = try XCTUnwrap(BeatAudioClipLoader.shared.flattened(doc.effectiveAudioClips[0],
                                                                         secondsPerBar: 240 / doc.tempo, in: root))
        XCTAssertEqual(cached.residentBytes, 0)
        XCTAssertTrue(cached.voice.isMapped)
        let mixer = BeatMixer()
        mixer.install(snap)
        mixer.play()
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 4096), r = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
        defer { l.deallocate(); r.deallocate() }
        func checkAll(_ offset: Int) {
            for i in 0..<12 {
                XCTAssertEqual(l[offset + i], 0.25 * BeatScheduler.masterGain, accuracy: 1e-6)
                XCTAssertEqual(r[offset + i], -0.125 * BeatScheduler.masterGain, accuracy: 1e-6)
            }
        }
        mixer.render(2048, l, r)
        checkAll(1024 + Limiter.lookahead)
        mixer.seek(frames - 2048)
        mixer.setLoop((frames - 2048)..<frames)
        XCTAssertEqual(try mallocCalls { mixer.render(4096, l, r) }, 0)
        XCTAssertTrue(mixer.playbackState().wrapped)
        checkAll(1024 + Limiter.lookahead)
        checkAll(3072 + Limiter.lookahead)

        let mix = BeatMixer.renderAll(snap)
        let stems = BeatMixer.renderStems(snap, rows: snap.renderPlan.audio.map(\.row))
        XCTAssertEqual(stems.count, 12)
        for (i, stem) in stems.enumerated() {
            XCTAssertEqual(stem.count, frames * 2)
            for marker in markers {
                let j = (marker + i) * 2
                XCTAssertEqual(stem[j], 0.25 * BeatScheduler.masterGain, accuracy: 1e-6)
                XCTAssertEqual(stem[j + 1], -0.125 * BeatScheduler.masterGain, accuracy: 1e-6)
                XCTAssertEqual(mix[j], stem[j])
                XCTAssertEqual(mix[j + 1], stem[j + 1])
                XCTAssertEqual(stem[2 * (marker + (i + 1) % 12)], 0)
            }
        }

        // Fill the remaining lanes, past 1 GiB of stereo PCM. The first twelve stay mapped.
        for i in 12..<16 {
            let name = "stem-\(i)"
            try FileManager.default.copyItem(at: recordings.appendingPathComponent("stem-0.wav"),
                                             to: recordings.appendingPathComponent(name + ".wav"))
            doc.audio_tracks?.append(AudioTrack(id: name, name: name))
            doc.audio_clips?.append(AudioClip(id: name, track_id: name, start_bar: 0,
                                              length_bars: 180 * doc.tempo / 240, file: "recordings/\(name).wav"))
        }
        let full = BeatScheduler(projectRoot: root).build(doc)
        XCTAssertTrue(full.warnings.isEmpty)
        XCTAssertEqual(full.renderPlan.audio.count, 16)
        XCTAssertEqual(full.renderPlan.audio.first?.voice.data, snap.renderPlan.audio.first?.voice.data)
        try full.validateAudioForExport()
        mixer.install(full)
        mixer.setLoop(nil)
        mixer.seek(frames / 2)
        XCTAssertEqual(try mallocCalls { mixer.render(2048, l, r) }, 0)
        XCTAssertGreaterThan(l[1024 + Limiter.lookahead], 0.25 * BeatScheduler.masterGain)
    }

    func testClipMappingIsPrivateAndRejectsSymlinkedCache() throws {
        let root = try fixture(), other = try fixture()
        let cache = root.appendingPathComponent("cache")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: cache, withDestinationURL: other)
        XCTAssertThrowsError(try BeatAudioFiles.clipBacking(in: root))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: other.path).isEmpty)
        try fm.removeItem(at: cache)
        try fm.createDirectory(at: cache, withIntermediateDirectories: false)
        let clips = cache.appendingPathComponent("clips")
        try fm.createSymbolicLink(at: clips, withDestinationURL: other)
        XCTAssertThrowsError(try BeatAudioFiles.clipBacking(in: root))
        try fm.removeItem(at: clips)
        let backing = try BeatAudioFiles.clipBacking(in: root)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: clips.path).isEmpty)
        try backing.writer.write(contentsOf: [Float(0.1), -0.2].withUnsafeBytes { Data($0) })
        try backing.writer.close()
        XCTAssertThrowsError(try VoiceBuffer(mapping: backing.reader, frames: 2, channels: 2))
        let mapped = try VoiceBuffer(mapping: backing.reader, frames: 1, channels: 2)
        try fm.removeItem(at: cache)
        XCTAssertEqual(mapped.data[0], 0.1)
        XCTAssertEqual(mapped.data[1], -0.2)
    }

    func testFourFullLengthTracksPlusFourTakeCompStayMonoAndFitTheAudioBudget() throws {
        let root = try fixture()
        let recordings = root.appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: false)
        let seconds = 185.0
        let frames = Int(seconds * rate)
        let markerFrames = [20, 65, 110, 155].map { $0 * Int(rate) }
        let header = WAV.headerFloat32(frames: frames, channels: 1, sampleRate: Int(rate))
        let takes = try markerFrames.enumerated().map { i, frame in
            let name = "take-\(i).wav"
            let url = recordings.appendingPathComponent(name)
            try header.write(to: url)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.truncate(atOffset: UInt64(header.count + frames * 4))
            try file.seek(toOffset: UInt64(header.count + frame * 4))
            let marker = Float(i + 1) / 10
            try file.write(contentsOf: withUnsafeBytes(of: marker) { Data($0) })
            return AudioTake(id: "take-\(i)", file: "recordings/" + name, duration_s: seconds)
        }
        var doc = emptyBeat()
        doc.audio_tracks = (0...4).map { AudioTrack(id: "voice-\($0)", name: "Voice \($0)") }
        let bars = seconds / (240 / doc.tempo)
        let comp = takes.enumerated().map { i, take in
            CompSegment(id: take.id, take_id: take.id, start_s: Double(i) * seconds / 4, end_s: Double(i + 1) * seconds / 4)
        }
        doc.audio_clips = takes.enumerated().map { i, take in
            AudioClip(id: take.id, track_id: "voice-\(i)", start_bar: 0, length_bars: bars, takes: [take])
        } + [AudioClip(id: "four-take-comp", track_id: "voice-4", start_bar: 0, length_bars: bars, takes: takes, comp: comp)]
        let snapshot = BeatScheduler(projectRoot: root).build(doc)
        try snapshot.validateAudioForExport()
        XCTAssertEqual(snapshot.warnings, [])
        XCTAssertEqual(snapshot.renderPlan.audio.count, 5)
        XCTAssertTrue(snapshot.renderPlan.audio.allSatisfy { $0.voice.channels == 1 && $0.voice.frames == frames })
        let voice = try XCTUnwrap(snapshot.renderPlan.audio.last?.voice)
        for (i, frame) in markerFrames.enumerated() {
            XCTAssertEqual(voice.data[frame], Float(i + 1) / 10, accuracy: 1e-6)
        }
    }

    func testDrumAndMixerEditsReuseFlattenedBufferAndPeaksUntilSourceChanges() throws {
        let root = try fixture()
        var doc = emptyBeat()
        doc.audio_tracks = [AudioTrack(id: "voice", name: "Voice")]
        let path = try wav(Array(repeating: 0.3, count: 2400), named: "mic.wav", in: root)
        doc.audio_clips = [AudioClip(id: "clip", track_id: "voice", start_bar: 0, length_bars: 1, file: path)]
        let scheduler = BeatScheduler(projectRoot: root)
        let before = scheduler.build(doc)
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 2, vel: 0.6)]]
        doc.audio_tracks?[0].gain_db = -3
        let after = scheduler.build(doc)
        let original = try XCTUnwrap(before.renderPlan.audio.first?.voice)
        let reused = try XCTUnwrap(after.renderPlan.audio.first?.voice)
        XCTAssertEqual(original.data, reused.data)
        let firstPeaks = try XCTUnwrap(before.clipPeaks["clip"])
        let reusedPeaks = try XCTUnwrap(after.clipPeaks["clip"])
        firstPeaks.mins.withUnsafeBufferPointer { a in
            reusedPeaks.mins.withUnsafeBufferPointer { b in XCTAssertEqual(a.baseAddress, b.baseAddress) }
        }
        XCTAssertEqual(firstPeaks.frames, 2400)
        _ = try wav(Array(repeating: 0.15, count: 2400), named: "mic.wav", in: root)
        let changed = scheduler.build(doc)
        let updated = try XCTUnwrap(changed.renderPlan.audio.first?.voice)
        XCTAssertNotEqual(updated.data, original.data)
        XCTAssertEqual(updated.data[1000], 0.15, accuracy: 2e-7)
    }

    @MainActor
    func testMissingAudibleClipBlocksWAVStemsAndBounceBeforeWriting() throws {
        let root = try fixture()
        var doc = emptyBeat()
        doc.audio_tracks = [AudioTrack(id: "voice", name: "Voice")]
        doc.audio_clips = [AudioClip(id: "clip", track_id: "voice", name: "Missing vocal", start_bar: 0, length_bars: 1,
                                    file: "recordings/missing.wav")]
        XCTAssertTrue(ProjectFiles(root: root).write(doc, "beat.json"))
        let snap = BeatScheduler(projectRoot: root).build(doc)
        XCTAssertThrowsError(try BeatSongBridge.createSong(from: doc, beatRoot: root, title: "Test", snapshot: snap) { _, _ in
            XCTFail("MIDI ran with missing audio")
        }) { error in
            XCTAssertEqual((error as? BeatAudioExportError)?.clips, ["Missing vocal"])
        }
        let model = BeatModel(root: root, title: "Test")
        model.player.headless = true
        defer { model.close() }
        func waitForExport(_ running: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while running(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertFalse(running())
            XCTAssertEqual(model.status, BeatAudioExportError(clips: ["Missing vocal"]).localizedDescription)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("bases").path))
        }
        model.exportBase()
        waitForExport { model.exporting }
        model.exportStems()
        waitForExport { model.exportingStems }
        doc.audio_tracks?[0].muted = true
        XCTAssertNoThrow(try BeatScheduler(projectRoot: root).build(doc).validateAudioForExport())
    }

    func testCompCrossfadeTrimGainAndBakedMerge() throws {
        let root = try fixture()
        let a = try wav(Array(repeating: 0.4, count: 48_000), named: "a.wav", in: root)
        let b = try wav(Array(repeating: -0.2, count: 48_000), named: "b.wav", in: root)
        let clip = AudioClip(id: "comp", track_id: "voice", start_bar: 0, length_bars: 0.65, offset_s: 0.1,
            gain_db: -6.0205999, fade_in_ms: 10, fade_out_ms: 20,
            takes: [AudioTake(id: "a", file: a, duration_s: 1, gain_db: -6.0205999), AudioTake(id: "b", file: b, duration_s: 1)],
            active_take_id: "a",
            comp: [CompSegment(id: "1", take_id: "a", start_s: 0, end_s: 0.4, fade_ms: 20),
                   CompSegment(id: "2", take_id: "b", start_s: 0.4, end_s: 0.8, fade_ms: 20)])
        let pcm = try XCTUnwrap(loader.flatten(clip, secondsPerBar: 1, in: root))
        let splice = BeatAudioClipLoader.frames(0.4 - 0.1)
        XCTAssertEqual(pcm.frames, 31_200)
        XCTAssertEqual(pcm.channels, 1)
        XCTAssertEqual(pcm.data[0], 0)
        XCTAssertEqual(pcm.data[pcm.frames - 1], 0)
        XCTAssertEqual(pcm.data[2000], 0.1, accuracy: 1e-6)
        XCTAssertEqual(pcm.data[splice + 1000], -0.1, accuracy: 1e-6)
        XCTAssertEqual(pcm.data[splice], 0, accuracy: 1e-6)
        var maxJump: Float = 0
        for i in (splice - 600)..<(splice + 600) {
            maxJump = max(maxJump, abs(pcm.data[i] - pcm.data[i - 1]))
        }
        XCTAssertLessThan(maxJump, 0.0003)
        let merged = try BeatAudioFiles.writeComp(pcm, in: root)
        let baked = AudioClip(id: "comp", track_id: "voice", start_bar: 0, length_bars: 0.65,
                              fade_in_ms: 0, fade_out_ms: 0, file: merged)
        let read = try XCTUnwrap(loader.flatten(baked, secondsPerBar: 1, in: root))
        XCTAssertEqual(read.channels, 1)
        let peakError = (0..<pcm.frames).reduce(Float(0)) { max($0, abs(pcm.data[$1] - read.data[$1])) }
        XCTAssertLessThan(peakError, 2e-7)
        let hot = VoiceBuffer(left: [1.75, 0.1], right: [-1.6, -0.1])
        let hotPath = try BeatAudioFiles.writeComp(hot, in: root)
        let restored = try loader.load(hotPath, in: root).voice
        XCTAssertEqual(restored.data[0], 1.75)
        XCTAssertEqual(restored.data[1], -1.6)
    }

    func testRangedReadKeepsResampledSourceInPhaseWithFullRead() throws {
        let root = try fixture()
        let nativeRate = 44_100
        let samples = (0..<nativeRate).map { Float(0.5 * sin(Double($0) * 0.83)) }
        let file = try wav(samples, named: "44k.wav", in: root, rate: nativeRate)
        let full = try loader.load(file, in: root).voice
        let start = 19_001, length = 1329
        let clip = AudioClip(id: "trim", track_id: "voice", start_bar: 0, length_bars: Double(length) / rate,
                             offset_s: Double(start) / rate, fade_in_ms: 0, fade_out_ms: 0, file: file)
        let trimmed = try XCTUnwrap(loader.flatten(clip, secondsPerBar: 1, in: root))
        XCTAssertEqual(trimmed.frames, length)
        let residual = (0..<length).reduce(Float(0)) { max($0, abs(trimmed.data[$1] - full.data[start + $1])) }
        XCTAssertLessThan(residual, 2e-6)
    }

    @MainActor
    func testCompSwipeMapsTakeFileTimeToLatencyAdjustedClipTime() throws {
        let root = try fixture()
        let guide = try wav(Array(repeating: 0, count: 30_000), named: "guide.wav", in: root)
        var captured = [Float](repeating: 0, count: 30_000)
        captured[9600] = 0.5
        let file = try wav(captured, named: "take.wav", in: root)
        let take = AudioTake(id: "take", file: file, duration_s: Double(captured.count) / rate, latency_comp_ms: 50)
        var doc = emptyBeat()
        doc.audio_tracks = [AudioTrack(id: "voice", name: "Voice")]
        let clip = AudioClip(id: "comp", track_id: "voice", start_bar: 0, length_bars: 0.5, file: guide, takes: [take])
        doc.audio_clips = [clip]
        XCTAssertTrue(ProjectFiles(root: root).write(doc, "beat.json"))
        let model = BeatModel(root: root, title: "Comp")
        model.player.headless = true
        defer { model.close() }
        model.swipeComp(clip: clip.id, take: take, fileStart: 0.195, fileEnd: 0.235)
        let edited = try XCTUnwrap(model.doc.audioClip(clip.id))
        let range = try XCTUnwrap(edited.comp?.only)
        XCTAssertEqual(range.start_s, 0.145, accuracy: 1e-10)
        XCTAssertEqual(range.end_s, 0.185, accuracy: 1e-10)
        let flattened = try XCTUnwrap(loader.flatten(edited, secondsPerBar: 240 / doc.tempo, in: root))
        XCTAssertEqual(flattened.data[7200], 0.5, accuracy: 2e-7)
    }

    func testAudioDirectoryLeafAndSlugRejectSymlinksAndTraversal() throws {
        let root = try fixture()
        let outside = try fixture()
        let path = try wav([0.2, 0.4], named: "source.wav", in: outside)
        let recordings = root.appendingPathComponent("recordings")
        let target = outside.appendingPathComponent("recordings")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: root.appendingPathComponent("samples"), withDestinationURL: target)
        XCTAssertThrowsError(try loader.load("samples/source.wav", in: root))
        try fm.createSymbolicLink(at: recordings, withDestinationURL: target)
        XCTAssertThrowsError(try loader.load(path, in: root))
        XCTAssertThrowsError(try BeatAudioFiles.recordings(in: root))
        XCTAssertThrowsError(try BeatAudioClipLoader.importFile(outside.appendingPathComponent(path), into: root))
        try fm.removeItem(at: recordings)
        try fm.createDirectory(at: recordings, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: root.appendingPathComponent(path), withDestinationURL: outside.appendingPathComponent(path))
        for invalid in [path, "../source.wav", "recordings/../source.wav", "samples/a/source.wav", outside.appendingPathComponent(path).path] {
            XCTAssertThrowsError(try loader.load(invalid, in: root), invalid)
        }
        for link in ["", ".", "../song", "a/b", "a\\b", "song..old", "nul\u{0}slug"] {
            var beat = emptyBeat()
            beat.linked_song = link
            XCTAssertNil(beat.sanitized().linked_song, link)
            XCTAssertNil(BeatSongBridge.counterpart(link, of: root, kind: "song"), link)
        }
        let siblingLink = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.copyItem(at: outside.appendingPathComponent(path), to: outside.appendingPathComponent("audio.wav"))
        XCTAssertTrue(ProjectFiles(root: outside).write(
            ProjectMeta(title: "Other", slug: outside.lastPathComponent, audio: "audio.wav", sample_rate: 48_000,
                        channels: 1, duration: 2 / rate, kind: "song"), "project.json"))
        XCTAssertNotNil(BeatSongBridge.counterpart(outside.lastPathComponent, of: root, kind: "song"))
        try fm.createSymbolicLink(at: siblingLink, withDestinationURL: outside)
        defer { try? fm.removeItem(at: siblingLink) }
        XCTAssertNil(BeatSongBridge.counterpart(siblingLink.lastPathComponent, of: root, kind: "song"))
    }

    func testCountInAndMetronomeAreLiveOnlyAndGateInput() throws {
        let mixer = BeatMixer()
        let plan = BeatSnapshot(id: 1, events: [], voices: [], lengthFrames: 8192,
                                stepFrames: 128, sectionStarts: [0, 8192], rowCount: 1, rowIDs: ["audio"])
        mixer.install(plan)
        let root = try fixture()
        let recorder = try BeatRecorder(root: root,
                                        selections: [.init(id: "audio", channel: 0, records: true, monitors: false)],
                                        rate: rate, passFrames: 1000, passes: 1, latencyMS: 0, automaticDrain: false)
        mixer.setCaptureInput(recorder.input)
        mixer.play(countInBars: 1, recording: true)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
        defer { mixer.setCaptureInput(nil); l.deallocate(); r.deallocate() }
        mixer.render(512, l, r)
        XCTAssertTrue(mixer.countingIn)
        XCTAssertFalse(recorder.started)
        XCTAssertEqual(mixer.renderFrame, 0)
        XCTAssertGreaterThan(UnsafeBufferPointer(start: l, count: 512).map(abs).max() ?? 0, 0.2)
        mixer.render(1536, l, r)
        XCTAssertFalse(mixer.countingIn)
        XCTAssertFalse(recorder.started)
        mixer.setMetronome(true)
        mixer.render(1024, l, r)
        XCTAssertTrue(recorder.started)
        XCTAssertEqual(mixer.renderFrame, 1024)
        XCTAssertGreaterThan(UnsafeBufferPointer(start: l, count: 1024).map(abs).max() ?? 0, 0.2)
        XCTAssertEqual(mixer.meterSnapshot()?.master.peakL, 0)
        XCTAssertEqual(mixer.meterSnapshot()?.momentary, -.infinity)
        XCTAssertTrue(BeatMixer.renderAll(plan).allSatisfy { $0 == 0 })
        XCTAssertTrue(try XCTUnwrap(BeatMixer.renderStems(plan, rows: [0]).only).allSatisfy { $0 == 0 })
    }

    func testAudioStartsAndCrossfadesSmoothlyAtSeekLoopWrapAndProposalInstall() throws {
        let root = try fixture()
        let samples = (0..<25_000).map { Float(0.5 * sin(Double($0) * 2 * .pi * 110 / rate)) }
        let first = try wav(samples, named: "a.wav", in: root)
        let second = try wav(samples.map { -$0 }, named: "b.wav", in: root)
        var doc = emptyBeat()
        doc.audio_tracks = [AudioTrack(id: "voice", name: "Voice")]
        doc.audio_clips = [AudioClip(id: "clip", track_id: "voice", start_bar: 0, length_bars: 1, file: first)]
        let scheduler = BeatScheduler(projectRoot: root)
        let snapshot = scheduler.build(doc)
        doc.audio_clips?[0].file = second
        let proposal = scheduler.build(doc)
        let limit = 3 * maximumStep(samples) * BeatScheduler.masterGain
        let mixer = BeatMixer()
        mixer.install(snapshot)
        mixer.seek(6000)
        mixer.play()
        let start = render(mixer, 2000).left
        XCTAssertLessThan(maximumStep(start), limit)
        XCTAssertGreaterThan(start.map(abs).max() ?? 0, 0.25)

        mixer.seek(10_800)
        let sought = render(mixer, 2000).left
        XCTAssertLessThan(maximumStep([start.last!] + sought), limit)
        let firstAfterSeek = sought[Limiter.lookahead]
        XCTAssertEqual(firstAfterSeek, samples[8000] * BeatScheduler.masterGain, accuracy: 1e-5)

        mixer.setLoop(11_100..<12_600)
        let looped = render(mixer, 3500).left
        XCTAssertTrue(mixer.playbackState().wrapped)
        XCTAssertLessThan(maximumStep([sought.last!] + looped), limit)

        mixer.install(proposal, crossfade: true)
        XCTAssertTrue(mixer.reclaim().0.isEmpty)
        let auditioned = render(mixer, 900).left
        XCTAssertLessThan(maximumStep([looped.last!] + auditioned), limit)

        let left = UnsafeMutablePointer<Float>.allocate(capacity: 3000)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 3000)
        defer { left.deallocate(); right.deallocate() }
        XCTAssertEqual(try mallocCalls { mixer.render(3000, left, right) }, 0)
    }

    func testMonitorUsesTrackFaderAndPanAfterMasterMetersAndSmoothsUnderflow() throws {
        let input = BeatCaptureInput(selections: [.init(id: "mic", channel: 0, records: false, monitors: true)],
                                     rate: 24_000, maxInputFrames: 0)
        func receive(_ count: Int) {
            let samples = [Float](repeating: 0.5, count: count)
            samples.withUnsafeBufferPointer { raw in
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(count * 4), mData: UnsafeMutableRawPointer(mutating: raw.baseAddress!)))
                input.state.pointee.receive(1, frames: count, list: &buffers)
            }
        }
        var doc = emptyBeat()
        doc.audio_tracks = [AudioTrack(id: "mic", name: "Mic", gain_db: -12, pan: -1)]
        doc.master = MasterBus(limiter_drive_db: 12)
        let scheduler = BeatScheduler()
        let mixer = BeatMixer()
        mixer.install(scheduler.build(doc))
        mixer.setCaptureInput(input)
        mixer.setInputMonitor(true)
        defer { mixer.setCaptureInput(nil) }
        receive(192)
        XCTAssertTrue(render(mixer, 256).left.allSatisfy { $0 == 0 })
        receive(1536)
        let steady = render(mixer, 2048)
        let level: Float = 0.5 * 0.18 * beatLinearGain(-12) * sqrt(2)
        XCTAssertEqual(try XCTUnwrap(steady.left.last), level, accuracy: 1e-5)
        XCTAssertTrue(steady.right.allSatisfy { $0 == 0 })
        let dry = render(mixer, 2048).left
        XCTAssertLessThan(maximumStep([steady.left.last!] + dry), level * 0.01)
        XCTAssertGreaterThan(try XCTUnwrap(dry.last), 0)
        XCTAssertLessThan(try XCTUnwrap(dry.last), level * 0.5)

        doc.audio_tracks?[0].muted = true
        mixer.install(scheduler.build(doc))
        receive(1728)
        let muted = render(mixer, 2048).left
        XCTAssertEqual(try XCTUnwrap(muted.last), 0)
        let meters = try XCTUnwrap(mixer.meterSnapshot())
        XCTAssertFalse(meters.clipHold)
        XCTAssertEqual(meters.master.peakL, 0)
        XCTAssertEqual(meters.master.peakR, 0)
        XCTAssertEqual(meters.momentary, -.infinity)
        XCTAssertEqual(meters.shortTerm, -.infinity)
    }

    func testAudioStripAutomationFingerprintStemsAndZeroAllocationRender() throws {
        let root = try fixture()
        let synth = (0..<12_000).map { i in Float(0.42 * sin(Double(i) * .pi / 85)) }
        let wavPath = try wav(synth, named: "synth.wav", in: root)
        var doc = emptyBeat()
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.68)]]
        doc.audio_tracks = [AudioTrack(id: "audio", name: "Voice", room_send: 0.11)]
        doc.audio_clips = [AudioClip(id: "clip", track_id: "audio", start_bar: 0, length_bars: 0.24, file: wavPath)]
        doc.room = 0.17
        doc.delay = DelayFX(enabled: true, division: "1/16", feedback: 0.2, mix: 0.13)
        doc.mixer = ["audio": ChannelStrip(eq: ChannelEQ(hp_hz: 80),
                                         comp: ChannelComp(threshold_db: -20, ratio: 4, sidechain_source: "kick"),
                                         delay_send: 0.32)]
        doc.automation = [AutomationLane(id: "p", target: "audio", param: "pan", points: [
            AutomationPoint(id: "a", step: 0, value: -0.75), AutomationPoint(id: "b", step: 4, value: 0.75)])]
        doc = doc.sanitized()
        let snap = BeatScheduler(projectRoot: root).build(doc)
        let row = try XCTUnwrap(snap.rowIDs.firstIndex(of: "audio"))
        XCTAssertEqual(snap.rowIDs.last, "audio")
        XCTAssertEqual(snap.renderPlan.rows[row].comp.sidechainRow, 0)
        XCTAssertFalse(snap.renderPlan.rows[row].automation.pan.isEmpty)
        XCTAssertEqual(snap.renderPlan.rows[row].room, 0.11, accuracy: 1e-6)
        XCTAssertEqual(snap.renderPlan.rows[row].delay, 0.32, accuracy: 1e-6)
        XCTAssertEqual(snap.activeRows, Set([0, row]))

        let mix = BeatMixer.renderAll(snap)
        let stems = BeatMixer.renderStems(snap, rows: [0, row])
        XCTAssertEqual(stems.count, 2)
        XCTAssertGreaterThan(stems[1].map(abs).max() ?? 0, 0.05)
        let residual = mix.indices.reduce(Float(0)) { max($0, abs(mix[$1] - stems[0][$1] - stems[1][$1])) }
        XCTAssertLessThan(residual, 1e-5)
        let channel = stems[1]
        for (range, preferred) in [(600..<2300, 0), (10800..<11600, 1)] {
            let main = range.reduce(Float(0)) { $0 + abs(channel[$1 * 2 + preferred]) }
            let other = range.reduce(Float(0)) { $0 + abs(channel[$1 * 2 + 1 - preferred]) }
            XCTAssertGreaterThan(main, other)
        }
        let m = BeatMixer()
        m.install(snap)
        m.play()
        let size = 317
        let l = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let input = BeatCaptureInput(selections: [.init(id: "audio", channel: 0, records: true, monitors: true)],
                                     rate: rate, maxInputFrames: size * 8, capacity: 4096)
        defer { m.setCaptureInput(nil); l.deallocate(); r.deallocate() }
        m.setCaptureInput(input)
        m.setInputMonitor(true)
        let raw = UnsafeMutablePointer<Float>.allocate(capacity: size)
        raw.initialize(repeating: 0.04, count: size)
        defer { raw.deallocate() }
        var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                                                                               mDataByteSize: UInt32(size * 4), mData: raw))
        input.state.pointee.start(1, intoBuffer: 0)
        input.state.pointee.receive(1, frames: size, list: &buffers)
        let allocations = try mallocCalls {
            var i = 0
            while i < 6 {
                input.state.pointee.receive(1, frames: size, list: &buffers)
                m.render(size, l, r)
                i += 1
            }
        }
        XCTAssertEqual(allocations, 0)
        m.setCaptureInput(nil)
        m.seek(0)
        let liveMixer = BeatMixer()
        liveMixer.install(snap)
        liveMixer.play()
        var error: Float = 0
        for f in stride(from: 0, to: snap.totalFrames + Limiter.lookahead, by: size) {
            let n = min(size, snap.totalFrames + Limiter.lookahead - f)
            liveMixer.render(n, l, r)
            for i in 0..<n where i + f >= Limiter.lookahead {
                let j = (i + f - Limiter.lookahead) * 2
                error = max(error, abs(l[i] - mix[j]), abs(r[i] - mix[j + 1]))
            }
        }
        XCTAssertLessThan(error, 1e-5)

        let before = BeatModel.hash(doc, projectRoot: root)
        _ = try wav(synth.map { $0 * 0.5 }, named: "synth.wav", in: root)
        XCTAssertNotEqual(BeatModel.hash(doc, projectRoot: root), before)
    }

    func testLegacyAudioKeysAreOmittedAndCollidingRowsAreRepaired() throws {
        let json = """
        {"schema_version":1,"tempo":120,"swing":0.5,"key":{"root":0,"mode":"major"},
        "tracks":[{"id":"kick","name":"Kick","sound":"kick","gain_db":0,"pan":0}],
        "sections":[{"id":"a","name":"One","bars":1,"pattern":{"bars":1,"hits":{}},"chords":[null],"mute":[]}],
        "keys":{"sound":"ep","rhythm":"comp","gain_db":0},"bass":{"sound":"808","rhythm":"kick","gain_db":0},
        "humanize":false,"seed":7,"updated":"old"}
        """
        var doc = try JSONDecoder().decode(BeatDocument.self, from: Data(json.utf8))
        let dry = BeatMixer.renderAll(BeatScheduler().build(doc))
        XCTAssertEqual(BeatModel.hash(doc), "159074523662")
        doc.audio_tracks = []
        doc.audio_clips = []
        XCTAssertEqual(BeatModel.hash(doc), "159074523662")
        XCTAssertEqual(BeatMixer.renderAll(BeatScheduler().build(doc)), dry)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(doc)) as? [String: Any])
        for name in ["audio_tracks", "audio_clips", "linked_song"] { XCTAssertNil(encoded[name]) }
        doc.audio_tracks = ["kick", "keys", "bass", "master", "audio-kick", "kick"].map {
            AudioTrack(id: $0, name: "Audio", gain_db: 80, pan: -10, input_channel: -1)
        }
        doc.audio_clips = [AudioClip(id: "first", track_id: "kick", start_bar: -1, length_bars: 800,
                                    file: "recordings/../a.wav")]
        let clean = doc.sanitized()
        XCTAssertEqual(Set(clean.mixerRowIDs).count, clean.mixerRowIDs.count)
        let row = try XCTUnwrap(clean.effectiveAudioTracks.first)
        let clip = try XCTUnwrap(clean.effectiveAudioClips.first)
        XCTAssertNotEqual(row.id, "audio-kick")
        XCTAssertEqual(clip.track_id, row.id)
        XCTAssertEqual(row.gain_db, 12)
        XCTAssertEqual(row.pan, -1)
        XCTAssertEqual(row.input_channel, 0)
        XCTAssertEqual(clip.start_bar, 0)
        XCTAssertEqual(clip.length_bars, 256)
        XCTAssertNil(clip.file)
    }

    func testCompressedFileImportResamplesAndPreservesMono() throws {
        let root = try fixture()
        let original = root.appendingPathComponent("voice.m4a")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let frames: AVAudioFrameCount = 22_050
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        let samples = try XCTUnwrap(pcm.floatChannelData?[0])
        for i in 0..<Int(frames) { samples[i] = Float(0.24 * sin(Double(i) * 0.2)) }
        do {
            let file = try AVAudioFile(forWriting: original, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: pcm)
        }
        let imported = try BeatAudioClipLoader.importFile(original, into: root)
        XCTAssertTrue(imported.path.hasSuffix(".m4a"))
        XCTAssertEqual(imported.duration, 0.5, accuracy: 0.025)
        let asset = try loader.load(imported.path, in: root)
        XCTAssertEqual(asset.voice.channels, 1)
        XCTAssertGreaterThan(asset.peaks.top, 0.15)
    }

    func testApplyingOlderProposalsPreservesNewTakesAndWorkspaceLink() {
        var original = emptyBeat()
        original.audio_tracks = [AudioTrack(id: "voice", name: "Mic")]
        original.audio_clips = [AudioClip(id: "verse", track_id: "voice", start_bar: 0, length_bars: 1,
                                         takes: [AudioTake(id: "a", file: "recordings/a.wav", duration_s: 1)])]
        var editing = original
        editing.tempo = 100
        editing.audio_tracks?[0].name = "Vocal"
        editing.audio_clips?[0].fade_in_ms = 50
        var proposal = BeatProposal(id: "tempo", label: "Arrange", beat: editing)
        var live = original
        live.audio_clips?[0].takes?.append(AudioTake(id: "b", file: "recordings/b.wav", duration_s: 1))
        live.linked_song = "song"
        let unrelated = proposal.mergedAudio(with: live)
        XCTAssertEqual(unrelated.audio_tracks, live.audio_tracks)
        XCTAssertEqual(unrelated.audio_clips, live.audio_clips)
        XCTAssertEqual(unrelated.linked_song, "song")
        proposal.audio_base = BeatProposalAudio(audio_tracks: original.audio_tracks, audio_clips: original.audio_clips)
        let merged = proposal.mergedAudio(with: live)
        XCTAssertEqual(merged.tempo, 100)
        XCTAssertEqual(merged.audio_tracks?.first?.name, "Vocal")
        XCTAssertEqual(merged.audio_clips?.first?.takes?.count, 2)
        XCTAssertNil(merged.audio_clips?.first?.fade_in_ms)
        XCTAssertEqual(merged.linked_song, "song")
    }

    func testStagingSweepReclaimsOnlyStaleUnlockedBounceDirectories() throws {
        let root = try fixture()
        let fm = FileManager.default
        let now = Date()
        let earlier = now.addingTimeInterval(-48 * 60 * 60)
        func stage(_ modified: Date) throws -> URL {
            let url = root.appendingPathComponent(".aftertake-" + UUID().uuidString)
            try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data([1]).write(to: url.appendingPathComponent("project.json"))
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url
        }
        let stale = try stage(earlier)
        let locked = try stage(earlier)
        let young = try stage(now)
        let other = root.appendingPathComponent(".aftertake-unrelated")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        let linked = root.appendingPathComponent(".aftertake-" + UUID().uuidString)
        try fm.createSymbolicLink(at: linked, withDestinationURL: other)
        try fm.createSymbolicLink(at: stale.appendingPathComponent("payload"), withDestinationURL: other)
        try fm.setAttributes([.modificationDate: earlier], ofItemAtPath: stale.path)

        let lock = try BeatAudioFiles.directory(locked)
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        BeatSongBridge.sweepStaleStages(in: root, now: now)
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
        for retained in [locked, young, other, linked] { XCTAssertTrue(fm.fileExists(atPath: retained.path)) }
        Darwin.close(lock)
        BeatSongBridge.sweepStaleStages(in: root, now: now)
        XCTAssertFalse(fm.fileExists(atPath: locked.path))
    }

    /// Research stems (a local Demucs split, #327) taken into a beat keep their licence in beat.json, and a song
    /// bounced from that beat says it again in stems.json, so its release checklist still warns. The licence is
    /// not part of the render: the legacy beat's hash stays 159074523662.
    func testResearchStemsKeepTheirLicenceThroughABeatIntoTheBouncedSong() throws {
        let research = "Research / MUSDB18 (#327)"
        let parent = try fixture()
        func header(_: URL, _ midi: URL) throws {
            try Data([0x4D, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 1, 0, 1, 1, 0xE0]).write(to: midi)
        }
        // a song whose stems came from a research split
        let first = parent.appendingPathComponent("first-beat", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
        var seed = emptyBeat()
        seed.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.8)]]
        let song = try BeatSongBridge.createSong(from: seed, beatRoot: first, title: "Seed",
                                                 snapshot: BeatScheduler(projectRoot: first).build(seed), exportMIDI: header)
        let songFiles = ProjectFiles(root: song)
        var stems = try XCTUnwrap(songFiles.read(StemsFile.self, "stems.json"))
        XCTAssertNil(stems.source?.weights_license)                               // a plain beat: nothing to carry
        stems.source = .init(provider: "local-mlx", mode: "4stems", model: "htdemucs", weights_license: research,
                             sample_locked: true)
        XCTAssertTrue(songFiles.write(stems, "stems.json"))

        // into a second beat
        let beatRoot = parent.appendingPathComponent("demo-beat", isDirectory: true)
        try FileManager.default.createDirectory(at: beatRoot, withIntermediateDirectories: false)
        let doc = emptyBeat()
        let legacyHash = BeatModel.hash(doc)
        let batch = try BeatSongBridge.importBatch(song.lastPathComponent, parts: nil, original: false, into: beatRoot)
        XCTAssertEqual(batch.weightsLicense, research)
        let onlyOriginal = try BeatSongBridge.importBatch(song.lastPathComponent, parts: [], original: true, into: beatRoot)
        XCTAssertNil(onlyOriginal.weightsLicense)                                 // the original mix carries no stems
        let inserted = try batch.inserting(into: doc, track: nil, at: 0)
        XCTAssertEqual(inserted.stems_weights_license, research)
        var plain = BeatAudioBatch()
        plain.items = batch.items
        XCTAssertEqual(try plain.inserting(into: inserted, track: nil, at: 0).stems_weights_license, research)   // kept
        var bare = inserted
        bare.stems_weights_license = nil
        XCTAssertEqual(BeatModel.hash(inserted), BeatModel.hash(bare))            // not part of the render
        XCTAssertEqual(BeatModel.hash(doc), legacyHash)
        let encoded = try JSONEncoder().encode(inserted)
        XCTAssertEqual(try JSONDecoder().decode(BeatDocument.self, from: encoded).stems_weights_license, research)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(bare), as: UTF8.self).contains("stems_weights_license"))

        // bounced into a song: its stems.json says the licence, and so the checklist's restricted terms match
        let bounced = try BeatSongBridge.createSong(from: inserted, beatRoot: beatRoot, title: "Demo",
                                                    snapshot: BeatScheduler(projectRoot: beatRoot).build(inserted),
                                                    exportMIDI: header)
        let source = try XCTUnwrap(ProjectFiles(root: bounced).read(StemsFile.self, "stems.json")?.source)
        XCTAssertEqual(source.provider, "aftertake-beat")
        XCTAssertEqual(source.weights_license, research)
        XCTAssertTrue(source.isResearchWeights)
        XCTAssertFalse(source.isLocalSplit)

        let legacy = Data("""
        {"schema_version":1,"tempo":120,"swing":0.5,"key":{"root":0,"mode":"major"},
        "tracks":[{"id":"kick","name":"Kick","sound":"kick","gain_db":0,"pan":0}],
        "sections":[{"id":"a","name":"One","bars":1,"pattern":{"bars":1,"hits":{}},"chords":[null],"mute":[]}],
        "keys":{"sound":"ep","rhythm":"comp","gain_db":0},"bass":{"sound":"808","rhythm":"kick","gain_db":0},
        "humanize":false,"seed":7,"updated":"old"}
        """.utf8)
        var old = try JSONDecoder().decode(BeatDocument.self, from: legacy)
        XCTAssertNil(old.stems_weights_license)
        XCTAssertEqual(BeatModel.hash(old), "159074523662")
        old.stems_weights_license = research
        XCTAssertEqual(BeatModel.hash(old), "159074523662")
    }

    @MainActor
    func testBridgeOpensTwoWayLinksAndImportsOriginalAndStemInOneUndo() throws {
        let parent = try fixture()
        let beatRoot = parent.appendingPathComponent("demo-beat", isDirectory: true)
        try FileManager.default.createDirectory(at: beatRoot, withIntermediateDirectories: false)
        let files = ProjectFiles(root: beatRoot)
        var doc = emptyBeat()
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.8)]]
        doc.audio_tracks = [AudioTrack(id: "vox", name: "Vocals")]
        let signal = Array(repeating: Float(0.08), count: 6000)
        doc.audio_clips = [AudioClip(id: "src", track_id: "vox", start_bar: 0, length_bars: 0.2,
                                    file: try wav(signal, named: "voice.wav", in: beatRoot))]
        XCTAssertTrue(files.write(doc, "beat.json"))
        XCTAssertTrue(files.write(["title": "Demo", "slug": "demo-beat", "kind": "beat"], "project.json"))
        let snapshot = BeatScheduler(projectRoot: beatRoot).build(doc)
        let uv = try XCTUnwrap(Paths.uv)
        let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("engine")
        var env = ProcessInfo.processInfo.environment
        env["AFTERTAKE_PROJECTS"] = parent.path
        let song = try BeatSongBridge.createSong(from: doc, beatRoot: beatRoot, title: "Demo", snapshot: snapshot) {
            try BeatSongBridge.exportMIDI(from: $0, to: $1, command: .development(uv: uv, engineDirectory: engine),
                                          environment: env)
        }
        let model = BeatModel(root: beatRoot, title: "Demo")
        model.player.headless = true
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.attachUndo(undo)
        defer { model.close() }
        XCTAssertTrue(model.linkSong(song.lastPathComponent))
        XCTAssertEqual(files.read(BeatDocument.self, "beat.json")?.linked_song, song.lastPathComponent)
        let songFiles = ProjectFiles(root: song)
        let meta = try XCTUnwrap(songFiles.read(ProjectMeta.self, "project.json"))
        XCTAssertEqual(meta.kind, "song")
        XCTAssertEqual(meta.linked_beat, beatRoot.lastPathComponent)
        XCTAssertEqual(meta.source?.beat, beatRoot.lastPathComponent)
        XCTAssertEqual(meta.source?.audio, "audio.wav")
        XCTAssertNotNil(meta.source?.imported_at.flatMap(ISO.parse))
        XCTAssertEqual(BeatSongBridge.counterpart(meta.linked_beat, of: song, kind: "beat")?.path, beatRoot.path)
        XCTAssertEqual(model.linkedSongURL?.path, song.path)
        let original = try AVAudioFile(forReading: songFiles.url(meta.audio))
        XCTAssertEqual(original.fileFormat.sampleRate, rate)
        XCTAssertEqual(original.fileFormat.channelCount, 2)
        XCTAssertEqual(original.fileFormat.streamDescription.pointee.mBitsPerChannel, 24)
        XCTAssertEqual(original.length, AVAudioFramePosition(snapshot.totalFrames))
        let stems = try XCTUnwrap(songFiles.read(StemsFile.self, "stems.json"))
        XCTAssertEqual(stems.source?.provider, "aftertake-beat")
        XCTAssertEqual(stems.parts.count, 2)
        XCTAssertTrue(stems.parts.allSatisfy { $0.fix == true && $0.lag == 0 && $0.pieces?.first?.lag == 0 })
        func read(_ file: AVAudioFile) throws -> AVAudioPCMBuffer {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            return buffer
        }
        let mix = try read(original)
        let parts = try stems.parts.map { part in try read(AVAudioFile(forReading: songFiles.url(XCTUnwrap(part.file)))) }
        XCTAssertTrue(parts.allSatisfy { $0.frameLength == mix.frameLength })
        var residual: Float = 0
        for channel in 0..<2 {
            let sum = try XCTUnwrap(mix.floatChannelData?[channel])
            let stems = try parts.map { try XCTUnwrap($0.floatChannelData?[channel]) }
            for i in 0..<Int(mix.frameLength) {
                let recombined = stems.reduce(Float(0)) { $0 + $1[i] }
                residual = max(residual, abs(sum[i] - recombined))
            }
        }
        XCTAssertLessThan(residual, 4e-7)
        let midi = try Data(contentsOf: songFiles.url("midi/arrangement.mid"))
        XCTAssertEqual(Array(midi[8..<10]), [0, 1])
        XCTAssertTrue(BeatSongBridge.sources(in: song).contains { $0.part == "vocals" })
        let assets = try [nil, "vocals"].map { try BeatSongBridge.importSong(song.lastPathComponent, part: $0, into: beatRoot) }
        XCTAssertTrue(assets.allSatisfy { $0.path.hasPrefix("recordings/import-") && $0.duration > 0 })
        undo.beginUndoGrouping()
        XCTAssertTrue(model.insertImportedAudio(path: assets[1].path, duration: assets[1].duration, name: "Vocal stem",
                                                track: nil, at: 0.5))
        undo.endUndoGrouping()
        XCTAssertEqual(model.doc.effectiveAudioTracks.count, 2)
        XCTAssertEqual(model.doc.effectiveAudioClips.count, 2)
        model.undo()
        XCTAssertEqual(model.doc.effectiveAudioTracks.count, 1)
        XCTAssertEqual(model.doc.effectiveAudioClips.count, 1)
        XCTAssertEqual(model.doc.linked_song, song.lastPathComponent)

        let rebounced = try BeatSongBridge.createSong(from: doc, beatRoot: beatRoot, title: "Demo", snapshot: snapshot) {
            try BeatSongBridge.exportMIDI(from: $0, to: $1, command: .development(uv: uv, engineDirectory: engine),
                                          environment: env)
        }
        XCTAssertNotEqual(rebounced, song)
        XCTAssertTrue(model.linkSong(rebounced.lastPathComponent))
        XCTAssertEqual(model.linkedSongURL?.path, rebounced.path)
        XCTAssertTrue(songFiles.exists("audio.wav"))

        var invalid = stems
        let vocals = try XCTUnwrap(invalid.parts.firstIndex { $0.part == "vocals" })
        invalid.parts[vocals].file = "stems/../audio.wav"
        XCTAssertTrue(songFiles.write(invalid, "stems.json"))
        XCTAssertFalse(BeatSongBridge.sources(in: song).contains { $0.part == "vocals" })
        XCTAssertThrowsError(try BeatSongBridge.importSong(song.lastPathComponent, part: "vocals", into: beatRoot))
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
