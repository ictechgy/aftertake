import AVFoundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// 비트 (2026-11-25): chords, the schedule, the mixer (exact loops, the limiter), the export and the model's edits.
final class BeatTests: XCTestCase {

    // MARK: chords

    func testChordSymbolsAndTheTestBeatsVoicings() {
        XCTAssertEqual(Chord("Dm9")?.voicing, [53, 57, 60, 64])     // F3 A3 C4 E4, as the beat the user liked
        XCTAssertEqual(Chord("G13")?.voicing, [53, 57, 59, 64])     // F3 A3 B3 E4
        XCTAssertEqual(Chord("Am9")?.voicing, [55, 59, 60, 64])     // G3 B3 C4 E4
        XCTAssertEqual([Chord("Dm9")!, Chord("G13")!, Chord("Cmaj9")!, Chord("Am9")!].map(\.bassNote), [38, 31, 36, 33])
        XCTAssertEqual(Chord("B♭maj7")?.root, 10)
        XCTAssertEqual(Chord("Bbmaj7")?.root, 10)
        XCTAssertEqual(Chord("F#m7b5")?.quality, "m7b5")
        XCTAssertNil(Chord("N.C."))
        XCTAssertNil(Chord("H7"))
        XCTAssertEqual(Chord(root: 10, quality: "maj7").symbol(flats: true), "B♭maj7")
        // every voicing stays in the keys' register and never stacks two notes a half step apart in a triad
        for root in 0..<12 {
            for (q, _) in Chord.qualities {
                let v = Chord(root: root, quality: q).voicing
                XCTAssertFalse(v.isEmpty)
                XCTAssertTrue(v.allSatisfy { (45...76).contains($0) }, "\(root)\(q) \(v)")
            }
        }
    }

