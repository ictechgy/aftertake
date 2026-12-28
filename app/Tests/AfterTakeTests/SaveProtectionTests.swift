import AVFoundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// Saving next to another writer (2026-12-16): marks.json and beat.json are never written over a change this app
/// has not seen, a project that was only looked at is not written back at all, what belonged to one project does
/// not follow into the next, and the phone's receipts are let go oldest first.
final class SaveProtectionTests: ProjectTestCase {
    private func bytes(_ d: URL, _ name: String = "marks.json") throws -> Data {
        try Data(contentsOf: d.appendingPathComponent(name))
    }

    private func writeMarksFile(_ d: URL, _ rows: [String], extra: String = "", version: Int = 1) throws {
        try #"{"schema_version":\#(version),"marks":[\#(rows.joined(separator: ","))]\#(extra)}"#
            .write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
    }

    // MARK: marks.json changed by something else before the 0.5 s check saw it

    /// The file gained a mark and a receipt after this app last read it; a save here keeps them with its own edit.
    func testAWriteBeforeTheCheckKeepsWhatWasAddedToTheFile() throws {
        let d = try makeProject("marks-add")
        try writeMarks(d, [markRow("first", 0.1, 0.2)])
        let model = AppModel()
        defer { model.closeProject() }
        model.open(d)
        XCTAssertEqual(model.marksOnDisk.map(\.id), ["first"])
        XCTAssertFalse(model.marksDirty)

        // another writer, and no check in between (the run loop does not turn)
        try writeMarksFile(d, [markRow("first", 0.1, 0.2), markRow("remote", 0.5, 0.6)], extra: #","taken_ai_marks":{"ai1":"remote"}"#)
        model.updateMark("first") { $0.note = "mine" }
        XCTAssertTrue(model.marksDirty)
        XCTAssertTrue(model.writeMarksNow())

        let saved = try savedMarks(d)
        XCTAssertEqual(saved.marks.map(\.id), ["first", "remote"])
        XCTAssertEqual(saved.marks[0].note, "mine")
        XCTAssertEqual(saved.taken_ai_marks, ["ai1": "remote"])
        XCTAssertEqual(model.marks, saved.marks, "the screen shows what was saved")
        XCTAssertEqual(model.marksOnDisk, saved.marks)
        XCTAssertFalse(model.marksDirty)
        XCTAssertFalse(model.marksUnreadable)
    }

    /// The file's own edit and delete are kept; this app's edit of an untouched mark and its new mark are kept too;
    /// a mark both sides changed is taken as the file has it (mergeAfterStop).
    func testAWriteBeforeTheCheckKeepsEditsAndDeletesMadeInTheFile() throws {
        let d = try makeProject("marks-edit")
        try writeMarks(d, [markRow("first", 0.1, 0.12), markRow("second", 0.3, 0.32), markRow("third", 0.5, 0.52)])
        let model = AppModel()
        defer { model.closeProject() }
        model.open(d)

        try writeMarks(d, [markRow("first", 0.1, 0.12),
                           markRow("second", 0.3, 0.32).replacingOccurrences(of: #""note":"""#, with: #""note":"external""#)])
        model.updateMark("first") { $0.note = "local" }
        model.updateMark("second") { $0.note = "conflicting edit" }
        model.cursor = 0.8
        model.addMark()
        let new = try XCTUnwrap(model.marks.first { $0.start == 0.8 })
        XCTAssertTrue(model.writeMarksNow())

        let saved = try savedMarks(d).marks
        XCTAssertEqual(saved.map(\.id), ["first", "second", new.id], "third stays deleted, the new mark stays")
        XCTAssertEqual(saved.map(\.note), ["local", "external", ""])
        XCTAssertEqual(model.marks, saved)
        XCTAssertEqual(model.marksOnDisk, saved)
    }

    /// The ordinary save (0.25 s after an edit) goes the same way as the one made at once.
    func testTheDebouncedSaveKeepsWhatWasAddedToTheFile() throws {
        let d = try makeProject("marks-debounce")
        try writeMarks(d, [markRow("first", 0.1, 0.2)])
        let model = AppModel()
        defer { model.closeProject() }
        model.open(d)
        try writeMarks(d, [markRow("first", 0.1, 0.2), markRow("remote", 0.5, 0.6)])
        model.updateMark("first") { $0.note = "mine" }
        wait { (try? self.savedMarks(d).marks.first?.note) == "mine" }
        settle(0.7)                                   // and the 0.5 s check after it changes nothing
        let saved = try savedMarks(d).marks
        XCTAssertEqual(saved.map(\.id), ["first", "remote"])
        XCTAssertEqual(saved[0].note, "mine")
        XCTAssertEqual(model.marks, saved)
        XCTAssertFalse(model.marksDirty)
    }

    /// An untouched file with an edit made here still saves the plain way, and a second save finds nothing to merge.
    func testSavingWithNoOutsideChangeIsUnchanged() throws {
        let d = try makeProject("marks-plain")
        try writeMarks(d, [markRow("first", 0.1, 0.2), markRow("second", 0.3, 0.4)])
        let model = AppModel()
        defer { model.closeProject() }
        model.open(d)
        model.deleteMark("second")
        model.updateMark("first") { $0.note = "a" }
        XCTAssertTrue(model.writeMarksNow())
        XCTAssertEqual(try savedMarks(d).marks.map(\.id), ["first"])
        model.updateMark("first") { $0.note = "b" }
        XCTAssertTrue(model.writeMarksNow())
        XCTAssertEqual(try savedMarks(d).marks.map(\.note), ["b"])
        XCTAssertEqual(model.marks.map(\.id), ["first"])
    }

    // MARK: leaving a project

    /// A song that was only opened is left byte for byte: a key this app does not know, written by something else,
    /// is not lost to a save nobody asked for.
    func testAnUntouchedSongIsNotWrittenBackOnLeaving() throws {
        for leave in ["close", "open another", "quit"] {
            let d = try makeProject("marks-untouched")
            try writeMarksFile(d, [markRow("first", 0.1, 0.2)], extra: #","made_by_something_else":{"keep":true}"#)
            let before = try bytes(d)
            let model = AppModel()
            model.open(d)
            XCTAssertEqual(model.marks.map(\.id), ["first"])
            settle(0.6)                               // a check or two
            // the file changes after the last look, and the project is left before the next one
            try writeMarksFile(d, [markRow("first", 0.1, 0.2), markRow("remote", 0.5, 0.6)], extra: #","made_by_something_else":{"keep":true}"#)
            let changed = try bytes(d)
            XCTAssertNotEqual(before, changed)
            switch leave {
            case "close": model.closeProject()
            case "open another": model.open(try makeProject("marks-next"))
            default: model.flush()
            }
            XCTAssertEqual(try bytes(d), changed, leave)
            model.closeProject()
        }
    }

    /// An edit made here is written on leaving, with what the file gained meanwhile.
    func testAnEditedSongIsWrittenOnLeaving() throws {
        let d = try makeProject("marks-dirty")
        try writeMarks(d, [markRow("first", 0.1, 0.2)])
        let model = AppModel()
        model.open(d)
        try writeMarks(d, [markRow("first", 0.1, 0.2), markRow("remote", 0.5, 0.6)])
        model.updateMark("first") { $0.note = "last words" }
        model.closeProject()                          // before the 0.25 s save
        let saved = try savedMarks(d).marks
        XCTAssertEqual(saved.map(\.id), ["first", "remote"])
        XCTAssertEqual(saved[0].note, "last words")
        XCTAssertFalse(model.marksDirty)
        XCTAssertTrue(model.marksOnDisk.isEmpty)
    }

    /// marks.json from a newer app: this one never writes it, on leaving or after an edit, with or without a change.
    func testAMarksFileFromANewerAppIsNeverWritten() throws {
        let d = try makeProject("marks-newer")
        try writeMarksFile(d, [markRow("first", 0.1, 0.2)], extra: #","layers":[1,2]"#, version: schemaVersion + 1)
        let before = try bytes(d)
        let model = AppModel()
        model.open(d)
        XCTAssertTrue(model.marksUnreadable, "saving is stopped, as for a file that does not read")
        XCTAssertFalse(model.writeMarksNow())
        model.cursor = 0.4
        model.addMark()                               // an edit while stopped
        settle(0.5)
        XCTAssertEqual(try bytes(d), before)
        model.closeProject()
        XCTAssertEqual(try bytes(d), before)

        // it becomes a newer app's file while the song is open, after the last check: leaving does not write it
        let e = try makeProject("marks-newer-later")
        try writeMarks(e, [markRow("first", 0.1, 0.2)])
        model.open(e)
        model.updateMark("first") { $0.note = "mine" }
        try writeMarksFile(e, [markRow("first", 0.1, 0.2)], version: schemaVersion + 1)
        let newer = try bytes(e)
        model.closeProject()
        XCTAssertEqual(try bytes(e), newer)

        // the phone's ops on a project that is not open do not write it either
        let op = LinkOp(op_id: "op-1", type: .addMark, mark_id: "mphone1", start: 0.3, end: 0.3)
        let answer = try XCTUnwrap(model.applyMobileOps(LinkOpBatchRequest(client_id: "dev", ops: [op]),
                                                        forSlug: e.lastPathComponent, inDir: e))
        XCTAssertEqual(answer.receipts.map(\.status), ["rejected"])
        XCTAssertEqual(answer.receipts.first?.reason, "marks_unreadable")
        XCTAssertEqual(try bytes(e), newer)
    }

    // MARK: 모두 마커 추가 belongs to its project

    private func projectWithSuggestions(_ name: String) throws -> URL {
        let d = try makeProject(name)
        try writeMarks(d, [markRow("m1", 0.2, 0.2)])
        try #"{"schema_version":1,"searches":[{"mark_id":"m1","template":[0.2,0.21],"suggestions":[{"id":"m1@500","start":0.5,"end":0.5,"score":0.9},{"id":"m1@700","start":0.7,"end":0.7,"score":0.8},{"id":"m1@900","start":0.9,"end":0.9,"score":0.7}]}]}"#
            .write(to: d.appendingPathComponent("suggestions.json"), atomically: true, encoding: .utf8)
        return d
    }

    func testTheLastAcceptAllIsForgottenWhenTheProjectIsLeft() throws {
        let model = AppModel()
        defer { model.closeProject() }

        // another song opened
        let a = try projectWithSuggestions("accept-a")
        model.open(a)
        model.acceptAllSuggestions(from: "m1")
        XCTAssertEqual(model.lastAcceptedAll.count, 3)
        let b = try makeProject("accept-b")
        try writeMarks(b, [markRow("other", 0.4, 0.4)])
        model.open(b)
        XCTAssertTrue(model.lastAcceptedAll.isEmpty)
        model.undoAcceptAll()                                        // nothing of the song before to take back
        XCTAssertEqual(model.marks.map(\.id), ["other"])
        XCTAssertEqual(try savedMarks(a).marks.count, 4, "the marks made in the first song stay in it")

        // the project closed
        let c = try projectWithSuggestions("accept-c")
        model.open(c)
        model.acceptAllSuggestions(from: "m1")
        XCTAssertEqual(model.lastAcceptedAll.count, 3)
        model.closeProject()
        XCTAssertTrue(model.lastAcceptedAll.isEmpty)
        XCTAssertEqual(try savedMarks(c).marks.count, 4)

        // a beat opened over the song
        let e = try projectWithSuggestions("accept-e")
        model.open(e)
        model.acceptAllSuggestions(from: "m1")
        XCTAssertEqual(model.lastAcceptedAll.count, 3)
        let beat = try makeProject("accept-beat")
        try #"{"schema_version":1,"kind":"beat","title":"Beat"}"#
            .write(to: beat.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        model.open(beat)
        model.beat?.player.headless = true
        XCTAssertNotNil(model.beat)
        XCTAssertTrue(model.lastAcceptedAll.isEmpty)
        XCTAssertEqual(try savedMarks(e).marks.count, 4)

        // the same song opened again keeps nothing either
        model.open(e)
        XCTAssertTrue(model.lastAcceptedAll.isEmpty)
        XCTAssertEqual(model.marks.count, 4)
    }

    // MARK: the phone's receipts

    /// Past 2,000 receipts the oldest go, in the order they were made. With ids that sort backwards (each newer one
    /// before the older ones) the newest must still be the ones kept: sending the last op again is a duplicate.
    func testReceiptsPast2000LetTheOldestGoNotTheFirstByName() throws {
        XCTAssertEqual(MobileReceiptsFile.maxReceipts, 2000)
        let d = try makeProject("receipts")
        try writeMarks(d, [markRow("m1", 0.2, 0.3)])
        let model = AppModel()
        let slug = d.lastPathComponent
        let total = 2005
        // op-9999 first, then op-9998, …: every later id sorts before every earlier one
        let ids = (0..<total).map { String(format: "op-%04d", 9999 - $0) }
        let ops = ids.enumerated().map { i, id in
            LinkOp(op_id: id, type: .requestAI, mark_id: "m1", requested: i % 2 == 0)
        }
        let first = try XCTUnwrap(model.applyMobileOps(LinkOpBatchRequest(client_id: "dev", ops: ops), forSlug: slug, inDir: d))
        XCTAssertEqual(Set(first.receipts.map(\.status)), ["applied"])

        let file = try JSONDecoder().decode(MobileReceiptsFile.self, from: bytes(d, ".mobile_receipts.json"))
        XCTAssertEqual(file.applied_ops.count, 2000)
        XCTAssertEqual(file.applied_order.count, 2000)
        XCTAssertEqual(Set(file.applied_order), Set(file.applied_ops.keys))
        XCTAssertEqual(file.applied_order, ids.suffix(2000).map { "dev:\($0)" }, "oldest first, as they were applied")
        for gone in ids.prefix(5) { XCTAssertNil(file.applied_ops["dev:\(gone)"], gone) }
        for kept in ids.suffix(5) { XCTAssertNotNil(file.applied_ops["dev:\(kept)"], kept) }

        // the newest ops sent again (the answer was lost on the way): duplicates, not applied twice
        let again = try XCTUnwrap(model.applyMobileOps(LinkOpBatchRequest(client_id: "dev", ops: Array(ops.suffix(3))),
                                                       forSlug: slug, inDir: d))
        XCTAssertEqual(again.receipts.map(\.status), ["duplicate", "duplicate", "duplicate"])
        XCTAssertEqual(again.receipts.map(\.mark_id), ["m1", "m1", "m1"])
    }

    func testReceiptOrderIsRepairedAndWrittenOnlyWhenThereIsOne() throws {
        // a file from before the order was kept: read, and written back as it was while nothing is recorded
        let old = #"{"applied_ops":{"b":"m2","a":"m1"},"schema_version":1}"#
        var file = try JSONDecoder().decode(MobileReceiptsFile.self, from: Data(old.utf8))
        XCTAssertTrue(file.applied_order.isEmpty)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        XCTAssertEqual(String(decoding: try enc.encode(file), as: UTF8.self), #"{"applied_ops":{"a":"m1","b":"m2"},"schema_version":1}"#)

        // its receipts are the oldest, by name; then the recorded ones in order
        file.repairOrder()
        XCTAssertEqual(file.applied_order, ["a", "b"])
        file.record(key: "0-new", markID: "m3", limit: 3)
        XCTAssertEqual(file.applied_order, ["a", "b", "0-new"])
        file.record(key: "0-newer", markID: "", limit: 3)
        XCTAssertEqual(file.applied_order, ["b", "0-new", "0-newer"])
        XCTAssertEqual(file.applied_ops, ["b": "m2", "0-new": "m3", "0-newer": ""])
        file.record(key: "0-new", markID: "m9", limit: 3)             // the same op again keeps its place
        XCTAssertEqual(file.applied_order, ["b", "0-new", "0-newer"])
        XCTAssertEqual(file.applied_ops["0-new"], "m9")
        XCTAssertEqual(try JSONDecoder().decode(MobileReceiptsFile.self, from: try enc.encode(file)), file)

        // an order that does not match the map (keys gone, a key twice, keys it never had) is put right
        var bent = MobileReceiptsFile(applied_ops: ["x": "", "y": "", "z": ""], applied_order: ["gone", "y", "y", "x"])
        bent.repairOrder()
        XCTAssertEqual(bent.applied_order, ["z", "y", "x"])
    }

    // MARK: beat.json

    private func makeBeatFolder(_ name: String) throws -> URL {
        let d = try makeProject(name)
        try FileManager.default.removeItem(at: d.appendingPathComponent("marks.json"))
        try #"{"schema_version":1,"kind":"beat","title":"\#(name)"}"#
            .write(to: d.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        return d
    }

    private func openBeat(_ d: URL) -> BeatModel {
        let m = BeatModel(root: d, title: "beat")
        m.player.headless = true
        m.previewOnPick = false
        return m
    }

    /// beat.json rewritten by another writer with one change (as the app writes it).
    private func writeBeatElsewhere(_ d: URL, tempo: Double) throws -> Data {
        var doc = try JSONDecoder().decode(BeatDocument.self, from: bytes(d, "beat.json"))
        doc.tempo = tempo
        let data = try XCTUnwrap(ProjectFiles.encoded(doc))
        try data.write(to: d.appendingPathComponent("beat.json"), options: .atomic)
        return data
    }

    private func conflictCopies(_ d: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("beat.conflict-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func savedTempo(_ d: URL) throws -> Double {
        try JSONDecoder().decode(BeatDocument.self, from: bytes(d, "beat.json")).tempo
    }

    /// A beat that was only opened is not written when it is closed: what another writer put in beat.json stays.
    func testClosingAnUntouchedBeatLeavesBeatJSONAsItIs() throws {
        let d = try makeBeatFolder("beat-untouched")
        let first = openBeat(d)                       // no beat.json yet: the template is written
        XCTAssertFalse(first.isDirty)
        first.close()
        let made = try bytes(d, "beat.json")

        let m = openBeat(d)
        XCTAssertFalse(m.isDirty)
        let outside = try writeBeatElsewhere(d, tempo: 133)
        XCTAssertNotEqual(outside, made)
        XCTAssertTrue(m.flush(), "nothing to save is not a failed save")
        XCTAssertEqual(try bytes(d, "beat.json"), outside)
        m.close()
        XCTAssertEqual(try bytes(d, "beat.json"), outside)
        XCTAssertEqual(try savedTempo(d), 133)
        XCTAssertTrue(try conflictCopies(d).isEmpty)

        // through the app, the way a beat is really left
        let app = AppModel()
        app.open(d)
        app.beat?.player.headless = true
        XCTAssertEqual(app.beat?.doc.tempo, 133)
        let later = try writeBeatElsewhere(d, tempo: 71)
        app.flush()                                   // quitting
        XCTAssertEqual(try bytes(d, "beat.json"), later)
        app.closeProject()
        XCTAssertEqual(try bytes(d, "beat.json"), later)
        XCTAssertTrue(try conflictCopies(d).isEmpty)
    }

    /// An edit made here is saved, and what something else had written into beat.json meanwhile is kept beside it.
    func testSavingOverAnOutsideChangeKeepsACopyOfIt() throws {
        let d = try makeBeatFolder("beat-conflict")
        let m = openBeat(d)
        defer { m.close() }
        let outside = try writeBeatElsewhere(d, tempo: 77)

        m.setTempo(99)
        XCTAssertTrue(m.isDirty)
        XCTAssertTrue(m.flush())
        XCTAssertFalse(m.isDirty)
        XCTAssertEqual(try savedTempo(d), 99, "this app's beat is the one saved")
        let copies = try conflictCopies(d)
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try Data(contentsOf: copies[0]), outside, "the other writer's file, byte for byte")
        XCTAssertEqual(m.lastConflictBackup?.lastPathComponent, copies[0].lastPathComponent)
        XCTAssertTrue(m.status.contains(copies[0].lastPathComponent), m.status)

        // its own file is not an outside change: more edits and saves make no more copies
        m.setTempo(101)
        XCTAssertTrue(m.flush())
        m.setTempo(103)
        settle(0.5)                                   // the debounced save
        XCTAssertFalse(m.isDirty)
        XCTAssertEqual(try savedTempo(d), 103)
        XCTAssertEqual(try conflictCopies(d).count, 1)

        // a second outside change in the same second gets its own copy
        let outside2 = try writeBeatElsewhere(d, tempo: 55)
        m.setTempo(105)
        XCTAssertTrue(m.flush())
        let all = try conflictCopies(d)
        XCTAssertEqual(all.count, 2)
        XCTAssertTrue(try all.contains { try Data(contentsOf: $0) == outside2 })
        XCTAssertEqual(try savedTempo(d), 105)

        // a file that already holds exactly what is about to be written is not a conflict
        m.setTempo(107)
        try XCTUnwrap(ProjectFiles.encoded(m.doc)).write(to: d.appendingPathComponent("beat.json"), options: .atomic)
        XCTAssertTrue(m.flush())
        XCTAssertEqual(try conflictCopies(d).count, 2)
        XCTAssertEqual(try savedTempo(d), 107)
    }

    /// Closing an edited beat saves it, also over an outside change (kept as a copy).
    func testClosingAnEditedBeatSavesIt() throws {
        let d = try makeBeatFolder("beat-close")
        let m = openBeat(d)
        m.setTempo(111)
        XCTAssertTrue(m.isDirty)
        m.close()                                     // before the debounced save
        XCTAssertEqual(try savedTempo(d), 111)
        XCTAssertTrue(try conflictCopies(d).isEmpty)

        let n = openBeat(d)
        let outside = try writeBeatElsewhere(d, tempo: 66)
        n.setTempo(112)
        n.close()
        XCTAssertEqual(try savedTempo(d), 112)
        let copies = try conflictCopies(d)
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try Data(contentsOf: copies[0]), outside)
    }

    /// A save that fails leaves the beat unsaved: it is tried again, not taken as done.
    func testAFailedBeatSaveIsNotTakenAsSaved() throws {
        let d = try makeBeatFolder("beat-fail")
        let m = openBeat(d)
        defer { m.close() }
        let before = try bytes(d, "beat.json")
        m.setTempo(123)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: d.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path) }
        XCTAssertFalse(m.flush())
        XCTAssertTrue(m.isDirty)
        XCTAssertEqual(try bytes(d, "beat.json"), before)

        // an outside change that cannot be copied (the folder takes no new file) is not written over either
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path)
        let outside = try writeBeatElsewhere(d, tempo: 44)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: d.path)
        XCTAssertFalse(m.flush())
        XCTAssertTrue(m.isDirty)
        XCTAssertEqual(try bytes(d, "beat.json"), outside)
        XCTAssertNil(m.lastConflictBackup)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path)
        XCTAssertTrue(m.flush())
        XCTAssertFalse(m.isDirty)
        XCTAssertEqual(try savedTempo(d), 123)
        XCTAssertEqual(try conflictCopies(d).count, 1)
    }

    /// Unsaved marks refuse close, switching away to another song or beat, and hold undo intact until saved or forced.
    func testUnsavedMarksBlockCloseAndProjectSwitchUntilSavedOrForced() throws {
        let d1 = try makeProject("dirty-song")
        let d2 = try makeProject("other-song")
        let b2 = try makeBeatFolder("other-beat")
        try writeMarks(d1, [markRow("first", 0.1, 0.2)])

        let model = AppModel()
        let undo = UndoManager()
        model.undoManager = undo
        model.open(d1)
        model.setKind("first", .melody)
        model.updateMark("first") { $0.note = "edited" }
        XCTAssertTrue(model.marksDirty)
        XCTAssertTrue(undo.canUndo)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: d1.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d1.path) }

        XCTAssertFalse(model.flush())
        XCTAssertFalse(model.closeProject())
        XCTAssertEqual(model.root, d1)
        XCTAssertEqual(model.marks.first?.note, "edited")
        XCTAssertTrue(model.marksDirty)
        XCTAssertTrue(undo.canUndo)
        XCTAssertNotNil(model.activeError)

        XCTAssertFalse(model.open(d2))
        XCTAssertEqual(model.root, d1)
        XCTAssertEqual(model.marks.first?.note, "edited")

        XCTAssertFalse(model.openBeat(b2, title: "other-beat"))
        XCTAssertEqual(model.root, d1)
        XCTAssertTrue(undo.canUndo)

        let recoveryURL = d2.appendingPathComponent("marks.recovery.json")
        XCTAssertTrue(model.saveRecoveryCopy(to: recoveryURL))
        let recovered = try JSONDecoder().decode(MarksFile.self, from: Data(contentsOf: recoveryURL))
        XCTAssertEqual(recovered.marks.first?.note, "edited")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d1.path)
        XCTAssertTrue(model.closeProject())
        XCTAssertNil(model.root)
        XCTAssertEqual(try savedMarks(d1).marks.first?.note, "edited")

        // Force close discards un-saveable edits only when explicitly asked
        model.open(d1)
        model.updateMark("first") { $0.note = "discard-me" }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: d1.path)
        XCTAssertFalse(model.closeProject())
        XCTAssertEqual(model.root, d1)
        XCTAssertTrue(model.closeProject(force: true))
        XCTAssertNil(model.root)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d1.path)
        XCTAssertEqual(try savedMarks(d1).marks.first?.note, "edited")
    }

    /// Unsaved beat edits block close/switch under write failure, whereas clean unreadable projects still close cleanly.
    func testUnsavedBeatBlocksCloseAndSwitchWhileCleanUnreadableClosesCleanly() throws {
        let dBeat = try makeBeatFolder("dirty-beat")
        let dSong = try makeProject("switch-song")

        let app = AppModel()
        let undo = UndoManager()
        app.undoManager = undo
        app.open(dBeat)
        let beat = try XCTUnwrap(app.beat)
        beat.player.headless = true
        beat.previewOnPick = false
        beat.setTempo(138)
        XCTAssertTrue(beat.isDirty)
        XCTAssertTrue(undo.canUndo)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dBeat.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dBeat.path) }

        XCTAssertFalse(beat.close())
        XCTAssertFalse(app.closeProject())
        XCTAssertEqual(app.root, dBeat)
        XCTAssertEqual(app.beat?.doc.tempo, 138)
        XCTAssertTrue(app.beat?.isDirty == true)
        XCTAssertTrue(undo.canUndo)

        XCTAssertFalse(app.open(dSong))
        XCTAssertEqual(app.root, dBeat)
        XCTAssertTrue(undo.canUndo)

        XCTAssertTrue(app.closeProject(force: true))
        XCTAssertNil(app.root)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dBeat.path)

        // Clean unreadable marks.json still lets closing & switching succeed without overwriting the file
        let cleanBad = try makeProject("clean-unreadable")
        let badBytes = Data("{not json".utf8)
        try badBytes.write(to: cleanBad.appendingPathComponent("marks.json"), options: .atomic)
        let app2 = AppModel()
        app2.open(cleanBad)
        XCTAssertTrue(app2.marksUnreadable)
        XCTAssertFalse(app2.hasUnsavedEdits)
        XCTAssertTrue(app2.closeProject())
        XCTAssertNil(app2.root)
        XCTAssertEqual(try bytes(cleanBad, "marks.json"), badBytes)
    }

    /// ProjectFiles.write(data:_:) refuses newer schema_version (including 64-bit integer boundaries) and read failures,
    /// while allowing v1, lower/non-integer/bool/string/missing versions, and non-JSON files.
    func testProjectFilesWriteGuardsNewerSchemaVersion() throws {
        let d = try makeProject("schema-guard")
        let files = ProjectFiles(root: d)
        let replacement = Data(#"{"schema_version":1,"ok":true}"#.utf8)

        for rawVersion in ["2", "2.0", "999", "9223372036854775807", "9223372036854775808", "18446744073709551615", "1e30"] {
            let futureBytes = Data(#"{"schema_version":\#(rawVersion),"extra":"keep"}"#.utf8)
            try futureBytes.write(to: files.url("app.json"), options: .atomic)
            XCTAssertFalse(files.write(data: replacement, "app.json"), "must refuse schema_version \(rawVersion)")
            XCTAssertEqual(try bytes(d, "app.json"), futureBytes, "must keep bytes for \(rawVersion)")
        }

        for allowed in [
            #"{"schema_version":1}"#,
            #"{"schema_version":1.0}"#,
            #"{"schema_version":0}"#,
            #"{"schema_version":-1}"#,
            #"{"schema_version":2.5}"#,
            #"{"schema_version":true}"#,
            #"{"schema_version":"2"}"#,
            #"{"unversioned":true}"#,
            "{not json",
        ] {
            try Data(allowed.utf8).write(to: files.url("note.json"), options: .atomic)
            XCTAssertTrue(files.write(data: replacement, "note.json"), "must allow \(allowed)")
            XCTAssertEqual(try bytes(d, "note.json"), replacement, "must write exact raw bytes for \(allowed)")
        }

        // Read failure on an existing file must refuse overwrite rather than bypassing the version check.
        let protected = Data(#"{"schema_version":2,"secret":"keep"}"#.utf8)
        let protectedURL = files.url("locked.json")
        try protected.write(to: protectedURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: protectedURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: protectedURL.path) }
        XCTAssertFalse(files.write(data: replacement, "locked.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: protectedURL.path)
        XCTAssertEqual(try bytes(d, "locked.json"), protected)
    }

    /// Quitting or closing during an active beat MIDI recording commits and persists the take before flushing.
    func testClosingAndFlushingBeatCommitsActiveMIDIRecording() throws {
        for mode in ["close", "flush"] {
            let dBeat = try makeBeatFolder("beat-rec-\(mode)")
            let app = AppModel()
            let undo = UndoManager()
            app.undoManager = undo
            app.open(dBeat)
            let beat = try XCTUnwrap(app.beat)
            beat.player.headless = true
            beat.previewOnPick = false
            let row = try XCTUnwrap(beat.addInstrumentTrack(createStarterClip: false))
            XCTAssertTrue(beat.flush())
            var take = BeatMIDITake(row: row, startBar: 0, limitBars: 4, looping: false,
                                    stepFrames: 6000, quantize: .off, mode: .overdub)
            take.receive(BeatMIDIEvent(channel: 0, message: .noteOn(60, 100)),
                         port: .init(source: 1, channel: 0), step: 0)
            take.receive(BeatMIDIEvent(channel: 0, message: .noteOff(60)),
                         port: .init(source: 1, channel: 0), step: 4)
            beat.midiTake = take
            beat.midiRecordingTrackID = row
            XCTAssertFalse(beat.isDirty)
            XCTAssertTrue(beat.recordingBusy)
            XCTAssertTrue(app.hasUnsavedEdits)

            if mode == "close" {
                XCTAssertTrue(beat.close())
            } else {
                XCTAssertTrue(app.flush())
            }
            XCTAssertFalse(beat.recordingBusy)
            let saved = try XCTUnwrap(ProjectFiles(root: dBeat).read(BeatDocument.self, "beat.json"))
            XCTAssertTrue(saved.effectiveClips.contains { $0.track_id == row && $0.notes.contains { $0.pitch == 60 } },
                          "recorded MIDI take must be saved on \(mode)")
            _ = app.closeProject(force: true)
        }
    }

    /// MIDI clip limit failure, recovery copy round-trip, deleted track rejection, queued recordings,
    /// replace-mode retry semantics, and sticky audio failure must all hold without silent loss.
    func testRecordingCommitFailureBlocksCloseAndSwitchUntilRetryOrForce() throws {
        func makeTake(row: String, startBar: Int = 0, limitBars: Int = 4,
                      mode: BeatMIDIRecordMode = .overdub, pitch: UInt8) -> BeatMIDITake {
            var take = BeatMIDITake(row: row, startBar: startBar, limitBars: limitBars, looping: false,
                                    stepFrames: 6000, quantize: .off, mode: mode)
            take.receive(BeatMIDIEvent(channel: 0, message: .noteOn(pitch, 100)),
                         port: .init(source: 1, channel: 0), step: 0)
            take.receive(BeatMIDIEvent(channel: 0, message: .noteOff(pitch)),
                         port: .init(source: 1, channel: 0), step: 4)
            return take
        }

        // 1. Valid 128-clip limit (Finding E) + recovery copy save & reopen round-trip.
        let dBeat = try makeBeatFolder("beat-rec-full")
        let dRecovery = try makeBeatFolder("beat-rec-recovery")
        let dSong = try makeProject("beat-rec-switch-song")
        let app = AppModel()
        let undo = UndoManager()
        undo.groupsByEvent = false
        app.undoManager = undo
        func separateUndo(_ body: () -> Void) {
            undo.beginUndoGrouping()
            defer { undo.endUndoGrouping() }
            body()
        }
        app.open(dBeat)
        let beat = try XCTUnwrap(app.beat)
        beat.player.headless = true
        beat.previewOnPick = false
        var createdRow: String?
        separateUndo { createdRow = beat.addInstrumentTrack(createStarterClip: false) }
        let row = try XCTUnwrap(createdRow)
        let filler = (0..<BeatDocument.maxClips).map { i in
            MidiClip(id: "filler-\(i)", track_id: "bass", name: "F", start_bar: 0, bars: 1, notes: [])
        }
        separateUndo { beat.change("fill") { $0.clips = filler } }
        XCTAssertTrue(beat.flush())
        XCTAssertFalse(beat.isDirty)

        beat.midiTake = makeTake(row: row, pitch: 64)
        beat.midiRecordingTrackID = row
        XCTAssertFalse(beat.close())
        XCTAssertEqual(beat.pendingMIDIRecordings.count, 1)
        XCTAssertTrue(beat.hasPendingRecordingFailure)
        XCTAssertTrue(app.hasUnsavedEdits)
        XCTAssertFalse(app.flush())
        XCTAssertFalse(app.open(dSong))
        XCTAssertEqual(app.root, dBeat)

        // Save recovery copy and reopen from it: all 128 bass clips AND pending take A survive.
        let recoveryURL = dBeat.appendingPathComponent("beat.recovery.json")
        XCTAssertTrue(app.saveRecoveryCopy(to: recoveryURL))
        let recoveryData = try Data(contentsOf: recoveryURL)
        try recoveryData.write(to: dRecovery.appendingPathComponent("beat.json"), options: .atomic)
        let reopened = BeatModel(root: dRecovery, title: "Recovery")
        reopened.player.headless = true
        reopened.previewOnPick = false
        XCTAssertEqual(reopened.doc.effectiveClips.count, BeatDocument.maxClips)
        XCTAssertEqual(reopened.pendingMIDIRecordings.count, 1)
        XCTAssertEqual(reopened.pendingMIDIRecordings.first?.clip.notes.first?.pitch, 64)
        XCTAssertEqual(reopened.pendingMIDIRecordings.first?.mode, .overdub)
        reopened.change("tempo-while-pending") { $0.tempo = 104 }
        XCTAssertTrue(reopened.flush())
        XCTAssertFalse(reopened.close())
        XCTAssertTrue(reopened.close(force: true))
        let reopenedAfterFlush = BeatModel(root: dRecovery, title: "RecoveryAfterFlush")
        reopenedAfterFlush.player.headless = true
        reopenedAfterFlush.previewOnPick = false
        XCTAssertEqual(reopenedAfterFlush.doc.tempo, 104)
        XCTAssertEqual(reopenedAfterFlush.pendingMIDIRecordings.count, 1)
        XCTAssertEqual(reopenedAfterFlush.pendingMIDIRecordings.first?.clip.notes.first?.pitch, 64)
        reopenedAfterFlush.change("free-slot") { $0.clips?.removeLast() }
        XCTAssertTrue(reopenedAfterFlush.close())
        let reloadedFromRecovery = BeatModel(root: dRecovery, title: "Recovery2")
        reloadedFromRecovery.player.headless = true
        reloadedFromRecovery.previewOnPick = false
        XCTAssertEqual(reloadedFromRecovery.doc.effectiveClips.count, BeatDocument.maxClips)
        XCTAssertTrue(reloadedFromRecovery.pendingMIDIRecordings.isEmpty)
        XCTAssertTrue(reloadedFromRecovery.doc.effectiveClips.contains {
            $0.track_id == row && $0.notes.contains { $0.pitch == 64 }
        })
        XCTAssertTrue(reloadedFromRecovery.close(force: true))

        // 2. Removing the target track of a pending MIDI take is refused (Finding #2).
        separateUndo { beat.removeInstrumentTrack(row) }
        XCTAssertNotNil(beat.doc.instrument(row))
        XCTAssertEqual(beat.pendingMIDIRecordings.count, 1)

        // 3. Second recording never discards take A (Finding B).
        // B1: Still at 128 clips -> toggleRecording() is blocked; direct stopMIDIRecording queues [A, B].
        beat.midiArmedTrackID = row
        beat.toggleRecording()
        XCTAssertFalse(beat.recordingBusy)
        XCTAssertEqual(beat.pendingMIDIRecordings.count, 1)
        beat.midiTake = makeTake(row: row, startBar: 1, pitch: 67)
        beat.midiRecordingTrackID = row
        var stoppedB1 = true
        separateUndo { stoppedB1 = beat.stopMIDIRecording() }
        XCTAssertFalse(stoppedB1)
        XCTAssertEqual(beat.pendingMIDIRecordings.map { $0.clip.notes.first?.pitch }, [64, 67])

        // B2: Free 1 slot -> direct take C commits A first, then queues [B, C] (never losing A!).
        separateUndo { beat.change("free-one-slot") { $0.clips?.removeLast() } }
        beat.midiTake = makeTake(row: row, startBar: 2, pitch: 69)
        beat.midiRecordingTrackID = row
        var stoppedB2 = true
        separateUndo { stoppedB2 = beat.stopMIDIRecording() }
        XCTAssertFalse(stoppedB2)
        XCTAssertTrue(beat.doc.effectiveClips.contains {
            $0.track_id == row && $0.notes.contains { $0.pitch == 64 }
        })
        XCTAssertEqual(beat.pendingMIDIRecordings.map { $0.clip.notes.first?.pitch }, [67, 69])

        // Free two more slots so B and C both flush and survive reload.
        separateUndo {
            beat.change("free-two-slots") {
                $0.clips?.removeAll { $0.id == "filler-0" || $0.id == "filler-1" }
            }
        }
        var flushedBC = false
        separateUndo { flushedBC = app.flush() }
        XCTAssertTrue(flushedBC)
        XCTAssertTrue(beat.pendingMIDIRecordings.isEmpty)
        XCTAssertFalse(beat.hasPendingRecordingFailure)
        let saved = try XCTUnwrap(ProjectFiles(root: dBeat).read(BeatDocument.self, "beat.json"))
        for pitch in [64, 67, 69] {
            XCTAssertTrue(saved.effectiveClips.contains {
                $0.track_id == row && $0.notes.contains { $0.pitch == pitch }
            })
        }

        // 4. Replace mode retry preserves .replace split semantics (Finding D).
        let dReplace = try makeBeatFolder("beat-rec-replace")
        let replaceApp = AppModel()
        let replaceUndo = UndoManager()
        replaceApp.undoManager = replaceUndo
        replaceApp.open(dReplace)
        let rBeat = try XCTUnwrap(replaceApp.beat)
        rBeat.player.headless = true
        rBeat.previewOnPick = false
        let rRow = try XCTUnwrap(rBeat.addInstrumentTrack(createStarterClip: false))
        let bass126 = (0..<(BeatDocument.maxClips - 2)).map { i in
            MidiClip(id: "b-\(i)", track_id: "bass", name: "B", start_bar: 0, bars: 1, notes: [])
        }
        let fourBarClip = MidiClip(
            id: "orig-4bar",
            track_id: rRow,
            name: "Orig",
            start_bar: 0,
            bars: 4,
            notes: [
                MidiNote(pitch: 60, step: 0, len: 1, vel: 0.8),
                MidiNote(pitch: 62, step: 16, len: 1, vel: 0.8),
                MidiNote(pitch: 64, step: 32, len: 1, vel: 0.8),
                MidiNote(pitch: 65, step: 48, len: 1, vel: 0.8),
            ]
        )
        rBeat.change("setup-replace") { $0.clips = bass126 + [fourBarClip] }
        XCTAssertEqual(rBeat.doc.effectiveClips.count, BeatDocument.maxClips - 1)
        XCTAssertTrue(rBeat.flush())

        rBeat.midiTake = makeTake(row: rRow, startBar: 1, limitBars: 1, mode: .replace, pitch: 72)
        rBeat.midiRecordingTrackID = rRow
        XCTAssertFalse(rBeat.stopMIDIRecording())
        XCTAssertEqual(rBeat.pendingMIDIRecordings.count, 1)
        XCTAssertEqual(rBeat.pendingMIDIRecordings.first?.mode, .replace)
        // Two consecutive flushes must BOTH return false (never degrading .replace to .overdub).
        XCTAssertFalse(replaceApp.flush())
        XCTAssertFalse(replaceApp.flush())

        rBeat.change("free-bass-slot") { $0.clips?.removeAll { $0.id == "b-0" } }
        XCTAssertTrue(replaceApp.flush())
        let rSaved = try XCTUnwrap(ProjectFiles(root: dReplace).read(BeatDocument.self, "beat.json"))
        XCTAssertEqual(rSaved.effectiveClips.count, BeatDocument.maxClips)
        let rowClips = rSaved.effectiveClips.filter { $0.track_id == rRow }.sorted { $0.start_bar < $1.start_bar }
        XCTAssertEqual(rowClips.map(\.start_bar), [0, 1, 2])
        XCTAssertEqual(rowClips.map(\.bars), [1, 1, 2])
        XCTAssertEqual(rowClips[0].notes.map(\.pitch), [60])
        XCTAssertEqual(rowClips[1].notes.map(\.pitch), [72])
        XCTAssertEqual(rowClips[2].notes.map(\.pitch), [64, 65])
        XCTAssertTrue(replaceApp.closeProject(force: true))

        // 5. Audio failure banner NEVER discards a later pending MIDI take (Finding #1 P0).
        beat.midiArmedTrackID = nil
        beat.armedAudioTracks.removeAll()
        let rec = try BeatRecorder(root: dBeat,
                                   selections: [.init(id: "mic", channel: 0, records: true, monitors: false)],
                                   rate: 48_000, passFrames: 180, passes: 2, latencyMS: 0,
                                   ringCapacity: 128, automaticDrain: false)
        rec.inject(interleaved: Array(repeating: 0.25, count: 100))
        rec.inject(interleaved: Array(repeating: 0.25, count: 140))
        beat.recorder = rec
        beat.recordAnchor = (0, nil, 96_000)
        beat.recordingState = .recording
        XCTAssertFalse(beat.close())
        XCTAssertTrue(beat.audioRecordingCommitFailed)
        XCTAssertTrue(app.hasUnsavedEdits)

        // Pressing Record with no armed tracks must NOT clear audioRecordingCommitFailed.
        beat.toggleRecording()
        XCTAssertTrue(beat.audioRecordingCommitFailed)
        XCTAssertFalse(app.flush())

        // Capture the stale audio-ignore banner action BEFORE recording a pending MIDI take.
        XCTAssertFalse(app.open(dSong))
        XCTAssertEqual(app.root, dBeat)
        let staleAudioDiscard = try XCTUnwrap(app.activeError?.actions.first {
            $0.kind == .discardAudioRecordingFailure
        })

        // Now record a pending MIDI take at bar 3 (128 clips already full).
        beat.midiTake = makeTake(row: row, startBar: 3, pitch: 74)
        beat.midiRecordingTrackID = row
        var stoppedWithAudioFail = true
        separateUndo { stoppedWithAudioFail = beat.stopMIDIRecording() }
        XCTAssertFalse(stoppedWithAudioFail)
        XCTAssertEqual(beat.pendingMIDIRecordings.map { $0.clip.notes.first?.pitch }, [74])

        // Invoking the stale audio-ignore button clears ONLY audioRecordingCommitFailed; MIDI stays intact!
        app.performErrorAction(staleAudioDiscard)
        XCTAssertFalse(beat.audioRecordingCommitFailed)
        XCTAssertEqual(beat.pendingMIDIRecordings.map { $0.clip.notes.first?.pitch }, [74])
        XCTAssertFalse(app.flush())
        XCTAssertFalse(beat.retryPendingRecordingCommit())

        // Auto-save while pending persists pending_midi_recordings; targeted discard clears only named IDs.
        separateUndo { beat.change("tempo-auto-save-pending") { $0.tempo = 108 } }
        XCTAssertTrue(beat.flush())
        beat.midiTake = makeTake(row: row, startBar: 4, pitch: 76)
        beat.midiRecordingTrackID = row
        var stoppedExtra = true
        separateUndo { stoppedExtra = beat.stopMIDIRecording() }
        XCTAssertFalse(stoppedExtra)
        let pendingIDs = beat.pendingMIDIRecordings.map(\.clip.id)
        XCTAssertEqual(pendingIDs.count, 2)
        beat.discardPendingMIDIRecordings(ids: [pendingIDs[1]])
        XCTAssertEqual(beat.pendingMIDIRecordings.map(\.clip.id), [pendingIDs[0]])
        beat.discardPendingMIDIRecordings(ids: [pendingIDs[0]])
        XCTAssertTrue(beat.pendingMIDIRecordings.isEmpty)
        XCTAssertTrue(beat.isDirty)
        XCTAssertTrue(app.flush())
        let clearedAfterDiscard = BeatModel(root: dBeat, title: "Cleared")
        clearedAfterDiscard.player.headless = true
        clearedAfterDiscard.previewOnPick = false
        XCTAssertTrue(clearedAfterDiscard.pendingMIDIRecordings.isEmpty)
        XCTAssertTrue(clearedAfterDiscard.close(force: true))
        XCTAssertTrue(app.closeProject(force: true))
        XCTAssertNil(app.root)
    }

    /// Reopened recovery files with missing tracks offer rebind-to-keys and targeted discard (Finding #2).
    func testReopenedMissingTrackPendingMIDIOffersRebindAndDiscard() throws {
        let dSong = try makeProject("missing-track-switch-song")
        for actionKind in ["rebind", "discard"] {
            let dBeat = try makeBeatFolder("beat-missing-\(actionKind)")
            let baseDoc = BeatDocument.template(.boomBap)
            let pending = PendingMIDIRecording(
                clip: MidiClip(id: "pending-missing-1", track_id: "inst-gone", name: "Synth",
                               start_bar: 0, bars: 1, notes: [MidiNote(pitch: 67, step: 0, len: 1, vel: 0.8)]),
                mode: .overdub
            )
            let envData = try XCTUnwrap(ProjectFiles.encoded(BeatRecoveryDocument(beat: baseDoc, pending_midi_recordings: [pending])))
            try envData.write(to: dBeat.appendingPathComponent("beat.json"), options: .atomic)

            let app = AppModel()
            let undo = UndoManager()
            app.undoManager = undo
            app.open(dBeat)
            let beat = try XCTUnwrap(app.beat)
            beat.player.headless = true
            beat.previewOnPick = false
            XCTAssertEqual(beat.pendingMIDIRecordings.count, 1)
            XCTAssertFalse(app.flush())
            XCTAssertFalse(app.open(dSong))
            XCTAssertEqual(app.root, dBeat)

            if actionKind == "rebind" {
                let rebindAction = try XCTUnwrap(app.activeError?.actions.first {
                    if case .rebindMissingPendingMIDIToKeys = $0.kind { return true }
                    return false
                })
                app.performErrorAction(rebindAction)
                XCTAssertTrue(beat.pendingMIDIRecordings.isEmpty)
                XCTAssertTrue(app.flush())
                let reloaded = BeatModel(root: dBeat, title: "Rebound")
                reloaded.player.headless = true
                reloaded.previewOnPick = false
                XCTAssertTrue(reloaded.pendingMIDIRecordings.isEmpty)
                XCTAssertTrue(reloaded.doc.effectiveClips.contains {
                    $0.track_id == "keys" && $0.notes.contains { $0.pitch == 67 }
                })
                XCTAssertTrue(reloaded.close(force: true))
            } else {
                let discardAction = try XCTUnwrap(app.activeError?.actions.first {
                    if case .discardPendingMIDIRecordings(_, let missingOnly) = $0.kind { return !missingOnly }
                    return false
                })
                app.performErrorAction(discardAction)
                XCTAssertTrue(beat.pendingMIDIRecordings.isEmpty)
                XCTAssertTrue(app.flush())
                let reloaded = BeatModel(root: dBeat, title: "Discarded")
                reloaded.player.headless = true
                reloaded.previewOnPick = false
                XCTAssertTrue(reloaded.pendingMIDIRecordings.isEmpty)
                XCTAssertTrue(reloaded.doc.effectiveClips.isEmpty)
                XCTAssertTrue(reloaded.close(force: true))
            }
            XCTAssertTrue(app.closeProject(force: true))
        }

        // P1-A: Rebinding missing-track .replace takes to "keys" must NOT erase existing "keys" or sibling takes.
        let dRebindReplace = try makeBeatFolder("beat-rebind-replace")
        var replaceDoc = BeatDocument.template(.boomBap)
        replaceDoc.clips = [
            MidiClip(id: "existing-keys", track_id: "keys", name: "Keys", start_bar: 0, bars: 1,
                     notes: [MidiNote(pitch: 64, step: 0, len: 1, vel: 0.8)]),
        ]
        let pendingA = PendingMIDIRecording(
            clip: MidiClip(id: "pending-a", track_id: "inst-a", name: "A", start_bar: 0, bars: 1,
                           notes: [MidiNote(pitch: 60, step: 0, len: 1, vel: 0.8)]),
            mode: .replace
        )
        let pendingB = PendingMIDIRecording(
            clip: MidiClip(id: "pending-b", track_id: "inst-b", name: "B", start_bar: 0, bars: 1,
                           notes: [MidiNote(pitch: 72, step: 0, len: 1, vel: 0.8)]),
            mode: .replace
        )
        let rrData = try XCTUnwrap(ProjectFiles.encoded(
            BeatRecoveryDocument(beat: replaceDoc, pending_midi_recordings: [pendingA, pendingB])
        ))
        try rrData.write(to: dRebindReplace.appendingPathComponent("beat.json"), options: .atomic)
        let rrBeat = BeatModel(root: dRebindReplace, title: "RebindReplace")
        rrBeat.player.headless = true
        rrBeat.previewOnPick = false
        XCTAssertTrue(rrBeat.rebindMissingPendingMIDITracksToKeys(ids: ["pending-a", "pending-b"]))
        XCTAssertTrue(rrBeat.pendingMIDIRecordings.isEmpty)
        let keysPitches = Set(rrBeat.doc.effectiveClips.filter { $0.track_id == "keys" }.flatMap { $0.notes.map(\.pitch) })
        XCTAssertEqual(keysPitches, [60, 64, 72])
        XCTAssertTrue(rrBeat.close())

        // P2-D: Mixed queue (missing track + valid "bass") offers targeted missing-only discard and discard-all.
        let dMixed = try makeBeatFolder("beat-mixed-pending")
        let mixedMissing = PendingMIDIRecording(
            clip: MidiClip(id: "miss-p", track_id: "inst-gone", name: "P", start_bar: 0, bars: 1,
                           notes: [MidiNote(pitch: 67, step: 0, len: 1, vel: 0.8)]),
            mode: .overdub
        )
        let mixedValid = PendingMIDIRecording(
            clip: MidiClip(id: "valid-q", track_id: "bass", name: "Q", start_bar: 1, bars: 1,
                           notes: [MidiNote(pitch: 48, step: 0, len: 1, vel: 0.8)]),
            mode: .overdub
        )
        let mixedData = try XCTUnwrap(ProjectFiles.encoded(
            BeatRecoveryDocument(beat: BeatDocument.template(.boomBap), pending_midi_recordings: [mixedMissing, mixedValid])
        ))
        try mixedData.write(to: dMixed.appendingPathComponent("beat.json"), options: .atomic)
        let mixedApp = AppModel()
        let mixedUndo = UndoManager()
        mixedApp.undoManager = mixedUndo
        mixedApp.open(dMixed)
        let mixedBeat = try XCTUnwrap(mixedApp.beat)
        mixedBeat.player.headless = true
        mixedBeat.previewOnPick = false
        XCTAssertFalse(mixedApp.open(dSong))
        let discardOnlyMissing = try XCTUnwrap(mixedApp.activeError?.actions.first {
            if case .discardPendingMIDIRecordings(let ids, let missingOnly) = $0.kind {
                return missingOnly && ids == ["miss-p"]
            }
            return false
        })
        XCTAssertTrue(mixedApp.activeError?.actions.contains {
            if case .discardPendingMIDIRecordings(let ids, let missingOnly) = $0.kind {
                return !missingOnly && ids == ["miss-p", "valid-q"]
            }
            return false
        } == true)
        mixedApp.performErrorAction(discardOnlyMissing)
        XCTAssertEqual(mixedBeat.pendingMIDIRecordings.map(\.clip.id), ["valid-q"])
        XCTAssertTrue(mixedApp.flush())
        XCTAssertTrue(mixedApp.closeProject(force: true))

        // R5 P1-1: Valid keys .replace queued after or before a missing-track .replace must not erase the rebound take.
        for (name, order) in [("missing-first", true), ("keys-first", false)] {
            let dOrder = try makeBeatFolder("beat-rebind-order-\(name)")
            var docWithKeys = BeatDocument.template(.boomBap)
            docWithKeys.clips = [
                MidiClip(id: "old-keys", track_id: "keys", name: "Old", start_bar: 0, bars: 1,
                         notes: [MidiNote(pitch: 64, step: 0, len: 1, vel: 0.8)]),
            ]
            let missTake = PendingMIDIRecording(
                clip: MidiClip(id: "miss-60", track_id: "inst-gone", name: "Miss", start_bar: 0, bars: 1,
                               notes: [MidiNote(pitch: 60, step: 0, len: 1, vel: 0.8)]),
                mode: .replace
            )
            let keysReplace = PendingMIDIRecording(
                clip: MidiClip(id: "keys-72", track_id: "keys", name: "Keys", start_bar: 0, bars: 1,
                               notes: [MidiNote(pitch: 72, step: 0, len: 1, vel: 0.8)]),
                mode: .replace
            )
            let queue = order ? [missTake, keysReplace] : [keysReplace, missTake]
            let orderData = try XCTUnwrap(ProjectFiles.encoded(
                BeatRecoveryDocument(beat: docWithKeys, pending_midi_recordings: queue)
            ))
            try orderData.write(to: dOrder.appendingPathComponent("beat.json"), options: .atomic)
            let oBeat = BeatModel(root: dOrder, title: "Order-\(name)")
            oBeat.player.headless = true
            oBeat.previewOnPick = false
            XCTAssertTrue(oBeat.rebindMissingPendingMIDITracksToKeys(ids: ["miss-60"]))
            XCTAssertTrue(oBeat.pendingMIDIRecordings.isEmpty)
            XCTAssertTrue(oBeat.flush())
            XCTAssertTrue(oBeat.close())
            let oReload = BeatModel(root: dOrder, title: "OrderReload-\(name)")
            oReload.player.headless = true
            oReload.previewOnPick = false
            let pitches = Set(oReload.doc.effectiveClips.filter { $0.track_id == "keys" }.flatMap { $0.notes.map(\.pitch) })
            XCTAssertEqual(pitches, [60, 72], "failed for \(name)")
            XCTAssertTrue(oReload.pendingMIDIRecordings.isEmpty)
            XCTAssertTrue(oReload.close(force: true))
        }

        // R5 P1-2: Identical or whitespace-colliding recovery IDs are deduplicated and missing-track-only discard keeps valid bass.
        for (name, secondID) in [("exact", "p"), ("whitespace", " p ")] {
            let dDup = try makeBeatFolder("beat-dup-id-\(name)")
            let dupMiss = PendingMIDIRecording(
                clip: MidiClip(id: "p", track_id: "inst-gone", name: "Miss", start_bar: 0, bars: 1,
                               notes: [MidiNote(pitch: 67, step: 0, len: 1, vel: 0.8)]),
                mode: .overdub
            )
            let dupBass = PendingMIDIRecording(
                clip: MidiClip(id: secondID, track_id: "bass", name: "Bass", start_bar: 1, bars: 1,
                               notes: [MidiNote(pitch: 48, step: 0, len: 1, vel: 0.8)]),
                mode: .overdub
            )
            let dupData = try XCTUnwrap(ProjectFiles.encoded(
                BeatRecoveryDocument(beat: BeatDocument.template(.boomBap), pending_midi_recordings: [dupMiss, dupBass])
            ))
            try dupData.write(to: dDup.appendingPathComponent("beat.json"), options: .atomic)
            let dupApp = AppModel()
            let dupUndo = UndoManager()
            dupApp.undoManager = dupUndo
            dupApp.open(dDup)
            let dupBeat = try XCTUnwrap(dupApp.beat)
            dupBeat.player.headless = true
            dupBeat.previewOnPick = false
            XCTAssertEqual(dupBeat.pendingMIDIRecordings.count, 2)
            XCTAssertEqual(Set(dupBeat.pendingMIDIRecordings.map(\.clip.id)).count, 2)
            XCTAssertFalse(dupApp.open(dSong))
            let discardMissing = try XCTUnwrap(dupApp.activeError?.actions.first {
                if case .discardPendingMIDIRecordings(_, let missingOnly) = $0.kind { return missingOnly }
                return false
            })
            dupApp.performErrorAction(discardMissing)
            XCTAssertEqual(dupBeat.pendingMIDIRecordings.map(\.clip.track_id), ["bass"])
            XCTAssertTrue(dupApp.flush())
            XCTAssertTrue(dupApp.closeProject(force: true))
            let dupReload = BeatModel(root: dDup, title: "DupReload-\(name)")
            dupReload.player.headless = true
            dupReload.previewOnPick = false
            XCTAssertTrue(dupReload.pendingMIDIRecordings.isEmpty)
            XCTAssertTrue(dupReload.doc.effectiveClips.contains {
                $0.track_id == "bass" && $0.notes.contains { $0.pitch == 48 }
            })
            XCTAssertTrue(dupReload.close(force: true))
        }

        // Direct in-memory defense-in-depth check: missingTrackOnly removes only missing-track entries even if IDs match.
        let dMem = try makeBeatFolder("beat-dup-mem")
        let memBeat = BeatModel(root: dMem, title: "DupMem")
        memBeat.player.headless = true
        memBeat.previewOnPick = false
        memBeat.pendingMIDIRecordings = [
            PendingMIDIRecording(
                clip: MidiClip(id: "dup", track_id: "inst-gone", name: "M", start_bar: 0, bars: 1,
                               notes: [MidiNote(pitch: 67, step: 0, len: 1, vel: 0.8)]),
                mode: .overdub
            ),
            PendingMIDIRecording(
                clip: MidiClip(id: "dup", track_id: "bass", name: "B", start_bar: 1, bars: 1,
                               notes: [MidiNote(pitch: 48, step: 0, len: 1, vel: 0.8)]),
                mode: .overdub
            ),
        ]
        memBeat.discardPendingMIDIRecordings(ids: ["dup"], missingTrackOnly: true)
        XCTAssertEqual(memBeat.pendingMIDIRecordings.map(\.clip.track_id), ["bass"])
        XCTAssertTrue(memBeat.close(force: true))
    }

    /// Audio-extended MIDI recordings (e.g. bar 2049) round-trip through recovery while bars past maxMIDIStartBar are refused (P1-B).
    func testAudioExtendedMIDIRecordingBoundsMatchRecoveryAndRejectOutOfRange() throws {
        let dBeat = try makeBeatFolder("beat-audio-extended-midi")
        let beat = BeatModel(root: dBeat, title: "Extended")
        beat.player.headless = true
        beat.previewOnPick = false
        let filler = (0..<BeatDocument.maxClips).map { i in
            MidiClip(id: "bass-\(i)", track_id: "bass", name: "B", start_bar: 0, bars: 1, notes: [])
        }
        beat.change("audio-extend-and-fill") { d in
            d.audio_tracks = [AudioTrack(id: "vox", name: "Vox", color: "cyan")]
            d.audio_clips = [AudioClip(id: "ac1", track_id: "vox", name: "Long", start_bar: 2048, length_bars: 4, file: "recordings/test.wav")]
            d.clips = filler
        }
        XCTAssertEqual(beat.doc.arrangementBars, 2052)

        beat.beginMIDITake(row: "keys", startBar: BeatDocument.maxMIDIStartBar + 1, limitBars: 1, looping: false, stepFrames: 6000)
        XCTAssertNil(beat.midiTake)

        beat.beginMIDITake(row: "keys", startBar: 2049, limitBars: 3, looping: false, stepFrames: 6000)
        XCTAssertNotNil(beat.midiTake)
        beat.midiTake?.receive(BeatMIDIEvent(channel: 0, message: .noteOn(60, 100)),
                               port: .init(source: 1, channel: 0), step: 0)
        beat.midiTake?.receive(BeatMIDIEvent(channel: 0, message: .noteOff(60)),
                               port: .init(source: 1, channel: 0), step: 4)
        XCTAssertFalse(beat.stopMIDIRecording(atStep: 4))
        XCTAssertEqual(beat.pendingMIDIRecordings.count, 1)
        XCTAssertEqual(beat.pendingMIDIRecordings.first?.clip.start_bar, 2049)
        XCTAssertTrue(beat.flush())
        XCTAssertTrue(beat.close(force: true))

        let reopened = BeatModel(root: dBeat, title: "ExtendedReopen")
        reopened.player.headless = true
        reopened.previewOnPick = false
        XCTAssertFalse(reopened.unreadable)
        XCTAssertEqual(reopened.pendingMIDIRecordings.count, 1)
        reopened.change("free-bass") { $0.clips?.removeLast() }
        XCTAssertTrue(reopened.close())

        let reloaded = BeatModel(root: dBeat, title: "ExtendedReload")
        reloaded.player.headless = true
        reloaded.previewOnPick = false
        XCTAssertTrue(reloaded.pendingMIDIRecordings.isEmpty)
        XCTAssertTrue(reloaded.doc.effectiveClips.contains {
            $0.track_id == "keys" && $0.start_bar == 2049 && $0.notes.contains { $0.pitch == 60 }
        })
        XCTAssertTrue(reloaded.close(force: true))
    }

    /// Corrupt recovery entries and overflowing start_bar values mark beat.json unreadable without overwriting bytes (Findings #3, #4).
    func testMalformedOrOverflowingPendingMIDIRecoveryPreservesDiskBytes() throws {
        let validDoc = BeatDocument.template(.boomBap)
        let baseData = try XCTUnwrap(ProjectFiles.encoded(validDoc))

        // Finding #3: one valid entry + one entry with invalid mode.
        var json1 = try XCTUnwrap(JSONSerialization.jsonObject(with: baseData) as? [String: Any])
        json1["pending_midi_recordings"] = [
            [
                "mode": "overdub",
                "clip": [
                    "id": "good-1",
                    "track_id": "keys",
                    "name": "Good",
                    "start_bar": 0,
                    "bars": 1,
                    "notes": [["id": "n1", "pitch": 60, "step": 0, "len": 1, "vel": 0.8]],
                ],
            ],
            [
                "mode": "unknown",
                "clip": [
                    "id": "bad-1",
                    "track_id": "keys",
                    "name": "Bad",
                    "start_bar": 1,
                    "bars": 1,
                    "notes": [["id": "n2", "pitch": 62, "step": 0, "len": 1, "vel": 0.8]],
                ],
            ],
        ]
        let corruptData = try JSONSerialization.data(withJSONObject: json1, options: [.sortedKeys])
        let dCorrupt = try makeBeatFolder("beat-corrupt-pending")
        try corruptData.write(to: dCorrupt.appendingPathComponent("beat.json"), options: .atomic)
        let corruptBeat = BeatModel(root: dCorrupt, title: "Corrupt")
        corruptBeat.player.headless = true
        corruptBeat.previewOnPick = false
        XCTAssertTrue(corruptBeat.unreadable)
        XCTAssertFalse(corruptBeat.flush())
        XCTAssertEqual(try bytes(dCorrupt, "beat.json"), corruptData)
        XCTAssertTrue(corruptBeat.close(force: true))

        // Finding #4: Int.max start_bar with bars=1 must refuse cleanly without overflow trap.
        var json2 = try XCTUnwrap(JSONSerialization.jsonObject(with: baseData) as? [String: Any])
        json2["pending_midi_recordings"] = [
            [
                "mode": "overdub",
                "clip": [
                    "id": "overflow-1",
                    "track_id": "keys",
                    "name": "Overflow",
                    "start_bar": Int.max,
                    "bars": 1,
                    "notes": [["id": "n1", "pitch": 60, "step": 0, "len": 1, "vel": 0.8]],
                ],
            ],
        ]
        let overflowData = try JSONSerialization.data(withJSONObject: json2, options: [.sortedKeys])
        let dOverflow = try makeBeatFolder("beat-overflow-pending")
        try overflowData.write(to: dOverflow.appendingPathComponent("beat.json"), options: .atomic)
        let overflowBeat = BeatModel(root: dOverflow, title: "Overflow")
        overflowBeat.player.headless = true
        overflowBeat.previewOnPick = false
        XCTAssertTrue(overflowBeat.unreadable)
        XCTAssertFalse(overflowBeat.flush())
        XCTAssertEqual(try bytes(dOverflow, "beat.json"), overflowData)
        XCTAssertTrue(overflowBeat.close(force: true))

        // Direct applyMIDIRecording with Int.max start_bar returns .invalidDocument instead of trapping.
        let dClean = try makeBeatFolder("beat-direct-overflow")
        let cleanBeat = BeatModel(root: dClean, title: "Clean")
        cleanBeat.player.headless = true
        cleanBeat.previewOnPick = false
        let overflowPending = PendingMIDIRecording(
            clip: MidiClip(track_id: "keys", start_bar: Int.max, bars: 1,
                           notes: [MidiNote(pitch: 60, step: 0, len: 1, vel: 0.8)]),
            mode: .overdub
        )
        let res = cleanBeat.applyMIDIRecording(overflowPending, to: cleanBeat.doc)
        if case .failure(.invalidDocument) = res {
            // Expected
        } else {
            XCTFail("Expected .failure(.invalidDocument), got \(res)")
        }
        XCTAssertTrue(cleanBeat.close(force: true))
    }

    /// Closing a BeatModel cancels queued and in-flight BeatScheduler builds; a refused close keeps the beat open.
    func testClosedBeatCancelsBackgroundBuildWork() throws {
        let doc = BeatDocument.template(.boomBap)
        let scheduler = BeatScheduler()
        XCTAssertNil(scheduler.buildCancellable(doc, isCancelled: { true }))

        var checks = 0
        let cancelledMidBuild = scheduler.buildCancellable(doc, isCancelled: {
            checks += 1
            return checks > 3
        })
        XCTAssertNil(cancelledMidBuild)
        XCTAssertEqual(checks, 4)

        let dQuick = try makeBeatFolder("beat-cancel-close")
        let quick = openBeat(dQuick)
        XCTAssertTrue(quick.close())
        quick.buildQueue.sync {}
        XCTAssertTrue(quick.isClosed)

        let dRefused = try makeBeatFolder("beat-cancel-refused")
        let refused = openBeat(dRefused)
        refused.setTempo(118)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dRefused.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dRefused.path) }
        XCTAssertFalse(refused.close())
        XCTAssertFalse(refused.isClosed)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dRefused.path)
        refused.setTempo(120)
        XCTAssertTrue(refused.flush())
        XCTAssertTrue(refused.close())
        refused.buildQueue.sync {}
        XCTAssertTrue(refused.isClosed)
        XCTAssertEqual(try savedTempo(dRefused), 120)
    }
}
