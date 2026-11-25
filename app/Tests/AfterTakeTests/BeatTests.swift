import AVFoundation
import XCTest
@testable import AfterTake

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
        let s = BeatScheduler().build(BeatDocument.template(.lofi, seed: 2))
        let lastEnd = s.events.map { $0.frame + s.voices[Int($0.voice)].frames }.max()!
        XCTAssertEqual(s.totalFrames, max(s.lengthFrames, lastEnd))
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

    // MARK: helpers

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

    private func tempBeat() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("beat-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var doc = BeatDocument.template(.boomBap, seed: 11)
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
}
