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

    @MainActor
    func testSendSongToBeatAlignsStemMIDIAndTempoWithoutTruncatingTails() throws {
        let parent = try makeTempDir(), song = parent.appendingPathComponent("song", isDirectory: true)
        let files = ProjectFiles(root: song)
        for folder in ["midi", "stems"] {
            try FileManager.default.createDirectory(at: files.url(folder), withIntermediateDirectories: true)
        }
        try writeWav(to: files.url("audio.wav"), seconds: 3)
        let hash = try BeatSongBridge.digest(FileHandle(forReadingFrom: files.url("audio.wav")))
        let meta = ProjectMeta(title: "Demo", slug: "song", audio: "audio.wav", sample_rate: 48_000,
                               channels: 1, duration: 3, audio_sha256: hash)
        XCTAssertTrue(files.write(meta, "project.json"))
        let metadata = try Data(contentsOf: files.url("project.json"))
        var stems = StemsFile(parts: [StemPart(part: "guitar", name: "Guitar", file: "stems/guitar.wav"),
                                     StemPart(part: "bass", name: "Bass", file: "stems/bass.wav"),
                                     StemPart(part: "silent", name: "Silent", silent: true)])
        stems.audio_sha256 = hash
        for part in stems.present {
            var samples = [Float](repeating: 0, count: 144_000)
            samples[12_300] = 0.25
            samples[samples.count - 300] = -0.375
            try WAV.write24(files.url(try XCTUnwrap(part.file)), interleaved: samples, channels: 1, sampleRate: 48_000)
        }
        XCTAssertTrue(files.write(stems, "stems.json"))
        let tempo = TempoFile(audio_sha256: hash, bpm: 124, beats: [0.25, 0.73, 1.37], downbeats: [0.25, 2.1])
        XCTAssertTrue(files.write(tempo, "tempo.json"))
        XCTAssertTrue(BeatSongBridge.variableTempo(tempo))
        XCTAssertFalse(BeatSongBridge.variableTempo(TempoFile(beats: [0.25, 0.75, 1.25])))
        // At 120 BPM / 480 PPQ, 240 ticks of lead-in and another 120 ticks to the built-in lead note.
        let events: [UInt8] = [0x81, 0x70, 0x99, 36, 100, 60, 0x89, 36, 0,
                               60, 0x90, 64, 100, 120, 0x80, 64, 0, 0, 0xff, 0x2f, 0]
        var smf = Data([77, 84, 104, 100, 0, 0, 0, 6, 0, 0, 0, 1, 1, 224, 77, 84, 114, 107, 0, 0, 0, UInt8(events.count)])
        smf.append(contentsOf: events)
        try smf.write(to: files.url("midi/lead.mid"))
        let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("engine")
        let app = AppModel(engineDirectory: engine)
        app.open(song)
        defer { app.closeProject() }
        app.sendSongToBeat(original: true, midi: true)
        let deadline = Date().addingTimeInterval(15)
        while app.isImportingOrCreating, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
        let beat = try XCTUnwrap(app.beat, app.activeError?.summary ?? "")
        beat.player.headless = true
        XCTAssertEqual(beat.doc.tempo, 124)
        XCTAssertEqual(beat.linkedSongURL?.path, song.path)
        XCTAssertEqual(files.read(AppSettingsFile.self, "app.json")?.linked_beat, beat.root.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: files.url("project.json")), metadata)
        XCTAssertEqual(beat.status, String(localized: "박자 분석에서 곡 템포가 흔들려 고정 격자와 어긋날 수 있어요"))
        XCTAssertEqual(beat.doc.effectiveAudioTracks.count, 3)
        XCTAssertEqual(beat.doc.effectiveAudioTracks.last?.muted, true)
        XCTAssertEqual(beat.doc.effectiveAudioClips.count, 3)
        XCTAssertTrue(beat.doc.effectiveAudioClips.allSatisfy { $0.start_bar == 0 && $0.offset_s == 0.25 })
        XCTAssertEqual(beat.doc.sections[0].pattern.hits["kick"]?.first?.step, 0)
        let note = try XCTUnwrap(beat.doc.effectiveClips.first?.notes.first)
        XCTAssertEqual(note.step, 0.125 * 124 / 15, accuracy: 0.001)
        var swung = beat.doc
        swung.swing = 0.75
        swung.humanize = true
        swung.clips?[0].notes[0].step = 1.01
        let scheduler = BeatScheduler(projectRoot: beat.root)
        let plan = scheduler.build(swung)
        let target = try XCTUnwrap(beat.doc.effectiveClips.first?.track_id)
        let row = try XCTUnwrap(plan.rowIDs.firstIndex(of: target))
        XCTAssertEqual(plan.events.first { Int($0.row) == row }?.frame, Int((1.01 * plan.stepFrames).rounded()))
        let undo = UndoManager()
        undo.groupsByEvent = false
        beat.attachUndo(undo)
        undo.beginUndoGrouping()
        beat.setTempo(140)
        undo.endUndoGrouping()
        let faster = scheduler.build(beat.doc)
        XCTAssertTrue(faster.warnings.isEmpty)
        XCTAssertEqual(faster.renderPlan.audio.count, 3)
        for span in faster.renderPlan.audio.prefix(2) {
            XCTAssertEqual(span.start, 0)
            XCTAssertEqual(span.voice.frames, 132_000)
            XCTAssertEqual(span.voice.data[300], 0.25, accuracy: 1e-6)
            XCTAssertEqual(span.voice.data[131_700], -0.375, accuracy: 1e-6)
        }
        XCTAssertEqual(faster.renderPlan.audio.first?.voice.data, plan.renderPlan.audio.first?.voice.data)
        undo.undo()
        XCTAssertEqual(beat.doc.tempo, 124)
        XCTAssertEqual(beat.doc.effectiveAudioClips[0].length_bars, 2.75 * 124 / 240, accuracy: 1e-9)
        // Adding a selected subset to an existing arrangement retimes its old audio in the same edit.
        let options = BeatSongBridge.choices(in: song)
        XCTAssertNil(options.warning)
        let parts = options.sources.filter { $0.part != nil }
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(files.write(TempoFile(bpm: 237, downbeats: [0.25]), "tempo.json"))
        undo.beginUndoGrouping()
        app.importSongAudio(.init(url: song, title: "Demo"), sources: parts, into: beat, track: nil)
        let limit = Date().addingTimeInterval(5)
        while beat.importingAudio, Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        undo.endUndoGrouping()
        XCTAssertEqual(beat.doc.tempo, 200)
        XCTAssertEqual(beat.doc.effectiveAudioTracks.count, 5)
        XCTAssertTrue(beat.doc.effectiveAudioClips.allSatisfy { abs($0.length_bars * 240 / 200 - 2.75) < 1e-8 })
        undo.undo()
        XCTAssertEqual(beat.doc.tempo, 124)
        XCTAssertEqual(beat.doc.effectiveAudioTracks.count, 3)
        XCTAssertTrue(files.write(tempo, "tempo.json"))
        stems.parts[0].stale = true
        XCTAssertTrue(files.write(stems, "stems.json"))
        XCTAssertThrowsError(try BeatSongBridge.importSong("song", part: "guitar", into: beat.root))
        stems.parts[0].stale = nil
        XCTAssertTrue(files.write(stems, "stems.json"))
        let dest = beat.root
        app.openLinkedSong(for: beat)
        XCTAssertEqual(app.linkedBeatURL?.path, dest.path)
        // The metadata still has the old digest. Even an in-place audio swap must fail.
        try writeWav(to: files.url("audio.wav"), freq: 220, seconds: 3)
        let stale = BeatSongBridge.choices(in: song)
        XCTAssertNotNil(stale.warning)
        XCTAssertEqual(stale.sources.count, 1)
        XCTAssertThrowsError(try BeatSongBridge.importSong("song", part: "guitar", into: dest)) { error in
            XCTAssertEqual(error as? BeatSongBridge.Failure, .stale)
        }
        XCTAssertThrowsError(try BeatSongBridge.createBeat(from: song, title: "Bad", original: true, midi: false, engine: engine))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted(), ["song", "song-beat"])
    }

    @MainActor
    func testMultiAudioDropIsOneAlignedEditAndRollsBackBadBatch() throws {
        let parent = try makeTempDir(), dir = parent.appendingPathComponent("beat")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let files = ProjectFiles(root: dir)
        XCTAssertTrue(files.write(["kind": "beat", "title": "Test"], "project.json"))
        var doc = BeatDocument.template(.empty)
        doc.audio_tracks = [AudioTrack(id: "lane", name: "Lane")]
        XCTAssertTrue(files.write(doc, "beat.json"))
        let urls = ["one.wav", "two.wav", "three.wav"].map { parent.appendingPathComponent($0) }
        for url in urls { try writeWav(to: url) }
        let app = AppModel()
        app.open(dir)
        defer { app.closeProject() }
        let beat = try XCTUnwrap(app.beat)
        beat.player.headless = true
        let undo = UndoManager()
        undo.groupsByEvent = false
        beat.attachUndo(undo)
        XCTAssertEqual(app.dropAction(for: urls), .beatAudio)
        undo.beginUndoGrouping()
        let providers = urls.map { NSItemProvider(item: $0 as NSURL, typeIdentifier: "public.file-url") }
        XCTAssertTrue(app.resolveDrop(providers) { beat.importAudioFiles($0, track: "lane") })
        let deadline = Date().addingTimeInterval(10)
        while beat.doc.effectiveAudioClips.count < 3, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        undo.endUndoGrouping()
        let clips = beat.doc.effectiveAudioClips
        XCTAssertEqual(clips.map(\.name), ["one", "two", "three"])
        XCTAssertEqual(clips.first?.track_id, "lane")
        XCTAssertEqual(Set(clips.map(\.track_id)).count, 3)
        XCTAssertTrue(clips.allSatisfy { $0.start_bar == 0 })
        undo.undo()
        XCTAssertEqual(beat.doc.effectiveAudioTracks.count, 1)
        XCTAssertTrue(beat.doc.effectiveAudioClips.isEmpty)
        XCTAssertFalse(undo.canUndo)
        let copies = try FileManager.default.contentsOfDirectory(atPath: files.url("recordings").path).sorted()
        beat.importAudioFiles([urls[0], parent.appendingPathComponent("missing.wav")], track: nil)
        while beat.importingAudio, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertFalse(beat.importingAudio)
        XCTAssertTrue(beat.doc.effectiveAudioClips.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.url("recordings").path).sorted(), copies)
    }

    @MainActor
    func testOpenBeatImportsSMFInOneUndoAndRestoresLegacyHash() throws {
        let dir = try makeTempDir()
        let legacy = """
        {"schema_version":1,"tempo":120,"swing":0.5,"key":{"root":0,"mode":"major"},
        "tracks":[{"id":"kick","name":"Kick","sound":"kick","gain_db":0,"pan":0}],
        "sections":[{"id":"a","name":"One","bars":1,"pattern":{"bars":1,"hits":{}},"chords":[null],"mute":[]}],
        "keys":{"sound":"ep","rhythm":"comp","gain_db":0},"bass":{"sound":"808","rhythm":"kick","gain_db":0},
        "humanize":false,"seed":7,"updated":"old"}
        """
        try legacy.write(to: dir.appendingPathComponent("beat.json"), atomically: true, encoding: .utf8)
        try #"{"kind":"beat","title":"Test"}"#.write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        let midi = dir.appendingPathComponent("test.mid")
        // Format 0 at 480 PPQ, electric guitar and a drum on channel 9.
        let events: [UInt8] = [
            0, 0xc0, 27, 0, 0x90, 64, 100, 30, 0x99, 36, 110,
            90, 0x89, 36, 0, 0x82, 0x68, 0x80, 64, 0, 0, 0xff, 0x2f, 0,
        ]
        var smf = Data([77, 84, 104, 100, 0, 0, 0, 6, 0, 0, 0, 1, 1, 224, 77, 84, 114, 107, 0, 0, 0, UInt8(events.count)])
        smf.append(contentsOf: events)
        try smf.write(to: midi)
        let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("engine")
        let app = AppModel(engineDirectory: engine)
        app.open(dir)
        defer { app.closeProject() }
        let beat = try XCTUnwrap(app.beat)
        beat.player.headless = true
        let undo = UndoManager()
        undo.groupsByEvent = false
        beat.attachUndo(undo)
        XCTAssertEqual(BeatModel.hash(beat.doc), "159074523662")
        undo.beginUndoGrouping()
        app.handleDroppedURL(midi)
        let deadline = Date().addingTimeInterval(15)
        while app.importingMIDI && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
        undo.endUndoGrouping()
        XCTAssertFalse(app.importingMIDI)
        XCTAssertTrue(app.beat === beat)
        XCTAssertNil(app.activeError, app.activeError?.summary ?? "")
        XCTAssertEqual(beat.doc.effectiveInstruments.first?.sound, "electric-guitar")
        XCTAssertEqual(beat.doc.effectiveClips.first?.notes.first?.pitch, 64)
        XCTAssertEqual(beat.doc.sections.first?.pattern.hits["kick"]?.first?.offset, 0.25)
        XCTAssertEqual(beat.editorTab, .pianoRoll)
        XCTAssertFalse(beat.files.exists("beat_proposals.json"))
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertFalse(undo.canUndo)
        XCTAssertEqual(BeatModel.hash(beat.doc), "159074523662")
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
