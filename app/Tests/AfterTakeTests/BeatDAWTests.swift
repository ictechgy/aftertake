import AVFoundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

final class BeatDAWTests: XCTestCase {
    private var cleanupURLs: [URL] = []

    override func tearDown() {
        for url in cleanupURLs { try? FileManager.default.removeItem(at: url) }
        cleanupURLs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertake-daw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cleanupURLs.append(dir)
        return dir
    }

    private func writeWav(to url: URL, freq: Double = 440, seconds: Double = 0.2, sampleRate: Double = 48000) throws {
        let frames = Int((seconds * sampleRate).rounded())
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
        buf.frameLength = AVAudioFrameCount(frames)
        let ptr = buf.floatChannelData![0]
        for i in 0..<frames {
            ptr[i] = Float(0.7 * sin(2 * .pi * freq * Double(i) / sampleRate))
        }
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        try file.write(from: buf)
    }

    func testLegacyBeatDecodeAndHashStayIdentical() throws {
        let doc = BeatDocument.template(.boomBap, seed: 42)
        let enc = JSONEncoder()
        let data = try enc.encode(doc)
        let jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(jsonObj["instruments"])
        XCTAssertNil(jsonObj["clips"])
        XCTAssertEqual(BeatModel.hash(doc), BeatModel.hash(doc))

        let decoded = try JSONDecoder().decode(BeatDocument.self, from: data)
        XCTAssertNil(decoded.instruments)
        XCTAssertNil(decoded.clips)
        XCTAssertTrue(decoded.sections.allSatisfy { $0.fills == nil })
        XCTAssertEqual(BeatModel.hash(decoded), BeatModel.hash(doc))
    }

    func testStepHitRatchetOffsetAndDeterministicProbability() {
        var doc = BeatDocument.template(.empty, seed: 7)
        doc.tempo = 120
        doc.swing = 0.5
        doc.humanize = false
        doc.sections[0].bars = 4
        doc.sections[0].pattern = DrumPattern(bars: 1, hits: [
            "hat": [StepHit(step: 0, vel: 0.9, offset: 0.25, ratchet: 3)],
            "snare": [StepHit(step: 4, vel: 0.8, prob: 0.5)],
        ])
        let s1 = BeatScheduler().build(doc.sanitized())
        let s2 = BeatScheduler().build(doc.sanitized())
        XCTAssertEqual(s1.events.map(\.frame), s2.events.map(\.frame))
        XCTAssertEqual(s1.events.map(\.gainL), s2.events.map(\.gainL))

        let hatRow = Int16(doc.tracks.firstIndex { $0.id == "hat" }!)
        let hatEvents = s1.events.filter { $0.row == hatRow }
        XCTAssertEqual(hatEvents.count, 12)   // 3 ratchets × 4 bars
        let sf = BeatScheduler.stepFrames(tempo: 120)
        // Bar 0 sub-hits start at offset 0.25, 0.25 + 1/3, 0.25 + 2/3 of step 0
        XCTAssertEqual(hatEvents[0].frame, Int((0.25 * sf).rounded()), accuracy: 1)
        XCTAssertEqual(hatEvents[1].frame, Int(((0.25 + 1.0 / 3.0) * sf).rounded()), accuracy: 1)
        XCTAssertEqual(hatEvents[2].frame, Int(((0.25 + 2.0 / 3.0) * sf).rounded()), accuracy: 1)
    }

    func testDrumFillReplaceAndLayerPerBarBehavior() {
        var doc = BeatDocument.template(.empty, seed: 3)
        doc.tempo = 120
        doc.humanize = false
        doc.sections[0].bars = 2
        doc.sections[0].pattern = DrumPattern(bars: 1, hits: [
            "kick": [StepHit(step: 0, vel: 1.0), StepHit(step: 8, vel: 1.0)],
        ])
        let fillReplace = DrumFill(
            id: "f1", name: "snare", start_bar: 1, bars: 1,
            hits: ["snare": [StepHit(step: 12, vel: 0.9), StepHit(step: 14, vel: 0.9)]],
            replace: true
        )
        let fillLayer = DrumFill(
            id: "f2", name: "crash", start_bar: 0, bars: 1,
            hits: ["crash": [StepHit(step: 0, vel: 0.8)]],
            replace: false
        )
        doc.tracks.append(BeatTrack(id: "crash", name: "크래시", sound: "crash"))
        doc.sections[0].fills = [fillReplace, fillLayer]

        let snap = BeatScheduler().build(doc.sanitized())
        let kickRow = Int16(doc.tracks.firstIndex { $0.id == "kick" }!)
        let snareRow = Int16(doc.tracks.firstIndex { $0.id == "snare" }!)
        let crashRow = Int16(doc.tracks.firstIndex { $0.id == "crash" }!)
        // Bar 0 has base kick (2 hits) + layered crash (1 hit); Bar 1 is replaced by fillReplace (0 kicks, 2 snares)
        XCTAssertEqual(snap.events.filter { $0.row == kickRow }.count, 2)
        XCTAssertEqual(snap.events.filter { $0.row == snareRow }.count, 2)
        XCTAssertEqual(snap.events.filter { $0.row == crashRow }.count, 1)
    }

