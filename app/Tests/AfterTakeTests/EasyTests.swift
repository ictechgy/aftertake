import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// 쉽게 다듬기 (2026-12-13): the same markers and fixes as the detailed side, reached by naming a sound.
@MainActor
final class EasyTests: ProjectTestCase {
    private func easyModel(_ d: URL) -> AppModel {
        let model = AppModel()
        model.open(d)
        model.songEasy = true
        return model
    }

    func testTestsStartOnTheDetailedSideAndTheChoiceIsNotSaved() throws {
        let key = "songEasy"
        let before = UserDefaults.standard.object(forKey: key)
        let model = AppModel()
        XCTAssertFalse(model.songEasy)                                   // the other tests were written for this side
        model.songEasy = true
        XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? Bool, before as? Bool)
    }

    func testTheSideIsChosenOnceNotFlippedInTheBar() throws {
        let model = AppModel()
        XCTAssertFalse(model.askSide)                                    // a test run is never asked
        model.askSide = true                                             // a first launch
        model.chooseSide(easy: true)
        XCTAssertTrue(model.songEasy)
        XCTAssertFalse(model.askSide)
        model.chooseSide(easy: false)                                    // 설정, later
        XCTAssertFalse(model.songEasy)
        XCTAssertFalse(model.askSide)
    }

    func testADraggedStretchBecomesAMarkerAndRepeats() throws {
        let d = try makeProject("easy-drag")
        let model = easyModel(d)
        model.markRange(0.3...0.9)
        let m = try XCTUnwrap(model.selectedMark)
        XCTAssertEqual(model.marks.count, 1)
        XCTAssertEqual(m.start, 0.3, accuracy: 0.001)                    // the stretch as dragged, not the last 5 s
        XCTAssertEqual(m.end, 0.9, accuracy: 0.001)
        XCTAssertEqual(m.kind, .noise)
        XCTAssertNil(model.selection)
        XCTAssertTrue(model.looping)
        XCTAssertEqual(model.activeSlot, 0)                              // on the original
        XCTAssertNil(model.easyOutside(m))
        model.markRange(0.5...0.52)                                      // a slip of the mouse is not a place
        XCTAssertEqual(model.marks.count, 1)
        model.markRange(-2...0.2)                                        // dragged past the song's start: held at 0
        XCTAssertEqual(model.marks.count, 2)
        XCTAssertEqual(try XCTUnwrap(model.selectedMark).start, 0, accuracy: 0.001)
    }

    func testNamingASoundTurnsOnItsOneCard() throws {
        let d = try makeProject("easy-fix")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        let model = easyModel(d)
        model.easyFix("m1", .hiss)
        model.renderWork.values.forEach { $0.cancel() }                  // no engine run in a test
        var m = try XCTUnwrap(model.marks.first)
        XCTAssertEqual(model.cards(for: m).filter(\.on).map(\.kind), ["denoise"])
        XCTAssertEqual(m.note, EasySound.hiss.label)
        XCTAssertEqual(model.easyCard(of: m), .denoise)
        XCTAssertTrue(EasyMarkPage.making(model, m))                     // its fix is on the way: not the question again
        // another sound: the card and the name follow
        model.easyFix("m1", .sibilant)
        model.renderWork.values.forEach { $0.cancel() }
        m = try XCTUnwrap(model.marks.first)
        XCTAssertEqual(model.cards(for: m).filter(\.on).map(\.kind), ["deess"])
        XCTAssertEqual(m.note, EasySound.sibilant.label)
        // a note the person wrote is theirs to keep
        model.updateMark("m1") { $0.note = "후렴 첫 줄" }
        model.easyFix("m1", .click)
        model.renderWork.values.forEach { $0.cancel() }
        m = try XCTUnwrap(model.marks.first)
        XCTAssertEqual(m.note, "후렴 첫 줄")
        XCTAssertEqual(model.cards(for: m).filter(\.on).map(\.kind), ["declick"])
    }

    func testWhatSunoHasToRedoGetsNoCard() throws {
        let d = try makeProject("easy-suno")
        try writeMarks(d, [markRow("m1", 0.2, 0.7), markRow("m2", 0.8, 0.9)])
        let model = easyModel(d)
        model.easyFix("m1", .lyrics)
        model.easyFix("m2", .melody)
        XCTAssertTrue(model.renderWork.isEmpty)                          // nothing is made for them
        let a = try XCTUnwrap(model.marks.first { $0.id == "m1" }), b = try XCTUnwrap(model.marks.first { $0.id == "m2" })
        XCTAssertEqual(a.kind, .other)
        XCTAssertEqual(a.note, EasySound.lyrics.label)
        XCTAssertEqual(model.easyOutside(a), .lyrics)
        XCTAssertEqual(b.kind, .melody)
        XCTAssertEqual(model.easyOutside(b), .melody)
        XCTAssertFalse(EasyMarkPage.making(model, a))
        XCTAssertEqual(EasyMarkPage.stateText(model, a).text, "Suno에서 고칠 것")
        // an ordinary 기타 marker with its own note is not taken for one
        model.updateMark("m1") { $0.note = "숨소리" }
        XCTAssertNil(model.easyOutside(try XCTUnwrap(model.marks.first { $0.id == "m1" })))
    }

    func testTheLevelMovesTheCardThatIsOn() throws {
        let d = try makeProject("easy-level")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        let model = easyModel(d)
        model.easyFix("m1", .hiss)
        let base = try XCTUnwrap(model.cards(for: model.marks[0]).first { $0.on }).amount
        model.setEasyLevel("m1", .hard)
        var m = model.marks[0]
        XCTAssertEqual(m.amount, .hard)
        XCTAssertEqual(try XCTUnwrap(model.cards(for: m).first { $0.on }).amount, (base * 0.8 / 0.5 * 100).rounded() / 100, accuracy: 0.001)
        XCTAssertEqual(model.cards(for: m).filter(\.on).map(\.kind), ["denoise"])
        model.setEasyLevel("m1", .soft)
        m = model.marks[0]
        XCTAssertEqual(m.amount, .soft)
        XCTAssertEqual(try XCTUnwrap(model.cards(for: m).first { $0.on }).amount, base * 0.3 / 0.5, accuracy: 0.011)
        model.renderWork.values.forEach { $0.cancel() }
    }

    func testAFoundPlaceIsNamedInPlainWordsAndHeardWithWhatIsAroundIt() throws {
        let d = try makeProject("easy-found")
        try #"""
        {"schema_version":1,"checks":[{"check":"sibilance","name":"ㅅ·ㅈ·ㅊ 소리","found":1,"ran":true}],"findings":[
          {"id":"sibilance-0.4","check":"sibilance","scope":"place","start":0.4,"end":0.58,"fmin":5000,"fmax":10000,"score":7,
           "kind":"noise","title":"「소리」의 'ㅅ' 소리가 날카로운 것 같아요","detail":"이 곡의 다른 ㅅ·ㅈ·ㅊ보다 7dB 세요",
           "chain":[{"kind":"deess","on":true,"amount":0.4}]},
          {"id":"top","check":"top","scope":"song","score":1,"kind":"other","title":"15kHz 위 고음이 거의 없어요","detail":""}]}
        """#.write(to: d.appendingPathComponent("checkup.json"), atomically: true, encoding: .utf8)
        let model = easyModel(d)
        let f = try XCTUnwrap(model.shownFindings.first { $0.id == "sibilance-0.4" })
        let top = try XCTUnwrap(model.shownFindings.first { $0.id == "top" })
        XCTAssertTrue(AppModel.easyFixable(f))
        XCTAssertFalse(AppModel.easyFixable(top))                        // told, not fixed
        model.easyAccept(f)
        model.renderWork.values.forEach { $0.cancel() }
        let m = try XCTUnwrap(model.selectedMark)
        XCTAssertEqual(m.note, "ㅅ 소리가 따가워요")                       // not the finding's 치찰음 and dB
        XCTAssertEqual(model.cards(for: m).filter(\.on).map(\.kind), ["deess"])
        XCTAssertEqual(m.start, 0.4, accuracy: 0.001)                    // the marker keeps the finding's span
        XCTAssertEqual(m.end, 0.58, accuracy: 0.001)
        XCTAssertTrue(model.looping)
        // 0.18 s is a stutter: the easy side repeats it with what is around it (here the whole 1 s song)
        XCTAssertEqual(model.loopRange, 0...1)
        model.songEasy = false
        XCTAssertEqual(try XCTUnwrap(model.loopRange).lowerBound, 0.4, accuracy: 0.001)   // the detailed side: the marker itself
        XCTAssertEqual(try XCTUnwrap(model.loopRange).upperBound, 0.58, accuracy: 0.001)
    }

    func testEveryCheckHasPlainWords() {
        for check in ["sibilance", "resonance", "clipping", "level", "stereo", "top", "ending", "pitch"] {
            let f = Finding(id: check, check: check, scope: "song", kind: .other, title: "t", detail: "d")
            let t = AppModel.easyText(f)
            XCTAssertNotNil(t, check)
            for word in ["dB", "kHz", "Hz", "LUFS", "치찰음"] {
                XCTAssertFalse(t?.title.contains(word) ?? false, "\(check): \(word)")
                XCTAssertFalse(t?.detail.contains(word) ?? false, "\(check): \(word)")
            }
        }
        XCTAssertNil(AppModel.easyText(Finding(id: "x", check: "new-check", scope: "song", kind: .other, title: "t", detail: "d")))
    }

    func testOpeningAMarkerRepeatsItOnlyOnTheEasySide() throws {
        let d = try makeProject("easy-open")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        let model = AppModel()
        model.open(d)
        model.selectMark("m1")
        XCTAssertFalse(model.looping)                                    // the detailed side: as before
        model.selectMark(nil)
        model.songEasy = true
        model.selectMark("m1")
        XCTAssertTrue(model.looping)
    }

    func testPlacesOverTheWaveformAreMarkersAndFoundPlaces() throws {
        let d = try makeProject("easy-places")
        try #"""
        {"schema_version":1,"checks":[{"check":"sibilance","name":"ㅅ·ㅈ·ㅊ 소리","found":1,"ran":true}],"findings":[
          {"id":"sibilance-0.1","check":"sibilance","scope":"place","start":0.1,"end":0.2,"fmin":5000,"fmax":10000,"score":7,
           "kind":"noise","title":"t","detail":"d","chain":[{"kind":"deess","on":true,"amount":0.4}]},
          {"id":"top","check":"top","scope":"song","score":1,"kind":"other","title":"t","detail":""}]}
        """#.write(to: d.appendingPathComponent("checkup.json"), atomically: true, encoding: .utf8)
        let hiss = EasySound.hiss.label
        try writeMarks(d, [
            #"{"id":"m1","start":0.4,"end":0.6,"kind":"noise","note":"\#(hiss)","amount":"normal","keep":[],"status":"open","created":"2026-11-22T10:00:00.000+09:00","updated":"2026-11-22T10:00:00.000+09:00"}"#,
            #"{"id":"m2","start":0.7,"end":0.9,"kind":"noise","note":"","amount":"normal","keep":[],"status":"resolved","chosen_candidate_id":"original","created":"2026-11-22T10:00:00.000+09:00","updated":"2026-11-22T10:00:00.000+09:00"}"#,
        ])
        let model = easyModel(d)
        let places = model.easyPlaces
        XCTAssertEqual(places.map(\.id), ["f-sibilance-0.1", "m-m1", "m-m2"])   // in song order; the song-wide note is no place
        XCTAssertEqual(places[0].label, "0:00 ㅅ 소리")                    // two or three words, not the finding's sentence
        XCTAssertNil(places[0].markID)
        XCTAssertFalse(places[0].done)
        XCTAssertEqual(places[1].label, "0:00 쉬— 잡음")
        XCTAssertEqual(places[1].markID, "m1")
        XCTAssertFalse(places[1].done)
        XCTAssertEqual(places[2].label, "0:00 원본 유지")                  // finished: drawn grey
        XCTAssertTrue(places[2].done)
        // a found place that became a marker is one place, the marker's
        let f = try XCTUnwrap(model.shownFindings.first { $0.id == "sibilance-0.1" })
        model.easyAccept(f)
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.easyPlaces.count, 3)
        XCTAssertEqual(model.easyPlaces.first?.label, "0:00 ㅅ 소리")
        XCTAssertNotNil(model.easyPlaces.first?.markID)
    }

    func testClosingASongGoesBackToTheListAndKeepsItsWork() throws {
        let d = try makeProject("easy-close")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        let model = easyModel(d)
        model.selectMark("m1")
        model.closeProject()
        XCTAssertNil(model.root)                                         // the start screen
        XCTAssertTrue(model.marks.isEmpty)
        XCTAssertNil(model.selectedMarkID)
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(model.easyPlaces.isEmpty)
        let session = try XCTUnwrap(ProjectFiles(root: d).read(SessionFile.self, "session.json"))
        XCTAssertEqual(session.open, false)                                   // an AI reading the folder sees it is closed
        model.closeProject()                                             // nothing open: nothing to do
        model.open(d)
        XCTAssertEqual(model.marks.map(\.id), ["m1"])                    // the work is as it was left
    }
}
