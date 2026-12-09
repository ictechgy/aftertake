import AppKit
import SwiftUI
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// AI-made marks: the engine's add_marks writes ai_marks.json, the app takes each entry once and writes a receipt
/// for it in marks.json (taken_ai_marks), in the same write as the marks.
@MainActor
final class AIMarksTests: ProjectTestCase {
    func testAnEntryBecomesAMarkWithItsIdAndAReceiptInTheSameFile() throws {
        let d = try makeProject("ai")
        try #"{"lines":[{"text":"어느새","start":0.1,"end":0.9,"words":[{"w":"어느새","s":0.25,"e":0.6,"est":false}]}]}"#
            .write(to: d.appendingPathComponent("lyrics.json"), atomically: true, encoding: .utf8)
        try writeAIMarks(d, [aiRow("m1a2b3c4d", "0.3", 0.45, extra: #","fmin":2000,"fmax":6000"#)])
        let model = AppModel()
        model.open(d)
        let m = try XCTUnwrap(model.marks.first)
        XCTAssertEqual(m.id, "m1a2b3c4d")                            // the AI's id: its fixes made meanwhile join it
        XCTAssertEqual(m.source, "ai")
        XCTAssertEqual(m.kind, .noise)
        XCTAssertEqual(m.note, "AI가 들은 칙 소리")
        XCTAssertEqual(m.band, 2000...6000)
        XCTAssertEqual(m.amount, .normal)
        XCTAssertEqual(m.keep, ["melody", "timing"])
        XCTAssertEqual(m.status, "open")
        XCTAssertNil(m.requested)
        XCTAssertEqual(m.created, "2026-11-23T10:00:00.000+09:00")
        XCTAssertEqual(m.anchor?.text, "어느새")                      // placed by the app, as for its own marks
        XCTAssertNil(model.selectedMarkID)                           // not opened
        XCTAssertEqual(model.status, "AI가 마커 1개를 추가했어요")
        let saved = try savedMarks(d)                                // written at once, with its receipt
        XCTAssertEqual(saved.marks.map(\.id), ["m1a2b3c4d"])
        XCTAssertEqual(saved.marks.first?.source, "ai")
        XCTAssertEqual(saved.taken_ai_marks, ["m1a2b3c4d": "m1a2b3c4d"])
        // a mark the user adds later is saved with the receipts still there
        model.cursor = 0.8
        model.addMark()
        model.flush()
        XCTAssertEqual(try savedMarks(d).taken_ai_marks, ["m1a2b3c4d": "m1a2b3c4d"])
        XCTAssertNil(try savedMarks(d).marks.first { $0.id != "m1a2b3c4d" }?.source)
    }

    func testADeletedAIMarkDoesNotComeBack() throws {
        let d = try makeProject("aidel")
        let rows = [aiRow("maaaa0001", "0.3", 0.4)]
        try writeAIMarks(d, rows)
        let undo = UndoManager()                                     // grouped per run-loop pass, as in the window
        let model = AppModel()
        model.undoManager = undo
        model.open(d)
        XCTAssertEqual(model.marks.map(\.id), ["maaaa0001"])
        settle(0.1)
        model.deleteMark("maaaa0001")
        settle()
        try writeAIMarks(d, rows + [aiRow("maaaa0002", "0.7", 0.8)])   // the file changes again (another add_marks)
        wait { model.marks.count == 1 }
        XCTAssertEqual(model.marks.map(\.id), ["maaaa0002"])
        model.open(d)                                                // reopening the song
        XCTAssertEqual(model.marks.map(\.id), ["maaaa0002"])
        let fresh = AppModel()                                       // and another run of the app
        fresh.open(d)
        XCTAssertEqual(fresh.marks.map(\.id), ["maaaa0002"])
        XCTAssertEqual(try savedMarks(d).taken_ai_marks?["maaaa0001"], "maaaa0001")
        // ⌘Z: the newer batch goes first, then the deleted one comes back from the app's own undo
        settle(0.1)
        undo.undo()
        XCTAssertEqual(model.marks.map(\.id), [])
        undo.undo()
        XCTAssertEqual(model.marks.map(\.id), ["maaaa0001"])
        XCTAssertEqual(model.marks.first?.source, "ai")
    }

    func testDuplicatesInvalidAndBrokenEntries() throws {
        let d = try makeProject("aibad")
        try writeMarks(d, [markRow("mUser", 0.2, 0.4)])
        try writeAIMarks(d, [
            aiRow("mdup00001", "0.205", 0.405),                                         // the user's spot
            aiRow("mkind0001", "0.5", 0.6, kind: "squeak"),                             // no such kind
            aiRow("mlong0001", "0.9", 1.5),                                             // past the end of the song
            aiRow("mpntband1", "0.5", 0.5, extra: #","fmin":2000,"fmax":6000"#),        // a band on a point
            aiRow("mlowband1", "0.5", 0.6, extra: #","fmin":10,"fmax":6000"#),          // under 20 Hz
            aiRow("mhighbnd1", "0.5", 0.6, extra: #","fmin":2000,"fmax":30000"#),       // past Nyquist
            aiRow("mhalfbnd1", "0.5", 0.6, extra: #","fmin":2000"#),                    // one edge only
            aiRow("mstem0001", "0.5", 0.6, extra: #","stem":"vocals""#),               // no such stem to fix on
            aiRow("mpitch001", "0.5", 0.6, extra: #","pitch":60,"pitch_part":"vocals""#),   // a note: the app's own
            aiRow("mbroken01", "\"soon\"", 0.6),                                        // does not decode
            #"{"start":0.5,"end":0.6}"#,                                                // no id
            aiRow("mgood0001", "0.6", 0.7),
            aiRow("mgood0002", "0.605", 0.705),                                         // the same spot, same batch
            aiRow("mpoint001", "0.8", 0.8, kind: "other"),
        ])
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.marks.map(\.id), ["mUser", "mgood0001", "mpoint001"])     // in time order
        XCTAssertTrue(model.marks[2].isPoint)
        let receipts = model.takenAIMarks
        XCTAssertEqual(receipts["mdup00001"], "mUser")
        XCTAssertEqual(receipts["mgood0002"], "mgood0001")
        for id in ["mkind0001", "mlong0001", "mpntband1", "mlowband1", "mhighbnd1", "mhalfbnd1", "mstem0001", "mpitch001"] {
            XCTAssertEqual(receipts[id], "", id)
        }
        XCTAssertNil(receipts["mbroken01"], "a broken entry is skipped; it hides none of the others")
        XCTAssertEqual(try savedMarks(d).taken_ai_marks, receipts)
        XCTAssertEqual(model.status, "AI가 마커 2개를 추가했어요")
    }

    func testTakingMarksMovesNothingAndOneUndoTakesTheBatchBack() throws {
        let d = try makeProject("aiquiet")
        try writeMarks(d, [markRow("mA", 0.1, 0.3)])
        try writeFixes(d, [("a1", 1, "mA")])
        let undo = UndoManager()
        let model = AppModel()
        model.undoManager = undo
        model.open(d)
        model.selectMark("mA")
        wait { model.loadedSlots.contains(1) }
        model.pressDigit(1)
        model.looping = true
        model.seek(0.2)
        let before = (model.selectedMarkID, model.loopRange, model.cursor, model.activeSlot, model.player?.active, model.markFocused)
        try writeAIMarks(d, [aiRow("mzzzz0001", "0.5", 0.6), aiRow("mzzzz0002", "0.7", 0.8)])
        wait { model.marks.count == 3 }
        XCTAssertEqual(model.selectedMarkID, before.0)
        XCTAssertEqual(model.loopRange, before.1)
        XCTAssertTrue(model.looping)
        XCTAssertEqual(model.cursor, before.2, accuracy: 1e-9)
        XCTAssertEqual(model.activeSlot, before.3)
        XCTAssertEqual(model.player?.active, before.4)
        XCTAssertEqual(model.markFocused, before.5)
        XCTAssertEqual(model.status, "AI가 마커 2개를 추가했어요")
        settle(0.1)                                                  // the run loop closes the undo group
        XCTAssertEqual(undo.undoActionName, "AI 마커 추가")
        undo.undo()                                                  // the whole batch, in one step
        XCTAssertEqual(model.marks.map(\.id), ["mA"])
        undo.redo()
        XCTAssertEqual(model.marks.map(\.id), ["mA", "mzzzz0001", "mzzzz0002"])
        undo.undo()
        settle()
        // the receipts stay: the entries do not come back from the file
        XCTAssertEqual(try savedMarks(d).marks.map(\.id), ["mA"])
        XCTAssertEqual(try savedMarks(d).taken_ai_marks?.count, 2)
        try writeAIMarks(d, [aiRow("mzzzz0001", "0.5", 0.6), aiRow("mzzzz0002", "0.7", 0.8)])
        settle(0.8)
        XCTAssertEqual(model.marks.map(\.id), ["mA"])
        model.stop()
    }

    func testAMarksFileThatDoesNotReadIsNotWrittenOver() throws {
        let d = try makeProject("aibroken")
        // a kind this build does not know: the whole file fails to decode
        let broken = #"{"schema_version":1,"marks":[{"id":"m1","start":0.2,"end":0.3,"kind":"hiss","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""}]}"#
        try broken.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        try writeAIMarks(d, [aiRow("mwait0001", "0.5", 0.6)])
        let model = AppModel()
        model.open(d)
        XCTAssertTrue(model.marksUnreadable)
        XCTAssertEqual(model.status, "marks.json을 읽지 못해 저장을 멈췄어요")
        model.cursor = 0.8
        model.addMark()                                              // shown, but not saved over the file
        let added = try XCTUnwrap(model.selectedMarkID)
        settle()
        model.flush()
        XCTAssertEqual(try String(contentsOf: d.appendingPathComponent("marks.json"), encoding: .utf8), broken)
        XCTAssertTrue(model.takenAIMarks.isEmpty, "no receipt can be saved: the AI marks wait")
        // fixed by hand: it reads again, the AI mark that waited comes in, and the mark added meanwhile is kept
        try writeMarks(d, [markRow("m1", 0.2, 0.3)])
        wait { model.marks.contains { $0.id == "mwait0001" } }
        XCTAssertFalse(model.marksUnreadable)
        XCTAssertEqual(model.marks.map(\.id), ["m1", "mwait0001", added])
        XCTAssertEqual(try savedMarks(d).marks.map(\.id), ["m1", "mwait0001", added])
        XCTAssertEqual(try savedMarks(d).taken_ai_marks, ["mwait0001": "mwait0001"])
    }

    /// marks.json that does not read, as a newer build or a broken edit leaves it: a kind this build does not know.
    private let unreadable = #"{"schema_version":1,"marks":[{"id":"m1","start":0.2,"end":0.3,"kind":"hiss","note":"","amount":"normal","keep":[],"status":"open","created":"","updated":""}]}"#

    func testMarksAddedWhileSavingWasStoppedAreKeptWhenTheFileReadsAgain() throws {
        let d = try makeProject("aispell")
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        let model = AppModel()
        model.open(d)
        var stopped: [Bool] = []                                     // what the panel's notice follows
        let sub = model.$marksUnreadable.dropFirst().sink { stopped.append($0) }
        defer { sub.cancel() }
        try unreadable.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        wait { model.marksUnreadable }                               // it broke while the song was open
        XCTAssertEqual(model.marks.map(\.id), ["mA"])
        model.updateMark("mA") { $0.note = "고친 메모" }
        model.cursor = 0.8
        model.addMark()
        let added = try XCTUnwrap(model.selectedMarkID)
        settle()
        XCTAssertTrue(model.marksUnreadable, "still stopped after the changes: the notice stays up")
        XCTAssertEqual(try String(contentsOf: d.appendingPathComponent("marks.json"), encoding: .utf8), unreadable)
        // fixed by hand, as it was: the memo edited meanwhile stays (the file left that mark alone), and the mark added
        // meanwhile joins it, saved
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        wait { !model.marksUnreadable }
        XCTAssertEqual(model.marks.map(\.id), ["mA", added])
        XCTAssertEqual(model.marks.first?.note, "고친 메모")
        XCTAssertEqual(try savedMarks(d).marks.map(\.id), ["mA", added])
        XCTAssertEqual(try savedMarks(d).marks.first?.note, "고친 메모")
        XCTAssertEqual(model.status, "marks.json 저장을 다시 시작했어요")
        XCTAssertEqual(stopped, [true, false])
    }

    /// Put back as it was, the file left every mark alone: what was done on screen while saving was stopped (memo,
    /// 선택, status, a delete) is kept and saved, not undone by the file's old copy.
    func testChangesMadeWhileSavingWasStoppedAreKeptWhenTheFileIsPutBack() throws {
        let d = try makeProject("aikeep")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
        try writeFixes(d, [("a1", 1, "mA")])
        let model = AppModel()
        model.open(d)
        try unreadable.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        wait { model.marksUnreadable }
        model.updateMark("mA") { $0.note = "고친 메모"; $0.chosen_candidate_id = "a1"; $0.status = "resolved" }
        model.deleteMark("mB")
        settle()
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
        wait { !model.marksUnreadable }
        for (name, list) in [("shown", model.marks), ("saved", try savedMarks(d).marks)] {
            XCTAssertEqual(list.map(\.id), ["mA"], name)                  // mB stays deleted
            XCTAssertEqual(list.first?.note, "고친 메모", name)
            XCTAssertEqual(list.first?.chosen_candidate_id, "a1", name)
            XCTAssertEqual(list.first?.status, "resolved", name)
        }
    }

    /// A mark the fixed file changed is taken as the file has it, also when it was changed on screen too.
    func testAMarkTheFixedFileChangedIsTakenAsTheFileHasIt() throws {
        let d = try makeProject("aiconflict")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
        let model = AppModel()
        model.open(d)
        try unreadable.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        wait { model.marksUnreadable }
        model.updateMark("mA") { $0.note = "앱에서 고침" }
        settle()
        let noted = { (row: String, note: String) in row.replacingOccurrences(of: #""note":"""#, with: #""note":"\#(note)""#) }
        try writeMarks(d, [noted(markRow("mA", 0.1, 0.2), "파일에서 고침"), noted(markRow("mB", 0.6, 0.7), "파일만 고침")])
        wait { !model.marksUnreadable }
        XCTAssertEqual(model.marks.map(\.note), ["파일에서 고침", "파일만 고침"])
        XCTAssertEqual(try savedMarks(d).marks.map(\.note), ["파일에서 고침", "파일만 고침"])
    }

    /// The three-way rule itself (mergeAfterStop): from the marks the file held when it last read, each side keeps what
    /// it changed since, the file's on a conflict; new marks on either side are kept.
    func testTheMergeAfterSavingStoppedKeepsEachSidesChanges() {
        func mark(_ id: String, _ start: Double, _ note: String = "") -> Mark {
            Mark(id: id, start: start, end: start + 0.05, kind: .noise, note: note, amount: .normal, keep: [], anchor: nil,
                 status: "open", chosen_candidate_id: nil, created: "", updated: "")
        }
        let base = [mark("mA", 0.1), mark("mB", 0.3), mark("mC", 0.5)]
        func merge(_ mine: [Mark], _ file: [Mark], base: [Mark] = base) -> [String] {
            AppModel.mergeAfterStop(base: base, mine: mine, file: file).map { $0.note.isEmpty ? $0.id : "\($0.id):\($0.note)" }
        }
        // put back as it was: the app's own list (its edit, its delete)
        XCTAssertEqual(merge([mark("mA", 0.1, "앱"), mark("mC", 0.5)], base), ["mA:앱", "mC"])
        // the file's edit of a mark the app left alone, and its delete of one
        XCTAssertEqual(merge(base, [mark("mA", 0.1), mark("mB", 0.3, "파일")]), ["mA", "mB:파일"])
        // both changed it: the file's; the app deleted one the file changed: the file's comes back; the file deleted one
        // the app changed: gone
        XCTAssertEqual(merge([mark("mA", 0.1, "앱"), mark("mC", 0.5, "앱")], [mark("mA", 0.1, "파일"), mark("mB", 0.3, "파일")]),
                       ["mA:파일", "mB:파일"])
        // new on both sides: the file's where the file has it, the app's in time order; one on a spot the file took is
        // the file's
        XCTAssertEqual(merge(base + [mark("mX", 0.2), mark("mY", 0.7), mark("mZ", 0.9)], base + [mark("mF", 0.8), mark("mG", 0.9)]),
                       ["mA", "mX", "mB", "mC", "mY", "mF", "mG"])
        // no base (the file did not read at open): every mark on screen is new, kept unless the file has its id or spot
        XCTAssertEqual(merge([mark("mA", 0.1, "앱"), mark("mN", 0.6)], [mark("mA", 0.1, "파일"), mark("mB", 0.3)], base: []),
                       ["mA:파일", "mB", "mN"])
    }

    /// marks.json broken just after a check, before the next one: a save in between (quitting, another song, or the
    /// 250 ms save of an edit) stops saving instead of writing over it, as that check would.
    func testASaveRightAfterTheFileBrokeStopsInsteadOfWritingOverIt() throws {
        for flush in [true, false] {
            let d = try makeProject("airace")
            try writeMarks(d, [markRow("mA", 0.1, 0.2)])
            let model = AppModel()
            model.open(d)
            try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
            wait { model.marks.count == 2 }                          // a check has just read the file
            if !flush { model.updateMark("mA") { $0.note = "고친 메모" } }
            try unreadable.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
            if flush { model.flush() } else { settle(0.3) }          // the save lands before the next check
            XCTAssertEqual(try String(contentsOf: d.appendingPathComponent("marks.json"), encoding: .utf8), unreadable, "flush \(flush)")
            XCTAssertTrue(model.marksUnreadable, "flush \(flush)")
            XCTAssertEqual(model.status, "marks.json을 읽지 못해 저장을 멈췄어요")
            guard !flush else { continue }
            // put back as it was: the memo edited just before it broke never reached the file, and it is kept
            try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
            wait { !model.marksUnreadable }
            XCTAssertEqual(model.marks.map(\.note), ["고친 메모", ""])
            XCTAssertEqual(try savedMarks(d).marks.map(\.note), ["고친 메모", ""])
        }
    }

    /// An entry the AI already made a fix on (on its id while it was pending) stays a marker of its own on a spot the user
    /// marked meanwhile: joined to that mark, its fix would show under no marker and never reach it.
    func testAnEntryWithAFixIsNotJoinedToTheMarkOnItsSpot() throws {
        let d = try makeProject("aifixed")
        try writeMarks(d, [markRow("mUser", 0.2, 0.4), markRow("mUser2", 0.6, 0.7)])
        try writeAIMarks(d, [aiRow("mpend0001", "0.2", 0.4), aiRow("mpend0002", "0.205", 0.405)])
        try writeFixes(d, [("a1", 1, "mpend0001")])
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.takenAIMarks["mpend0001"], "mpend0001")
        XCTAssertEqual(model.marks.first { $0.id == "mpend0001" }?.source, "ai")
        XCTAssertEqual(model.candidates(for: "mpend0001").map(\.id), ["a1"])
        XCTAssertTrue(model.shownCandidates(for: nil).isEmpty, "no fix left without a marker")
        XCTAssertEqual(model.takenAIMarks["mpend0002"], "mUser", "one without fixes still joins the mark there")
        // the fix and the entry in one check: the fixes are read first
        try writeFixes(d, [("a1", 1, "mpend0001"), ("b1", 1, "mpend0003")])
        try writeAIMarks(d, [aiRow("mpend0001", "0.2", 0.4), aiRow("mpend0002", "0.205", 0.405), aiRow("mpend0003", "0.6", 0.7)])
        wait { model.takenAIMarks["mpend0003"] != nil }
        XCTAssertEqual(model.takenAIMarks["mpend0003"], "mpend0003")
        XCTAssertEqual(model.candidates(for: "mpend0003").map(\.id), ["b1"])
        XCTAssertEqual(try savedMarks(d).taken_ai_marks?["mpend0003"], "mpend0003")
    }

    /// An entry on a part that becomes fixable in the same check in which marks.json reads again: it is checked after
    /// the stems of that check, not refused for good against the old ones.
    func testAStemEntryWaitingForTheFileIsCheckedAgainstTheNewStems() throws {
        for movedAway in [false, true] {
            let d = try makeProject("aistem")
            try writeMarks(d, [markRow("mA", 0.1, 0.2)])
            let model = AppModel()
            model.open(d)
            try unreadable.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
            wait { model.marksUnreadable }
            // with no check in between: the vocal becomes fixable, an AI mark on it comes in, and marks.json reads again
            try FileManager.default.createDirectory(at: d.appendingPathComponent("stems"), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: d.appendingPathComponent("stems/vocals.wav"))
            try #"{"at":"2026-11-23T10:00:00.000+09:00","parts":[{"part":"vocals","name":"보컬","file":"stems/vocals.wav","fix":true}]}"#
                .write(to: d.appendingPathComponent("stems.json"), atomically: true, encoding: .utf8)
            try writeAIMarks(d, [aiRow("mvoc00001", "0.5", 0.6, extra: #","stem":"vocals""#)])
            if movedAway {
                try FileManager.default.moveItem(at: d.appendingPathComponent("marks.json"), to: d.appendingPathComponent("marks-broken.json"))
            } else {
                try writeMarks(d, [markRow("mA", 0.1, 0.2)])
            }
            wait { !model.marksUnreadable }
            settle(0.2)
            let name = movedAway ? "moved away" : "fixed"
            XCTAssertEqual(model.fixableStems.map(\.part), ["vocals"], name)
            XCTAssertEqual(model.takenAIMarks["mvoc00001"], "mvoc00001", name)
            XCTAssertEqual(model.marks.first { $0.id == "mvoc00001" }?.stem, "vocals", name)
            XCTAssertEqual(try savedMarks(d).taken_ai_marks?["mvoc00001"], "mvoc00001", name)
            let fresh = AppModel()
            fresh.open(d)
            XCTAssertTrue(fresh.marks.contains { $0.id == "mvoc00001" }, name)
        }
    }

    /// A card change made while saving was stopped could not be rendered (the engine reads the cards from marks.json):
    /// its render is made once saving resumes, whether the file was moved away or put back.
    func testACardRenderAskedWhileSavingWasStoppedIsMadeWhenItResumes() throws {
        for movedAway in [true, false] {
            let d = try makeProject("airesume")
            try writeMarks(d, [markRow("mA", 0.1, 0.2)])
            let model = AppModel()
            model.open(d)
            try unreadable.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
            wait { model.marksUnreadable }
            model.setCard("mA", .declick, on: true, amount: 0.7)
            settle(0.6)
            XCTAssertNil(model.renderingMarkID)
            XCTAssertTrue(model.renderWork.isEmpty)
            if movedAway {
                try FileManager.default.moveItem(at: d.appendingPathComponent("marks.json"), to: d.appendingPathComponent("marks-broken.json"))
            } else {
                try writeMarks(d, [markRow("mA", 0.1, 0.2)])         // as it was: the card change on screen is kept
            }
            wait { !model.marksUnreadable }
            let name = movedAway ? "moved away" : "put back"
            let render = try XCTUnwrap(model.renderWork["mA"], "\(name): the render that waited is scheduled")
            render.cancel()                                          // not the engine itself here
            XCTAssertEqual(model.cards(for: try XCTUnwrap(model.marks.first)).first { $0.kind == "declick" }?.amount, 0.7, name)
        }
    }

    /// ⇧⌘Z of an AI batch after the user marked one of its spots meanwhile: that AI mark joins the user's mark (its receipt
    /// names it), as when the batch came in, instead of a second marker on the spot; one the AI made a fix on comes back.
    func testRedoingABatchJoinsAMarkMadeMeanwhileOnItsSpot() throws {
        for withFix in [false, true] {
            let d = try makeProject("airedo")
            if withFix { try writeFixes(d, [("f1", 1, "maiai0001")]) }
            let undo = UndoManager()
            let model = AppModel()
            model.undoManager = undo
            model.open(d)
            settle(0.1)
            try writeAIMarks(d, [aiRow("maiai0001", "0.3", 0.4), aiRow("maiai0002", "0.6", 0.7)])
            wait { model.marks.count == 2 }
            settle(0.1)
            undo.undo()                                              // the batch goes
            settle(0.1)
            model.selection = 0.3...0.4                              // the user marks the first one's spot (a word, M)
            model.addMark()
            let user = try XCTUnwrap(model.selectedMarkID)
            settle(0.1)
            XCTAssertTrue(undo.canRedo)
            undo.redo()
            let expected = withFix ? [user, "maiai0001", "maiai0002"] : [user, "maiai0002"]
            XCTAssertEqual(model.marks.map(\.id), expected, "with a fix: \(withFix)")
            XCTAssertEqual(model.takenAIMarks["maiai0001"], withFix ? "maiai0001" : user)
            model.flush()
            XCTAssertEqual(try savedMarks(d).marks.map(\.id), expected)
            XCTAssertEqual(try savedMarks(d).taken_ai_marks?["maiai0001"], withFix ? "maiai0001" : user)
            settle(0.1)
            undo.undo()
            XCTAssertEqual(model.marks.map(\.id), [user])
            undo.redo()
            XCTAssertEqual(model.marks.map(\.id), expected)
        }
    }

    /// The saving notice sits under the marker list, not over it: a list that fills the panel still scrolls its last rows
    /// out from under the notice (they stayed covered for as long as saving was stopped).
    func testTheSavingNoticeLeavesRoomToScrollTheLastRowsOut() throws {
        let d = try makeProject("ainotice")
        try writeMarks(d, (0..<14).map { markRow(String(format: "m%02d", $0), 0.02 + Double($0) * 0.065, 0.04 + Double($0) * 0.065) })
        let model = AppModel()
        model.open(d)
        defer { model.stop() }
        let host = NSHostingView(rootView: ContentView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.borderless],
                              backing: .buffered, defer: false)       // the smallest window; never shown
        window.contentView = host
        defer { window.contentView = nil }                           // the view lets go of the model for the next tests
        settle(0.8)
        func scrollViews(_ v: NSView) -> [NSScrollView] {
            ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrollViews)
        }
        /// The top of what the marker list shows when scrolled as far down as it goes.
        func listEnd() throws -> CGFloat {
            let list = try XCTUnwrap(scrollViews(host).first { $0.convert($0.bounds, to: host).minX >= 600 }, "the marker list")
            let doc = try XCTUnwrap(list.documentView)
            let clip = list.contentView
            let down = NSPoint(x: clip.bounds.minX, y: doc.isFlipped ? 1e6 : -1e6)
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: down, size: clip.bounds.size)).origin)
            list.reflectScrolledClipView(clip)
            settle(0.3)
            return list.documentVisibleRect.minY
        }
        let plain = try listEnd()
        try unreadable.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        wait { model.marksUnreadable }
        settle(0.6)                                                  // the notice slides in
        XCTAssertGreaterThan(try listEnd() - plain, 40, "the last rows scroll out from under the notice")
    }

    func testMovingAnUnreadableMarksFileAwayKeepsTheMarksShown() throws {
        let d = try makeProject("aimoved")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.6, 0.7)])
        let model = AppModel()
        model.open(d)
        try unreadable.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        wait { model.marksUnreadable }
        XCTAssertEqual(model.marks.map(\.id), ["mA", "mB"])          // kept while saving is stopped
        try writeAIMarks(d, [aiRow("mwait0002", "0.4", 0.5)])
        settle(0.7)
        XCTAssertTrue(model.takenAIMarks.isEmpty, "no receipt can be saved: it waits")
        // the broken file moved aside: the marks kept are the only copy, so they are saved, not an empty list
        try FileManager.default.moveItem(at: d.appendingPathComponent("marks.json"), to: d.appendingPathComponent("marks-broken.json"))
        wait { !model.marksUnreadable }
        XCTAssertEqual(model.marks.map(\.id), ["mA", "mwait0002", "mB"])   // and the AI mark that waited comes in
        XCTAssertEqual(try savedMarks(d).marks.map(\.id), ["mA", "mwait0002", "mB"])
        XCTAssertEqual(try savedMarks(d).taken_ai_marks, ["mwait0002": "mwait0002"])
        model.flush()
        XCTAssertEqual(try savedMarks(d).marks.map(\.id), ["mA", "mwait0002", "mB"])
    }

    /// With saving stopped, nothing that has the engine read marks.json starts: it would work from the file's old
    /// marks and cards, not the ones on screen, and its busy message would hide the warning.
    func testEngineRunsDoNotStartWhileSavingIsStopped() throws {
        let d = try makeProject("aistale")
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        let model = AppModel()
        model.open(d)
        try unreadable.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        wait { model.marksUnreadable }
        let warning = "marks.json을 읽지 못해 저장을 멈췄어요"
        model.status = ""
        model.findSimilar("mA")
        XCTAssertNil(model.searchingMarkID)
        XCTAssertEqual(model.status, warning)
        model.status = ""
        model.findDonors("mA")
        XCTAssertNil(model.searchingDonorsMarkID)
        XCTAssertEqual(model.status, warning)
        model.status = ""
        model.buildMaster()
        XCTAssertNil(model.masterWork)
        XCTAssertEqual(model.status, warning)
        model.status = ""
        model.setCard("mA", .declick, on: true, amount: 0.7)        // a slider let go: its render waits too
        settle(0.6)
        XCTAssertNil(model.renderingMarkID)
        XCTAssertTrue(model.renderWork.isEmpty)
        XCTAssertEqual(model.status, warning)
        XCTAssertEqual(try String(contentsOf: d.appendingPathComponent("marks.json"), encoding: .utf8), unreadable)
    }

    /// AI marks that come in while the delete panel is up: 되돌리기 brings the marker back and the batch keeps its own
    /// ⌘Z step (it takes them out by id); the panel stops saying ⌘Z brings the marker back, as ⌘Z takes the batch first.
    func testABatchAfterADeleteKeepsItsUndoStep() throws {
        let d = try makeProject("aibar")
        try writeMarks(d, [markRow("mA", 0.1, 0.2)])
        let undo = UndoManager()                                     // grouped per run-loop pass, as in the window
        let model = AppModel()
        model.undoManager = undo
        model.open(d)
        settle(0.1)
        model.deleteMark("mA")
        settle(0.1)
        XCTAssertEqual(model.deletedMark?.commandZ, true)
        try writeAIMarks(d, [aiRow("mzzzz0001", "0.5", 0.6)])
        wait { model.marks.count == 1 }
        settle(0.1)
        XCTAssertEqual(model.deletedMark?.mark.id, "mA")             // the panel is still up
        XCTAssertEqual(model.deletedMark?.commandZ, false)
        model.undoDelete()
        XCTAssertEqual(model.marks.map(\.id), ["mA", "mzzzz0001"])
        XCTAssertNil(model.deletedMark)
        XCTAssertTrue(undo.canUndo)
        XCTAssertEqual(undo.undoActionName, "AI 마커 추가")
        settle(0.1)
        undo.undo()                                                  // the batch goes; the marker stays
        XCTAssertEqual(model.marks.map(\.id), ["mA"])
        undo.redo()
        XCTAssertEqual(model.marks.map(\.id), ["mA", "mzzzz0001"])
    }

    func testTheSessionSaysWhichMarkerIsOpenAndWhatThisBuildTakes() throws {
        let d = try makeProject("aisession")
        try writeMarks(d, [markRow("mA", 0.1, 0.3)])
        try writeFixes(d, [("a1", 1, "mA")])
        let model = AppModel()
        model.open(d)
        model.selectMark("mA")
        wait { model.loadedSlots.contains(1) }
        model.pressDigit(1)
        settle()
        var s = try session(d)
        XCTAssertEqual(s.open_mark, "mA")
        XCTAssertEqual(s.open, true)
        XCTAssertEqual(s.caps, ["ai_marks", "numbers"])
        XCTAssertEqual(s.active_source, "a1")
        XCTAssertEqual(s.active_label, "a1")                         // no "1. ": fix numbers count per marker
        model.deleteMark("mA")                                       // the page closes by itself
        settle()
        XCTAssertNil(try session(d).open_mark)
        model.flush()                                                // leaving the song (another one, or quitting)
        s = try session(d)
        XCTAssertEqual(s.open, false)
    }

    func testAFolderThatCannotBeOpenedLeavesTheSongOnScreenOpen() throws {
        let a = try makeProject("stay")
        let bad = try makeProject("bad")
        try "not a project".write(to: bad.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(a)
        settle(0.3)
        model.open(bad)
        XCTAssertEqual(model.root, a, "still the song on screen")
        XCTAssertEqual(try session(a).open, true, "its session was not closed")
        // and its check goes on: an AI mark for it still comes in
        try writeAIMarks(a, [aiRow("mstay0001", "0.2", 0.3)])
        wait { model.marks.contains { $0.id == "mstay0001" } }
        XCTAssertTrue(model.marks.contains { $0.id == "mstay0001" })
    }
}