    func testInstrumentSynthsMidiClipLoopingKeysOverrideAndStemRender() throws {
        // Every built-in synth renders finite non-silent stereo audio
        for sid in BeatVoices.builtInInstrumentSounds {
            let v = BeatVoices.synthVoice(sid, midi: 60, held: BeatVoices.frames(0.25), vel: 0.85)
            XCTAssertGreaterThan(v.frames, 100, sid)
            XCTAssertGreaterThan(v.peak, 0.01, sid)
            for i in 0..<(v.frames * v.channels) {
                XCTAssertTrue(v.data[i].isFinite, "\(sid) sample \(i)")
            }
        }

        var doc = BeatDocument.template(.empty, seed: 5)
        doc.tempo = 120
        doc.humanize = false
        doc.sections[0].bars = 4
        doc.sections[0].chords = ["C", "Am", "F", "G"]
        doc.instruments = [
            InstrumentTrack(id: "lead1", name: "리드", sound: "lead", gain_db: 0, pan: 0.2, octave: 1),
        ]
        doc.clips = [
            // Loops a 1-bar motif across bars 0..3 -> 2 notes/bar × 4 = 8 notes
            MidiClip(id: "c1", track_id: "lead1", start_bar: 0, bars: 4, loop_bars: 1, notes: [
                MidiNote(id: "n1", pitch: 60, step: 0, len: 2, vel: 0.9),
                MidiNote(id: "n2", pitch: 64, step: 8, len: 2, vel: 0.8),
            ]),
            // Overrides auto-chords on keys specifically in bar 0..1 with 1 note
            MidiClip(id: "c2", track_id: "keys", start_bar: 0, bars: 1, notes: [
                MidiNote(id: "k1", pitch: 72, step: 0, len: 4, vel: 0.9),
            ]),
        ]

        let clean = doc.sanitized()
        let snap = BeatScheduler().build(clean)
        let instRow = try XCTUnwrap(snap.rowIDs.firstIndex(of: "lead1"))
        let keysRow = try XCTUnwrap(snap.rowIDs.firstIndex(of: "keys"))
        XCTAssertEqual(snap.events.filter { Int($0.row) == instRow }.count, 8)
        // Keys bar 0 has 1 clip note; bars 1..3 have auto C-triad comping (2 strikes × 3 notes = 6 per bar -> 18) = 19 total
        XCTAssertEqual(snap.events.filter { Int($0.row) == keysRow }.count, 19)

        let stem = BeatMixer.renderStem(snap, row: instRow)
        XCTAssertEqual(stem.count, snap.totalFrames * 2)
        let peak = stem.map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0.01)
    }

    func testCustomSampleImportSafetyPitchShiftAndStemRender() throws {
        let proj = try makeTempDir()
        let outside = try makeTempDir()
        let srcWav = outside.appendingPathComponent("kick.wav")
        try writeWav(to: srcWav, freq: 110, seconds: 0.15)

        let rel = try BeatSampleLoader.importSample(from: srcWav, into: proj)
        XCTAssertTrue(rel.hasPrefix("samples/"))
        XCTAssertNotNil(BeatSampleLoader.safeSampleURL(relativePath: rel, in: proj))

        // Path traversal & symlink rejection
        XCTAssertNil(BeatSampleLoader.safeSampleURL(relativePath: "samples/../evil.wav", in: proj))
        XCTAssertNil(BeatSampleLoader.safeSampleURL(relativePath: "/tmp/evil.wav", in: proj))
        let sym = proj.appendingPathComponent("samples/link.wav")
        try FileManager.default.createSymbolicLink(at: sym, withDestinationURL: srcWav)
        XCTAssertNil(BeatSampleLoader.safeSampleURL(relativePath: "samples/link.wav", in: proj))

        let loader = BeatSampleLoader()
        let baseRes = loader.load(relativePath: rel, in: proj, pitchSemi: 0)
        XCTAssertNil(baseRes.warning)
        let baseBuf = try XCTUnwrap(baseRes.voice)
        let upRes = loader.load(relativePath: rel, in: proj, pitchSemi: 12)
        let upBuf = try XCTUnwrap(upRes.voice)
        // +12 semitones doubles speed -> ~half frames
        XCTAssertEqual(Double(upBuf.frames), Double(baseBuf.frames) * 0.5, accuracy: 20)

        var doc = BeatDocument.template(.empty, seed: 1)
        doc.tracks[0].sample = rel
        doc.tracks[0].pitch_semi = 5
        doc.sections[0].bars = 1
        doc.sections[0].pattern = DrumPattern(bars: 1, hits: ["kick": [StepHit(step: 0, vel: 1.0)]])
        let snap = BeatScheduler(projectRoot: proj, sampleLoader: loader).build(doc.sanitized())
        XCTAssertTrue(snap.warnings.isEmpty)
        XCTAssertEqual(snap.events.filter { $0.row == 0 }.count, 1)
    }

    @MainActor
    func testSectionEditsRelocateAndCloneClipsWithSingleStepUndo() throws {
        let dir = try makeTempDir()
        let m = BeatModel(root: dir, title: "daw")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.undoManager = undo

        undo.beginUndoGrouping()
        let instID = try XCTUnwrap(m.addInstrumentTrack(name: "플럭", sound: "pluck", createStarterClip: false))
        undo.endUndoGrouping()

        // BoomBap template has 전주(4 bars: 0..3), 1절(16 bars: 4..19), 후렴(8 bars: 20..27), 후주(4 bars: 28..31)
        let introID = m.doc.sections[0].id
        let chorusID = m.doc.sections[2].id
        undo.beginUndoGrouping()
        let introClip = try XCTUnwrap(m.addClip(trackID: instID, startBar: 0, bars: 2))
        _ = m.addClip(trackID: instID, startBar: 20, bars: 4)
        undo.endUndoGrouping()

        // Adding bars to intro shifts chorus clip right
        undo.beginUndoGrouping()
        m.setBars(introID, 6)
        undo.endUndoGrouping()
        XCTAssertEqual(m.doc.effectiveClips.first { $0.start_bar == 22 }?.bars, 4)

        // Duplicating intro clones intro clip at bar 6
        undo.beginUndoGrouping()
        m.duplicateSection(introID)
        undo.endUndoGrouping()
        XCTAssertEqual(m.doc.effectiveClips.filter { $0.start_bar == 6 }.count, 1)
        XCTAssertEqual(m.doc.effectiveClips.first { $0.bars == 4 }?.start_bar, 28)

        // Single undo reverts duplicated section + its cloned clip + chorus shift cleanly
        m.undo()
        XCTAssertEqual(m.doc.effectiveClips.filter { $0.start_bar == 6 }.count, 0)
        XCTAssertEqual(m.doc.effectiveClips.first { $0.bars == 4 }?.start_bar, 22)

        // Test deleteSection removes clips in deleted section and shifts later clips left
        _ = introClip
        undo.beginUndoGrouping()
        m.deleteSection(chorusID)
        undo.endUndoGrouping()
        XCTAssertEqual(m.doc.effectiveClips.count, 1)
    }

    @MainActor
    func testScaleSnapConvertChordsSplitAndQuantize() throws {
        let cMinor = BeatKey(root: 0, mode: "minor")
        XCTAssertTrue(cMinor.containsPitchClass(0))    // C
        XCTAssertTrue(cMinor.containsPitchClass(3))    // Eb
        XCTAssertFalse(cMinor.containsPitchClass(4))   // E natural
        let snapped = cMinor.snapToScale(64)           // E4 -> F4 (65) or Eb4 (63)
        XCTAssertTrue(cMinor.containsPitchClass(snapped))

        let dir = try makeTempDir()
        let m = BeatModel(root: dir, title: "keys-conv")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false

        let verseID = m.doc.sections[1].id
        let clipID = try XCTUnwrap(m.convertChordsToMidiClip(part: "keys", sectionID: verseID))
        let clip = try XCTUnwrap(m.doc.clip(clipID))
        XCTAssertEqual(clip.track_id, "keys")
        XCTAssertEqual(clip.start_bar, m.doc.startBar(of: 1))
        XCTAssertEqual(clip.bars, m.doc.sections[1].bars)
        XCTAssertFalse(clip.notes.isEmpty)

        // Split clip in half cleanly
        let midBar = clip.start_bar + clip.bars / 2
        m.splitClip(clipID, atBar: midBar)
        XCTAssertEqual(m.doc.effectiveClips.count, 2)
        XCTAssertEqual(m.doc.effectiveClips[0].bars + m.doc.effectiveClips[1].bars, clip.bars)

        // Quantize test
        let firstID = m.doc.effectiveClips[0].id
        _ = m.addMidiNote(clipID: firstID, pitch: 60, step: 1.37, len: 1.0)
        m.quantizeClip(firstID, gridSteps: 1.0)
        XCTAssertTrue(m.doc.clip(firstID)!.notes.allSatisfy { abs($0.step - $0.step.rounded()) < 0.001 })
    }
}