    @MainActor
    func testAKeyChangeMovesTheChordsWithIt() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        let before = m.doc.sections[1].chords
        m.setKey(root: 2, minor: false)   // C -> D
        XCTAssertEqual(before, ["Dm9", "G13", "Cmaj9", "Am9"])
        XCTAssertEqual(m.doc.sections[1].chords, ["Em9", "A13", "Dmaj9", "Bm9"])
        m.setKey(root: 2, minor: true)    // mode only: the chords stay
        XCTAssertEqual(m.doc.sections[1].chords, ["Em9", "A13", "Dmaj9", "Bm9"])
    }

    // MARK: presets and the timeline (2026-11-26 redesign)

    func testTheTemplatesAreMadeOfNamedPatternsAndThePresetsAreSane() {
        // every section of the starting beats shows a pattern name on the timeline, not 직접 고친 패턴
        for t in BeatDocument.Template.allCases {
            for s in BeatDocument.template(t, seed: 1).sections {
                XCTAssertNotNil(DrumPreset.matching(s.pattern), "\(t) \(s.name)")
            }
        }
        // the liked test beat is still the 붐뱁 card (v2, ghost snare on the last 16th)
        XCTAssertEqual(DrumPreset.named("boombap").pattern.hit("snare", 31)?.vel, 0.23)
        var ids = Set<String>()
        let rows = Set(BeatDocument.defaultTracks.map(\.id))
        for p in DrumPreset.all {
            XCTAssertTrue(ids.insert(p.id).inserted, p.id)
            // presets survive sanitize unchanged, so the name keeps matching after a save and a load
            var d = BeatDocument.template(.empty, seed: 1)
            d.sections[0].pattern = p.pattern
            XCTAssertEqual(d.sanitized().sections[0].pattern, p.pattern, p.id)
            XCTAssertTrue(Set(p.pattern.hits.keys).isSubset(of: rows), p.id)
        }
        XCTAssertEqual(DrumPreset.cards.count, 8)
    }

    func testProgressionsAreSpelledInTheKey() {
        let c = BeatKey(root: 0, mode: "major")
        XCTAssertEqual(ChordProgression.major.first { $0.numerals == "2516" }?.symbols(c), ["Dm9", "G13", "Cmaj9", "Am9"])
        XCTAssertEqual(ChordProgression.major.first { $0.numerals == "4536" }?.symbols(BeatKey(root: 5, mode: "major")),
                       ["B♭maj7", "C7", "Am7", "Dm7"])
        XCTAssertEqual(ChordProgression.minor.first { $0.numerals == "1637" }?.symbols(BeatKey(root: 9, mode: "minor")),
                       ["Am7", "Fmaj7", "Cmaj7", "G7"])
        for p in ChordProgression.major + ChordProgression.minor {
            XCTAssertTrue((1...8).contains(p.chords.count), p.id)
            XCTAssertTrue(p.symbols(c).allSatisfy { $0.flatMap(Chord.init) != nil }, p.id)
        }
    }

    @MainActor
    func testPickingACardOrAProgressionIsOneUndoStepOnTheSelectedSection() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        m.previewOnPick = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.undoManager = undo
        XCTAssertEqual(m.selected?.name, String(localized: "1절"))   // opens on the verse, not the hat-only intro
        let before = m.doc
        undo.beginUndoGrouping()
        m.setPattern(DrumPreset.named("trap"))
        undo.endUndoGrouping()
        XCTAssertEqual(DrumPreset.matching(m.selected!.pattern)?.id, "trap")
        XCTAssertEqual(m.doc.sections[0].pattern, before.sections[0].pattern)   // other sections untouched
        undo.undo()
        var expected = before
        expected.updated = m.doc.updated
        XCTAssertEqual(m.doc, expected)
        m.undoManager = nil
        m.setProgression(ChordProgression.major.first { $0.numerals == "1564" }!)
        XCTAssertEqual(m.selected?.chords, ["C", "G", "Am", "F"])
        m.setPart("bass", on: false)
        XCTAssertTrue(m.selected!.mute.contains("bass"))
        m.setPart("bass", on: false)   // already off: no second toggle
        XCTAssertTrue(m.selected!.mute.contains("bass"))
        m.setPart("bass", on: true)
        XCTAssertFalse(m.selected!.mute.contains("bass"))
    }

    @MainActor
    func testDraggingASectionsEdgeIsOneUndoStep() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.undoManager = undo
        let id = m.doc.sections[2].id
        undo.beginUndoGrouping()
        let g = m.beginGesture()
        for n in [9, 10, 11, 12, 0] { m.setBars(id, n, gesture: g) }   // dragged past the start: one bar at least
        m.endGesture()
        undo.endUndoGrouping()
        XCTAssertEqual(m.doc.sections[2].bars, 1)
        undo.undo()
        XCTAssertEqual(m.doc.sections[2].bars, 8)
    }

    // MARK: schedule

    func testTheTemplateIsTheTestBeatAndEveryHitIsOnTheGrid() {
        let d = BeatDocument.template(.boomBap, seed: 1)
        XCTAssertEqual(d.sections.map(\.bars), [4, 16, 8, 4])
        XCTAssertEqual(d.tempo, 90)
        XCTAssertEqual(d.swing, 0.57)
        for s in d.sections {
            for (_, row) in s.pattern.hits {
                XCTAssertTrue(row.allSatisfy { $0.step >= 0 && $0.step < s.pattern.bars * 16 })
                XCTAssertEqual(row.map(\.step), row.map(\.step).sorted())
            }
        }
        // the ghost snare of the prototype is a cell now (bar 2, step 15), not a hidden rule
        XCTAssertEqual(d.sections[1].pattern.hit("snare", 31)?.vel, 0.23)
    }

    func testStepsSwingAndSectionsLandWhereTheyShould() {
        var d = plain()
        d.swing = 0.6
        let s = BeatScheduler().build(d)
        let sf = BeatScheduler.stepFrames(tempo: 120)   // 6000 frames a 16th at 48 kHz
        XCTAssertEqual(sf, 6000)
        let kicks = s.events.filter { $0.row == 0 }.map(\.frame)
        // the verse starts at bar 2; step 7 is late by (0.6 - 0.5) * 2 of a step
        XCTAssertEqual(Array(kicks.prefix(3)), [2 * 16 * 6000, 2 * 16 * 6000 + 7 * 6000 + 1200, 3 * 16 * 6000])
        XCTAssertEqual(s.sectionStarts, [0, 2 * 16 * 6000, 4 * 16 * 6000])
        XCTAssertEqual(s.lengthFrames, 4 * 16 * 6000)
        XCTAssertEqual(s.events.map(\.frame), s.events.map(\.frame).sorted())
    }

    func testChordsHoldRestAndMutedRowsStaySilent() {
        var d = plain()
        d.sections[1].chords = ["G13", nil, Chord.noChord, nil]
        d.sections[1].bars = 4
        d.sections[0].mute = ["bass", "kick"]
        let s = BeatScheduler().build(d)
        let bar = 16 * 6000
        func keys(inBar b: Int) -> Int { s.events.filter { $0.row == 2 && $0.frame >= b * bar && $0.frame < (b + 1) * bar }.count }
        func bass(inBar b: Int) -> Int { s.events.filter { $0.row == 3 && $0.frame >= b * bar && $0.frame < (b + 1) * bar }.count }
        XCTAssertEqual(bass(inBar: 0), 0)                 // muted in the intro
        XCTAssertGreaterThan(keys(inBar: 0), 0)
        XCTAssertEqual(s.events.filter { $0.row == 0 && $0.frame < 2 * bar }.count, 0)   // kick muted in the intro
        XCTAssertGreaterThan(keys(inBar: 3), 0)           // G13 held over the null
        XCTAssertEqual(keys(inBar: 4), 0)                 // N.C.
        XCTAssertEqual(keys(inBar: 5), 0)                 // a hold after a rest still rests
        XCTAssertEqual(bass(inBar: 4), 0)
    }

    func testTheSameBeatAlwaysSoundsTheSame() {
        let d = BeatDocument.template(.boomBap, seed: 42)
        let a = BeatScheduler().build(d), b = BeatScheduler().build(d)
        XCTAssertEqual(a.events.map(\.frame), b.events.map(\.frame))
        XCTAssertEqual(a.events.map(\.gainL), b.events.map(\.gainL))
        // humanize nudges by hit, not by render order: an edit in one bar moves nothing in another
        var e = d
        e.sections[1].pattern.set("kick", 3, 0.5)
        let c = BeatScheduler().build(e)
        let firstVerseBar = a.sectionStarts[1]
        XCTAssertEqual(a.events.filter { $0.frame < firstVerseBar }.map(\.frame), c.events.filter { $0.frame < firstVerseBar }.map(\.frame))
        // and a different seed humanizes differently
        XCTAssertNotEqual(BeatScheduler().build(BeatDocument.template(.boomBap, seed: 43)).events.map(\.frame), a.events.map(\.frame))
    }

    // MARK: instruments

    func testDefaultInstrumentSamplesMatchTheOriginalSynthsAcrossBuilds() throws {
        let doc = instrumentBeat()
        let a = BeatScheduler().build(doc)
        let b = BeatScheduler().build(doc)
        XCTAssertTrue(a.warnings.isEmpty)
        XCTAssertEqual(a.voices.map(pcm), b.voices.map(pcm))

        let keys = try firstVoice(in: a, row: 0)
        let bass = try firstVoice(in: a, row: 1)
        let chord = try XCTUnwrap(Chord("C"))
        let midi = try XCTUnwrap(chord.voicing.first)
        XCTAssertEqual(pcm(keys), pcm(BeatVoices.ep(midi: midi, held: 2 * 6000 - 960, vel: 14.0 / 16)))
        XCTAssertEqual(pcm(bass), pcm(BeatVoices.bass(midi: chord.bassNote, held: 16 * 6000 - 480, vel: 1.0)))
    }

    func testTinySoundFontRendersDeterministicStereoWithARelease() throws {
        let directory = try temporarySoundFonts()
        try sineSoundFont().write(to: directory.appendingPathComponent("sine.sf2"))
        let bank = BeatSoundBank(directory: directory)
        let selection = bank.resolve("sf2:sine.sf2:0")
        let render = bank.makeRenderer(selection, for: .keys)
        let first = render(60, 4800, 0.8)
        _ = render(72, 1200, 0.5)
        let again = render(60, 4800, 0.8)

        XCTAssertNil(first.warning)
        XCTAssertNil(again.warning)
        XCTAssertEqual(first.voice.channels, 2)
        XCTAssertGreaterThan(first.voice.frames, 4800)
        XCTAssertLessThanOrEqual(first.voice.frames, 4800 + BeatVoices.frames(0.4))
        XCTAssertGreaterThan(first.voice.peak, 0.01)
        XCTAssertGreaterThan(abs(first.voice.data[2 * 4816]), 0.0001)
        XCTAssertEqual(first.voice.data[2 * first.voice.frames - 1], 0)
        XCTAssertEqual(pcm(first.voice), pcm(again.voice))
        XCTAssertEqual(bank.fingerprint(for: "sf2:sine.sf2"), selection.fingerprint)
        XCTAssertNotEqual(bank.fingerprint(for: "sf2:sine.sf2:1"), selection.fingerprint)

        let missingPreset = bank.makeRenderer(bank.resolve("sf2:sine.sf2:1"), for: .bass)(36, 4800, 1)
        XCTAssertNotNil(missingPreset.warning)
        XCTAssertEqual(pcm(missingPreset.voice), pcm(BeatVoices.bass(midi: 36, held: 4800)))
    }

    func testInstrumentCacheAndExportHashFollowTheSoundAndItsContents() throws {
        let directory = try temporarySoundFonts()
        let file = directory.appendingPathComponent("test.sf2")
        try sineSoundFont().write(to: file)
        let bank = BeatSoundBank(directory: directory)
        let scheduler = BeatScheduler(soundBank: bank)
        var doc = instrumentBeat()
        let defaultHash = BeatModel.hash(doc, soundBank: bank)
        let defaultKeys = try firstVoice(in: scheduler.build(doc), row: 0)

        doc.keys.sound = "sf2:test.sf2:0"
        let sampled = scheduler.build(doc)
        let firstKeys = try firstVoice(in: sampled, row: 0)
        XCTAssertTrue(sampled.warnings.isEmpty)
        XCTAssertNotEqual(pcm(firstKeys), pcm(defaultKeys))
        let cachedKeys = try firstVoice(in: scheduler.build(doc), row: 0)
        XCTAssertTrue(cachedKeys === firstKeys)
        let firstHash = BeatModel.hash(doc, soundBank: bank)
        XCTAssertNotEqual(firstHash, defaultHash)

        let original = try FileManager.default.attributesOfItem(atPath: file.path)
        let date = try XCTUnwrap(original[.modificationDate] as? Date)
        let changed = sineSoundFont(amplitude: 8000)
        XCTAssertEqual(changed.count, original[.size] as? Int)
        try changed.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let rebuilt = scheduler.build(doc)
        let changedKeys = try firstVoice(in: rebuilt, row: 0)
        XCTAssertTrue(rebuilt.warnings.isEmpty)
        XCTAssertFalse(changedKeys === firstKeys)
        XCTAssertNotEqual(pcm(changedKeys), pcm(firstKeys))
        XCTAssertNotEqual(BeatModel.hash(doc, soundBank: bank), firstHash)

        doc.keys.sound = "ep"
        doc.bass.sound = "sf2:test.sf2:0"
        let withSampledBass = scheduler.build(doc)
        let bass = try firstVoice(in: withSampledBass, row: 1)
        XCTAssertTrue(withSampledBass.warnings.isEmpty)
        XCTAssertEqual(pcm(try firstVoice(in: withSampledBass, row: 0)), pcm(defaultKeys))
        XCTAssertEqual(bass.channels, 2)
        XCTAssertGreaterThan(bass.peak, 0.01)
        XCTAssertNotEqual(BeatModel.hash(doc, soundBank: bank), defaultHash)
    }

    func testSoundFontSelectionRejectsUnsafePathsAndListsOnlyRegularBanks() throws {
        let parent = try temporarySoundFonts()
        let directory = parent.appendingPathComponent("fonts", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = sineSoundFont()
        let outside = parent.appendingPathComponent("evil.sf2")
        try fixture.write(to: outside)
        for name in ["z.sf2", "a.SF2", "readme.txt"] {
            try fixture.write(to: directory.appendingPathComponent(name))
        }
        let symlink = directory.appendingPathComponent("linked.sf2")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)
        XCTAssertEqual(BeatSoundBank.availableSoundFonts(in: directory), ["a.SF2", "z.sf2"])

        let bank = BeatSoundBank(directory: directory)
        var doc = instrumentBeat()
        doc.keys.sound = "  sf2:z.sf2:0 \n"
        doc.bass.sound = " finger-bass "
        XCTAssertEqual(doc.sanitized(soundBank: bank).keys.sound, "sf2:z.sf2:0")
        XCTAssertEqual(doc.sanitized(soundBank: bank).bass.sound, "finger-bass")
        for unsafe in ["sf2:../evil.sf2", "sf2:/abs.sf2", "sf2:linked.sf2", "sf2:sub\\z.sf2", "sf2:z\0.sf2",
                       "sf2:", "sf2:readme.txt", "sf2:z.sf2:-1", "sf2:z.sf2:abc", "unknown"] {
            doc.keys.sound = unsafe
            doc.bass.sound = unsafe
            let sanitized = doc.sanitized(soundBank: bank)
            XCTAssertEqual(sanitized.keys.sound, "ep", unsafe)
            XCTAssertEqual(sanitized.bass.sound, "808", unsafe)
        }

        let scheduler = BeatScheduler(soundBank: bank)
        for unsafe in ["sf2:../evil.sf2", "sf2:/abs.sf2", "sf2:linked.sf2"] {
            doc.keys.sound = unsafe
            doc.bass.sound = "808"
            let snapshot = scheduler.build(doc)
            XCTAssertEqual(snapshot.warnings.count, 1, unsafe)
            XCTAssertGreaterThan(try firstVoice(in: snapshot, row: 0).peak, 0.01)
        }
    }

    func testATestRunHasASoundFontFolderOfItsOwn() throws {
        let name = "AFTERTAKE_SOUNDFONTS"
        let previous = ProcessInfo.processInfo.environment[name]
        defer { if let previous { setenv(name, previous, 1) } else { unsetenv(name) } }
        let directory = try temporarySoundFonts()
        try sineSoundFont().write(to: directory.appendingPathComponent("own.sf2"))
        setenv(name, directory.path, 1)
        XCTAssertEqual(BeatSoundBank.soundfontsDirectory.standardizedFileURL.path, directory.standardizedFileURL.path)
        XCTAssertEqual(BeatSoundBank.availableSoundFonts(), ["own.sf2"])
        XCTAssertEqual(BeatSoundBank().directory.standardizedFileURL.path, directory.standardizedFileURL.path)
        for unset in [nil, ""] as [String?] {
            if let unset { setenv(name, unset, 1) } else { unsetenv(name) }
            XCTAssertTrue(BeatSoundBank.soundfontsDirectory.path.hasSuffix("/Library/Application Support/AfterTake/soundfonts"))
        }
    }

    func testMissingAndCorruptSoundFontsWarnAndUseSynths() throws {
        let directory = try temporarySoundFonts()
        try sineSoundFont(instrument: 1).write(to: directory.appendingPathComponent("corrupt.sf2"))
        try sineSoundFont(sampleEndOffset: 256).write(to: directory.appendingPathComponent("bad-sample.sf2"))
        let scheduler = BeatScheduler(soundBank: BeatSoundBank(directory: directory))
        var doc = instrumentBeat()
        let synths = scheduler.build(doc)
        doc.keys.sound = "sf2:does-not-exist.sf2"
        doc.bass.sound = "sf2:corrupt.sf2"
        let fallback = scheduler.build(doc)
        XCTAssertEqual(fallback.warnings.count, 2)
        XCTAssertTrue(fallback.warnings.contains { $0.contains("does-not-exist.sf2") })
        XCTAssertTrue(fallback.warnings.contains { $0.contains("corrupt.sf2") })
        XCTAssertEqual(fallback.voices.map(pcm), synths.voices.map(pcm))
        XCTAssertTrue(fallback.voices.allSatisfy { $0.peak > 0.01 })

        try sineSoundFont().write(to: directory.appendingPathComponent("does-not-exist.sf2"))
        let recovered = scheduler.build(doc)
        XCTAssertEqual(recovered.warnings.count, 1)
        XCTAssertGreaterThan(try firstVoice(in: recovered, row: 0).peak, 0.01)
        XCTAssertNotEqual(pcm(try firstVoice(in: recovered, row: 0)), pcm(try firstVoice(in: synths, row: 0)))

        doc.keys.sound = "ep"
        doc.bass.sound = "sf2:bad-sample.sf2"
        let invalidSample = scheduler.build(doc)
        XCTAssertEqual(invalidSample.warnings.count, 1)
        XCTAssertEqual(invalidSample.voices.map(pcm), synths.voices.map(pcm))
    }

    func testBuiltInDLSPianoRendersOrFallsBack() throws {
        let directory = try temporarySoundFonts()
        let bank = BeatSoundBank(directory: directory)
        let render = bank.makeRenderer(bank.resolve("piano"), for: .keys)
        let note = render(60, 4800, 0.8)
        XCTAssertGreaterThan(note.voice.peak, 0)
        XCTAssertTrue(UnsafeBufferPointer(start: note.voice.data, count: note.voice.frames * note.voice.channels).allSatisfy(\.isFinite))
        if note.warning == nil {
            XCTAssertTrue(FileManager.default.fileExists(atPath: BeatSoundBank.dlsURL.path))
            XCTAssertEqual(note.voice.channels, 2)
            XCTAssertEqual(note.voice.frames, 4800 + BeatVoices.frames(0.65))
            XCTAssertEqual(note.voice.data[note.voice.frames * 2 - 1], 0)
            let next = render(64, 2400, 0.6)
            XCTAssertNil(next.warning)
            XCTAssertGreaterThan(next.voice.peak, 0)
        } else {
            XCTAssertEqual(pcm(note.voice), pcm(BeatVoices.ep(midi: 60, held: 4800, vel: 0.8)))
        }

        let absent = BeatSoundBank(directory: directory, dlsURL: directory.appendingPathComponent("absent.dls"))
        XCTAssertEqual(absent.fingerprint(for: "upright-bass"), "synth")
        let bass = absent.makeRenderer(absent.resolve("upright-bass"), for: .bass)(36, 4800, 0.8)
        XCTAssertNotNil(bass.warning)
        XCTAssertEqual(pcm(bass.voice), pcm(BeatVoices.bass(midi: 36, held: 4800, vel: 0.8)))
    }

    @MainActor
    func testInstrumentEditsAreUndoableAndWarningsReachTheModel() throws {
        let root = tempBeat()
        ProjectFiles(root: root).write(instrumentBeat(), "beat.json")
        let bank = BeatSoundBank(directory: try temporarySoundFonts())
        let model = BeatModel(root: root, title: "t", soundBank: bank)
        defer { model.close() }
        model.player.headless = true
        model.previewOnPick = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.attachUndo(undo)

        undo.beginUndoGrouping()
        model.setKeysSound(" sf2:missing-keys.sf2 ")
        model.setBassSound("sf2:missing-bass.sf2")
        undo.endUndoGrouping()
        XCTAssertEqual(model.doc.keys.sound, "sf2:missing-keys.sf2")
        XCTAssertEqual(model.doc.bass.sound, "sf2:missing-bass.sf2")
        XCTAssertFalse(model.playing)
        waitUntil { model.status.contains("missing-keys.sf2") && model.status.contains("missing-bass.sf2") }

        model.undo()
        XCTAssertEqual(model.doc.keys.sound, "ep")
        XCTAssertEqual(model.doc.bass.sound, "808")
        waitUntil { model.status.isEmpty }
    }

    func testAPatternTilesAndResizes() {
        var p = DrumPattern(bars: 1, hits: ["kick": [StepHit(step: 0, vel: 1), StepHit(step: 10, vel: 0.8)]])
        p.resize(2)
        XCTAssertEqual(p.hits["kick"]?.map(\.step), [0, 10, 16, 26])
        p.set("kick", 26, nil)
        p.resize(1)
        XCTAssertEqual(p.hits["kick"]?.map(\.step), [0, 10])
        p.set("kick", 0, nil); p.set("kick", 10, nil)
        XCTAssertNil(p.hits["kick"])
    }

    func testHumanizeNeverPullsAHitBeforeItsSectionStarts() {
        // a loop starts its cursor at the section's first frame: a downbeat nudged a few ms early was skipped on
        // every wrap (DeepSeek, p1 review)
        for seed in 1...12 {
            let s = BeatScheduler().build(BeatDocument.template(.boomBap, seed: seed))
            for (i, start) in s.sectionStarts.dropLast().enumerated() {
                let end = s.sectionStarts[i + 1]
                // anything within 400 frames (8 ms) before the start would be a hit of this section nudged early
                let firstInSection = s.events.filter { $0.frame >= start - 400 && $0.frame < end }.map(\.frame).min() ?? start
                XCTAssertGreaterThanOrEqual(firstInSection, start, "seed \(seed) section \(i)")
            }
        }
    }

    // MARK: mixer

    func testALoopWrapsAtItsExactFrameSoEveryDownbeatIsOnTime() {
        // one kick on beat 1 of a one-bar section, nothing else; loop the section and find each kick's onset
        var d = plain()
        d.sections = [BeatSection(id: "a", name: "a", bars: 1, pattern: DrumPattern(bars: 1, hits: ["kick": [StepHit(step: 0, vel: 1)]]),
                                  chords: [Chord.noChord])]
        let s = BeatScheduler().build(d)
        let m = BeatMixer()
        m.install(s)
        m.setLoop(0..<s.lengthFrames)
        m.play()
        let bar = s.lengthFrames   // 96000 frames
        let out = render(m, frames: bar * 3 + 5000)
        let onsets = onsetFrames(out, threshold: 0.05)
        XCTAssertGreaterThanOrEqual(onsets.count, 3)
        for (a, b) in zip(onsets, onsets.dropFirst()) { XCTAssertEqual(b - a, bar) }   // no 10 ms seam, no drift
    }

    func testTheLimiterTurnsPeaksDownWithoutCuttingThem() {
        var lim = Limiter()
        var maxOut: Float = 0
        var ratios: [Float] = []
        for i in 0..<48000 {
            let x = Float(sin(Double(i) * 2 * .pi * 100 / 48000)) * 2.5   // 8 dB over the ceiling
            var l = x, r = x
            lim.process(&l, &r)
            maxOut = max(maxOut, abs(l))
            // the sample coming out now went in `lookahead` samples ago
            let input = Float(sin(Double(i - Limiter.lookahead) * 2 * .pi * 100 / 48000)) * 2.5
            if i > 24000, abs(input) > 1 { ratios.append(l / input) }
        }
        XCTAssertLessThanOrEqual(maxOut, Limiter.ceiling + 1e-6)
        // the wave keeps its shape: a steady gain, not a flattened top
        let spread = (ratios.max() ?? 0) - (ratios.min() ?? 0)
        XCTAssertLessThan(spread, 0.02)
    }

    func testTheExportIsTheBeatAsItPlaysAndNeverClips() throws {
        let d = BeatDocument.template(.boomBap, seed: 5)
        let s = BeatScheduler().build(d)
        let a = BeatMixer.renderAll(s), b = BeatMixer.renderAll(s)
        XCTAssertEqual(a.count, s.totalFrames * 2)
        XCTAssertEqual(a, b)
        let peak = a.map(abs).max() ?? 0
        XCTAssertLessThanOrEqual(peak, Limiter.ceiling + 1e-6)
        XCTAssertGreaterThan(peak, 0.5)   // a beat, not silence
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("beat-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try WAV.write24(url, interleaved: Array(a.prefix(48000 * 2)), channels: 2, sampleRate: 48000)
        let f = try AVAudioFile(forReading: url)
        XCTAssertEqual(f.length, 48000)
        XCTAssertEqual(f.fileFormat.sampleRate, 48000)
        XCTAssertEqual(f.fileFormat.channelCount, 2)
    }

    func testTheExportNameFollowsTheMusicNotTheSaveTime() {
        var d = BeatDocument.template(.boomBap, seed: 9)
        let h = BeatModel.hash(d)
        d.updated = "2030-01-01T00:00:00.000+09:00"
        XCTAssertEqual(BeatModel.hash(d), h)
        d.tempo = 91
        XCTAssertNotEqual(BeatModel.hash(d), h)
        XCTAssertEqual(h.count, 12)
    }

    func testABeatFromDiskIsPutInRangeBeforeItPlays() {
        // tempo 0 trapped the frame math; a 0-bar section made an empty loop that spun under the audio lock (Codex)
        var d = BeatDocument.template(.boomBap, seed: 1)
        d.tempo = 0
        d.swing = .nan
        d.sections[0].bars = 0
        d.sections[1].pattern.bars = 3
        d.sections[1].pattern.hits["kick"] = [StepHit(step: 70, vel: 2), StepHit(step: 0, vel: 1), StepHit(step: 0, vel: 0.5)]
        d.sections[2].chords = []
        let s = d.sanitized()
        XCTAssertEqual(s.tempo, BeatDocument.tempoRange.lowerBound)
        XCTAssertEqual(s.swing, 0.5)
        XCTAssertEqual(s.sections[0].bars, 1)
        XCTAssertEqual(s.sections[1].pattern.bars, 2)
        XCTAssertEqual(s.sections[1].pattern.hits["kick"]?.map(\.step), [0])   // out of range and the repeat dropped
        XCTAssertEqual(s.sections[2].chords.count, 1)
        _ = BeatScheduler().build(s)   // builds without trapping
        let good = BeatDocument.template(.boomBap, seed: 4)
        XCTAssertEqual(good.sanitized(), good)   // a beat the editor made comes through unchanged
    }

    func testAnEmptyLoopNeverHoldsTheAudioThread() {
        let s = BeatScheduler().build(plain())
        let m = BeatMixer()
        m.install(s, loop: .some(0..<0))
        m.play()
        _ = render(m, frames: 4096)            // returns (an empty loop used to spin under the lock)
        m.seek(100, loop: .some(500..<500))
        _ = render(m, frames: 4096)
        XCTAssertNil(m.isLooping)
    }

    func testEveryDrumEndsAtSilence() {
        for (sound, _) in BeatVoices.drumSounds {
            let v = BeatVoices.drum(sound)
            XCTAssertEqual(v.data[v.frames - 1], 0, sound)                 // the kick used to stop at a quarter level
            let tail = (0..<48).map { abs(v.data[v.frames - 48 + $0]) }
            XCTAssertLessThan(tail.max() ?? 1, 0.05, sound)
        }
    }

    func testTheExportEndsWhenTheLastSoundDoes() {
        var dryDoc = BeatDocument.template(.lofi, seed: 2)
        dryDoc.room = 0
        let sDry = BeatScheduler().build(dryDoc)
        let lastDryEnd = sDry.events.map { $0.frame + sDry.voices[Int($0.voice)].frames }.max()!
        XCTAssertEqual(sDry.totalFrames, max(sDry.lengthFrames, lastDryEnd))

        let s = BeatScheduler().build(BeatDocument.template(.lofi, seed: 2))
        let lastEnd = s.events.map { $0.frame + s.voices[Int($0.voice)].frames }.max()!
        let lastWetEnd = s.events.compactMap { e -> Int? in
            let r = Int(e.row)
            guard r >= 0 && r < s.rowRoomSend.count && s.rowRoomSend[r] > 0 else { return nil }
            return e.frame + s.voices[Int(e.voice)].frames + BeatRoomIR.frames
        }.max()!
        let expectedEnd = max(lastEnd, min(s.lengthFrames + Int(BeatVoices.sampleRate * 1.6), lastWetEnd))
        XCTAssertEqual(s.totalFrames, max(s.lengthFrames, expectedEnd))
        XCTAssertLessThan(s.totalFrames - s.lengthFrames, Int(BeatMixer.sampleRate * 2))   // not 3 s of silence
    }

    func testSwappingTwoSectionsOfTheSameLengthMovesThePlayHeadWithItsSection() {
        var d = BeatDocument.template(.boomBap, seed: 1)
        d.sections[2].bars = 16   // 후렴 as long as 1절
        var e = d
        e.sections.swapAt(1, 2)
        let a = BeatScheduler().build(d), b = BeatScheduler().build(e)
        XCTAssertEqual(a.sectionStarts, b.sectionStarts)    // the same boundaries...
        XCTAssertTrue(BeatModel.timeBaseChanged((a, d), (b, e)))   // ...but the music moved
        let inVerse = a.sectionStarts[1] + 1000
        XCTAssertEqual(BeatModel.remap(from: (a, d), to: (b, e))(inVerse), b.sectionStarts[2] + 1000)
        XCTAssertFalse(BeatModel.timeBaseChanged((a, d), (a, d)))
    }

    /// One hat on step 1 (the 16th swing moves) of a 1-bar section, nothing else.
    private func oneSwungHat(swing: Double) -> BeatDocument {
        var d = plain()
        d.swing = swing
        d.sections = [BeatSection(id: "a", name: "a", bars: 1, pattern: DrumPattern(bars: 1, hits: ["hat": [StepHit(step: 1, vel: 1)]]),
                                  chords: [Chord.noChord])]
        return d
    }

    func testASwingChangeWhilePlayingNeitherRepeatsNorSkipsAHit() {
        let straight = BeatScheduler().build(oneSwungHat(swing: 0.5))   // the hat at 6000
        let swung = BeatScheduler().build(oneSwungHat(swing: 0.64))     // at 6000 + 0.28 * 6000 = 7680
        XCTAssertEqual(straight.events.map(\.frame), [6000])
        XCTAssertEqual(swung.events.map(\.frame), [7680])
        // heard at 6000, then swing moves it ahead of the play head: not again
        let m = BeatMixer()
        m.install(straight)
        m.play()
        _ = render(m, frames: 6500)
        XCTAssertEqual(m.activeVoices, 1)
        m.install(swung, retimed: true)
        _ = render(m, frames: 1600)   // past 7680
        XCTAssertEqual(m.activeVoices, 1)          // the first hat still rings; no second one
        // not heard yet at 7000, then swing moves it behind the play head: it plays now, not never
        let n = BeatMixer()
        n.install(swung)
        n.play()
        _ = render(n, frames: 7000)
        XCTAssertEqual(n.activeVoices, 0)
        n.install(straight, retimed: true)
        _ = render(n, frames: 512)
        XCTAssertEqual(n.activeVoices, 1)
    }

    func testTheBassOnTheKickLandsWithTheKick() {
        let d = BeatDocument.template(.boomBap, seed: 21)   // humanize on, bass 킥 따라
        let s = BeatScheduler().build(d)
        let kickRow: Int16 = 0, bassRow = Int16(d.tracks.count + 1)
        let kicks = Dictionary(s.events.filter { $0.row == kickRow }.map { ($0.step, $0.frame) }, uniquingKeysWith: { a, _ in a })
        let bass = s.events.filter { $0.row == bassRow }
        XCTAssertFalse(bass.isEmpty)
        for b in bass { if let k = kicks[b.step] { XCTAssertEqual(b.frame, k) } }   // the same nudge: no flam
    }

    // MARK: model

    @MainActor
    func testEditsUndoAsOneStepPerGestureAndAreSaved() throws {
        let dir = tempBeat()
        let m = BeatModel(root: dir, title: "t")
        defer { m.close() }
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.undoManager = undo
        m.selectedSectionID = m.doc.sections[1].id
        let before = m.doc
        undo.beginUndoGrouping()
        let g = m.beginGesture()
        m.toggleStep("kick", 3, gesture: g, on: true)
        m.toggleStep("kick", 4, gesture: g, on: true)
        m.endGesture()
        undo.endUndoGrouping()
        XCTAssertNotNil(m.doc.sections[1].pattern.hit("kick", 4))
        undo.undo()
        XCTAssertEqual(m.doc.sections[1].pattern, before.sections[1].pattern)
        undo.redo()
        XCTAssertNotNil(m.doc.sections[1].pattern.hit("kick", 3))
        m.flush()
        let saved = try JSONDecoder().decode(BeatDocument.self, from: Data(contentsOf: dir.appendingPathComponent("beat.json")))
        XCTAssertEqual(saved.sections[1].pattern, m.doc.sections[1].pattern)
    }

    @MainActor
    func testASaveThatFailsSaysSo() throws {
        let dir = tempBeat()
        let m = BeatModel(root: dir, title: "t")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            m.close()
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)   // read-only folder
        m.selectedSectionID = m.doc.sections[1].id
        m.toggleStep("kick", 5, on: true)
        m.flush()
        XCTAssertTrue(m.status.contains("beat.json"))
    }

    @MainActor
    func testADuplicatedSectionIsEditedOnItsOwn() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        let verse = m.doc.sections[1].id
        m.duplicateSection(verse)
        XCTAssertEqual(m.doc.sections.count, 5)
        XCTAssertEqual(m.selectedSectionID, m.doc.sections[2].id)
        m.toggleStep("kick", 5, on: true)
        XCTAssertNotNil(m.doc.sections[2].pattern.hit("kick", 5))
        XCTAssertNil(m.doc.sections[1].pattern.hit("kick", 5))
    }

    @MainActor
    func testJumpingToASectionTheSnapshotDoesNotHaveYetIsSafe() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        m.toggleLoop()
        m.select(m.doc.sections.last!.id)
        m.addSection("브릿지")
        m.addSection("후주")          // two sections the playing snapshot doesn't have yet
        m.jump(toSection: m.selectedSectionID)
        m.goToStart()
        XCTAssertGreaterThanOrEqual(m.player.mixer.renderFrame, 0)
    }

    @MainActor
    func testATempoChangeKeepsThePlayHeadInTheSameBar() {
        let d = BeatDocument.template(.boomBap, seed: 3)
        var e = d
        e.tempo = 120
        let a = BeatScheduler().build(d), b = BeatScheduler().build(e)
        let map = BeatModel.remap(from: (a, d), to: (b, e))
        // bar 6, step 8 (the verse's third bar, halfway)
        let frame = Int((Double(5 * 16 + 8) * a.stepFrames).rounded())
        let moved = map(frame)
        XCTAssertEqual(Double(moved) / b.stepFrames, Double(5 * 16 + 8), accuracy: 0.01)
        // a section removed before it: the same place in the same section
        var f = d
        f.sections.remove(at: 0)
        let c = BeatScheduler().build(f)
        let shifted = BeatModel.remap(from: (a, d), to: (c, f))(frame)
        XCTAssertEqual(Double(shifted) / c.stepFrames, Double(1 * 16 + 8), accuracy: 0.01)
    }

    @MainActor
    func testGoToStartGoesToZeroAndEndsALoopNotAtZero() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        m.player.headless = true
        waitUntil { m.player.mixer.snapshot != nil }

        // looping 1절 (starts at bar 4): 처음으로 goes to 0:00 and ends the loop
        m.select(m.doc.sections[1].id)
        m.toggleLoop()
        XCTAssertTrue(m.looping)
        m.jump(toSection: m.doc.sections[1].id)
        XCTAssertGreaterThan(m.player.mixer.renderFrame, 0)
        m.goToStart()
        XCTAssertFalse(m.looping)
        XCTAssertEqual(m.player.mixer.renderFrame, 0)

        // looping 전주 (starts at 0:00): 처음으로 goes to 0:00 and keeps the loop
        m.select(m.doc.sections[0].id)
        m.toggleLoop()
        XCTAssertTrue(m.looping)
        m.seek(bar: 2)
        XCTAssertGreaterThan(m.player.mixer.renderFrame, 0)
        m.goToStart()
        XCTAssertTrue(m.looping)
        XCTAssertEqual(m.player.mixer.renderFrame, 0)
    }

    @MainActor
    func testPickingACardPlaysTheNewPatternsFirstBeatAndJumpsFromAnotherSection() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        m.setPattern(DrumPreset.named("none"))
        m.setPart("keys", on: false)
        m.setPart("bass", on: false)
        waitUntil {
            guard let s = m.player.mixer.snapshot, s.sectionStarts.count > 2 else { return false }
            let a = s.sectionStarts[1], b = s.sectionStarts[2]
            return !s.events.contains { $0.frame >= a && $0.frame < b }
        }

        // stopped: picking a card waits for the new build, loops, and plays beat 1 of the new pattern
        m.previewOnPick = true
        m.setPattern(DrumPreset.named("four"))
        waitUntil { m.player.mixer.isActivelyPlaying }
        XCTAssertTrue(m.looping)
        XCTAssertTrue(m.playing)
        let snap1 = m.player.mixer.snapshot!
        XCTAssertEqual(m.player.mixer.renderFrame, snap1.sectionStarts[1])
        let out = render(m.player.mixer, frames: 2048)
        XCTAssertGreaterThan(out.map(abs).max() ?? 0, 0.1)

        // playing another section (전주): picking a card in 1절 moves playback to 1절
        m.togglePlay()
        m.toggleLoop()
        XCTAssertFalse(m.looping)
        m.seek(bar: 0)
        m.togglePlay()
        waitUntil { m.player.mixer.isActivelyPlaying }
        m.select(m.doc.sections[1].id)
        let prevID = snap1.id
        m.setPattern(DrumPreset.named("trap"))
        waitUntil { (m.player.mixer.snapshot?.id ?? 0) > prevID }
        let snap2 = m.player.mixer.snapshot!
        XCTAssertFalse(m.looping)
        XCTAssertGreaterThanOrEqual(m.player.mixer.renderFrame, snap2.sectionStarts[1])
        XCTAssertLessThan(m.player.mixer.renderFrame, snap2.sectionStarts[2])
    }

    @MainActor
    func testExportStatusTracksWhetherTheBeatChangedSinceSave() {
        let dir = tempBeat(barsPerSection: 1)
        let m = BeatModel(root: dir, title: "t")
        defer { m.close() }
        XCTAssertFalse(m.isCurrentExported)
        XCTAssertNil(m.currentExportURL)

        m.exportBase()
        waitUntil(10) { !m.exporting }
        XCTAssertTrue(m.isCurrentExported)
        XCTAssertNotNil(m.currentExportURL)
        let savedURL = m.lastExport
        XCTAssertNotNil(savedURL)

        m.setTempo(95)
        XCTAssertFalse(m.isCurrentExported)
        XCTAssertNil(m.currentExportURL)
        XCTAssertEqual(m.lastExport, savedURL)

        m.flush()
        let reopened = BeatModel(root: dir, title: "t")
        defer { reopened.close() }
        XCTAssertEqual(reopened.lastExport?.resolvingSymlinksInPath(), savedURL?.resolvingSymlinksInPath())
        XCTAssertFalse(reopened.isCurrentExported)
        reopened.setTempo(90)
        XCTAssertTrue(reopened.isCurrentExported)
    }

    // MARK: easy mode (2026-12-04 beginner UX)

    func testVibesAreSaneAndBoomBapMatchesHiphop() {
        var ids = Set<String>()
        for v in BeatVibe.all {
            XCTAssertTrue(ids.insert(v.id).inserted, v.id)
            let d = v.makeDocument(seed: 1)
            XCTAssertEqual(d.sanitized(), d, v.id)
            XCTAssertEqual(d.sections.count, 4, v.id)
            let q = BeatEnergy.density(of: d.sections[0])
            let n = BeatEnergy.density(of: d.sections[1])
            let f = BeatEnergy.density(of: d.sections[2])
            XCTAssertLessThan(q, n, "\(v.id) quiet < normal")
            XCTAssertLessThan(n, f, "\(v.id) normal < full")
            XCTAssertEqual(v.energy(of: d.sections[0]), .quiet, v.id)
            XCTAssertEqual(v.energy(of: d.sections[1]), .normal, v.id)
            XCTAssertEqual(v.energy(of: d.sections[2]), .full, v.id)
            XCTAssertEqual(BeatVibe.matching(d)?.id, v.id)
        }

        let boom = BeatDocument.template(.boomBap, seed: 1)
        let hiphop = BeatVibe.named("hiphop").makeDocument(seed: 1)
        XCTAssertEqual(boom.tempo, hiphop.tempo)
        XCTAssertEqual(boom.swing, hiphop.swing)
        XCTAssertEqual(boom.key, hiphop.key)
        XCTAssertEqual(boom.keys, hiphop.keys)
        XCTAssertEqual(boom.bass, hiphop.bass)
        XCTAssertEqual(boom.sections.map(\.name), hiphop.sections.map(\.name))
        XCTAssertEqual(boom.sections.map(\.bars), hiphop.sections.map(\.bars))
        XCTAssertEqual(boom.sections.map(\.pattern), hiphop.sections.map(\.pattern))
        XCTAssertEqual(boom.sections.map(\.chords), hiphop.sections.map(\.chords))
        XCTAssertEqual(boom.sections.map(\.mute), hiphop.sections.map(\.mute))
        XCTAssertEqual(BeatVibe.matching(boom)?.id, "hiphop")
    }

    @MainActor
    func testEasyModeVibeMoodEnergyAndLengthAreSingleUndoSteps() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.attachUndo(undo)

        // setMood changes key.mode AND chords in one undo step
        let beforeMood = m.doc
        undo.beginUndoGrouping()
        m.setMood(BeatMood.named("dark"))
        undo.endUndoGrouping()
        XCTAssertEqual(m.doc.key.mode, "minor")
        XCTAssertEqual(m.currentMood?.id, "dark")
        XCTAssertEqual(m.doc.sections[1].chords, BeatMood.named("dark").symbols(root: m.doc.key.root))
        undo.undo()
        var expectedMood = beforeMood
        expectedMood.updated = m.doc.updated
        XCTAssertEqual(m.doc, expectedMood)

        // setEnergy changes pattern + mute in one undo step
        undo.beginUndoGrouping()
        m.setEnergy(.quiet)
        undo.endUndoGrouping()
        XCTAssertEqual(m.energy(of: m.selected!), .quiet)
        XCTAssertTrue(m.selected!.mute.contains("bass"))
        undo.undo()
        XCTAssertEqual(m.energy(of: m.selected!), .normal)
        XCTAssertFalse(m.selected!.mute.contains("bass"))

        // applyVibe(keepStructure: true) preserves custom section bars and names
        m.attachUndo(nil)
        m.setSectionBars(12)
        m.renameSection(m.selectedSectionID, "커스텀 절")
        m.attachUndo(undo)
        undo.beginUndoGrouping()
        m.applyVibe(BeatVibe.named("ballad"), keepStructure: true)
        undo.endUndoGrouping()
        XCTAssertEqual(m.currentVibe?.id, "ballad")
        XCTAssertEqual(m.selected?.name, "커스텀 절")
        XCTAssertEqual(m.selected?.bars, 12)
        XCTAssertEqual(m.energy(of: m.selected!), .normal)
        XCTAssertEqual(m.doc.tempo, 72)
        undo.undo()
        XCTAssertEqual(m.currentVibe?.id, "hiphop")
        XCTAssertEqual(m.doc.tempo, 90)
        XCTAssertEqual(m.selected?.bars, 12)

        // length nudges and easy section add
        m.attachUndo(nil)
        m.nudgeSectionLength(longer: true)
        XCTAssertEqual(m.selected?.bars, 16)
        m.nudgeSectionLength(longer: false)
        XCTAssertEqual(m.selected?.bars, 12)
        m.addSectionEasy("후렴")
        XCTAssertEqual(m.selected?.name, "후렴")
        XCTAssertEqual(m.selected?.bars, 8)
        XCTAssertEqual(m.energy(of: m.selected!), .full)
    }

    @MainActor
    func testAIProposalDecodePreviewApplyUndoAndDismiss() {
        let dir = tempBeat()
        let baseDoc = ProjectFiles(root: dir).read(BeatDocument.self, "beat.json")!
        var p1Doc = baseDoc
        p1Doc.tempo = 104
        p1Doc.sections.append(BeatSection(id: "br1", name: "브릿지", bars: 4, pattern: DrumPreset.named("hats").pattern,
                                          chords: ["Fmaj7", "G7", "Em7", "Am7"], mute: ["bass"]))
        let p2Doc = BeatVibe.named("lofi").makeDocument(seed: 12)
        ProjectFiles(root: dir).write(BeatProposalsFile(schema_version: 1, proposals: [
            BeatProposal(id: "p2", label: "로파이 전환", beat: p2Doc),
            BeatProposal(id: "p1", label: "브릿지 추가", note: "104 BPM + 브릿지 4마디",
                         base_updated: baseDoc.updated, beat: p1Doc),
        ]), "beat_proposals.json")

        let m = BeatModel(root: dir, title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.attachUndo(undo)

        XCTAssertEqual(m.proposals.map(\.id), ["p1", "p2"])
        XCTAssertFalse(m.isPreviewingProposal)
        XCTAssertEqual(m.doc.tempo, 90)
        waitUntil { m.player.mixer.snapshot != nil }
        let origSnapID = m.player.mixer.snapshot!.id

        // Preview swaps activeDoc and builds proposal audio without mutating user doc or disk beat.json
        m.previewProposal("p1")
        XCTAssertTrue(m.isPreviewingProposal)
        XCTAssertEqual(m.activeDoc.tempo, 104)
        XCTAssertEqual(m.doc.tempo, 90)
        XCTAssertEqual(ProjectFiles(root: dir).read(BeatDocument.self, "beat.json")?.tempo, 90)
        waitUntil { (m.player.mixer.snapshot?.id ?? 0) > origSnapID }
        XCTAssertEqual(m.player.mixer.snapshot?.sectionStarts.count, 6)   // 5 sections + end

        // ` toggle A/B switches cleanly between user doc and focused proposal
        m.toggleProposalAB()
        XCTAssertFalse(m.isPreviewingProposal)
        XCTAssertEqual(m.activeDoc.tempo, 90)
        m.toggleProposalAB()
        XCTAssertTrue(m.isPreviewingProposal)
        XCTAssertEqual(m.activeDoc.tempo, 104)

        // Dismiss records receipt in app.json while leaving p1 preview intact
        m.dismissProposal("p2")
        XCTAssertEqual(m.proposals.map(\.id), ["p1"])
        XCTAssertTrue(m.isPreviewingProposal)
        XCTAssertEqual(ProjectFiles(root: dir).read(BeatAppState.self, "app.json")?.handled_proposals["p2"], "dismissed")

        // Apply commits p1 in one Undo step and records receipt
        undo.beginUndoGrouping()
        m.applyProposal("p1")
        undo.endUndoGrouping()
        XCTAssertFalse(m.isPreviewingProposal)
        XCTAssertEqual(m.doc.tempo, 104)
        XCTAssertEqual(m.doc.sections.count, 5)
        XCTAssertTrue(m.proposals.isEmpty)
        XCTAssertEqual(ProjectFiles(root: dir).read(BeatAppState.self, "app.json")?.handled_proposals["p1"], "applied")

        undo.undo()
        XCTAssertEqual(m.doc.tempo, 90)
        XCTAssertEqual(m.doc.sections.count, 4)

        // Reopening never brings back handled proposals
        m.flush()
        let reopened = BeatModel(root: dir, title: "t")
        defer { reopened.close() }
        XCTAssertTrue(reopened.proposals.isEmpty)
    }

    @MainActor
    func testManualEditWhilePreviewingExitsPreviewAndEditsUserDoc() {
        let dir = tempBeat()
        let pDoc = BeatVibe.named("dance").makeDocument(seed: 2)
        ProjectFiles(root: dir).write(BeatProposalsFile(proposals: [
            BeatProposal(id: "pdance", label: "댄스 스타일", beat: pDoc),
        ]), "beat_proposals.json")

        let m = BeatModel(root: dir, title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        m.previewProposal("pdance")
        XCTAssertTrue(m.isPreviewingProposal)
        XCTAssertEqual(m.activeDoc.tempo, 124)

        m.setTempo(95)
        XCTAssertFalse(m.isPreviewingProposal)
        XCTAssertEqual(m.doc.tempo, 95)
        XCTAssertEqual(m.activeDoc.tempo, 95)
        XCTAssertEqual(m.doc.sections.count, 4)   // kept user sections, not proposal's
    }

    @MainActor
    func testLivePollingDetectsNewBeatProposal() {
        let dir = tempBeat()
        let m = BeatModel(root: dir, title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        XCTAssertTrue(m.proposals.isEmpty)

        var pDoc = m.doc
        pDoc.tempo = 100
        ProjectFiles(root: dir).write(BeatProposalsFile(proposals: [
            BeatProposal(id: "plive", label: "템포 올리기", beat: pDoc),
        ]), "beat_proposals.json")

        m.checkProposalsNow()
        XCTAssertEqual(m.proposals.map(\.id), ["plive"])
        XCTAssertTrue(m.status.contains("AI 비트 제안이 도착했어요"))
    }

    @MainActor
    func testEditWhilePreviewingLargerProposalDoesNotCrash() {
        let dir = tempBeat()
        var pDoc = BeatVibe.named("hiphop").makeDocument(seed: 3)
        let extra = BeatSection(id: "br_extra", name: "브릿지", bars: 4, pattern: DrumPreset.named("hats").pattern,
                                chords: ["Fmaj7", "G7"], mute: ["bass"])
        pDoc.sections.append(extra)
        ProjectFiles(root: dir).write(BeatProposalsFile(proposals: [
            BeatProposal(id: "pbig", label: "구간 추가 제안", beat: pDoc),
        ]), "beat_proposals.json")

        let m = BeatModel(root: dir, title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        m.previewProposal("pbig")
        m.select(extra.id)
        XCTAssertEqual(m.selectedIndex, 4)

        // Editing while previewing a proposal's extra section must target user's doc safely without crashing
        m.setEnergy(.full)
        m.toggleStep("kick", 1)
        m.toggleMute("keys")
        XCTAssertFalse(m.isPreviewingProposal)
        XCTAssertEqual(m.doc.sections.count, 4)
        XCTAssertNotNil(m.doc.sectionIndex(m.selectedSectionID))
    }

    @MainActor
    func testUndoDuringProposalPreviewExitsPreview() {
        let dir = tempBeat()
        let m = BeatModel(root: dir, title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.attachUndo(undo)

        undo.beginUndoGrouping()
        m.setTempo(98)
        undo.endUndoGrouping()
        XCTAssertEqual(m.doc.tempo, 98)

        var pDoc = m.doc
        pDoc.tempo = 122
        ProjectFiles(root: dir).write(BeatProposalsFile(proposals: [
            BeatProposal(id: "pfast", label: "빠르게", beat: pDoc),
        ]), "beat_proposals.json")
        m.checkProposalsNow()
        m.previewProposal("pfast")
        XCTAssertTrue(m.isPreviewingProposal)
        XCTAssertEqual(m.activeDoc.tempo, 122)

        m.undo()
        XCTAssertFalse(m.isPreviewingProposal)
        XCTAssertEqual(m.doc.tempo, 90)
        XCTAssertEqual(m.activeDoc.tempo, 90)
    }

    @MainActor
    func testBeatProposalsFileSkipsMalformedEntry() throws {
        let dir = tempBeat()
        let raw = #"""
        {
          "schema_version": 1,
          "proposals": [
            {"id": "bad", "label": "깨진 제안", "beat": {"tempo": "not-a-number"}},
            {"id": "good", "label": "정상 제안", "beat": \#(String(data: try JSONEncoder().encode(BeatVibe.named("lofi").makeDocument(seed: 5)), encoding: .utf8)!)}
          ]
        }
        """#
        try raw.write(to: dir.appendingPathComponent("beat_proposals.json"), atomically: true, encoding: .utf8)

        let m = BeatModel(root: dir, title: "t")
        defer { m.close() }
        XCTAssertEqual(m.proposals.map(\.id), ["good"])
    }

    @MainActor
    func testApplyProposalFlushesBeatBeforeReceipt() {
        let dir = tempBeat()
        var pDoc = ProjectFiles(root: dir).read(BeatDocument.self, "beat.json")!
        pDoc.tempo = 108
        ProjectFiles(root: dir).write(BeatProposalsFile(proposals: [
            BeatProposal(id: "pflush", label: "108 BPM", beat: pDoc),
        ]), "beat_proposals.json")

        let m = BeatModel(root: dir, title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        m.applyProposal("pflush")

        // Without calling flush(), disk beat.json must already match applied proposal and receipt must exist
        XCTAssertEqual(ProjectFiles(root: dir).read(BeatDocument.self, "beat.json")?.tempo, 108)
        XCTAssertEqual(ProjectFiles(root: dir).read(BeatAppState.self, "app.json")?.handled_proposals["pflush"], "applied")
    }

    func testBeatMixerCrossfadesVoicesOnProposalSwitch() {
        var d1 = plain()
        d1.sections = [BeatSection(id: "s1", name: "1절", bars: 2, pattern: DrumPattern(bars: 1, hits: [:]), chords: ["C"], mute: ["bass"])]
        var d2 = plain()
        d2.sections = [BeatSection(id: "s2", name: "1절", bars: 2, pattern: DrumPattern(bars: 1, hits: [:]), chords: [Chord.noChord], mute: ["bass"])]

        let scheduler = BeatScheduler()
        let snap1 = scheduler.build(d1)
        let snap2 = scheduler.build(d2)
        let mixer = BeatMixer()
        mixer.install(snap1)
        mixer.play()
        let beforeSwitch = render(mixer, frames: 4800)
        XCTAssertGreaterThan(beforeSwitch.map(abs).max() ?? 0, 0.01)

        mixer.install(snap2, loop: .some(nil), crossfade: true)
        _ = render(mixer, frames: 960)   // 20 ms: 10 ms rampOut + 5 ms limiter lookahead
        let afterFade = render(mixer, frames: 2400)
        XCTAssertLessThan(afterFade.map(abs).max() ?? 1, 1e-4)

        // Switching back mid-bar to ringing snap1 starts sustained chord immediately
        mixer.install(snap1, loop: .some(nil), crossfade: true)
        _ = render(mixer, frames: 480)
        let resumed = render(mixer, frames: 2400)
        XCTAssertGreaterThan(resumed.map(abs).max() ?? 0, 0.01)
    }

    @MainActor
    func testCopyPromptsIncludeSlugPathAndExportFilename() {
        let dir = tempBeat(barsPerSection: 1)
        let m = BeatModel(root: dir, title: "새벽 산책")
        defer { m.close() }
        m.exportBase()
        waitUntil(10) { !m.exporting }

        m.copyAIPrompt()
        let songPrompt = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertTrue(songPrompt.contains(dir.lastPathComponent))
        XCTAssertTrue(songPrompt.contains(dir.path))
        if let wav = m.currentExportURL?.lastPathComponent {
            XCTAssertTrue(songPrompt.contains(wav))
        }

        m.copyAICollabPrompt()
        let collabPrompt = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertTrue(collabPrompt.contains(dir.lastPathComponent))
        XCTAssertTrue(collabPrompt.contains(dir.path))
    }

    func testStrummedChordNotesHaveDistinctIdentitiesOnRetime() {
        var d = BeatDocument.template(.boomBap, seed: 5)
        d.tempo = 120
        d.swing = 0.5
        d.humanize = true
        d.tracks = []
        d.keys.rhythm = "comp"   // strike at step 10
        d.sections = [BeatSection(id: "a", name: "a", bars: 1, pattern: DrumPattern(bars: 1, hits: [:]),
                                  chords: ["Dm9"], mute: ["bass"])]
        let snap1 = BeatScheduler().build(d)
        let keysStep0 = snap1.events.filter { $0.row == 0 && $0.step == 0 }
        XCTAssertEqual(keysStep0.count, 4)
        XCTAssertEqual(Set(keysStep0.map(\.identity)).count, 4)

        // Render halfway through the step-10 strum so notes k=0,1 played while k=2,3 have not yet played.
        // Switching humanize off (retimed: true) must NOT skip k=2,3 via shared identity!
        let step10 = snap1.events.filter { $0.row == 0 && $0.step == 10 }.sorted { $0.frame < $1.frame }
        XCTAssertEqual(step10.count, 4)
        let midFrame = (step10[1].frame + step10[2].frame) / 2
        let m = BeatMixer()
        m.install(snap1)
        m.play()
        _ = render(m, frames: midFrame)
        let voicesBeforeStep10 = m.activeVoices
        XCTAssertEqual(voicesBeforeStep10, 6)   // 4 from step 0 + 2 from step 10

        var dNoHuman = d
        dNoHuman.humanize = false
        let snap2 = BeatScheduler().build(dNoHuman)
        m.install(snap2, retimed: true)
        _ = render(m, frames: 2048)
        XCTAssertEqual(m.activeVoices, 8)   // all 4 notes of step 10 played (k=2,3 not skipped)
    }

    func testLoopWrapClearsRetimeWindow() {
        var d = plain()
        d.tempo = 120
        d.swing = 0.5
        d.sections = [BeatSection(id: "a", name: "a", bars: 1,
                                  pattern: DrumPattern(bars: 1, hits: ["hat": [StepHit(step: 15, vel: 1)]]),
                                  chords: [Chord.noChord])]
        let straight = BeatScheduler().build(d)   // step 15 at 90000, length 96000
        d.swing = 0.64
        let swung = BeatScheduler().build(d)
        let loop = 0..<straight.lengthFrames
        let m = BeatMixer()
        m.install(straight, loop: .some(loop))
        m.play()
        let hitFrame = straight.events[0].frame
        _ = render(m, frames: hitFrame + 128)   // step 15 heard near loop end
        XCTAssertEqual(m.activeVoices, 1)

        // Retime window extends past loop.upperBound; wrapping must clear retimeUntil so iteration 2 plays step 15
        m.install(swung, retimed: true)
        _ = render(m, frames: straight.lengthFrames - (hitFrame + 128) + swung.events[0].frame + 64)
        XCTAssertGreaterThanOrEqual(m.activeVoices, 1)
        let state = m.playbackState()
        XCTAssertTrue(state.wrapped)
    }

    func testSoloToggleSmoothesRowGain() {
        let buf = VoiceBuffer(mono: [Float](repeating: 0.5, count: 4800))
        let snap = BeatSnapshot(
            id: 99,
            events: [BeatEvent(frame: 0, voice: 0, gainL: 1, gainR: 1, row: 0, step: 0)],
            voices: [buf],
            lengthFrames: 4800,
            stepFrames: 300,
            sectionStarts: [0, 4800],
            rowCount: 1
        )
        let m = BeatMixer()
        m.install(snap)
        m.play()
        _ = render(m, frames: 300)
        m.setHeardRows([1])   // mute row 0
        let out = render(m, frames: 720)
        let mid = out[Limiter.lookahead + 60]
        XCTAssertGreaterThan(mid, 0.05)
        XCTAssertLessThan(mid, 0.5 * BeatScheduler.masterGain)
        let tail = out[(Limiter.lookahead + BeatMixer.soloRampFrames + 10)...]
        XCTAssertLessThan(tail.map(abs).max() ?? 1, 1e-6)
    }

    func testPlayWhileAuditioningPreservesLimiterState() {
        let snap = BeatScheduler().build(plain())
        let m = BeatMixer()
        m.install(snap)
        m.audition(BeatVoices.drum("kick"), gain: 0.9)
        let before = render(m, frames: 300)
        XCTAssertGreaterThan(before[Limiter.lookahead..<300].map(abs).max() ?? 0, 0.05)

        m.play()
        let after = render(m, frames: 120)
        XCTAssertGreaterThan(after[0..<60].map(abs).max() ?? 0, 0.01)
    }

    @MainActor
    func testStartFromVibePickerClearsUndoAndLoop() {
        let m = BeatModel(root: tempBeat(), title: "t", showVibePicker: true)
        defer { m.close() }
        m.player.headless = true
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.undoManager = undo
        undo.beginUndoGrouping()
        m.applyVibe(BeatVibe.named("lofi"), keepStructure: false, previewSection: String(localized: "후렴"))
        undo.endUndoGrouping()
        waitUntil { m.player.mixer.isLooping != nil }
        XCTAssertTrue(m.canUndo)
        XCTAssertTrue(m.looping)

        m.togglePlay()
        m.startFromVibePicker(empty: false)
        XCTAssertFalse(m.showVibePicker)
        XCTAssertFalse(m.looping)
        XCTAssertNil(m.player.mixer.isLooping)
        XCTAssertFalse(m.canUndo)
        XCTAssertFalse(undo.canUndo)
    }

    @MainActor
    func testMaxSectionsCapAndWavSizeGuard() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        m.previewOnPick = false
        while m.doc.sections.count < BeatDocument.maxSections {
            m.addSection("브릿지")
        }
        XCTAssertEqual(m.doc.sections.count, BeatDocument.maxSections)
        m.addSection("추가")
        XCTAssertEqual(m.doc.sections.count, BeatDocument.maxSections)
        m.duplicateSection(m.doc.sections[0].id)
        XCTAssertEqual(m.doc.sections.count, BeatDocument.maxSections)
        m.addSectionEasy("간주")
        XCTAssertEqual(m.doc.sections.count, BeatDocument.maxSections)

        let badURL = FileManager.default.temporaryDirectory.appendingPathComponent("bad-\(UUID().uuidString).wav")
        XCTAssertThrowsError(try WAV.write24(badURL, interleaved: [0, 0], channels: 0, sampleRate: 48000))
    }

    @MainActor
    func testProposalChangesIncludesHumanize() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        var changed = m.doc
        changed.humanize.toggle()
        let p = BeatProposal(id: "p1", label: "손맛 변경", note: "", created: "", base_updated: m.doc.updated, beat: changed)
        XCTAssertFalse(m.proposalChanges(p).isEmpty)

        var changedRoom = m.doc
        changedRoom.room = 0.6
        let pRoom = BeatProposal(id: "p2", label: "공간감 변경", note: "", created: "", base_updated: m.doc.updated, beat: changedRoom)
        XCTAssertFalse(m.proposalChanges(pRoom).isEmpty)
    }

    // MARK: helpers

    private func instrumentBeat() -> BeatDocument {
        var doc = plain()
        doc.tracks = []
        doc.keys.rhythm = "stabs"
        doc.bass.rhythm = "root"
        doc.sections = [BeatSection(id: "notes", name: "Notes", bars: 1, pattern: DrumPattern(bars: 1, hits: [:]),
                                    chords: ["C"])]
        return doc
    }

    private func firstVoice(in snapshot: BeatSnapshot, row: Int16) throws -> VoiceBuffer {
        let event = try XCTUnwrap(snapshot.events.first { $0.row == row })
        return snapshot.voices[Int(event.voice)]
    }

    private func pcm(_ voice: VoiceBuffer) -> Data {
        Data(bytes: voice.data, count: voice.frames * voice.channels * MemoryLayout<Float>.size)
    }

    private func temporarySoundFonts() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("soundfonts-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// A single bank-0 preset, one instrument, and one looping 16-bit mono sine sample.
    private func sineSoundFont(amplitude: Int = 16000, instrument: Int = 0, sampleEndOffset: Int = 0) -> Data {
        func le16(_ value: Int) -> Data {
            withUnsafeBytes(of: UInt16(truncatingIfNeeded: value).littleEndian) { Data($0) }
        }
        func le32(_ value: Int) -> Data {
            withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) }
        }
        func name(_ string: String) -> Data {
            let bytes = Data(string.utf8)
            return bytes + Data(count: 20 - bytes.count)
        }
        func chunk(_ id: String, _ contents: Data) -> Data {
            Data(id.utf8) + le32(contents.count) + contents + Data(count: contents.count % 2)
        }
        func list(_ id: String, _ contents: Data) -> Data { chunk("LIST", Data(id.utf8) + contents) }
        func pair(_ lhs: Int, _ rhs: Int) -> Data { le16(lhs) + le16(rhs) }
        func preset(_ label: String, _ bag: Int) -> Data {
            name(label) + pair(0, 0) + le16(bag) + Data(count: 12)
        }

        let info = list("INFO", chunk("ifil", pair(2, 1)) + chunk("isng", Data("EMU8000\0".utf8)) + chunk("INAM", Data("Sine\0\0".utf8)))
        let sampleCount = 128
        var pcm = Data()
        for i in 0..<sampleCount {
            pcm.append(le16(Int(Double(amplitude) * sin(2 * .pi * Double(i) / 64))))
        }
        pcm.append(Data(count: 46 * 2))
        let sample = list("sdta", chunk("smpl", pcm))
        var sampleHeader = name("Sine") + le32(0) + le32(sampleCount)
        sampleHeader += le32(32) + le32(96) + le32(48000)
        sampleHeader += Data([60, 0]) + pair(0, 1)

        var tables = chunk("phdr", preset("Sine", 0) + preset("EOP", 1))
        tables += chunk("pbag", pair(0, 0) + pair(1, 0))
        tables += chunk("pmod", Data(count: 10))
        tables += chunk("pgen", pair(41, instrument) + pair(0, 0))
        tables += chunk("inst", name("Sine") + le16(0) + name("EOI") + le16(1))
        tables += chunk("ibag", pair(0, 0) + pair(4, 0))
        tables += chunk("imod", Data(count: 10))
        let generators = pair(1, sampleEndOffset) + pair(38, -2400) + pair(54, 1)
        tables += chunk("igen", generators + pair(53, 0) + pair(0, 0))
        tables += chunk("shdr", sampleHeader + name("EOS") + Data(count: 26))
        return chunk("RIFF", Data("sfbk".utf8) + info + sample + list("pdta", tables))
    }

    @MainActor
    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let limit = Date().addingTimeInterval(timeout)
        while !condition() && Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition())
    }

    /// 120 BPM, no swing or humanize: a 2-bar intro (hats) and a 2-bar verse (kick on 1 and the a of 2).
    private func plain() -> BeatDocument {
        var d = BeatDocument.template(.boomBap, seed: 1)
        d.tempo = 120
        d.swing = 0.5
        d.humanize = false
        d.tracks = [BeatTrack(id: "kick", name: "킥", sound: "kick"), BeatTrack(id: "hat", name: "햇", sound: "hat")]
        d.sections = [
            BeatSection(id: "i", name: "인트로", bars: 2, pattern: DrumPattern(bars: 1, hits: ["hat": [StepHit(step: 0, vel: 0.7)]]),
                        chords: ["Dm9"]),
            BeatSection(id: "v", name: "1절", bars: 2, pattern: DrumPattern(bars: 1, hits: ["kick": [StepHit(step: 0, vel: 1), StepHit(step: 7, vel: 0.7)]]),
                        chords: ["G13"]),
        ]
        return d
    }

    /// `barsPerSection`: every section this many bars long. A test that only follows an export's bookkeeping needs
    /// no 86-second render: the full template takes 5 s in a debug build here and over 10 s on the macos-15 runner.
    private func tempBeat(barsPerSection: Int? = nil) -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("beat-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var doc = BeatDocument.template(.boomBap, seed: 11)
        if let barsPerSection {
            for i in doc.sections.indices { doc.sections[i].bars = barsPerSection }
        }
        doc.updated = ISO.now()
        ProjectFiles(root: d).write(doc, "beat.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    private func render(_ m: BeatMixer, frames: Int) -> [Float] {
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 512), r = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { l.deallocate(); r.deallocate() }
        var out: [Float] = []
        var done = 0
        while done < frames {
            let k = min(512, frames - done)
            m.render(k, l, r)
            out.append(contentsOf: UnsafeBufferPointer(start: l, count: k))
            done += k
        }
        return out
    }

    /// Frames where the signal rises over `threshold` after at least 20 ms below it.
    private func onsetFrames(_ x: [Float], threshold: Float) -> [Int] {
        var out: [Int] = []
        var quiet = 0
        for (i, v) in x.enumerated() {
            if abs(v) > threshold {
                if quiet >= 960 { out.append(i) }
                quiet = 0
            } else {
                quiet += 1
            }
        }
        if let first = x.firstIndex(where: { abs($0) > threshold }), out.first != first { out.insert(first, at: 0) }
        return out
    }

    func testSoundFontFingerprintIsDeterministicAcrossTouchAndSilentPresetAndFailureCacheWork() throws {
        let directory = try temporarySoundFonts()
        let file = directory.appendingPathComponent("deterministic.sf2")
        try sineSoundFont().write(to: file)
        let bank = BeatSoundBank(directory: directory)
        var doc = instrumentBeat()
        doc.keys.sound = "sf2:deterministic.sf2:0"
        let fpBefore = bank.fingerprint(for: doc.keys.sound)
        let hashBefore = BeatModel.hash(doc, soundBank: bank)
        XCTAssertTrue(fpBefore.hasPrefix("sf2:"))

        // Changing mtime without changing contents keeps the exact same fingerprint & beat hash
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: file.path)
        XCTAssertEqual(bank.fingerprint(for: doc.keys.sound), fpBefore)
        XCTAssertEqual(BeatModel.hash(doc, soundBank: bank), hashBefore)

        // Corrupt SF2 caches its failure stamp until valid contents replace it
        let corrupt = directory.appendingPathComponent("retry-corrupt.sf2")
        try sineSoundFont(instrument: 1).write(to: corrupt)
        let badSel = bank.resolve("sf2:retry-corrupt.sf2:0")
        let badNote1 = bank.makeRenderer(badSel, for: .keys)(60, 4800, 0.8)
        XCTAssertNotNil(badNote1.warning)
        let badNote2 = bank.makeRenderer(badSel, for: .keys)(64, 4800, 0.8)
        XCTAssertNotNil(badNote2.warning)
        try sineSoundFont().write(to: corrupt, options: .atomic)
        let recovered = bank.makeRenderer(bank.resolve("sf2:retry-corrupt.sf2:0"), for: .keys)(60, 4800, 0.8)
        XCTAssertNil(recovered.warning)
        XCTAssertGreaterThan(recovered.voice.peak, 0.01)

        // Silent SF2 preset (amplitude 0) triggers fallback warning and renders built-in synth instead of silence
        try sineSoundFont(amplitude: 0).write(to: directory.appendingPathComponent("silent.sf2"))
        let silentRender = bank.makeRenderer(bank.resolve("sf2:silent.sf2:0"), for: .keys)(60, 4800, 0.8)
        XCTAssertNotNil(silentRender.warning)
        XCTAssertGreaterThan(silentRender.voice.peak, 0.01)
    }

    func testRoomConvolverLiveMatchesExportAndRoundRobinBassVelocityWork() {
        // 1. Round-robin drum variants produce distinct waveforms deterministically
        let hat0 = BeatVoices.drum("hat", variant: 0, vel: 1.0)
        let hat1 = BeatVoices.drum("hat", variant: 1, vel: 1.0)
        XCTAssertEqual(pcm(hat0), pcm(BeatVoices.drum("hat")))
        XCTAssertNotEqual(pcm(hat0), pcm(hat1))

        // 2. Bass velocity modifies timbre/drive (and vel=1.0 equals exact default)
        let bassSoft = BeatVoices.bass(midi: 36, held: 4800, vel: 0.3)
        let bassHard = BeatVoices.bass(midi: 36, held: 4800, vel: 1.0)
        XCTAssertNotEqual(pcm(bassSoft), pcm(bassHard))
        XCTAssertEqual(pcm(bassHard), pcm(BeatVoices.bass(midi: 36, held: 4800)))

        // 3. Convolution room bus stays bit/float aligned between chunked live render and renderAll()
        var doc = BeatDocument.template(.boomBap, seed: 7)
        doc.room = 0.28
        let snap = BeatScheduler().build(doc)
        XCTAssertEqual(snap.roomAmount, 0.28, accuracy: 0.001)
        XCTAssertEqual(snap.rowRoomSend.first, 0)       // kick strictly dry
        XCTAssertEqual(snap.rowRoomSend.last, 0)        // bass strictly dry
        XCTAssertGreaterThan(snap.rowRoomSend[1], 0)    // snare has studio send

        let exported = BeatMixer.renderAll(snap)
        let live = BeatMixer()
        live.install(snap)
        live.play()
        // Render exact same frames including lookahead offset with odd block sizes (317) to verify chunk-size independence
        let total = snap.totalFrames + Limiter.lookahead
        var lbuf = [Float](repeating: 0, count: total), rbuf = [Float](repeating: 0, count: total)
        let lp = UnsafeMutablePointer<Float>.allocate(capacity: 317)
        let rp = UnsafeMutablePointer<Float>.allocate(capacity: 317)
        defer { lp.deallocate(); rp.deallocate() }
        var done = 0
        while done < total {
            let k = min(317, total - done)
            live.render(k, lp, rp)
            for i in 0..<k { lbuf[done + i] = lp[i]; rbuf[done + i] = rp[i] }
            done += k
        }
        let checkCount = min(snap.totalFrames, 48_000)
        var maxDiff: Float = 0
        for i in 0..<checkCount {
            let diffL = abs(lbuf[Limiter.lookahead + i] - exported[2 * i])
            let diffR = abs(rbuf[Limiter.lookahead + i] - exported[2 * i + 1])
            maxDiff = max(maxDiff, diffL, diffR)
        }
        XCTAssertLessThan(maxDiff, 1e-5)
    }

    func testSoundFontConcurrentRenderingAcrossQueuesIsDeterministicAndSafe() throws {
        let directory = try temporarySoundFonts()
        try sineSoundFont().write(to: directory.appendingPathComponent("concurrent.sf2"))
        let bank = BeatSoundBank(directory: directory)
        let selection = bank.resolve("sf2:concurrent.sf2:0")
        let refNote = bank.makeRenderer(selection, for: .keys)(60, 2400, 0.8)
        XCTAssertNil(refNote.warning)
        XCTAssertGreaterThan(refNote.voice.peak, 0.01)
        let refPCM = pcm(refNote.voice)

        let group = DispatchGroup()
        let resultLock = NSLock()
        var failures: [String] = []
        for worker in 0..<6 {
            let q = DispatchQueue(label: "aftertake.test.sf2.\(worker)")
            group.enter()
            q.async {
                defer { group.leave() }
                let render = bank.makeRenderer(selection, for: .keys)
                for step in 0..<12 {
                    let midi = step % 2 == 0 ? 60 : 64 + (step % 5)
                    let note = render(midi, 2400, 0.8)
                    let samples = self.pcm(note.voice)
                    let finite = UnsafeBufferPointer(start: note.voice.data, count: note.voice.frames * note.voice.channels).allSatisfy(\.isFinite)
                    var issue: String?
                    if let warn = note.warning {
                        issue = "unexpected warning: \(warn)"
                    } else if !(note.voice.peak > 0.01) || !finite {
                        issue = "invalid voice output"
                    } else if midi == 60, samples != refPCM {
                        issue = "non-deterministic SF2 output"
                    }
                    if let issue {
                        resultLock.withLock { failures.append(issue) }
                    }
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(failures, [])
    }

    @MainActor
    func testOpenVibePickerPreviewAndCancelPreservesDocAndUndo() throws {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.undoManager = undo

        undo.beginUndoGrouping()
        m.setTempo(105)
        m.renameSection(m.doc.sections[0].id, "커스텀 인트로")
        undo.endUndoGrouping()
        XCTAssertTrue(m.flush())

        let beforeDoc = m.doc
        let beforeSec = m.selectedSectionID
        let diskBefore = m.files.read(BeatDocument.self, "beat.json")

        m.openVibePicker()
        XCTAssertTrue(m.showVibePicker)
        XCTAssertFalse(m.vibePickerIsInitial)

        m.previewVibe(BeatVibe.named("lofi"))
        XCTAssertEqual(m.doc, beforeDoc)
        XCTAssertEqual(m.activeDoc.tempo, BeatVibe.named("lofi").normalTempo)
        XCTAssertEqual(m.files.read(BeatDocument.self, "beat.json"), diskBefore)
        XCTAssertTrue(undo.canUndo)

        m.cancelVibePicker()
        XCTAssertFalse(m.showVibePicker)
        XCTAssertNil(m.previewingVibeID)
        XCTAssertEqual(m.doc, beforeDoc)
        XCTAssertEqual(m.activeDoc, beforeDoc)
        XCTAssertEqual(m.selectedSectionID, beforeSec)
        XCTAssertTrue(m.canUndo)
        XCTAssertTrue(undo.canUndo)
    }

    @MainActor
    func testOpenVibePickerApplyKeepStructureIsUndoable() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.undoManager = undo

        undo.beginUndoGrouping()
        m.setTempo(105)
        m.renameSection(m.doc.sections[0].id, "커스텀 1")
        undo.endUndoGrouping()

        m.openVibePicker()
        m.previewVibe(BeatVibe.named("ballad"))
        undo.beginUndoGrouping()
        m.applyPickedVibe(keepStructure: true)
        undo.endUndoGrouping()

        XCTAssertFalse(m.showVibePicker)
        XCTAssertEqual(m.doc.sections[0].name, "커스텀 1")
        XCTAssertEqual(m.doc.tempo, BeatVibe.named("ballad").normalTempo)

        m.undo()
        XCTAssertEqual(m.doc.sections[0].name, "커스텀 1")
        XCTAssertEqual(m.doc.tempo, 105)
        XCTAssertTrue(undo.canUndo)
    }

    @MainActor
    func testOpenVibePickerApplyReplaceStructureIsUndoable() {
        let m = BeatModel(root: tempBeat(), title: "t")
        defer { m.close() }
        m.player.headless = true
        m.previewOnPick = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.undoManager = undo

        undo.beginUndoGrouping()
        m.setTempo(105)
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        m.renameSection(m.doc.sections[0].id, "커스텀 인트로")
        undo.endUndoGrouping()

        m.openVibePicker()
        m.previewVibe(BeatVibe.named("dance"))
        undo.beginUndoGrouping()
        m.applyPickedVibe(keepStructure: false)
        undo.endUndoGrouping()

        XCTAssertFalse(m.showVibePicker)
        XCTAssertEqual(m.doc.tempo, BeatVibe.named("dance").normalTempo)
        XCTAssertNotEqual(m.doc.sections[0].name, "커스텀 인트로")

        // First undo reverts structure replacement, leaving earlier edit history intact
        m.undo()
        XCTAssertEqual(m.doc.sections[0].name, "커스텀 인트로")
        XCTAssertEqual(m.doc.tempo, 105)
        XCTAssertTrue(undo.canUndo)

        // Second undo reverts custom rename back to default section name
        m.undo()
        XCTAssertNotEqual(m.doc.sections[0].name, "커스텀 인트로")
        XCTAssertTrue(undo.canUndo)
    }
}
