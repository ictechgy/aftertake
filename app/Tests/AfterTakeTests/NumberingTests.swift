import AVFoundation
import Combine
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// Fix numbers per marker: the numbering rule shared with the engine, the digit keys that play the open marker's
/// fixes, and player slots 1-9 refilled for each marker opened.
@MainActor
final class NumberingTests: ProjectTestCase {
    /// engine/tests/fixtures/numbering_cases.json: the engine's test_numbering.py runs the same cases.
    func testTheSharedCasesGiveEveryFixItsNumber() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine/tests/fixtures/numbering_cases.json")
        let golden = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(golden["cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let d = try makeProject("golden")
            try FileManager.default.createDirectory(at: d.appendingPathComponent("candidates"), withIntermediateDirectories: true)
            // as the engine wrote them (odd slots and missing keys included), with the label and file every entry has;
            // only every other one has its audio: a fix whose audio is missing still holds its number
            var rows: [[String: Any]] = []
            for (i, entry) in try XCTUnwrap(c["candidates"] as? [[String: Any]]).enumerated() {
                var row = entry
                let id = try XCTUnwrap(entry["id"] as? String)
                row["label"] = id
                row["file"] = "candidates/\(id).wav"
                if i % 2 == 0 {
                    try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"),
                                                     to: d.appendingPathComponent("candidates/\(id).wav"))
                }
                rows.append(row)
            }
            let file: [String: Any] = ["schema_version": 1, "numbering": c["numbering"] ?? [:], "candidates": rows]
            try JSONSerialization.data(withJSONObject: file).write(to: d.appendingPathComponent("candidates.json"))
            let model = AppModel()
            model.open(d)
            XCTAssertEqual(model.candidates.count, (rows.count + 1) / 2, name)
            let expected = try XCTUnwrap(c["expected"] as? [String: Int])
            XCTAssertEqual(Set(expected.keys), Set(rows.compactMap { $0["id"] as? String }), name)
            for (id, n) in expected {
                let fix = model.candidates.first { $0.id == id } ?? Candidate(id: id, label: id, file: "candidates/\(id).wav")
                XCTAssertEqual(model.number(of: fix), n, "\(name): \(id)")
            }
        }
    }

    func testAStoredNumberWinsAndKeysAreTheOpenMarkersOneToNine() throws {
        let d = try makeProject("keys")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
        try writeFixes(d, [("a1", 1, "mA"), ("a10", 10, "mA"), ("b3", 3, "mB"), ("loose", nil, nil), ("gone", 2, "mX")])
        let model = AppModel()
        model.open(d)
        let fix = { (id: String) in model.candidates.first { $0.id == id }! }
        XCTAssertEqual(model.number(of: fix("b3")), 3)                 // stored: kept as the engine gave it
        XCTAssertEqual(model.number(of: fix("loose")), 1)              // fixes without a marker count on their own
        XCTAssertNil(model.key(of: fix("a1")), "no marker open: no number keys")
        model.selectMark("mA")
        XCTAssertEqual(model.key(of: fix("a1")), 1)
        XCTAssertNil(model.key(of: fix("a10")), "a fix numbered 10 has no key")
        XCTAssertNil(model.key(of: fix("b3")), "another marker's fix")
        XCTAssertEqual(model.rowKey(nil, at: "mA"), 0)                 // the original row: 0
        XCTAssertNil(model.rowKey(fix("a10"), at: "mA"))               // ▶ instead
        // the list of fixes without a marker (a deleted marker's fixes too) shows no key caps
        XCTAssertNil(model.rowKey(fix("loose"), at: nil))
        XCTAssertNil(model.rowKey(fix("gone"), at: nil))
        XCTAssertEqual(model.shownCandidates(for: nil).map(\.id).sorted(), ["gone", "loose"])
        // the 10th plays from its row through the spare slot
        model.listen(to: fix("a10"), at: "mA")
        wait { model.activeSlot == Player.spareSlot }
        model.stop()
        XCTAssertEqual(model.candidate(slot: Player.spareSlot)?.id, "a10")
    }

    func testDigitsPlayTheOpenMarkersFixesAndWaitForOneStillLoading() throws {
        let d = try makeProject("digits")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
        try writeFixes(d, [("a1", 1, "mA"), ("a2", 2, "mA"), ("b1", 1, "mB")])
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)
        let heard = { model.candidate(slot: model.activeSlot)?.id }
        model.selectMark("mA")
        press(19, on: timeline)                                   // 2 before its audio is in: it waits
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertEqual(model.status, "2번 수정본을 읽는 중이에요")
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "a2")
        wait { model.loadedSlots.contains(1) }
        press(18, on: timeline)                                   // 1: loaded, at once
        XCTAssertEqual(heard(), "a1")
        press(20, on: timeline)                                   // 3: none at this marker
        XCTAssertEqual(model.status, "3번 수정본이 없어요")
        XCTAssertEqual(heard(), "a1")
        press(29, on: timeline)                                   // 0: the original
        XCTAssertEqual(model.activeSlot, 0)
        model.selectMark("mB")
        press(18, on: timeline)                                   // 1 is B's fix 1 here
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "b1")
        // waiting while something else plays: the 완성본 stays heard until the fix is in, then the fix plays
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("master-ab12.wav"))
        try #"{"schema_version":1,"created":"2026-11-16T10:00:00.000+09:00","file":"master-ab12.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"bases":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"changed":[],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":null,"tp":null},"gain_db":0.0,"after":{"i":null,"tp":null},"stopped_by_peak":false},"warnings":[]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
        wait { model.loadedSlots.contains(Player.masterSlot) }
        model.listenMaster()
        model.selectMark("mA")                                    // the 완성본 pair stays
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
        press(19, on: timeline)
        XCTAssertEqual(model.activeSlot, Player.masterSlot)
        wait { model.activeSlot != Player.masterSlot }
        XCTAssertEqual(heard(), "a2")
        // a newer choice drops the wait: 0 pressed before the fix is in keeps the original
        model.selectMark("mB")
        press(18, on: timeline)
        press(29, on: timeline)
        settle(0.3)
        XCTAssertEqual(model.activeSlot, 0)
        model.stop()
    }

    func testWithNoMarkerOpenDigitsPlayNothingAndSayWhy() throws {
        let d = try makeProject("nomarker")
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        try writeFixes(d, [("a1", 1, "mA"), ("loose", 1, nil)])
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)
        var changes = 0
        let sub = model.$status.dropFirst().sink { _ in changes += 1 }
        defer { sub.cancel() }
        press(18, on: timeline)
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertEqual(model.status, "마커를 열면 숫자 키로 그 마커의 수정본을 들어요")
        press(18, on: timeline)                                   // the same hint is not said again
        XCTAssertEqual(changes, 1)
        press(50, on: timeline)                                   // ` has nothing to compare with yet either
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertEqual(model.status, "마커를 열면 그 마커의 수정본과 비교해요")
        // closing the page keeps the fix heard playing; the digits then play nothing again
        model.selectMark("mA")
        wait { model.loadedSlots.contains(1) }
        press(18, on: timeline)
        press(53, on: timeline)                                   // Esc: back to the list
        XCTAssertNil(model.selectedMarkID)
        XCTAssertEqual(model.candidate(slot: model.activeSlot)?.id, "a1")
        press(29, on: timeline)
        press(18, on: timeline)
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertEqual(model.status, "마커를 열면 숫자 키로 그 마커의 수정본을 들어요")
    }

    func testOpeningAnotherMarkerRefillsTheKeysAndABStaysOnTheRightFix() throws {
        let d = try makeProject("refill")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7), markRow("mC", 0.9, 0.95)])
        try writeFixes(d, [("a1", 1, "mA"), ("a2", 2, "mA"), ("b1", 1, "mB"), ("b2", 2, "mB")])
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)
        let heard = { model.candidate(slot: model.activeSlot)?.id }
        func open(_ id: String, _ fixes: [String]) {
            model.selectMark(id)
            wait { fixes.enumerated().allSatisfy { model.candidate(slot: $0 + 1)?.id == $1 && model.loadedSlots.contains($0 + 1) } }
        }
        open("mA", ["a1", "a2"])
        press(19, on: timeline)
        XCTAssertEqual(heard(), "a2")
        open("mB", ["b1", "b2"])                                  // A's fix 2 is left, and the keys hold B's fixes
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertEqual(model.candidate(slot: 2)?.id, "b2")
        press(50, on: timeline)                                   // `: B's first fix, not what key 2 held before
        XCTAssertEqual(heard(), "b1")
        press(19, on: timeline)
        press(50, on: timeline)                                   // ` back to the original, and again to B's fix 2
        XCTAssertEqual(model.activeSlot, 0)
        press(50, on: timeline)
        XCTAssertEqual(heard(), "b2")
        press(29, on: timeline)
        press(15, on: timeline)                                   // R: what B's fix 2 took out
        XCTAssertEqual(heard(), "b2")
        XCTAssertTrue(model.hearingRemoved)
        // a marker without fixes empties the keys; once it is closed, ` still finds A's fix 2 by its id
        open("mA", ["a1", "a2"])
        press(19, on: timeline)
        model.selectMark("mC")
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertNil(model.candidate(slot: 2))
        model.closeMark()
        press(50, on: timeline)
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "a2")
        XCTAssertEqual(model.activeSlot, Player.spareSlot)        // it is in no key now: the spare slot plays it
        model.stop()
        // the session names the fix, not a number that means something else at each marker
        model.flush()
        let s = try session(d)
        XCTAssertEqual(s.active_source, "a2")
        XCTAssertEqual(s.active_label, "a2")
    }

    func testAFixLeftForTheOriginalWhileStoppedIsEmptiedAtOnce() throws {
        // playing, its audio stays through the crossfade (RenderTests cover the player's side); stopped, the switch
        // is at once, so nothing reads it any more
        let d = try makeProject("fadeout")
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        try writeFixes(d, [("a1", 1, "mA")])
        let model = AppModel()
        model.open(d)
        model.selectMark("mA")
        // The two reads run independently. Leaving the fix needs a playable original.
        wait(10) { model.loadedSlots.isSuperset(of: [0, 1]) }
        XCTAssertTrue(model.loadedSlots.isSuperset(of: [0, 1]))
        model.pressDigit(1)
        XCTAssertEqual(model.activeSlot, 1)
        model.seek(0.6)
        model.addMark()                            // M opens a marker without a seek: A's fix leaves for the original
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertFalse(model.loadedSlots.contains(1))                 // nothing switches to it any more
        XCTAssertFalse(model.player?.fadesOut(1) ?? true)
        XCTAssertNil(model.player?.source(1))
    }

    func testAKeylessFixIsReadBeforeAnythingMoves() throws {
        // a related spot plays (a preview elsewhere); clicking a fix without a key reads it first: the loop and the
        // selection stay until it is in, and then it plays at its marker
        let d = try makeProject("keyless")
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        try writeFixes(d, [("a1", 1, "mA"), ("a10", 10, "mA")])
        let model = AppModel()
        model.open(d)
        model.selectMark("mA")
        wait { model.loadedSlots.contains(0) }
        let preview = 0.6...0.8
        model.selection = preview
        let a10 = try XCTUnwrap(model.candidates.first { $0.id == "a10" })
        model.listen(to: a10, at: "mA")
        XCTAssertEqual(model.selection, preview, "nothing moves before the fix is in")
        wait { model.activeSlot == Player.spareSlot }
        model.stop()
        XCTAssertNil(model.selection, "once in, it plays at its marker")
        XCTAssertEqual(model.candidate(slot: Player.spareSlot)?.id, "a10")
    }

    /// A one-second stereo file at a steady level.
    private func writeLevel(_ url: URL, _ level: Float) throws {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        b.frameLength = 48000
        for c in 0..<2 { for i in 0..<48000 { b.floatChannelData![c][i] = level } }
        try f.write(from: b)
        f.close()
    }

    func testOpeningAMarkerKeepsTheLevelOfItsFixMovingToItsKey() throws {
        // a quieter fix heard from the spare slot (loudness match: +6 dB), its marker opened with looping off: it moves
        // to key 1, and the move's levels must be worked out from there, not from before
        let d = try makeProject("gainkey")
        try writeLevel(d.appendingPathComponent("audio.wav"), 0.5)
        try FileManager.default.createDirectory(at: d.appendingPathComponent("candidates"), withIntermediateDirectories: true)
        try writeLevel(d.appendingPathComponent("candidates/a1.wav"), 0.25)
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mC", 0.9, 0.95)])
        try writeFixes(d, [("a1", 1, "mA")])
        let model = AppModel()
        model.open(d)
        XCTAssertTrue(model.loudnessMatch)
        let timeline = TimelineContentView(model: model)
        model.selectMark("mA")
        wait { model.candidate(slot: 1)?.id == "a1" && model.loadedSlots.contains(1) && model.loadedSlots.contains(0) }
        press(18, on: timeline)
        model.selectMark("mC")                                    // no fixes: the keys empty
        model.closeMark()
        press(50, on: timeline)                                   // `: A's fix, from the spare slot
        wait { model.activeSlot == Player.spareSlot }
        XCTAssertEqual(model.appliedGains[Player.spareSlot], 2, accuracy: 0.01)
        XCTAssertFalse(model.looping)
        model.selectMark("mA")                                    // with its move: the fix goes to key 1
        XCTAssertEqual(model.activeSlot, 1)
        XCTAssertEqual(model.appliedGains[1], 2, accuracy: 0.01, "the level it had, at its key")
        model.stop()
    }

    func testAnalysisOfAFixIsKeptForTheNextVisit() throws {
        let prev = UserDefaults.standard.object(forKey: "showSpectrum")
        defer {
            if let prev { UserDefaults.standard.set(prev, forKey: "showSpectrum") }
            else { UserDefaults.standard.removeObject(forKey: "showSpectrum") }
        }
        let d = try makeProject("cache")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
        try writeFixes(d, [("a1", 1, "mA"), ("b1", 1, "mB")])
        let model = AppModel()
        model.showSpectrum = true
        model.open(d)
        model.selectMark("mA")
        wait { model.loadedSlots.contains(1) && model.spectrograms[1] != nil }
        let first = try XCTUnwrap(model.spectrograms[1])
        model.selectMark("mB")
        wait { model.candidate(slot: 1)?.id == "b1" && model.spectrograms[1] != nil }
        model.selectMark("mA")
        wait { model.candidate(slot: 1)?.id == "a1" && model.spectrograms[1] != nil }
        XCTAssertTrue(model.spectrograms[1] === first, "worked out once, then taken from the cache")
    }

    func testSpectrogramComputedLazilyWhenShowSpectrumToggledOn() throws {
        let prev = UserDefaults.standard.object(forKey: "showSpectrum")
        defer {
            if let prev { UserDefaults.standard.set(prev, forKey: "showSpectrum") }
            else { UserDefaults.standard.removeObject(forKey: "showSpectrum") }
        }
        UserDefaults.standard.set(false, forKey: "showSpectrum")
        let d = try makeProject("lazy-spectrum")
        let model = AppModel()
        model.showSpectrum = false
        model.open(d)
        wait { model.loadedSlots.contains(0) && model.peaks[0] != nil }
        XCTAssertNil(model.spectrograms[0])

        model.showSpectrum = true
        wait { model.spectrograms[0] != nil }
    }

    /// Stored numbers and high-water marks below 1 are no numbers, as the engine reads them (`_whole(v, 1)`,
    /// `clean_numbering`); a whole-valued float reads as that int (JSONDecoder cannot tell 2.0 from 2).
    func testOddStoredValuesNumberAsTheEngineReadsThem() throws {
        func numbers(_ body: String) throws -> [String: Int] {
            try JSONDecoder().decode(CandidatesFile.self, from: Data(#"{"schema_version":1,\#(body)}"#.utf8)).numbers
        }
        func row(_ id: String, _ extra: String = "") -> String {
            #"{"id":"\#(id)","label":"\#(id)","file":"candidates/\#(id).wav","mark_id":"m"\#(extra)}"#
        }
        XCTAssertEqual(try numbers(#""candidates":[\#(row("a", #","number":0"#)),\#(row("b"))]"#), ["a": 1, "b": 2])
        XCTAssertEqual(try numbers(#""candidates":[\#(row("a", #","number":-2"#))]"#), ["a": 1])
        XCTAssertEqual(try numbers(#""numbering":{"m":-3},"candidates":[\#(row("a"))]"#), ["a": 1])
        XCTAssertEqual(try numbers(#""numbering":{"m":0},"candidates":[\#(row("a"))]"#), ["a": 1])
        XCTAssertEqual(try numbers(#""candidates":[\#(row("a", #","slot":5"#)),\#(row("b", #","slot":2.0"#))]"#), ["a": 2, "b": 1])
        // past Int.max there is no number left to give: none, as the engine gives none (it trapped)
        XCTAssertEqual(try numbers(#""numbering":{"m":9223372036854775807},"candidates":[\#(row("a"))]"#), [:])
        XCTAssertEqual(try numbers(#""candidates":[\#(row("s", #","number":9223372036854775807"#)),\#(row("a", #","number":9223372036854775808"#))]"#),
                       ["s": Int.max])
        let top = try makeProject("topnumber")
        try writeMarks(top, [markRow("mA", 0.1, 0.2)])
        try writeFixes(top, [("s", Int.max, "mA"), ("a", nil, "mA")])
        let full = AppModel()
        full.open(top)                                                // opens (it trapped reading the numbers)
        let last = try XCTUnwrap(full.candidates.first { $0.id == "a" })
        XCTAssertNil(full.number(of: last))
        XCTAssertEqual(full.candidates.first { $0.id == "s" }.flatMap(full.number(of:)), Int.max)
        full.selectMark("mA")
        XCTAssertNil(full.key(of: last))
        // the model shows the same numbers (a stored 0 is not "0번")
        let d = try makeProject("oddnumbers")
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        try writeFixes(d, [("a0", 0, "mA"), ("a1", nil, "mA")])
        let model = AppModel()
        model.open(d)
        let fix = { (id: String) in model.candidates.first { $0.id == id }! }
        XCTAssertEqual(model.number(of: fix("a0")), 1)
        XCTAssertEqual(model.number(of: fix("a1")), 2)
        model.selectMark("mA")
        XCTAssertEqual(model.key(of: fix("a0")), 1)
    }

    /// ↓ then ↑ before the first marker's fixes are read: its keys get them all the same. Two reads of one file at
    /// once raced on its cache, and a key could stay "loading" for good (or play the fix cut short).
    func testAMarkerOpenedAgainBeforeItsFixesAreReadGetsThem() throws {
        for run in 0..<3 {
            let d = try makeProject("downup")
            try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
            try writeFixes(d, [("a1", 1, "mA"), ("a2", 2, "mA"), ("b1", 1, "mB")])
            let model = AppModel()
            model.open(d)
            model.selectMark("mA")
            model.openAdjacentMark(1)                                 // ↓
            model.openAdjacentMark(-1)                                // ↑ back while A's fixes are still being read
            XCTAssertEqual(model.selectedMarkID, "mA")
            wait { model.loadedSlots.isSuperset(of: [1, 2]) && model.peaks[1] != nil && model.peaks[2] != nil }
            XCTAssertTrue(model.loadedSlots.isSuperset(of: [1, 2]), "run \(run): \(model.loadedSlots.sorted())")
            XCTAssertFalse(model.status.hasPrefix("오디오를 읽지 못했어요"), "run \(run): \(model.status)")
            XCTAssertEqual(model.candidate(slot: 1)?.id, "a1")
            XCTAssertEqual(model.player?.source(1)?.frames, 48000)
            XCTAssertEqual(model.player?.source(2)?.frames, 48000)
            model.pressDigit(2)
            XCTAssertEqual(model.candidate(slot: model.activeSlot)?.id, "a2")
            // ↑ does not stop the read ↓ started for B's fix: it decodes on in the background and puts its cache in
            // place (a later ↓ maps it). Its temp file is there until then, so the leak check waits for every read the
            // model started (a barrier on its concurrent decode queue) instead of racing the one still writing.
            model.work.sync(flags: .barrier) {}
            let cache = (try? FileManager.default.contentsOfDirectory(atPath: d.appendingPathComponent(".cache").path)) ?? []
            XCTAssertEqual(cache.filter { $0.hasSuffix(".part") }, [], "run \(run)")
            XCTAssertTrue(cache.contains { $0.hasPrefix("b1-") && $0.hasSuffix(".f32") }, "run \(run): \(cache)")
        }
    }

    /// A key whose file did not read is not left "loading" for good: its digit, or opening the marker again, reads
    /// it again; meanwhile its row is not a spinner.
    func testAKeyWhoseReadFailedReadsAgain() throws {
        let d = try makeProject("readfail")
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        try writeFixes(d, [("a1", 1, "mA"), ("a2", 2, "mA"), ("a3", 3, "mA")])
        let bad = ["a2", "a3"].map { d.appendingPathComponent("candidates/\($0).wav") }
        for url in bad {
            try FileManager.default.removeItem(at: url)
            try Data("not audio".utf8).write(to: url)
        }
        let model = AppModel()
        model.open(d)
        model.selectMark("mA")
        wait { model.loadedSlots.contains(1) && !model.isReading(2) && !model.isReading(3) }
        XCTAssertTrue(model.status.hasPrefix("오디오를 읽지 못했어요"), model.status)
        XCTAssertEqual(model.candidate(slot: 2)?.id, "a2")           // the key keeps its fix
        XCTAssertFalse(model.loadedSlots.contains(2))
        XCTAssertFalse(model.isReading(2), "nothing reads it: its row is not a spinner, a click reads it again")
        // the files are good again (made once more): the digit reads its fix and plays it
        for url in bad {
            try FileManager.default.removeItem(at: url)
            try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: url)
        }
        model.pressDigit(2)
        XCTAssertEqual(model.status, "2번 수정본을 읽는 중이에요")
        wait { model.activeSlot == 2 }
        XCTAssertEqual(model.candidate(slot: model.activeSlot)?.id, "a2")
        // and opening the marker again reads the other one
        model.closeMark()
        model.selectMark("mA")
        wait { model.loadedSlots.contains(3) }
        XCTAssertTrue(model.loadedSlots.contains(3))
        model.stop()
    }

    private func writeMaster(_ d: URL) throws {
        try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("master-ab12.wav"))
        try #"{"schema_version":1,"created":"2026-11-16T10:00:00.000+09:00","file":"master-ab12.wav","sample_rate":48000,"channels":2,"duration":1.0,"inputs":{"fixes":[],"bases":[],"settings":{"denoise":false,"soften":false,"loudness":true,"target":-14.0,"ceiling":-1.0}},"changed":[],"loudness":{"on":true,"target":-14.0,"ceiling":-1.0,"before":{"i":null,"tp":null},"gain_db":0.0,"after":{"i":null,"tp":null},"stopped_by_peak":false},"warnings":[]}"#
            .write(to: d.appendingPathComponent("master.json"), atomically: true, encoding: .utf8)
    }

    /// With no marker open, R and the top switch's fixed side mean the fix heard last, as ` does, though the keys were
    /// refilled since and hold another marker's fix or none.
    func testWithNoMarkerOpenRAndTheSwitchMeanTheFixHeardLast() throws {
        let d = try makeProject("lastheard")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7), markRow("mC", 0.9, 0.95)])
        try writeFixes(d, [("a1", 1, "mA"), ("a2", 2, "mA"), ("b1", 1, "mB")])
        try writeMaster(d)
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)
        let heard = { model.candidate(slot: model.activeSlot)?.id }
        wait { model.loadedSlots.contains(Player.masterSlot) }
        // A's fix 1, then a marker without fixes (the keys empty), then the list
        model.selectMark("mA")
        wait { model.loadedSlots.isSuperset(of: [1, 2]) }
        press(18, on: timeline)
        model.selectMark("mC")
        model.closeMark()
        XCTAssertEqual(model.lastCandidateID, "a1")
        XCTAssertEqual(model.fixedLabel, "a1", "the switch names what ` plays, not the 완성본")
        XCTAssertNotEqual(model.fixedSlot, Player.masterSlot)
        press(15, on: timeline)                                   // R: what A's fix 1 took out
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "a1")
        XCTAssertTrue(model.hearingRemoved)
        XCTAssertEqual(model.fixedLabel, "차이: a1")
        press(29, on: timeline)
        // A's fix 2, then B (its fix 1 takes key 1; opening B plays none of it), then the list
        model.selectMark("mA")
        wait { model.candidate(slot: 2)?.id == "a2" && model.loadedSlots.contains(2) }
        press(19, on: timeline)
        model.selectMark("mB")
        wait { model.candidate(slot: 1)?.id == "b1" && model.loadedSlots.contains(1) }
        model.closeMark()
        XCTAssertEqual(model.lastCandidateID, "a2")
        XCTAssertEqual(model.fixedLabel, "a2", "not B's fix in key 1")
        press(15, on: timeline)
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "a2")
        XCTAssertTrue(model.hearingRemoved)
        XCTAssertEqual(model.lastCandidateID, "a2")
        model.stop()
    }

    /// A fix heard from the spare slot whose marker opens goes on from its number key at once: never the original in
    /// between, and while its difference is heard, the same difference.
    func testAFixHeardFromTheSpareGoesOnFromItsKeyWhenItsMarkerOpens() throws {
        let d = try makeProject("sparekey")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7), markRow("mC", 0.9, 0.95)])
        try writeFixes(d, [("a1", 1, "mA"), ("b1", 1, "mB")])
        let model = AppModel()
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.open(d)
        let timeline = TimelineContentView(model: model)
        var seen: [Int] = []
        let sub = model.$activeSlot.dropFirst().sink { seen.append($0) }
        defer { sub.cancel() }
        func heardFromTheSpare(removed: Bool) {
            model.selectMark("mA")
            wait { model.candidate(slot: 1)?.id == "a1" && model.loadedSlots.contains(1) }
            press(18, on: timeline)
            model.selectMark("mC")                                // no fixes: the keys empty
            model.closeMark()
            press(removed ? 15 : 50, on: timeline)                // R or `: A's fix, from the spare slot
            wait { model.activeSlot == Player.spareSlot }
            XCTAssertEqual(model.hearingRemoved, removed)
        }
        heardFromTheSpare(removed: false)
        seen = []
        model.selectMark("mA", seek: false)                       // its marker opens while it plays
        XCTAssertEqual(model.activeSlot, 1)
        XCTAssertEqual(seen, [1], "never through the original")
        XCTAssertEqual(model.player?.active, 1)
        XCTAssertEqual(model.candidate(slot: 1)?.id, "a1")
        XCTAssertNil(model.candidate(slot: Player.spareSlot))
        XCTAssertNil(model.player?.source(Player.spareSlot))
        heardFromTheSpare(removed: true)
        seen = []
        model.selectMark("mA")                                    // a pin or a row: the same difference, from key 1
        XCTAssertEqual(seen, [1])
        XCTAssertEqual(model.player?.active, Player.removed(1))
        XCTAssertTrue(model.hearingRemoved)
        // a deleted marker stops playing its hidden fix; re-listening from the ⋯ submenu and moving it to the spare
        // slot (another marker took key 1) still brings it back to key 1 with ⌘Z
        model.setActive(0)
        XCTAssertFalse(model.hearingRemoved)
        model.pressDigit(1)
        XCTAssertEqual(model.activeSlot, 1)
        undo.beginUndoGrouping(); model.deleteMark("mA"); undo.endUndoGrouping()
        XCTAssertEqual(model.activeSlot, 0)
        let a1 = try XCTUnwrap(model.candidates.first { $0.id == "a1" })
        model.listen(to: a1, at: nil)
        XCTAssertEqual(model.activeSlot, 1)
        model.selectMark("mB")
        XCTAssertEqual(model.activeSlot, Player.spareSlot)
        XCTAssertEqual(model.candidate(slot: Player.spareSlot)?.id, "a1")
        seen = []
        undo.undo()                                               // it comes back, open again
        XCTAssertEqual(model.selectedMarkID, "mA")
        XCTAssertEqual(seen, [1])
        XCTAssertEqual(model.candidate(slot: model.activeSlot)?.id, "a1")
        model.stop()
    }

    /// Opening a marker plays none of its fixes, so the fix heard last stays the one really heard: with no marker open
    /// again ` and R go back to it, and back at its own marker ` finds it again (not the marker's first fix).
    func testOpeningAMarkerDoesNotChangeTheFixHeardLast() throws {
        let d = try makeProject("heardlast")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
        try writeFixes(d, [("a1", 1, "mA"), ("a2", 2, "mA"), ("b1", 1, "mB")])
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)
        let heard = { model.candidate(slot: model.activeSlot)?.id }
        model.selectMark("mA")
        wait { model.loadedSlots.isSuperset(of: [1, 2]) }
        press(19, on: timeline)                                   // A's fix 2
        XCTAssertEqual(heard(), "a2")
        model.selectMark("mB")
        wait { model.candidate(slot: 1)?.id == "b1" && model.loadedSlots.contains(1) }
        XCTAssertEqual(model.fixedLabel, "b1")                    // at B, ` compares with B's own fix
        model.closeMark()
        XCTAssertEqual(model.lastCandidateID, "a2")
        XCTAssertEqual(model.fixedLabel, "a2")
        press(50, on: timeline)                                   // `: A's fix 2 (no key holds it now: the spare slot)
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "a2")
        press(29, on: timeline)
        press(15, on: timeline)                                   // R: what it took out
        wait { model.activeSlot != 0 }
        XCTAssertEqual(heard(), "a2")
        XCTAssertTrue(model.hearingRemoved)
        // A reopened while its fix 2 plays: ` goes to the original, then back to fix 2
        press(29, on: timeline)
        model.selectMark("mA")
        wait { model.candidate(slot: 2)?.id == "a2" && model.loadedSlots.isSuperset(of: [1, 2]) }
        press(19, on: timeline)
        model.closeMark()
        model.selectMark("mA")
        press(50, on: timeline)
        XCTAssertEqual(model.activeSlot, 0)
        press(50, on: timeline)
        XCTAssertEqual(heard(), "a2")
        model.stop()
    }

    /// A minute of silence as a fix's audio: it takes longer to read than a one-second one.
    private func writeLongFix(_ d: URL, _ id: String) throws {
        let dir = d.appendingPathComponent("candidates")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try AVAudioFile(forWriting: dir.appendingPathComponent("\(id).wav"), settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        b.frameLength = 48000
        for _ in 0..<60 { try f.write(from: b) }
        f.close()
    }

    /// ` or R for fix 1 (still loading) after a click on fix 10's row (no key: it loads into the spare slot): fix 1 is
    /// the newer choice, so fix 10 does not take over when its read is in first (nor when it is in last).
    func testBacktickOrRAfterAKeylessRowWaitsForTheNewerFix() throws {
        for spareFirst in [true, false] {
            for (key, removed) in [(UInt16(50), false), (UInt16(15), true)] {
                let name = "spare first: \(spareFirst), key \(key)"
                let d = try makeProject("newer")
                try writeMarks(d, [markRow("mA", 0.1, 0.4)])
                try writeLongFix(d, spareFirst ? "a1" : "a10")        // the other one is the song's one second
                try writeFixes(d, [("a1", 1, "mA"), ("a10", 10, "mA")])
                let model = AppModel()
                model.open(d)
                wait { model.loadedSlots.contains(0) }
                let timeline = TimelineContentView(model: model)
                var order: [Int] = []
                let sub = model.$loadedSlots.sink { s in
                    for slot in [1, Player.spareSlot] where s.contains(slot) && !order.contains(slot) { order.append(slot) }
                }
                defer { sub.cancel() }
                model.selectMark("mA")                                // fix 1 starts loading into key 1
                model.listen(to: try XCTUnwrap(model.candidates.first { $0.id == "a10" }), at: "mA")   // the spare slot
                press(key, on: timeline)                              // then ` / R: fix 1
                XCTAssertEqual(model.status, "1번 수정본을 읽는 중이에요", name)
                // The deliberately slow, minute-long fixture can take over ten seconds on a loaded runner.
                wait(30) { model.loadedSlots.isSuperset(of: [1, Player.spareSlot]) }
                XCTAssertTrue(model.loadedSlots.isSuperset(of: [1, Player.spareSlot]), name)
                settle(0.2)
                model.stop()
                XCTAssertEqual(order, spareFirst ? [Player.spareSlot, 1] : [1, Player.spareSlot], "\(name): which read was in first")
                XCTAssertEqual(model.candidate(slot: model.activeSlot)?.id, "a1", name)
                XCTAssertEqual(model.hearingRemoved, removed, name)
            }
        }
    }

    /// A card fix made at the open marker says its number when it is ready, also past 9, where no digit plays it.
    func testACardFixSaysItsNumberWhenItIsReady() throws {
        let d = try makeProject("cardnumber")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
        try writeFixes(d, (1...9).map { (id: "a\($0)", number: Optional($0), mark: Optional("mA")) }
                       + [("cards-mA", 10, "mA"), ("cards-mB", 1, "mB")])
        let model = AppModel()
        model.open(d)
        model.selectMark("mA")
        model.renderFinished("mA", ok: true, text: "")             // as the engine's render leaves it
        XCTAssertEqual(model.status, "이펙트 수정본 완성 (10번, 숫자 키 없음: 줄을 눌러 들어요)")
        model.renderFinished("mB", ok: true, text: "")             // another marker's: its number is that marker's
        XCTAssertEqual(model.status, "마커 2의 이펙트 수정본 완성 (1번)")
        model.selectMark("mB")
        wait { model.candidate(slot: 1)?.id == "cards-mB" && model.loadedSlots.contains(1) }
        model.renderFinished("mB", ok: true, text: "")             // the open marker's, with a key: heard at once
        XCTAssertEqual(model.status, "이펙트 수정본 완성 (1번)")
        XCTAssertEqual(model.candidate(slot: model.activeSlot)?.id, "cards-mB")
        model.closeMark()
        model.renderFinished("mA", ok: true, text: "")
        XCTAssertEqual(model.status, "마커 1의 이펙트 수정본 완성 (10번)")
        model.stop()
    }

    /// A fix heard from a number key moves to the spare slot (a refill needs the key): the same tap, the same mode.
    func testWhatIsHeardMovesToACopyOfItsAudio() {
        let p = Player(sampleRate: 48000, channels: 2)
        let data = [Float](repeating: 0.3, count: 9600).withUnsafeBufferPointer { Data(buffer: $0) }
        let pcm = PCM(frames: 4800, channels: 2, sampleRate: 48000, data: data)
        p.setSource(0, pcm)
        p.setSource(1, pcm)
        XCTAssertTrue(p.setActive(Player.removed(1)))
        XCTAssertFalse(p.moveActive(to: Player.removed(Player.spareSlot)), "nothing there yet")
        p.setSource(Player.spareSlot, pcm)
        XCTAssertTrue(p.moveActive(to: Player.removed(Player.spareSlot)))
        XCTAssertEqual(p.active, Player.removed(Player.spareSlot))
    }

    func testRBeforeTheOriginalIsInPlaysTheDifferenceOnceBothAre() throws {
        let d = try makeProject("refwait")
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        try writeFixes(d, [("a1", 1, "mA")])                     // a copy of the one-second song
        // then a long original, so the fix's read finishes first
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let long = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000 * 60)!
        long.frameLength = 48000 * 60
        let out = try AVAudioFile(forWriting: d.appendingPathComponent("audio-long.wav"), settings: fmt.settings)
        try out.write(from: long)
        out.close()
        try FileManager.default.removeItem(at: d.appendingPathComponent("audio.wav"))
        try FileManager.default.moveItem(at: d.appendingPathComponent("audio-long.wav"), to: d.appendingPathComponent("audio.wav"))
        let model = AppModel()
        model.open(d)
        model.selectMark("mA")
        model.toggleRemoved()                                    // R while neither is in
        wait(10) { model.loadedSlots.contains(1) }
        XCTAssertFalse(model.loadedSlots.contains(0), "the fix came in first")
        wait(30) { model.loadedSlots.contains(0) }
        XCTAssertTrue(model.loadedSlots.contains(0), "the original read too")
        wait(5) { model.activeSlot == 1 }
        XCTAssertEqual(model.activeSlot, 1, "R's difference plays once the original is in too")
        XCTAssertTrue(model.hearingRemoved)
        model.stop()
    }
}
