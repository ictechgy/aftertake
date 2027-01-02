import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// 쉽게 다듬기 (2026-12-13): the same markers and fixes as the detailed side, reached by naming a sound.
@MainActor
final class EasyTests: ProjectTestCase {
    private func easyModel(_ d: URL) -> AppModel {
        let model = AppModel()
        model.open(d)
        model.showDetailStage = false
        return model
    }

    func testTestsStartWithDetailStageOpenAndDoNotWriteDefaults() throws {
        let key = "showDetailStage"
        let before = UserDefaults.standard.object(forKey: key)
        let model = AppModel()
        XCTAssertTrue(model.showDetailStage)
        model.showDetailStage = false
        XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? Bool, before as? Bool)
    }

    func testDetailStageDefaultAndLegacySongEasyMigration() {
        // Fresh install: closed whole-song overview by default
        XCTAssertFalse(AppModel.resolveInitialDetailStage(envDetail: nil, envEasy: nil, savedDetail: nil, legacyEasy: nil, underTestOrDebug: false))
        // Legacy "songEasy" migration
        XCTAssertFalse(AppModel.resolveInitialDetailStage(envDetail: nil, envEasy: nil, savedDetail: nil, legacyEasy: true, underTestOrDebug: false))
        XCTAssertTrue(AppModel.resolveInitialDetailStage(envDetail: nil, envEasy: nil, savedDetail: nil, legacyEasy: false, underTestOrDebug: false))
        // Explicit "showDetailStage" wins over legacy key
        XCTAssertTrue(AppModel.resolveInitialDetailStage(envDetail: nil, envEasy: nil, savedDetail: true, legacyEasy: true, underTestOrDebug: false))
        XCTAssertFalse(AppModel.resolveInitialDetailStage(envDetail: nil, envEasy: nil, savedDetail: false, legacyEasy: false, underTestOrDebug: false))
        // Environment overrides and test default
        XCTAssertTrue(AppModel.resolveInitialDetailStage(envDetail: "1", envEasy: "1", savedDetail: false, legacyEasy: true, underTestOrDebug: false))
        XCTAssertFalse(AppModel.resolveInitialDetailStage(envDetail: "0", envEasy: "0", savedDetail: true, legacyEasy: false, underTestOrDebug: true))
        XCTAssertFalse(AppModel.resolveInitialDetailStage(envDetail: nil, envEasy: "1", savedDetail: true, legacyEasy: false, underTestOrDebug: true))
        XCTAssertTrue(AppModel.resolveInitialDetailStage(envDetail: nil, envEasy: nil, savedDetail: false, legacyEasy: true, underTestOrDebug: true))
    }

    func testEasyMarkPageHeardRangeUsesActualLoopWhenLooping() {
        let mid = Mark(id: "m1", start: 10.0, end: 10.2, kind: .noise, note: "", amount: .normal,
                       keep: [], anchor: nil, status: "open", chosen_candidate_id: nil,
                       created: "", updated: "", requested: nil)
        let r1 = EasyMarkPage.heardRange(mark: mid, loopRange: 8.6...11.6, looping: true)
        XCTAssertEqual(r1.lowerBound, 8.6, accuracy: 0.001)
        XCTAssertEqual(EasyMarkPage.seconds(r1), "3")

        let edge = Mark(id: "m2", start: 0.0, end: 0.2, kind: .noise, note: "", amount: .normal,
                        keep: [], anchor: nil, status: "open", chosen_candidate_id: nil,
                        created: "", updated: "", requested: nil)
        let r2 = EasyMarkPage.heardRange(mark: edge, loopRange: 0.0...0.8, looping: true)
        XCTAssertEqual(r2.lowerBound, 0.0, accuracy: 0.001)
        XCTAssertEqual(EasyMarkPage.seconds(r2), "0.8")

        let stopped = EasyMarkPage.heardRange(mark: mid, loopRange: 8.6...11.6, looping: false)
        XCTAssertEqual(stopped.lowerBound, 10.0, accuracy: 0.001)
        XCTAssertEqual(stopped.upperBound, 10.2, accuracy: 0.001)
        XCTAssertEqual(EasyMarkPage.seconds(stopped), "0.2")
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
        // 0.18 s is a stutter: padded out to 3 s regardless of detail stage, toggleable back to the exact range
        XCTAssertEqual(model.loopRange, 0...1)
        model.showDetailStage = true
        XCTAssertEqual(model.loopRange, 0...1)
        XCTAssertTrue(model.canToggleLoopPadding)
        model.toggleLoopPadding()
        XCTAssertFalse(model.padShortLoop)
        XCTAssertEqual(try XCTUnwrap(model.loopRange).lowerBound, 0.4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(model.loopRange).upperBound, 0.58, accuracy: 0.001)
        model.toggleLoopPadding()
        XCTAssertEqual(model.loopRange, 0...1)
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

    func testOpeningAMarkerRepeatsOnlyWithListeningIntentAndRespectsUserLoopOff() throws {
        let d = try makeProject("easy-open")
        try writeMarks(d, [markRow("m1", 0.2, 0.7), markRow("m2", 0.75, 0.95)])
        let d2 = try makeProject("easy-open-other")
        try writeMarks(d2, [markRow("m3", 0.1, 0.5)])
        let model = AppModel()
        model.open(d)
        // Plain selectMark does NOT auto-enable looping in either mode
        model.selectMark("m1")
        XCTAssertFalse(model.looping)
        model.selectMark(nil)
        model.showDetailStage = false
        model.selectMark("m1")
        XCTAssertFalse(model.looping)

        // Listening intent auto-enables looping regardless of detail stage
        model.showDetailStage = true
        model.selectMark(nil)
        model.openMarkToListen("m1")
        XCTAssertTrue(model.looping)
        model.stop()

        // Session-scoped user loop off suppresses auto-loop on listen/open/listenAt until turned back on
        model.toggleLoopingByUser()
        XCTAssertFalse(model.looping)
        XCTAssertTrue(model.userDisabledLoop)
        model.easyOpen("m2")
        XCTAssertFalse(model.looping)
        model.listen(to: nil, at: "m1")
        XCTAssertFalse(model.looping)
        model.listenAt(0.1, 0.3)
        XCTAssertFalse(model.looping)
        model.stop()

        // Turning loop back on clears suppression
        model.setLoopingByUser(true)
        XCTAssertFalse(model.userDisabledLoop)
        XCTAssertTrue(model.looping)

        // Another song resets both userDisabledLoop and padShortLoop
        model.toggleLoopPadding()
        model.setLoopingByUser(false)
        model.open(d2)
        XCTAssertFalse(model.userDisabledLoop)
        XCTAssertTrue(model.padShortLoop)
        model.openMarkToListen("m3")
        XCTAssertTrue(model.looping)
        model.stop()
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

    func testLosslessBaselineStrengthRoundTripAndReopenRecovery() throws {
        let d = try makeProject("easy-lossless")
        try #"""
        {"schema_version":1,"checks":[{"check":"sibilance","name":"ㅅ·ㅈ·ㅊ 소리","found":1,"ran":true}],"findings":[
          {"id":"sibilance-0.4","check":"sibilance","scope":"place","start":0.4,"end":0.58,"fmin":5000,"fmax":10000,"score":7,
           "kind":"noise","title":"t","detail":"d",
           "chain":[{"kind":"deess","on":true,"amount":0.80}]}]}
        """#.write(to: d.appendingPathComponent("checkup.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        let f = try XCTUnwrap(model.shownFindings.first)
        let id = try XCTUnwrap(model.acceptFinding(f))
        model.renderWork.values.forEach { $0.cancel() }

        let amountOfDeess = { (m: Mark) -> Double in
            model.cards(for: m).first { $0.kind == CardKind.deess.rawValue }?.amount ?? -1
        }
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark(id))), .preset(.normal))
        model.setEasyLevel(id, .hard)                                    // 0.80 * 0.8 / 0.5 = 1.28 -> clamped 1.00
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(amountOfDeess(try XCTUnwrap(model.mark(id))), 1.0, accuracy: 0.001)

        // Switching back to 알맞게 restores exact 0.80 (not 0.63)
        model.setEasyLevel(id, .normal)
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(amountOfDeess(try XCTUnwrap(model.mark(id))), 0.80, accuracy: 0.001)

        // Rapid switching .hard -> .soft -> .normal preserves exact 0.80
        model.setEasyLevel(id, .hard)
        model.setEasyLevel(id, .soft)
        XCTAssertEqual(amountOfDeess(try XCTUnwrap(model.mark(id))), 0.48, accuracy: 0.001)
        model.setEasyLevel(id, .normal)
        XCTAssertEqual(amountOfDeess(try XCTUnwrap(model.mark(id))), 0.80, accuracy: 0.001)

        // Reopen recovery while checkup.json exists at .hard
        model.setEasyLevel(id, .hard)
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertTrue(model.flush())
        let reopened = AppModel()
        reopened.open(d)
        let mReopened = try XCTUnwrap(reopened.mark(id))
        XCTAssertEqual(reopened.strengthState(for: mReopened), .preset(.hard))
        reopened.setEasyLevel(id, .normal)
        reopened.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(reopened.cards(for: try XCTUnwrap(reopened.mark(id))).first { $0.kind == CardKind.deess.rawValue }?.amount ?? -1, 0.80, accuracy: 0.001)

        // Deleting checkup.json removes the deterministic baseline -> .custom (no guessing)
        try FileManager.default.removeItem(at: d.appendingPathComponent("checkup.json"))
        let withoutCheckup = AppModel()
        withoutCheckup.open(d)
        XCTAssertEqual(withoutCheckup.strengthState(for: try XCTUnwrap(withoutCheckup.mark(id))), .custom)
    }

    func testDirectEditInvalidatesStrengthBaseline() throws {
        let d = try makeProject("easy-custom-edit")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        let model = AppModel()
        model.open(d)
        model.easyFix("m1", .hiss)
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .preset(.normal))

        // Slider tweak -> .custom, setEasyLevel becomes a no-op
        model.setCard("m1", .denoise, amount: 0.91, render: false)
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .custom)
        model.setEasyLevel("m1", .soft)
        XCTAssertEqual(model.mark("m1")?.amount, .normal)
        XCTAssertEqual(model.cards(for: try XCTUnwrap(model.mark("m1"))).first { $0.kind == CardKind.denoise.rawValue }?.amount ?? -1, 0.91, accuracy: 0.001)

        // Harmonics edit -> .custom
        model.easyFix("m1", .hiss)
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .preset(.normal))
        model.setHarmonics("m1", "gaps")
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .custom)

        // Reference change -> .custom
        model.easyFix("m1", .hiss)
        model.renderWork.values.forEach { $0.cancel() }
        model.setCardReference("m1", "repeat")
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .custom)

        // Stem target change -> .custom
        model.easyFix("m1", .hiss)
        model.renderWork.values.forEach { $0.cancel() }
        model.setMarkStem("m1", "vocals")
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .custom)
    }

    func testSingleStepUndoOnEasyFixAndSetEasyLevel() throws {
        let d = try makeProject("easy-undo")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        let model = AppModel()
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.open(d)

        undo.beginUndoGrouping(); model.easyFix("m1", .hiss); undo.endUndoGrouping()
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.mark("m1")?.note, EasySound.hiss.label)
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .preset(.normal))

        undo.beginUndoGrouping(); model.setEasyLevel("m1", .hard); undo.endUndoGrouping()
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.mark("m1")?.amount, .hard)

        // Switch sound to outside (.lyrics) in one step, then undo all back cleanly step by step
        undo.beginUndoGrouping(); model.easyFix("m1", .lyrics); undo.endUndoGrouping()
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .outside(.lyrics))

        undo.undo()
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.mark("m1")?.note, EasySound.hiss.label)
        XCTAssertEqual(model.mark("m1")?.amount, .hard)
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .preset(.hard))

        undo.undo()
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.mark("m1")?.amount, .normal)

        undo.undo()
        XCTAssertNil(model.mark("m1")?.chain)
        XCTAssertEqual(model.mark("m1")?.note, "")
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .none)

        undo.redo()
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertEqual(model.mark("m1")?.note, EasySound.hiss.label)
        XCTAssertEqual(model.strengthState(for: try XCTUnwrap(model.mark("m1"))), .preset(.normal))
    }

    func testStaleRenderCompletionIsIgnored() throws {
        let d = try makeProject("easy-stale-render")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        try writeFixes(d, [("cards-m1", 1, "m1")])
        let model = AppModel()
        model.open(d)
        model.selectMark("m1")
        wait { model.loadedSlots.contains(0) && model.loadedSlots.contains(1) }
        model.setActive(0)
        model.choose(model.cardCandidate(for: "m1"), for: "m1")

        model.easyFix("m1", .hiss)
        model.renderWork.values.forEach { $0.cancel() }
        XCTAssertTrue(model.staleChosenMarks.contains("m1"))
        let staleGen = model.renderGeneration["m1"] ?? 0

        // Newer edit bumps generation before old render reports back
        model.setEasyLevel("m1", .hard)
        model.renderWork.values.forEach { $0.cancel() }
        model.renderFinished("m1", generation: staleGen, ok: true, text: "")
        XCTAssertTrue(model.staleChosenMarks.contains("m1"))
        XCTAssertEqual(model.activeSlot, 0)
        model.stop()
    }

    func testMarkRangeSubFiftyMsSelectsWithGuidance() throws {
        let d = try makeProject("easy-sub50ms")
        let model = AppModel()
        model.open(d)
        model.markRange(0.5...0.52)
        XCTAssertTrue(model.marks.isEmpty)
        XCTAssertEqual(model.selection, 0.5...0.52)
        XCTAssertEqual(model.cursor, 0.5, accuracy: 0.001)
        XCTAssertEqual(model.status, "50ms 이하 구간은 선택만 했어요. 마커로 만들려면 M을 누르세요")
    }

    func testLoudnessMatchStaysStableWhenTogglingLoopPadding() throws {
        let d = try makeProject("easy-pad-gains")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        // Original: 0.2 inside 0.4...0.6, 0.8 outside
        let origBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        origBuf.frameLength = 48000
        for ch in 0..<2 {
            let ptr = origBuf.floatChannelData![ch]
            for i in 0..<48000 { ptr[i] = (i >= 19200 && i < 28800) ? 0.2 : 0.8 }
        }
        let origFile = try AVAudioFile(forWriting: d.appendingPathComponent("audio.wav"), settings: fmt.settings)
        try origFile.write(from: origBuf)
        origFile.close()

        try FileManager.default.createDirectory(at: d.appendingPathComponent("candidates"), withIntermediateDirectories: true)
        let candBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        candBuf.frameLength = 48000
        for ch in 0..<2 {
            let ptr = candBuf.floatChannelData![ch]
            for i in 0..<48000 { ptr[i] = 0.4 }
        }
        let candFile = try AVAudioFile(forWriting: d.appendingPathComponent("candidates/c1.wav"), settings: fmt.settings)
        try candFile.write(from: candBuf)
        candFile.close()
        try #"{"schema_version":1,"candidates":[{"id":"c1","number":1,"label":"c1","file":"candidates/c1.wav","mark_id":"m1","created":"2026-11-23T10:00:00.000+09:00"}]}"#
            .write(to: d.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
        try writeMarks(d, [markRow("m1", 0.4, 0.6)])

        let model = AppModel()
        model.open(d)
        model.selectMark("m1")
        wait { model.loadedSlots.contains(0) && model.loadedSlots.contains(1) }
        XCTAssertEqual(model.loopRange, 0.0...1.0)
        let paddedGain = model.appliedGains[1]
        XCTAssertGreaterThan(paddedGain, 1.5)

        // Turning short-loop padding off narrows the playback loop to the marker span,
        // while loudness matching keeps its fixed 3 s (clamped to song) reference window
        // so a short edit does not jump the comparison gain.
        model.toggleLoopPadding()
        let unpaddedLoop = try XCTUnwrap(model.loopRange)
        XCTAssertEqual(unpaddedLoop.lowerBound, 0.4, accuracy: 0.001)
        XCTAssertEqual(unpaddedLoop.upperBound, 0.6, accuracy: 0.001)
        XCTAssertEqual(model.appliedGains[1], paddedGain, accuracy: 0.001)
        model.stop()
    }

    func testLoudnessMatchUpdatesWhenTogglingLoopPadding() throws {
        let d = try makeProject("easy-pad-gains-toggle")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let origBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        origBuf.frameLength = 48000
        for ch in 0..<2 {
            let ptr = origBuf.floatChannelData![ch]
            for i in 0..<48000 { ptr[i] = (i >= 19200 && i < 28800) ? 0.2 : 0.8 }
        }
        let origFile = try AVAudioFile(forWriting: d.appendingPathComponent("audio.wav"), settings: fmt.settings)
        try origFile.write(from: origBuf)
        origFile.close()

        try FileManager.default.createDirectory(at: d.appendingPathComponent("candidates"), withIntermediateDirectories: true)
        let candBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        candBuf.frameLength = 48000
        for ch in 0..<2 {
            let ptr = candBuf.floatChannelData![ch]
            for i in 0..<48000 { ptr[i] = 0.4 }
        }
        let candFile = try AVAudioFile(forWriting: d.appendingPathComponent("candidates/c1.wav"), settings: fmt.settings)
        try candFile.write(from: candBuf)
        candFile.close()
        try #"{"schema_version":1,"candidates":[{"id":"c1","number":1,"label":"c1","file":"candidates/c1.wav","mark_id":"m1","created":"2026-11-23T10:00:00.000+09:00"}]}"#
            .write(to: d.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
        try writeMarks(d, [markRow("m1", 0.4, 0.6)])

        let model = AppModel()
        model.open(d)
        model.selectMark("m1")
        wait { model.loadedSlots.contains(0) && model.loadedSlots.contains(1) }
        XCTAssertTrue(model.loudnessMatch)
        XCTAssertEqual(model.loopRange, 0.0...1.0)
        let paddedGain = model.appliedGains[1]
        XCTAssertGreaterThan(paddedGain, 1.5)

        model.toggleLoopPadding()
        let unpaddedLoop = try XCTUnwrap(model.loopRange)
        XCTAssertEqual(unpaddedLoop.lowerBound, 0.4, accuracy: 0.001)
        XCTAssertEqual(unpaddedLoop.upperBound, 0.6, accuracy: 0.001)
        XCTAssertEqual(model.appliedGains[1], paddedGain, accuracy: 0.001)

        model.loudnessMatch = false
        XCTAssertEqual(model.appliedGains[1], 1.0, accuracy: 0.001)
        model.loudnessMatch = true
        XCTAssertEqual(model.appliedGains[1], paddedGain, accuracy: 0.001)

        model.toggleLoopPadding()
        XCTAssertEqual(model.loopRange, 0.0...1.0)
        model.stop()
    }

    func testAutoCheckupEligibilityIsModeIndependent() throws {
        let d1 = try makeProject("easy-autocheck-1")
        let d2 = try makeProject("easy-autocheck-2")
        let model = AppModel()
        model.open(d1)
        model.showDetailStage = true
        XCTAssertTrue(model.shouldAutoRunCheckup)
        model.showDetailStage = false
        XCTAssertTrue(model.shouldAutoRunCheckup)

        model.autoCheckupTriedRoot = d1
        XCTAssertFalse(model.shouldAutoRunCheckup)

        model.open(d2)
        XCTAssertNil(model.autoCheckupTriedRoot)
        XCTAssertTrue(model.shouldAutoRunCheckup)
    }

    func testListeningNeverChoosesFix() throws {
        let d = try makeProject("easy-listen-no-choose")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        try writeFixes(d, [("c1", 1, "m1")])
        let model = AppModel()
        model.open(d)
        model.selectMark("m1")
        wait { model.loadedSlots.contains(0) && model.loadedSlots.contains(1) }
        let cand = try XCTUnwrap(model.candidates.first)
        model.listen(to: cand, at: "m1")
        XCTAssertEqual(model.activeSlot, 1)
        XCTAssertNil(model.mark("m1")?.chosen_candidate_id)
        XCTAssertEqual(model.mark("m1")?.status, "open")
        model.stop()
    }

    func testWaveformAndRulerDragUnifiedAndEscCancelsDrag() throws {
        let d = try makeProject("easy-drag-rules")
        let model = AppModel()
        model.open(d)
        let size = CGSize(width: 1000, height: 600)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(origin: .zero, size: size)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.addSubview(timeline)
        win.contentView = root
        timeline.fitAll()

        func drag(_ a: CGPoint, to b: CGPoint, cancelWithEsc: Bool = false) {
            let p1 = timeline.convert(a, to: nil)
            let p2 = timeline.convert(b, to: nil)
            timeline.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: p1, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
            timeline.mouseDragged(with: NSEvent.mouseEvent(with: .leftMouseDragged, location: p2, modifierFlags: [], timestamp: 0.1, windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
            if cancelWithEsc {
                press(53, on: timeline)
                return
            }
            timeline.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: p2, modifierFlags: [], timestamp: 0.2, windowNumber: win.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)!)
        }

        // Detail stage open: ruler drag selects range without marking; waveform drag creates marker
        model.showDetailStage = true
        let rulerY = timeline.layout.rulerLane.midY
        drag(CGPoint(x: timeline.x(0.2), y: rulerY), to: CGPoint(x: timeline.x(0.4), y: rulerY))
        XCTAssertTrue(model.marks.isEmpty)
        XCTAssertNotNil(model.selection)

        let waveY = timeline.layout.wave.midY
        drag(CGPoint(x: timeline.x(0.2), y: waveY), to: CGPoint(x: timeline.x(0.5), y: waveY))
        XCTAssertEqual(model.marks.count, 1)

        // Esc during drag cancels without adding a marker
        drag(CGPoint(x: timeline.x(0.6), y: waveY), to: CGPoint(x: timeline.x(0.8), y: waveY), cancelWithEsc: true)
        XCTAssertEqual(model.marks.count, 1)

        // Detail stage closed (full overview): ruler drag selects range without marking; waveform drag creates marker
        model.showDetailStage = false
        timeline.fitAll()
        let easyRulerY = timeline.easyStage.rulerY + 4
        drag(CGPoint(x: timeline.overviewX(0.1), y: easyRulerY), to: CGPoint(x: timeline.overviewX(0.3), y: easyRulerY))
        XCTAssertEqual(model.marks.count, 1)
        XCTAssertNotNil(model.selection)

        let easyWaveY = timeline.easyStage.wave.midY
        drag(CGPoint(x: timeline.overviewX(0.6), y: easyWaveY), to: CGPoint(x: timeline.overviewX(0.8), y: easyWaveY))
        XCTAssertEqual(model.marks.count, 2)
        model.stop()
    }

    // MARK: - Phase 2: Unified MarkDetail & DecisionBar

    func testMarkEntryModeFiveTierPriority() throws {
        let d = try makeProject("entry-mode")
        try writeMarks(d, [markRow("m1", 0.2, 0.8)])
        let model = AppModel()
        model.open(d)
        let base = try XCTUnwrap(model.mark("m1"))

        // Tier 5: fresh noise mark
        XCTAssertEqual(MarkDetail.entryMode(model, base), .ask)

        // Tier 4: direct edit triggers
        var bandMark = base; bandMark.fmin = 2000; bandMark.fmax = 4000
        XCTAssertEqual(MarkDetail.entryMode(model, bandMark), .directEdit)
        var pitchMark = base; pitchMark.pitch = 60; pitchMark.pitch_part = "vocals"
        XCTAssertEqual(MarkDetail.entryMode(model, pitchMark), .directEdit)
        var stemMark = base; stemMark.stem = "vocals"
        XCTAssertEqual(MarkDetail.entryMode(model, stemMark), .directEdit)
        var harmMark = base; harmMark.harmonics = "gaps"
        XCTAssertEqual(MarkDetail.entryMode(model, harmMark), .directEdit)
        var chainMark = base; chainMark.chain = [ChainCard(kind: "denoise", on: true, amount: 0.4)]
        XCTAssertEqual(MarkDetail.entryMode(model, chainMark), .directEdit)
        var endingMark = base; endingMark.kind = .ending
        XCTAssertEqual(MarkDetail.entryMode(model, endingMark), .directEdit)

        // Tier 3: outside (lyrics / melody)
        var lyricsMark = base; lyricsMark.kind = .other; lyricsMark.note = EasySound.lyrics.label
        XCTAssertEqual(MarkDetail.entryMode(model, lyricsMark), .outside(.lyrics))
        var melodyMark = base; melodyMark.kind = .melody
        XCTAssertEqual(MarkDetail.entryMode(model, melodyMark), .outside(.melody))

        // Tier 2: working (requested / pending render / failed render)
        var requestedMark = base; requestedMark.requested = "2026-12-19T00:00:00Z"; requestedMark.kind = .melody
        XCTAssertEqual(MarkDetail.entryMode(model, requestedMark), .working)
        model.renderFailed["m1"] = "failed"
        XCTAssertEqual(MarkDetail.entryMode(model, lyricsMark), .working)
        model.renderFailed = [:]
        model.renderWork["m1"] = DispatchWorkItem {}
        XCTAssertEqual(MarkDetail.entryMode(model, lyricsMark), .working)
        model.renderWork.values.forEach { $0.cancel() }
        model.renderWork = [:]

        // Tier 1: compare (keptOriginal / chosenMissing / shelved-only candidate)
        var kept = requestedMark; kept.status = "resolved"; kept.chosen_candidate_id = "original"
        XCTAssertEqual(MarkDetail.entryMode(model, kept), .compare)
        var missing = requestedMark; missing.status = "resolved"; missing.chosen_candidate_id = "deleted-c"
        XCTAssertEqual(MarkDetail.entryMode(model, missing), .compare)

        let cand = try JSONDecoder().decode(Candidate.self, from: Data(#"{"id":"c1","number":1,"label":"c1","file":"candidates/c1.wav","mark_id":"m1","created":""}"#.utf8))
        model.candidates = [cand]
        model.archived = ["c1"]
        XCTAssertTrue(model.shownCandidates(for: "m1").isEmpty)
        XCTAssertEqual(model.archivedCandidates(for: "m1").count, 1)
        XCTAssertEqual(MarkDetail.entryMode(model, requestedMark), .compare)
    }

    func testLateCandidateUpdatesDecisionAvailabilityWithoutChangingFixedEntryMode() throws {
        let d = try makeProject("late-cand")
        try writeMarks(d, [markRow("m1", 0.2, 0.8)])
        let model = AppModel()
        model.open(d)
        let openedMark = try XCTUnwrap(model.mark("m1"))
        let fixedEntry = MarkDetail.entryMode(model, openedMark)
        XCTAssertEqual(fixedEntry, .ask)
        XCTAssertFalse(MarkDetail.opensToCompare(model, openedMark))

        // Late candidate arrives on disk
        try FileManager.default.createDirectory(at: d.appendingPathComponent("candidates"), withIntermediateDirectories: true)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48_000)!
        buf.frameLength = 48_000
        let f = try AVAudioFile(forWriting: d.appendingPathComponent("candidates/c1.wav"), settings: fmt.settings)
        try f.write(from: buf)
        try #"{"schema_version":1,"candidates":[{"id":"c1","number":1,"label":"c1","file":"candidates/c1.wav","mark_id":"m1","created":"2026-12-19T00:00:00.000+09:00"}]}"#
            .write(to: d.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
        model.reloadCandidates()

        let updatedMark = try XCTUnwrap(model.mark("m1"))
        XCTAssertTrue(MarkDetail.opensToCompare(model, updatedMark))
        XCTAssertEqual(fixedEntry, .ask)
        // Reopening later enters compare directly.
        XCTAssertEqual(MarkDetail.entryMode(model, updatedMark), .compare)
    }

    func testRenderFailureTrackingClearedOnRetrySuccessAndProjectSwitch() throws {
        let d1 = try makeProject("rf-1")
        let d2 = try makeProject("rf-2")
        try writeMarks(d1, [markRow("m1", 0.2, 0.6), markRow("m2", 0.7, 1.0)])
        try writeMarks(d2, [markRow("m1", 0.2, 0.6)])
        let model = AppModel()
        model.open(d1)

        // Matching-generation failure sets renderFailed
        model.renderFinished("m1", generation: 0, ok: false, text: "boom")
        XCTAssertNotNil(model.renderFailed["m1"])

        // Stale-generation failure is ignored
        model.renderFailed.removeValue(forKey: "m1")
        model.renderGeneration["m1"] = 2
        model.renderFinished("m1", generation: 1, ok: false, text: "stale boom")
        XCTAssertNil(model.renderFailed["m1"])

        // Direct edit / easyFix clears renderFailed
        model.renderFinished("m1", generation: 2, ok: false, text: "boom again")
        XCTAssertNotNil(model.renderFailed["m1"])
        model.setCard("m1", .denoise, on: true)
        model.renderWork.values.forEach { $0.cancel() }
        model.renderWork = [:]
        XCTAssertNil(model.renderFailed["m1"])

        // Successful render completion clears renderFailed
        let curGen = model.renderGeneration["m1"] ?? 0
        model.renderFinished("m1", generation: curGen, ok: false, text: "err")
        XCTAssertNotNil(model.renderFailed["m1"])
        model.renderFinished("m1", generation: curGen, ok: true, text: "ok")
        XCTAssertNil(model.renderFailed["m1"])

        // deleteMark clears renderFailed
        model.renderFinished("m1", generation: curGen, ok: false, text: "err")
        XCTAssertNotNil(model.renderFailed["m1"])
        model.deleteMark("m1")
        XCTAssertNil(model.renderFailed["m1"])

        // open(other) and closeProject() clear renderFailed
        model.renderFinished("m2", generation: 0, ok: false, text: "err")
        XCTAssertNotNil(model.renderFailed["m2"])
        model.open(d2)
        XCTAssertTrue(model.renderFailed.isEmpty)
        model.renderFinished("m1", generation: 0, ok: false, text: "err")
        XCTAssertNotNil(model.renderFailed["m1"])
        model.closeProject()
        XCTAssertTrue(model.renderFailed.isEmpty)
    }

    func testVocalRetakeReadinessStates() throws {
        let d = try makeProject("vr-ready")
        try writeMarks(d, [markRow("p1", 0.4, 0.4), markRow("r1", 0.2, 0.8)])
        let model = AppModel()
        model.open(d)
        let point = try XCTUnwrap(model.mark("p1"))
        let range = try XCTUnwrap(model.mark("r1"))

        XCTAssertEqual(model.vocalRetakeReadiness(for: point), .needsRange)
        XCTAssertEqual(model.vocalRetakeReadiness(for: range), .needsSplit)

        model.splittingStems = true
        XCTAssertEqual(model.vocalRetakeReadiness(for: range), .splitting)
        model.splittingStems = false

        model.stems = StemsFile(
            parts: [
                StemPart(part: "vocals", name: "Lead", file: "stems/vocals-demo.wav", fix: true, pitch_ok: true),
                StemPart(part: "instrumental", name: "Music", file: "stems/instrumental-demo.wav", fix: true, pitch_ok: true),
            ],
            source: .init(provider: "local-mlx", mode: "vocals", model: "kim-melband-roformer",
                          weights_license: "MIT", sample_locked: true, residual_rms_db: -137)
        )
        XCTAssertEqual(model.vocalRetakeReadiness(for: range), .ready)
    }

    func testDecisionBarArchiveVisibilityAndMidClickTargetGuard() {
        XCTAssertFalse(DecisionBar.shouldShowArchive(shownCount: 0, shelvedCount: 0))
        XCTAssertFalse(DecisionBar.shouldShowArchive(shownCount: 1, shelvedCount: 0))
        XCTAssertTrue(DecisionBar.shouldShowArchive(shownCount: 2, shelvedCount: 0))
        XCTAssertTrue(DecisionBar.shouldShowArchive(shownCount: 1, shelvedCount: 1))
        XCTAssertFalse(DecisionBar.shouldShowArchive(shownCount: 0, shelvedCount: 1))

        XCTAssertTrue(DecisionBar.canCommit(targetMarkID: "m1", targetCandidateID: "c1", currentSelectedMarkID: "m1", currentHeardCandidateID: "c1"))
        XCTAssertTrue(DecisionBar.canCommit(targetMarkID: "m1", targetCandidateID: nil, currentSelectedMarkID: "m1", currentHeardCandidateID: nil))
        XCTAssertFalse(DecisionBar.canCommit(targetMarkID: "m1", targetCandidateID: "c1", currentSelectedMarkID: "m2", currentHeardCandidateID: "c1"))
        XCTAssertFalse(DecisionBar.canCommit(targetMarkID: "m1", targetCandidateID: "c1", currentSelectedMarkID: "m1", currentHeardCandidateID: "c2"))
        XCTAssertFalse(DecisionBar.canCommit(targetMarkID: "m1", targetCandidateID: "c1", currentSelectedMarkID: "m1", currentHeardCandidateID: nil))
    }

    func testClearEasyOutsideSingleUndoStep() throws {
        let d = try makeProject("clear-outside")
        try writeMarks(d, [markRow("m1", 0.2, 0.8)])
        let model = AppModel()
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.open(d)

        undo.beginUndoGrouping()
        model.easyFix("m1", .lyrics)
        undo.endUndoGrouping()
        XCTAssertEqual(model.easyOutside(try XCTUnwrap(model.mark("m1"))), .lyrics)

        undo.beginUndoGrouping()
        model.clearEasyOutside("m1")
        undo.endUndoGrouping()
        let cleared = try XCTUnwrap(model.mark("m1"))
        XCTAssertEqual(cleared.kind, .noise)
        XCTAssertEqual(cleared.note, "")
        XCTAssertNil(model.easyOutside(cleared))

        undo.undo()
        let restored = try XCTUnwrap(model.mark("m1"))
        XCTAssertEqual(restored.kind, .other)
        XCTAssertEqual(restored.note, EasySound.lyrics.label)
        XCTAssertEqual(model.easyOutside(restored), .lyrics)
    }

    func testDecisionBarFourLanguageWidthsFit344pt() throws {
        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Localizable.xcstrings")
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let strings = try XCTUnwrap(raw["strings"] as? [String: [String: Any]])
        let chooseEntry = try XCTUnwrap(strings["이걸로 선택"])
        let keepEntry = try XCTUnwrap(strings["mark.decision.keepOriginal"])

        func localized(_ entry: [String: Any], key: String, lang: String) -> String {
            let locs = entry["localizations"] as? [String: [String: Any]]
            let unit = locs?[lang]?["stringUnit"] as? [String: String]
            return unit?["value"] ?? key
        }

        let font = NSFont.systemFont(ofSize: DecisionBar.buttonFontSize, weight: .semibold)
        let innerWidth = 344 - DecisionBar.horizontalPadding * 2
        for lang in ["ko", "en", "ja", "zh-Hans"] {
            let chooseText = localized(chooseEntry, key: "이걸로 선택", lang: lang)
            let keepText = localized(keepEntry, key: "원본 유지", lang: lang)
            let chooseW = ceil((chooseText as NSString).size(withAttributes: [.font: font]).width) + DecisionBar.buttonPadding * 2
            let keepW = ceil((keepText as NSString).size(withAttributes: [.font: font]).width) + DecisionBar.buttonPadding * 2
            let total = chooseW + keepW + DecisionBar.archiveIconSize + DecisionBar.buttonSpacing * 2
            XCTAssertLessThanOrEqual(total, innerWidth, "\(lang) DecisionBar overflow: \(total) > \(innerWidth) (\(chooseText) / \(keepText))")
        }
    }

    // MARK: - Phase 3: Unified TopBar, PaneTools & Project List Summary Cache

    func testTopBar960ptFourLanguageBudget() throws {
        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Localizable.xcstrings")
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let strings = try XCTUnwrap(rootStrings(raw))
        let listEntry = try XCTUnwrap(strings["곡 목록"])
        let shortSaveEntry = try XCTUnwrap(strings["topbar.save.short"])

        func localized(_ entry: [String: Any], key: String, lang: String) -> String {
            let locs = entry["localizations"] as? [String: [String: Any]]
            let unit = locs?[lang]?["stringUnit"] as? [String: String]
            return unit?["value"] ?? key
        }

        XCTAssertEqual(TopBar.speedMenuWidth, 64)
        let listFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let saveFont = NSFont.systemFont(ofSize: TopBar.saveFontSize, weight: .semibold)
        let innerWidth = 960 - TopBar.outerPadding * 2

        for lang in ["ko", "en", "ja", "zh-Hans"] {
            let listText = localized(listEntry, key: "곡 목록", lang: lang)
            let saveText = localized(shortSaveEntry, key: "저장…", lang: lang)
            let listW = 5 + 5 + ceil((listText as NSString).size(withAttributes: [.font: listFont]).width) + 16
            let saveW = ceil((saveText as NSString).size(withAttributes: [.font: saveFont]).width) + TopBar.saveHorizontalPadding * 2
            let baseTotal = listW
                + (TopBar.transportBackWidth + 4 + TopBar.transportPlayWidth)
                + TopBar.timeReadoutWidth
                + TopBar.iconButtonWidth          // loop icon
                + TopBar.speedMenuWidth
                + TopBar.iconButtonWidth * 4      // undo + feedback + settings + overflow
                + saveW
                + TopBar.itemSpacing * 10
            XCTAssertLessThanOrEqual(baseTotal, innerWidth, "\(lang) TopBar 960pt base overflow: \(baseTotal) > \(innerWidth) (\(listText) / \(saveText))")

            // Level 6 keeps divider + titleMax(88) visible in the 960pt bar
            let withTitleTotal = baseTotal + (1 + 12 + TopBar.itemSpacing) + (88 + TopBar.itemSpacing)
            XCTAssertLessThanOrEqual(withTitleTotal, innerWidth, "\(lang) TopBar 960pt level-6 title overflow: \(withTitleTotal) > \(innerWidth)")
        }
    }

    private func rootStrings(_ raw: [String: Any]) -> [String: [String: Any]]? {
        raw["strings"] as? [String: [String: Any]]
    }

    func testPaneToolStripAlwaysExposesAllToolsAndSwitchesCleanly() throws {
        let d = try makeProject("pane-tools")
        let model = AppModel()
        model.open(d)
        XCTAssertEqual(PanePage.allCases, [.checkup, .stems, .master])
        for page in PanePage.allCases {
            XCTAssertFalse(page.title.isEmpty)
            XCTAssertFalse(page.stripTitle.isEmpty)
        }
        XCTAssertNil(model.activePanePage)

        model.openTool(.stems)
        XCTAssertEqual(model.activePanePage, .stems)
        model.openTool(.stems)
        XCTAssertEqual(model.activePanePage, .stems)

        model.showTool(.checkup)
        XCTAssertEqual(model.activePanePage, .checkup)
        model.showTool(.checkup)
        XCTAssertEqual(model.activePanePage, .checkup)
        model.showTool(.master)
        XCTAssertEqual(model.activePanePage, .master)

        model.closeTool()
        XCTAssertNil(model.activePanePage)

        model.showTool(.stems)
        XCTAssertEqual(model.activePanePage, .stems)
        model.open(d)
        XCTAssertNil(model.activePanePage)
    }

    func testProjectListSummaryCacheAccuracyCorruptionAndInvalidation() throws {
        let cache = ProjectListSummaryCache()

        // 1. Fresh song
        let fresh = try makeProject("sum-fresh")
        XCTAssertEqual(cache.summary(for: fresh).status, .fresh)
        let missesAfterFresh = cache.missCount
        // Repeated call hits cache
        XCTAssertEqual(cache.summary(for: fresh).status, .fresh)
        XCTAssertEqual(cache.missCount, missesAfterFresh)

        // 2. Waiting (1 shown fix + 1 chosenMissing = 2; archived-only does not wait)
        let waiting = try makeProject("sum-waiting")
        try writeMarks(waiting, [
            markRow("m1", 0.1, 0.4),
            #"{"id":"m2","start":0.5,"end":0.8,"kind":"noise","note":"","amount":"normal","keep":["melody"],"status":"resolved","chosen_candidate_id":"missing","created":"","updated":""}"#,
            markRow("m3", 0.9, 1.0),
        ])
        try #"{"schema_version":1,"candidates":[{"id":"c1","number":1,"label":"c1","file":"candidates/c1.wav","mark_id":"m1","created":""},{"id":"c2","number":2,"label":"c2","file":"candidates/c2.wav","mark_id":"m3","created":""}]}"#
            .write(to: waiting.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
        try #"{"schema_version":1,"lyrics_offset":0,"archived_candidates":["c2"]}"#
            .write(to: waiting.appendingPathComponent("app.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(cache.summary(for: waiting).status, .waiting(2))

        // Invalidating via app.json stamp change updates archived exclusion
        let missBeforeAppChange = cache.missCount
        try #"{"schema_version":1,"lyrics_offset":0,"archived_candidates":[]}"#
            .write(to: waiting.appendingPathComponent("app.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(cache.summary(for: waiting).status, .waiting(3))
        XCTAssertGreaterThan(cache.missCount, missBeforeAppChange)

        // 3. All done
        let done = try makeProject("sum-done")
        try writeMarks(done, [
            #"{"id":"m1","start":0.1,"end":0.4,"kind":"noise","note":"","amount":"normal","keep":["melody"],"status":"resolved","chosen_candidate_id":"original","created":"","updated":""}"#,
            #"{"id":"m2","start":0.5,"end":0.8,"kind":"noise","note":"","amount":"normal","keep":["melody"],"status":"resolved","chosen_candidate_id":"c1","created":"","updated":""}"#,
        ])
        try #"{"schema_version":1,"candidates":[{"id":"c1","number":1,"label":"c1","file":"candidates/c1.wav","mark_id":"m2","created":""}]}"#
            .write(to: done.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(cache.summary(for: done).status, .allDone(2))

        // 4. In progress (fresh mark, no fixes)
        let prog = try makeProject("sum-prog")
        try writeMarks(prog, [markRow("m1", 0.1, 0.4)])
        XCTAssertEqual(cache.summary(for: prog).status, .inProgress(1))

        // 5. Beat project
        let beatDir = fresh.deletingLastPathComponent().appendingPathComponent("sum-beat")
        try FileManager.default.createDirectory(at: beatDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: beatDir) }
        try #"{"kind":"beat","title":"My Beat"}"#
            .write(to: beatDir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        let beatSummary = cache.summary(for: beatDir)
        XCTAssertEqual(beatSummary.kind, .beat)
        XCTAssertEqual(beatSummary.title, "My Beat")
        XCTAssertEqual(beatSummary.status, .beat)

        // 6. Unreadable marks / candidates / project
        let badMarks = try makeProject("sum-bad-marks")
        try "{not json".write(to: badMarks.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(cache.summary(for: badMarks).status, .unreadable)

        let badCands = try makeProject("sum-bad-cands")
        try "{not json".write(to: badCands.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(cache.summary(for: badCands).status, .unreadable)

        let badProj = fresh.deletingLastPathComponent().appendingPathComponent("sum-bad-proj")
        try FileManager.default.createDirectory(at: badProj, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: badProj) }
        try "{not json".write(to: badProj.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(cache.summary(for: badProj).status, .unreadable)
    }

    func testLoadRecentSummariesSummarizesAllProjects() async throws {
        var urls: [URL] = []
        for i in 0..<6 {
            urls.append(try makeProject("vis-\(i)"))
        }
        let model = AppModel()
        model.loadRecentSummaries(for: urls)
        await model.recentSummaryTask?.value

        XCTAssertEqual(model.recentSummaries.count, 6)
        XCTAssertEqual(model.projectSummaryCache.missCount, 6)
        for i in 0..<6 {
            XCTAssertNotNil(model.recentSummaries[urls[i].standardizedFileURL])
        }
    }

    // MARK: - Phase 4: Dual-stage timeline, TakeBar budget, DiffPeaks, and mode retirement

    func testDualStageOverviewHorizontalInvarianceAndSplitHeights() throws {
        let d = try makeProject("dual-layout")
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)

        // 960x540 window -> 615x484 timeline bounds
        timeline.frame = NSRect(x: 0, y: 0, width: 615, height: 484)
        model.showDetailStage = false
        let closedX0 = timeline.overviewX(0)
        let closedX1 = timeline.overviewX(model.duration)
        XCTAssertEqual(closedX0, EasyStage.margin)
        XCTAssertEqual(closedX1, 615 - EasyStage.margin)

        model.showDetailStage = true
        timeline.fitAll()
        XCTAssertEqual(timeline.overviewX(0), TimelineLayout.gutterPlain, accuracy: 1e-6)
        XCTAssertEqual(timeline.overviewX(model.duration), 615, accuracy: 1e-6)
        XCTAssertEqual(timeline.overviewX(model.duration * 0.4), timeline.x(model.duration * 0.4), accuracy: 1e-6)
        XCTAssertEqual(timeline.layout.overviewHeight, 120)
        XCTAssertEqual(timeline.layout.pinnedHeight, 172)

        // Banner-squeezed 960x540 (615x448) clamps overview to 84pt to preserve 312pt detail room
        let squeezed = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 615, height: 448), showSpectrum: true,
                                      gutter: TimelineLayout.gutterPlain, takeCount: 1, pairedSpectrum: true, detailOpen: true)
        XCTAssertEqual(squeezed.overviewHeight, 84)
        XCTAssertEqual(squeezed.pinnedHeight, 136)
        XCTAssertEqual(squeezed.bounds.height - squeezed.pinnedHeight, 312)

        // Default 1180x780 (835x724)
        let regular = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 835, height: 724), showSpectrum: true,
                                     gutter: TimelineLayout.gutterPlain, takeCount: 1, pairedSpectrum: true, detailOpen: true)
        XCTAssertEqual(regular.overviewHeight, 120)
        XCTAssertEqual(regular.pinnedHeight, 172)

        // Sticky takeHeader + diff + dual spectrogram fit inside 615x484 after revealSpectrum()
        try writeMarks(d, [markRow("m1", 0.1, 0.5)])
        try writeFixes(d, [("c1", 1, "m1")])
        model.open(d)
        timeline.frame = NSRect(x: 0, y: 0, width: 615, height: 484)
        model.showDetailStage = true
        model.selectMark("m1")
        model.showSpectrum = true
        timeline.revealSpectrum()
        let L = timeline.layout
        XCTAssertTrue(L.isTakeHeaderStuck)
        XCTAssertEqual(L.takeHeaderRect.minY, L.pinnedHeight, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(L.diffRect.minY, L.takeHeaderRect.maxY - 0.5)
        XCTAssertLessThanOrEqual(L.spectro.maxY, 484.5)
        XCTAssertEqual(L.spectroLanes.count, 2)
        XCTAssertGreaterThanOrEqual(L.spectroLanes[0].height, 112)
        XCTAssertGreaterThanOrEqual(L.spectroLanes[1].height, 112)
    }

    func testDualStageIndependentCoordsViewportHandleAndZoomOpensDetail() throws {
        let d = try makeProject("dual-coords")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        let model = AppModel()
        model.open(d)
        let size = CGSize(width: 615, height: 484)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(origin: .zero, size: size)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.addSubview(timeline)
        win.contentView = root

        // Closed detail stage: opening a mark does NOT auto-open detail stage
        model.showDetailStage = false
        model.openMarkToListen("m1")
        XCTAssertFalse(model.showDetailStage)

        // Zoom-in opens detail stage and zooms around cursor
        timeline.zoomInFromUser(by: 4.0, around: timeline.overviewX(0.5))
        XCTAssertTrue(model.showDetailStage)
        XCTAssertLessThan(timeline.visibleSeconds, timeline.duration)
        let beforePan = timeline.viewStart
        let countBefore = model.marks.count

        // Dragging the dedicated viewport handle pans detail viewport without adding a marker
        let S = timeline.easyStage
        let handle = try XCTUnwrap(timeline.overviewViewportHandle(in: S))
        func drag(_ a: CGPoint, to b: CGPoint) {
            let p1 = timeline.convert(a, to: nil)
            let p2 = timeline.convert(b, to: nil)
            timeline.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: p1, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
            timeline.mouseDragged(with: NSEvent.mouseEvent(with: .leftMouseDragged, location: p2, modifierFlags: [], timestamp: 0.1, windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
            timeline.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: p2, modifierFlags: [], timestamp: 0.2, windowNumber: win.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)!)
        }
        drag(CGPoint(x: handle.midX, y: handle.midY), to: CGPoint(x: handle.midX + 120, y: handle.midY))
        XCTAssertEqual(model.marks.count, countBefore)
        XCTAssertNotEqual(timeline.viewStart, beforePan)

        // Dragging top overview waveform BELOW handle creates marker at overviewT even while detail is zoomed
        timeline.setView(0.4, 0.5)   // 10x zoom on detail
        let ovY = S.wave.maxY - 12
        drag(CGPoint(x: timeline.overviewX(0.65), y: ovY), to: CGPoint(x: timeline.overviewX(0.85), y: ovY))
        XCTAssertEqual(model.marks.count, countBefore + 1)
        let added = try XCTUnwrap(model.selectedMark)
        XCTAssertEqual(added.start, 0.65 * model.duration, accuracy: 0.03)
        XCTAssertEqual(added.end, 0.85 * model.duration, accuracy: 0.03)

        // ⌘2 helper opens detail stage if closed and enables spectrogram
        model.showDetailStage = false
        model.showSpectrum = false
        model.setSpectrumVisible(true)
        XCTAssertTrue(model.showDetailStage)
        XCTAssertTrue(model.spectrumShown)
        model.stop()
    }

    func testTakeBarFourLanguageBudgetWithin419pt() throws {
        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Localizable.xcstrings")
        let data = try Data(contentsOf: catalogURL)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(root["strings"] as? [String: Any])

        func loc(_ key: String, _ lang: String) -> String {
            guard lang != "ko" else { return key }
            let entry = strings[key] as? [String: Any]
            let locs = entry?["localizations"] as? [String: Any]
            let unit = (locs?[lang] as? [String: Any])?["stringUnit"] as? [String: Any]
            return unit?["value"] as? String ?? key
        }
        func width(_ s: String, size: CGFloat, weight: NSFont.Weight = .semibold) -> CGFloat {
            (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width
        }

        let budget: CGFloat = 419
        for lang in ["ko", "en", "ja", "zh-Hans"] {
            let orig = loc("원본", lang)
            let fix = loc("수정본 %lld", lang).replacingOccurrences(of: "%lld", with: "7")
            let diff = loc("차이 듣기", lang)
            let ret = loc("수정본 듣기", lang)
            let segW = width(orig, size: 12) + width(fix, size: 12) + TakeBar.segmentedChrome
            let diffW = max(width(diff, size: 12), width(ret, size: 12)) + TakeBar.diffTextPadding
            let noKeysTotal = TakeBar.horizontalPadding * 2 + segW + TakeBar.groupSpacing + diffW
            XCTAssertLessThanOrEqual(noKeysTotal, budget, "\(lang) TakeBar noKeys overflow: \(noKeysTotal) > \(budget)")
        }
    }

    func testDiffPeaksDoesNotCancelStereoAntiPhase() throws {
        let frames = 128
        var sa = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames {
            sa[f * 2] = 0.5
            sa[f * 2 + 1] = -0.5
        }
        let sb = [Float](repeating: 0, count: frames * 2)
        let a = PCM(frames: frames, channels: 2, sampleRate: 48_000, data: sa.withUnsafeBytes { Data($0) })
        let b = PCM(frames: frames, channels: 2, sampleRate: 48_000, data: sb.withUnsafeBytes { Data($0) })
        let peaks = DiffPeaks(original: a, fixed: b, frames: 0..<frames)
        XCTAssertEqual(peaks.top, 0.5, accuracy: 1e-5)
    }

    func testStageShortcutsWorkWithoutModeBlockingAndRespectDataAvailability() throws {
        let d = try makeProject("stage-shortcuts")
        try writeMarks(d, [markRow("m1", 0.1, 0.4)])
        try writeFixes(d, [("c1", 1, "m1"), ("c2", 2, "m1")])
        let model = AppModel()
        model.open(d)
        model.showDetailStage = false
        XCTAssertFalse(model.hasNotes)
        XCTAssertFalse(model.hasStems)
        XCTAssertFalse(model.canFoldTakes)

        model.selectMark("m1")
        XCTAssertTrue(model.canFoldTakes)

        model.setTakesExpandedFromMenu(true)
        XCTAssertTrue(model.showDetailStage)
        XCTAssertFalse(model.takesFolded)

        model.setDetailStage(false)
        model.setSpectrumVisible(true)
        XCTAssertTrue(model.showDetailStage)
        XCTAssertTrue(model.spectrumShown)

        model.setDetailStage(false)
        model.setStemsVisibleFromMenu(true)
        XCTAssertTrue(model.showDetailStage)
        XCTAssertTrue(model.showStems)

        model.setDetailStage(false)
        model.setNotesVisibleFromMenu(true)
        XCTAssertTrue(model.showDetailStage)
    }

    func testOpenToolPreservesSelectedMarkAndCloseToolReturns() throws {
        let d = try makeProject("tool-overlay")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        let model = AppModel()
        model.open(d)
        model.selectMark("m1")
        XCTAssertEqual(model.selectedMarkID, "m1")

        model.openTool(.stems)
        XCTAssertEqual(model.activePanePage, .stems)
        XCTAssertEqual(model.selectedMarkID, "m1")

        model.closeTool()
        XCTAssertNil(model.activePanePage)
        XCTAssertEqual(model.selectedMarkID, "m1")
    }

    func testAskEntryHidesDecisionBarUntilFixExists() throws {
        let d = try makeProject("ask-hides-bar")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        let model = AppModel()
        model.open(d)
        let mark = try XCTUnwrap(model.mark("m1"))
        XCTAssertTrue(MarkDetail.hidesDecisionBar(model, mark))

        try writeFixes(d, [("c1", 1, "m1")])
        model.poll()
        XCTAssertFalse(MarkDetail.hidesDecisionBar(model, mark))
    }

    func testDeleteMarkHidesOrphanedCandidatesAndResetsPlayingSlot() throws {
        let d = try makeProject("orphan-hide")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        try writeFixes(d, [("c1", 1, "m1")])
        let model = AppModel()
        model.open(d)
        model.selectMark("m1")
        wait { model.loadedSlots.contains(1) }
        model.setActive(1)
        XCTAssertEqual(model.activeSlot, 1)

        model.deleteMark("m1")
        XCTAssertEqual(model.activeSlot, 0)
        XCTAssertTrue(model.visibleComparisonFixes.isEmpty)
        XCTAssertEqual(model.orphanedCandidates.map(\.id), ["c1"])

        model.undoDelete()
        XCTAssertTrue(model.orphanedCandidates.isEmpty)
        XCTAssertEqual(model.shownCandidates(for: "m1").map(\.id), ["c1"])
    }

    func testAdHocFourSecondLoopDoesNotPolluteSelectionOrMark() throws {
        let d = try makeProject("adhoc-loop")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let f = try AVAudioFile(forWriting: d.appendingPathComponent("audio.wav"), settings: fmt.settings)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48_000 * 10)!
        buf.frameLength = 48_000 * 10
        try f.write(from: buf)
        f.close()
        let meta = #"{"schema_version":1,"title":"adhoc-loop","slug":"adhoc-loop","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":10.0}"#
        try meta.write(to: d.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let model = AppModel()
        model.open(d)
        model.seek(5.0)
        model.setLoopingByUser(true)

        XCTAssertTrue(model.looping)
        XCTAssertNil(model.selection)
        let ad = try XCTUnwrap(model.adHocLoopRange)
        XCTAssertEqual(ad.lowerBound, 3.0, accuracy: 0.05)
        XCTAssertEqual(ad.upperBound, 7.0, accuracy: 0.05)

        // M creates a point mark without absorbing adHocLoopRange
        model.addMark()
        let m = try XCTUnwrap(model.marks.first)
        XCTAssertTrue(m.isPoint)
        XCTAssertEqual(m.start, 5.0, accuracy: 0.05)

        // Seeking outside clears adHocLoopRange
        model.selectMark(nil)
        model.seek(5.0)
        model.setLoopingByUser(true)
        XCTAssertNotNil(model.adHocLoopRange)
        model.seek(9.0)
        XCTAssertNil(model.adHocLoopRange)

        // Failure on a song shorter than 0.02s does not clobber userDisabledLoop
        let empty = AppModel()
        empty.userDisabledLoop = true
        empty.setLoopingByUser(true)
        XCTAssertTrue(empty.userDisabledLoop)
        XCTAssertFalse(empty.looping)
        XCTAssertNil(empty.adHocLoopRange)
        model.stop()
    }

    func testIsLibraryWarningLineFiltersHFHubNotice() {
        XCTAssertTrue(AppModel.isLibraryWarningLine("Warning: You are sending unauthenticated requests to the HF Hub. Please set a HF_TOKEN to enable higher rate limits and faster downloads."))
        XCTAssertFalse(AppModel.isLibraryWarningLine("모델 내려받는 중… (subroformer, 약 207 MB)"))
    }

    func testValidAndMissingChosenFixesSeparation() throws {
        let d = try makeProject("chosen-valid")
        try writeMarks(d, [
            #"{"id":"m1","start":0.1,"end":0.4,"kind":"noise","note":"","amount":"normal","keep":["melody"],"status":"resolved","chosen_candidate_id":"c1","created":"","updated":""}"#,
            #"{"id":"m2","start":0.4,"end":0.6,"kind":"noise","note":"","amount":"normal","keep":["melody"],"status":"resolved","chosen_candidate_id":"original","created":"","updated":""}"#,
            #"{"id":"m3","start":0.6,"end":0.9,"kind":"noise","note":"","amount":"normal","keep":["melody"],"status":"resolved","chosen_candidate_id":"missing-id","created":"","updated":""}"#,
        ])
        try writeFixes(d, [("c1", 1, "m1")])

        let model = AppModel()
        model.open(d)
        XCTAssertEqual(model.validChosenFixes.map(\.number), [1])
        XCTAssertEqual(model.validChosenFixes.map(\.candidate.id), ["c1"])
        XCTAssertEqual(model.missingChosenMarks, [3])
        model.stop()
    }

    func testRequestingFromAskHidesDecisionBarAndReRequestRefreshesTimestamp() throws {
        let d = try makeProject("ask-request-state")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        let model = AppModel()
        model.open(d)
        var mark = try XCTUnwrap(model.mark("m1"))
        XCTAssertTrue(MarkDetail.hidesDecisionBar(model, mark))

        // Requesting from .ask keeps DecisionBar hidden until a fix exists.
        model.request("m1")
        mark = try XCTUnwrap(model.mark("m1"))
        XCTAssertNotNil(mark.requested)
        XCTAssertTrue(MarkDetail.hidesDecisionBar(model, mark))
        XCTAssertTrue(AskClaude.showsStrengthMenu(for: mark))

        // Candidate arrival makes DecisionBar appear; calling request again refreshes timestamp and resets answers.
        try writeFixes(d, [("c1", 1, "m1")])
        model.poll()
        mark = try XCTUnwrap(model.mark("m1"))
        XCTAssertFalse(MarkDetail.hidesDecisionBar(model, mark))
        let firstRequested = try XCTUnwrap(mark.requested)

        Thread.sleep(forTimeInterval: 0.02)
        model.request("m1")
        mark = try XCTUnwrap(model.mark("m1"))
        let secondRequested = try XCTUnwrap(mark.requested)
        XCTAssertNotEqual(firstRequested, secondRequested)
        XCTAssertEqual(model.answers(to: mark), 0)

        // When an app effect chain exists, AI strength menu stays hidden so preset detection is unaffected.
        var chained = mark
        chained.chain = [ChainCard(kind: "denoise", on: true, amount: 0.4)]
        XCTAssertFalse(AskClaude.showsStrengthMenu(for: chained))
    }

    func testEasySoundFixChipCountAndHeaderTitle() throws {
        XCTAssertEqual(EasySound.allCases.filter { !$0.outside }.count, 6)
        let d = try makeProject("header-title")
        try writeMarks(d, [markRow("m1", 0.2, 0.9)])
        let model = AppModel()
        model.open(d)
        let m = try XCTUnwrap(model.mark("m1"))
        XCTAssertEqual(MarkDetail.headerTitle(model, m), "0:00–0:00")
        model.updateMark("m1") { $0.note = "숨소리 큼" }
        let named = try XCTUnwrap(model.mark("m1"))
        XCTAssertEqual(MarkDetail.headerTitle(model, named), "숨소리 큼")
    }

    func testDirectEditSubpageBackAndAutoClearOnMarkChange() throws {
        let d = try makeProject("direct-subpage")
        try writeMarks(d, [markRow("m1", 0.2, 0.5), markRow("m2", 0.6, 0.9)])
        let model = AppModel()
        model.open(d)
        let m1 = try XCTUnwrap(model.mark("m1"))
        let m2 = try XCTUnwrap(model.mark("m2"))

        model.openDirectEditSubpage(for: "m1")
        XCTAssertEqual(model.markDirectSubpageID, "m1")
        XCTAssertEqual(model.selectedMarkID, "m1")
        XCTAssertTrue(model.isDirectEditSubpageOpen(for: m1))
        XCTAssertFalse(model.isDirectEditSubpageOpen(for: m2))

        model.closeDirectEditSubpage()
        XCTAssertNil(model.markDirectSubpageID)
        XCTAssertEqual(model.selectedMarkID, "m1")

        model.openDirectEditSubpage(for: "m1")
        model.selectMark("m2", reveal: false, seek: false)
        XCTAssertNil(model.markDirectSubpageID)
        XCTAssertEqual(model.selectedMarkID, "m2")

        model.openDirectEditSubpage(for: "m2")
        model.closeMark()
        XCTAssertNil(model.markDirectSubpageID)
        XCTAssertNil(model.selectedMarkID)

        model.openDirectEditSubpage(for: "m1")
        model.deleteMark("m1")
        XCTAssertNil(model.markDirectSubpageID)

        model.openDirectEditSubpage(for: "m2")
        model.closeProject(force: true)
        XCTAssertNil(model.markDirectSubpageID)
    }

    func testGlobalActivityBannerSkipsCheckupButKeepsStemsAndImports() {
        for kind: AppModel.AppJob.Kind in [.importing, .creatingBeat, .midi, .beats] {
            XCTAssertTrue(GlobalActivityBanner.showsInGlobalBanner(kind), "\(kind) should stay in global banner")
        }
        for kind: AppModel.AppJob.Kind in [.stems, .checkup, .master, .export, .codec, .similar, .donors, .compare, .retake] {
            XCTAssertFalse(GlobalActivityBanner.showsInGlobalBanner(kind), "\(kind) should not shift workbench via global banner")
        }
    }

    func testStemProgressFractionParsingAndHUDHosting() throws {
        XCTAssertEqual(AppModel.parseProgressFraction("보컬 분리 중… 42% (21/50)"), 0.42)
        XCTAssertEqual(AppModel.parseProgressFraction("4스템 분리 중… 0% (0/12)"), 0.0)
        XCTAssertEqual(AppModel.parseProgressFraction("12스템 분리 중… 100% (118/118)"), 1.0)
        XCTAssertEqual(AppModel.parseProgressFraction("Downloading 67.5%") ?? -1, 0.675, accuracy: 0.0001)
        XCTAssertEqual(AppModel.parseProgressFraction("42%, ETA 5s"), 0.42)
        XCTAssertEqual(AppModel.parseProgressFraction("Stage 1: 42%, 21 of 50"), 0.42)
        XCTAssertEqual(AppModel.parseProgressFraction("[42%]"), 0.42)
        XCTAssertEqual(AppModel.parseProgressFraction("/tmp/song100%.wav -> 분리 진행 중… 35% (7/20)"), 0.35)
        XCTAssertEqual(AppModel.parseProgressFraction("Done 42%."), 0.42)
        XCTAssertNil(AppModel.parseProgressFraction("스템 저장 및 음표 분석 중…"))
        XCTAssertNil(AppModel.parseProgressFraction("song100%.wav"))
        XCTAssertNil(AppModel.parseProgressFraction("100%.wav"))
        XCTAssertNil(AppModel.parseProgressFraction("/tmp/100%/mix.wav"))
        XCTAssertNil(AppModel.parseProgressFraction("C:\\100%\\mix.wav"))
        XCTAssertNil(AppModel.parseProgressFraction("1,5%"))
        XCTAssertNil(AppModel.parseProgressFraction("100%_mix.wav"))
        XCTAssertNil(AppModel.parseProgressFraction("200%"))
        XCTAssertNil(AppModel.parseProgressFraction("-5%"))
        XCTAssertNil(AppModel.parseProgressFraction(nil))

        let d = try makeProject("stems-hud")
        let model = AppModel()
        model.open(d)
        let jobID = UUID()
        model.splittingStems = true
        model.activeJobs = [AppModel.AppJob(id: jobID, kind: .stems, title: "로컬 4스템 나누는 중…", detail: nil, cancellable: true)]
        let host = NSHostingView(rootView: StemsActivityHUD(model: model))
        host.layoutSubtreeIfNeeded()
        let hNil = host.fittingSize.height
        XCTAssertGreaterThan(host.fittingSize.width, 280)
        XCTAssertGreaterThan(hNil, 80)

        model.activeJobs = [AppModel.AppJob(id: jobID, kind: .stems, title: "로컬 4스템 나누는 중…", detail: "4스템 분리 중… 42% (5/12)", cancellable: true)]
        host.rootView = StemsActivityHUD(model: model)
        host.layoutSubtreeIfNeeded()
        let hPct = host.fittingSize.height
        XCTAssertLessThanOrEqual(abs(hNil - hPct), 1.0, "HUD height should stay stable when percentage appears")

        model.activeJobs = [AppModel.AppJob(id: jobID, kind: .stems, title: "로컬 4스템 나누는 중…", detail: "스템 저장 및 음표 분석 중…", cancellable: true)]
        host.rootView = StemsActivityHUD(model: model)
        host.layoutSubtreeIfNeeded()
        let hSave = host.fittingSize.height
        XCTAssertLessThanOrEqual(abs(hPct - hSave), 1.0, "HUD height should stay stable during save phase")

        model.activeStemEstimateLabels[jobID] = "예상 약 35초~1분"
        host.rootView = StemsActivityHUD(model: model)
        host.layoutSubtreeIfNeeded()
        let hEst = host.fittingSize.height
        XCTAssertLessThanOrEqual(abs(hSave - hEst), 1.0, "HUD height should stay stable when time estimate shows")

        let popoverHost = NSHostingView(rootView: StemsQuickPopover(model: model, close: {}))
        popoverHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(popoverHost.fittingSize.width, 280)

        model.splittingStems = false
        model.activeJobs = []
        let formHost = NSHostingView(rootView: StemSplitForm(model: model))
        formHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(formHost.fittingSize.height, 150)
    }

    func testConciseStemRunnerTitlePreservesRunnerIdentity() {
        XCTAssertEqual(AppModel.conciseStemRunnerTitle("DeFormer-M 12스템 (비상업·연구용)"), "DeFormer-M 12스템")
        XCTAssertEqual(AppModel.conciseStemRunnerTitle("DeFormer-S 12스템 (비상업·경량)"), "DeFormer-S 12스템")
        XCTAssertEqual(AppModel.conciseStemRunnerTitle("audio-separator (MIT · 다중 모델)"), "audio-separator")
        XCTAssertEqual(AppModel.conciseStemRunnerTitle("Demucs CLI (연구용 가중치 · 비상업)"), "Demucs CLI")
        XCTAssertEqual(AppModel.conciseStemRunnerTitle("DeFormer-M 12ステム（非商用・研究用）"), "DeFormer-M 12ステム")
        XCTAssertEqual(AppModel.conciseStemRunnerTitle("My Custom Tool"), "My Custom Tool")
        XCTAssertEqual(AppModel.conciseStemRunnerTitle("  (only parens)  "), "(only parens)")
    }

    func testStemTimeEstimatorScalesByDurationQualityModelAndCacheState() throws {
        let fm = FileManager.default
        let emptyCache = fm.temporaryDirectory.appendingPathComponent("aftertake-stem-cache-empty-\(UUID().uuidString)")
        try fm.createDirectory(at: emptyCache, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: emptyCache) }

        let shortEst = StemTimeEstimator.estimate(
            target: .localVocals, songDuration: 90, quality: "fast", isAppleSilicon: true, cacheRoot: emptyCache
        )
        let longEst = StemTimeEstimator.estimate(
            target: .localVocals, songDuration: 300, quality: "fast", isAppleSilicon: true, cacheRoot: emptyCache
        )
        XCTAssertGreaterThan(longEst.minSeconds, shortEst.minSeconds)
        XCTAssertFalse(shortEst.weightsCached)
        XCTAssertFalse(shortEst.usesReferenceSongDuration)
        XCTAssertTrue(shortEst.formSummaryText.contains("최초 다운로드"))

        let refEst = StemTimeEstimator.estimate(
            target: .localVocals, songDuration: nil, quality: "fast", isAppleSilicon: true, cacheRoot: emptyCache
        )
        XCTAssertTrue(refEst.usesReferenceSongDuration)

        let preciseEst = StemTimeEstimator.estimate(
            target: .localVocals, songDuration: 200, quality: "precise", isAppleSilicon: true, cacheRoot: emptyCache
        )
        let fastEst = StemTimeEstimator.estimate(
            target: .localVocals, songDuration: 200, quality: "fast", isAppleSilicon: true, cacheRoot: emptyCache
        )
        XCTAssertGreaterThan(preciseEst.minSeconds, fastEst.minSeconds)

        let defMFast = StemTimeEstimator.estimate(
            target: .deformerM, songDuration: 200, quality: "fast", isAppleSilicon: true, cacheRoot: emptyCache
        )
        let defMPrecise = StemTimeEstimator.estimate(
            target: .deformerM, songDuration: 200, quality: "precise", isAppleSilicon: true, cacheRoot: emptyCache
        )
        XCTAssertEqual(defMFast.minSeconds, defMPrecise.minSeconds)
        XCTAssertEqual(defMFast.maxSeconds, defMPrecise.maxSeconds)
        XCTAssertTrue(defMFast.weightsCached)

        let defS = StemTimeEstimator.estimate(
            target: .deformerS, songDuration: 200, quality: "fast", isAppleSilicon: true, cacheRoot: emptyCache
        )
        let localSix = StemTimeEstimator.estimate(
            target: .localSix, songDuration: 200, quality: "fast", isAppleSilicon: true, cacheRoot: emptyCache
        )
        XCTAssertGreaterThan(defMFast.minSeconds, defS.minSeconds)
        XCTAssertGreaterThan(defS.minSeconds, localSix.minSeconds)

        let populatedCache = fm.temporaryDirectory.appendingPathComponent("aftertake-stem-cache-full-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: populatedCache) }
        for rel in StemTimeEstimator.requiredCacheRelativePaths(for: .localFour(model: "subroformer"), isAppleSilicon: true) {
            let fileURL = populatedCache.appendingPathComponent(rel)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ok".utf8).write(to: fileURL)
        }
        let cachedEst = StemTimeEstimator.estimate(
            target: .localFour(model: "subroformer"), songDuration: 200, quality: "fast", isAppleSilicon: true, cacheRoot: populatedCache
        )
        XCTAssertTrue(cachedEst.weightsCached)
        XCTAssertFalse(cachedEst.formSummaryText.contains("최초 다운로드"))
    }

    func testDeFormerTimeEstimateReflectsMPSOverlapAndCPUArgs() throws {
        let fm = FileManager.default
        let emptyCache = fm.temporaryDirectory.appendingPathComponent("aftertake-def-est-\(UUID().uuidString)")
        try fm.createDirectory(at: emptyCache, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: emptyCache) }

        let defMDefault = StemTimeEstimator.estimate(
            target: .deformerM, songDuration: 232, quality: "fast", isAppleSilicon: true, cacheRoot: emptyCache
        )
        let defSDefault = StemTimeEstimator.estimate(
            target: .deformerS, songDuration: 232, quality: "fast", isAppleSilicon: true, cacheRoot: emptyCache
        )
        XCTAssertGreaterThanOrEqual(defMDefault.minSeconds, 15 * 60)
        XCTAssertLessThanOrEqual(defMDefault.maxSeconds, 35 * 60)
        XCTAssertGreaterThanOrEqual(defSDefault.minSeconds, 5 * 60)
        XCTAssertLessThan(defSDefault.maxSeconds, defMDefault.minSeconds)

        let defMOverlap05 = StemTimeEstimator.estimate(
            target: .deformerM, songDuration: 232, quality: "fast", isAppleSilicon: true,
            runnerArgs: ["--ckpt", "/tmp/m.pt", "--overlap", "0.5", "{input}", "-o", "{output_dir}"],
            cacheRoot: emptyCache
        )
        XCTAssertGreaterThan(defMOverlap05.minSeconds, Int(Double(defMDefault.minSeconds) * 1.35))

        let defMCPU = StemTimeEstimator.estimate(
            target: .deformerM, songDuration: 232, quality: "fast", isAppleSilicon: true,
            runnerArgs: ["--device=cpu", "{input}", "-o", "{output_dir}"],
            cacheRoot: emptyCache
        )
        XCTAssertGreaterThan(defMCPU.minSeconds, defMDefault.maxSeconds)

        // End-of-options "--" prevents filenames from being treated as flags.
        let defMPosix = StemTimeEstimator.estimate(
            target: .deformerM, songDuration: 232, quality: "fast", isAppleSilicon: true,
            runnerArgs: ["--", "--device", "cpu", "--overlap", "0.5"],
            cacheRoot: emptyCache
        )
        XCTAssertEqual(defMPosix.minSeconds, defMDefault.minSeconds)
        XCTAssertEqual(defMPosix.maxSeconds, defMDefault.maxSeconds)

        // Option value tokens (e.g. -o --overlap) are skipped properly.
        let overrides = StemTimeEstimator.parseDeFormerOverrides(from: ["-o", "--overlap", "--overlap=0.4", "--device", "mps"])
        XCTAssertEqual(overrides.overlap, 0.4)
        XCTAssertEqual(overrides.device, "mps")

        // Abbreviated argparse prefixes and attached -oVALUE are parsed identically to Python.
        let abbrev = StemTimeEstimator.parseDeFormerOverrides(from: ["-oOUT", "--dev", "cpu", "--ov=0.5"])
        XCTAssertEqual(abbrev.overlap, 0.5)
        XCTAssertEqual(abbrev.device, "cpu")

        // P2-1: Installed DeFormer-M runner with "deformer-separate" executable must classify as .deformerM, not .deformerS.
        let runnersRoot = fm.temporaryDirectory.appendingPathComponent("aftertake-runners-\(UUID().uuidString)")
        let managedExe = runnersRoot.appendingPathComponent("_venvs/deformer/bin/deformer-separate").path
        let installedM = CustomStemRunner(
            id: "deformer-m",
            name: "DeFormer-M 12스템 (비상업·연구용)",
            executable: managedExe,
            args: ["--ckpt", runnersRoot.appendingPathComponent("checkpoints/deformer_m.pt").path, "--format", "wav", "{input}", "-o", "{output_dir}"],
            sample_locked: "off",
            timeout_seconds: 7200
        )
        XCTAssertEqual(StemEstimateTarget.fromCustomRunner(installedM), .deformerM)
        XCTAssertTrue(StemTimeEstimator.isManagedDeFormerExecutable(managedExe, runnersRoot: runnersRoot))
        XCTAssertFalse(StemTimeEstimator.isManagedDeFormerExecutable("deformer-separate", runnersRoot: runnersRoot))
        let installedMEst = StemTimeEstimator.estimate(
            target: .fromCustomRunner(installedM), songDuration: 232, quality: "fast", isAppleSilicon: true,
            runnerArgs: installedM.args, isManagedRunner: true, cacheRoot: emptyCache
        )
        XCTAssertEqual(installedMEst.minSeconds, defMDefault.minSeconds)
        XCTAssertEqual(installedMEst.maxSeconds, defMDefault.maxSeconds)
        XCTAssertNil(installedMEst.exceedsTimeoutWarning(timeoutSeconds: 7200))

        // P2-2: Unmanaged DeFormer preset defaults to CPU + 0.5 overlap (strictly slower than managed MPS + 0.25).
        let unmanagedEst = StemTimeEstimator.estimate(
            target: .fromCustomRunner(.deformerPreset), songDuration: 232, quality: "fast", isAppleSilicon: true,
            runnerArgs: CustomStemRunner.deformerPreset.args, isManagedRunner: false, cacheRoot: emptyCache
        )
        XCTAssertGreaterThan(unmanagedEst.minSeconds, defMOverlap05.minSeconds)
        XCTAssertNotNil(unmanagedEst.exceedsTimeoutWarning(timeoutSeconds: 1800))

        // P2-3: Overlap 0.96 stays valid (< 1.0) and scales monotonically above 0.95 without resetting.
        let ov95 = StemTimeEstimator.estimate(
            target: .deformerM, songDuration: 232, quality: "fast", isAppleSilicon: true,
            runnerArgs: ["--overlap=0.95"], cacheRoot: emptyCache
        )
        let ov96 = StemTimeEstimator.estimate(
            target: .deformerM, songDuration: 232, quality: "fast", isAppleSilicon: true,
            runnerArgs: ["--overlap=0.96"], cacheRoot: emptyCache
        )
        XCTAssertGreaterThan(ov96.minSeconds, ov95.minSeconds)
        XCTAssertEqual(CustomStemRunner.deformerPreset.timeout_seconds, CustomStemRunnerStore.maxTimeoutSeconds)
    }

    func testStemProgressTimingLiveETAAndDownloadPhaseReset() throws {
        let d = try makeProject("stems-eta")
        let model = AppModel()
        model.open(d)
        let jobID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        model.splittingStems = true
        model.activeJobs = [AppModel.AppJob(id: jobID, kind: .stems, title: "DeFormer-M 12스템 분리 중…", detail: "12스템 분리 중… 0% (0/100)", cancellable: true)]
        model.activeStemEstimateLabels[jobID] = "예상 약 5~8분"
        model.observeStemJobProgress(jobID: jobID, detail: "12스템 분리 중… 0% (0/100)", now: t0)
        XCTAssertNil(model.activeStemsRemainingLabel)
        XCTAssertEqual(model.activeStemsTimeHintLabel, "예상 약 5~8분")

        model.observeStemJobProgress(jobID: jobID, detail: "12스템 분리 중… 1% (1/100)", now: t0.addingTimeInterval(1.0))
        XCTAssertNil(model.activeStemsRemainingLabel)
        XCTAssertEqual(model.activeStemsTimeHintLabel, "예상 약 5~8분")

        model.observeStemJobProgress(jobID: jobID, detail: "12스템 분리 중… 20% (20/100)", now: t0.addingTimeInterval(20.0))
        XCTAssertEqual(model.activeStemsRemainingLabel, "약 1분 15초 남음")
        XCTAssertEqual(model.activeStemsTimeHintLabel, "약 1분 15초 남음")

        model.observeStemJobProgress(jobID: jobID, detail: "12스템 분리 중… 99.8% (100/100)", now: t0.addingTimeInterval(99.8))
        XCTAssertEqual(model.activeStemsRemainingLabel, "곧 완료")

        // Download 0% -> 50% -> 100% over 60s, then inference drops back to 0% -> 10% in 5s.
        model.observeStemJobProgress(jobID: jobID, detail: "Downloading 0%", now: t0)
        model.observeStemJobProgress(jobID: jobID, detail: "Downloading 50%", now: t0.addingTimeInterval(30.0))
        model.observeStemJobProgress(jobID: jobID, detail: "Downloading 100%", now: t0.addingTimeInterval(60.0))
        model.observeStemJobProgress(jobID: jobID, detail: "보컬 분리 중… 0% (0/20)", now: t0.addingTimeInterval(61.0))
        XCTAssertNil(model.activeStemsRemainingLabel)
        model.observeStemJobProgress(jobID: jobID, detail: "보컬 분리 중… 10% (2/20)", now: t0.addingTimeInterval(66.0))
        XCTAssertEqual(model.activeStemsRemainingLabel, "약 45초 남음")

        // High progress followed by non-percentage save phase clears time hint.
        model.observeStemJobProgress(jobID: jobID, detail: "보컬 분리 중… 95% (19/20)", now: t0.addingTimeInterval(100.0))
        model.observeStemJobProgress(jobID: jobID, detail: "스템 저장 및 음표 분석 중…", now: t0.addingTimeInterval(102.0))
        XCTAssertNil(model.activeStemsTimeHintLabel)

        // Cancelled job suppresses live ETA and fallback hint.
        model.observeStemJobProgress(jobID: jobID, detail: "보컬 분리 중… 50% (10/20)", now: t0.addingTimeInterval(110.0))
        model.cancelledJobIDs.insert(jobID)
        XCTAssertNil(model.activeStemsRemainingLabel)
        XCTAssertNil(model.activeStemsTimeHintLabel)
    }

    func testDirectEditSubpageHidesDecisionBarUntilFixArrivesAndPromotesOwnFixOnly() throws {
        let d = try makeProject("subpage-promote")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        let model = AppModel()
        model.open(d)
        model.openDirectEditSubpage(for: "m1")
        model.updateMark("m1") { $0.chain = [ChainCard(kind: "denoise", on: true, amount: 0.3)] }
        let m1 = try XCTUnwrap(model.mark("m1"))
        XCTAssertTrue(MarkDetail.hidesDecisionBar(model, m1))

        // Late AI fix exposes DecisionBar, but does not count as an app-rendered own fix.
        try writeFixes(d, [("ai-1", 1, "m1")])
        model.poll()
        let withAI = try XCTUnwrap(model.mark("m1"))
        XCTAssertFalse(MarkDetail.hidesDecisionBar(model, withAI))
        let ownReadyAfterAI = model.cardCandidate(for: "m1") != nil && !model.isRenderPending(for: "m1")
        XCTAssertFalse(ownReadyAfterAI)
        XCTAssertFalse(MarkDetail.shouldPromoteToCompare(ownFixReady: ownReadyAfterAI, entryMode: .ask))

        // Own card fix promotes `.ask` / `.working` / `.outside` to `.compare`, but keeps native `.directEdit`.
        try writeFixes(d, [("ai-1", 1, "m1"), ("cards-m1", 2, "m1")])
        model.poll()
        let ownReadyAfterCard = model.cardCandidate(for: "m1") != nil && !model.isRenderPending(for: "m1")
        XCTAssertTrue(ownReadyAfterCard)
        XCTAssertTrue(MarkDetail.shouldPromoteToCompare(ownFixReady: ownReadyAfterCard, entryMode: .ask))
        XCTAssertTrue(MarkDetail.shouldPromoteToCompare(ownFixReady: ownReadyAfterCard, entryMode: .working))
        XCTAssertFalse(MarkDetail.shouldPromoteToCompare(ownFixReady: ownReadyAfterCard, entryMode: .directEdit))
        XCTAssertFalse(MarkDetail.shouldPromoteToCompare(ownFixReady: ownReadyAfterCard, entryMode: .compare))
    }

    func testMarkDetailAICardMemoPersistsToMarkAndRequestText() throws {
        let d = try makeProject("ai-memo-persist")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        let model = AppModel()
        model.open(d)
        let mark = try XCTUnwrap(model.mark("m1"))
        XCTAssertEqual(mark.note, "")

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        let host = NSHostingView(rootView: ScrollView {
            MarkDetail(model: model, mark: mark)
                .padding(16)
        }.frame(width: 344, height: 800))
        host.frame = NSRect(x: 0, y: 0, width: 344, height: 800)
        win.contentView = host
        win.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        func findEditable(in view: NSView) -> NSView? {
            if let tv = view as? NSTextView, tv.isEditable { return tv }
            if let tf = view as? NSTextField, tf.isEditable { return tf }
            for v in view.subviews {
                if let hit = findEditable(in: v) { return hit }
            }
            return nil
        }

        let editable = try XCTUnwrap(findEditable(in: host))
        XCTAssertTrue(win.makeFirstResponder(editable))
        if let tv = win.firstResponder as? NSTextView {
            tv.insertText("숨소리가 커요", replacementRange: NSRange(location: 0, length: 0))
            tv.didChangeText()
        } else if let tf = editable as? NSTextField {
            tf.stringValue = "숨소리가 커요"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: tf)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        let updated = try XCTUnwrap(model.mark("m1"))
        XCTAssertEqual(updated.note, "숨소리가 커요")
        XCTAssertTrue(model.requestText(for: updated).contains("숨소리가 커요"))
    }

    func testCheckupNoticeLifecycleEscapeAndModalSuppression() throws {
        let d = try makeProject("checkup-notice")
        let model = AppModel()
        model.open(d)
        let startSerial = model.statusSerial

        model.showCheckupResult(0)
        XCTAssertEqual(model.checkupNotice, .clean)
        XCTAssertEqual(model.statusSerial, startSerial)

        model.showCheckupResult(3)
        XCTAssertEqual(model.checkupNotice, .found(3))
        XCTAssertEqual(model.statusSerial, startSerial)

        model.showReleaseChecklist = true
        model.showCheckupResult(2)
        XCTAssertNil(model.checkupNotice)
        model.showReleaseChecklist = false

        model.checkupNotice = .found(2)
        model.activePanePage = .checkup
        let timeline = TimelineContentView(model: model)
        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        timeline.keyDown(with: esc)
        XCTAssertNil(model.checkupNotice)
        XCTAssertEqual(model.activePanePage, .checkup)
        timeline.keyDown(with: esc)
        XCTAssertNil(model.activePanePage)

        model.checkupNotice = .found(2)
        model.closeProject(force: true)
        XCTAssertNil(model.checkupNotice)

        XCTAssertEqual(CheckupHUD.autoDismiss(.clean), 4)
        XCTAssertEqual(CheckupHUD.autoDismiss(.found(2)), 10)
        XCTAssertNil(CheckupHUD.autoDismiss(.running))
        XCTAssertNil(CheckupHUD.autoDismiss(nil))
    }

    func testStemSplitFormMappingAndRound4FourLanguageBudgets() throws {
        XCTAssertEqual(StemSplitForm.pendingAction(for: .two), .localVocals)
        XCTAssertEqual(StemSplitForm.pendingAction(for: .four), .localFourStems)
        XCTAssertEqual(StemSplitForm.pendingAction(for: .six), .localSixStems)

        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Localizable.xcstrings")
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let strings = try XCTUnwrap(raw["strings"] as? [String: [String: Any]])

        func localized(_ key: String, lang: String) -> String {
            guard let entry = strings[key],
                  let locs = entry["localizations"] as? [String: [String: Any]],
                  let unit = locs[lang]?["stringUnit"] as? [String: String],
                  let val = unit["value"] else { return key }
            return val
        }

        XCTAssertEqual(localized("모든 스템 듣기", lang: "en"), "Hear all stems")

        let toggleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let recoveryFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let subtitleFont = NSFont.systemFont(ofSize: 12, weight: .regular)
        let popoverSubtitles = [
            "DeFormer 등을 설치해 이 Mac에서 나눠요",
            "WAV · 폴더 · Suno ZIP",
            "4스템에 기타 · 건반까지",
            "악기별 음표를 가져와요",
        ]

        for lang in ["ko", "en", "ja", "zh-Hans"] {
            let detailText = localized("정밀 보기", lang: lang)
            let detailW = ceil((detailText as NSString).size(withAttributes: [.font: toggleFont]).width)
            XCTAssertLessThanOrEqual(detailW, 71, "\(lang) 정밀 보기 overflow: \(detailW) > 71 (\(detailText))")

            for key in ["보컬 분리하기", "로컬 보컬로 바꾸기", "보컬 나누는 중…"] {
                let text = localized(key, lang: lang)
                let w = ceil((text as NSString).size(withAttributes: [.font: recoveryFont]).width)
                XCTAssertLessThanOrEqual(w, 178, "\(lang) \(key) overflow: \(w) > 178 (\(text))")
            }

            for key in popoverSubtitles {
                let text = localized(key, lang: lang)
                let w = ceil((text as NSString).size(withAttributes: [.font: subtitleFont]).width)
                XCTAssertLessThanOrEqual(w, 240, "\(lang) \(key) overflow: \(w) > 240 (\(text))")
            }
        }
    }

    func testStageControlBarNeverOverflows188ptAcrossDetailToggleStates() throws {
        let model = AppModel()
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }

        final class FrameBox { var frames: [String: CGRect] = [:] }
        let box = FrameBox()
        let host = NSHostingView(
            rootView: StageControlBar(model: model)
                .onPreferenceChange(StageButtonFramesKey.self) { box.frames = $0 }
        )
        host.sizingOptions = []
        win.contentView = host
        win.orderFront(nil)

        var recordedDetailXs: [CGFloat] = []
        for open in [false, true] {
            model.showDetailStage = open
            for width: CGFloat in [188, 600] {
                host.frame = NSRect(x: 0, y: 0, width: width, height: 32)
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                host.layoutSubtreeIfNeeded()
                XCTAssertLessThanOrEqual(
                    host.fittingSize.width,
                    188.5,
                    "StageControlBar overflowed 188pt (open=\(open), width=\(width), fitting=\(host.fittingSize.width))"
                )
                let detailFrame = try XCTUnwrap(
                    box.frames["detail"],
                    "Missing detail frame preference (open=\(open), width=\(width))"
                )
                let stemsFrame = try XCTUnwrap(
                    box.frames["stems"],
                    "Missing stems frame preference (open=\(open), width=\(width))"
                )
                XCTAssertEqual(detailFrame.width, 96, accuracy: 0.5)
                XCTAssertEqual(detailFrame.height, 30, accuracy: 0.5)
                XCTAssertEqual(stemsFrame.width, 86, accuracy: 0.5)
                XCTAssertEqual(stemsFrame.height, 30, accuracy: 0.5)
                XCTAssertEqual(stemsFrame.minX - detailFrame.maxX, 6, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(detailFrame.minX, -0.5, "Button shifted left (open=\(open), width=\(width))")
                recordedDetailXs.append(detailFrame.minX)
            }
        }
        let firstX = try XCTUnwrap(recordedDetailXs.first)
        for x in recordedDetailXs {
            XCTAssertEqual(x, firstX, accuracy: 0.5, "Button X shifted across detail toggle states: \(recordedDetailXs)")
        }
    }

    func testMarkerListSingleAndBulkDeleteConfirmationAndBatchUndo() throws {
        let d = try makeProject("marker-list-bulk-delete")
        try writeMarks(d, [
            markRow("m1", 0.1, 0.2),
            markRow("m2", 0.3, 0.4),
            markRow("m3", 0.5, 0.6),
            markRow("m4", 0.7, 0.8),
        ])
        let undo = UndoManager()
        let model = AppModel()
        model.undoManager = undo
        model.open(d)
        wait { model.marks.count == 4 }

        model.updateMark("m2") { $0.note = "팝 소리" }
        model.updateMark("m3") {
            $0.status = "resolved"
            $0.chosen_candidate_id = "original"
        }

        // Single marker confirmation flow from list: cancel leaves all intact, confirm removes once and undo restores.
        model.requestDeleteMarks(["m2"])
        XCTAssertEqual(model.marks.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(model.pendingDeleteMarksPrompt?.ids, ["m2"])
        XCTAssertEqual(model.pendingDeleteMarksPrompt?.singleNumber, 2)
        XCTAssertEqual(model.pendingDeleteMarksPrompt?.singleTitle, "팝 소리")
        XCTAssertTrue(model.anyModalOrAlertOpen)
        model.cancelPendingDeleteMarks()
        XCTAssertNil(model.pendingDeleteMarksPrompt)
        XCTAssertFalse(model.anyModalOrAlertOpen)
        XCTAssertEqual(model.marks.count, 4)

        model.requestDeleteMarks(["m2"])
        undo.beginUndoGrouping()
        model.confirmPendingDeleteMarks()
        undo.endUndoGrouping()
        XCTAssertEqual(model.marks.map(\.id), ["m1", "m3", "m4"])
        XCTAssertEqual(model.deletedMark?.number, 2)
        XCTAssertEqual(model.deletedMark?.isBatch, false)
        model.undoDelete()
        XCTAssertEqual(model.marks.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(model.mark("m2")?.note, "팝 소리")

        // Multi-select mode with Shift-range selection, toggle off, confirmation alert, single-step batch undo/redo.
        model.enterMarkSelectionMode()
        XCTAssertTrue(model.isSelectingMarks)
        model.toggleMarkForDeletion("m1")
        model.toggleMarkForDeletion("m3", extendRange: true)
        XCTAssertEqual(model.selectedMarkIDsForDeletion, ["m1", "m2", "m3"])
        model.toggleMarkForDeletion("m2")
        XCTAssertEqual(model.selectedMarkIDsForDeletion, ["m1", "m3"])

        model.requestDeleteMarks(model.selectedMarkIDsForDeletion)
        XCTAssertEqual(model.pendingDeleteMarksPrompt?.count, 2)
        XCTAssertNil(model.pendingDeleteMarksPrompt?.singleNumber)
        XCTAssertEqual(model.marks.count, 4)

        undo.beginUndoGrouping()
        model.confirmPendingDeleteMarks()
        undo.endUndoGrouping()
        XCTAssertFalse(model.isSelectingMarks)
        XCTAssertTrue(model.selectedMarkIDsForDeletion.isEmpty)
        XCTAssertEqual(model.marks.map(\.id), ["m2", "m4"])
        XCTAssertEqual(model.deletedMark?.isBatch, true)
        XCTAssertEqual(model.deletedMark?.count, 2)

        undo.undo()
        XCTAssertEqual(model.marks.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(model.mark("m3")?.status, "resolved")
        XCTAssertEqual(model.mark("m3")?.chosen_candidate_id, "original")
        undo.redo()
        XCTAssertEqual(model.marks.map(\.id), ["m2", "m4"])
        model.undoDelete()
        XCTAssertEqual(model.marks.map(\.id), ["m1", "m2", "m3", "m4"])

        // Esc exits marker selection mode when no mark or tool page is open.
        model.enterMarkSelectionMode()
        let timeline = TimelineContentView(model: model)
        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        timeline.keyDown(with: esc)
        XCTAssertFalse(model.isSelectingMarks)
    }

    func testAutoCheckupRunsQuietlyWhileManualCheckupShowsRunningHUD() throws {
        let d = try makeProject("auto-vs-manual-checkup")
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(0) }
        model.refreshEnvironmentStatus(force: true)
        defer { model.cancelProjectJobs() }

        if model.engineReady {
            model.autoCheckupIfNeeded(allowInTests: true)
            XCTAssertTrue(model.checkingUp)
            XCTAssertNil(model.checkupNotice)
            model.cancelProjectJobs()
            model.checkingUp = false
            model.checkupNotice = nil

            model.runCheckup()
            XCTAssertTrue(model.checkingUp)
            XCTAssertEqual(model.checkupNotice, .running)
        } else {
            model.checkupNotice = .running
        }

        // Waveform click dismisses even a running checkup HUD and still seeks.
        model.showDetailStage = true
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        let timeline = TimelineContentView(model: model)
        timeline.frame = NSRect(x: 0, y: 0, width: 800, height: 420)
        win.contentView = timeline
        win.orderFront(nil)
        let clickPt = NSPoint(x: 420, y: 20)
        let winPt = timeline.convert(clickPt, to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: winPt, modifierFlags: [], timestamp: 0,
            windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: winPt, modifierFlags: [], timestamp: 0.01,
            windowNumber: win.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0
        ))
        timeline.mouseDown(with: down)
        timeline.mouseUp(with: up)
        XCTAssertNil(model.checkupNotice)
        XCTAssertGreaterThan(model.cursor, 0)
    }

    func testMixDerivedPitchFindingKeepsAIRequestAndDirectEditWithoutLosingMetadata() throws {
        let d = try makeProject("mix-pitch-finding")
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(0) }

        let findingJSON = #"{"id":"pitch-1","check":"pitch","scope":"place","start":0.2,"end":0.5,"kind":"melody","title":"음정","detail":"원곡에서 추정","pitch":64,"pitch_part":"vocals","from_mix":true}"#
        let finding = try JSONDecoder().decode(Finding.self, from: Data(findingJSON.utf8))
        let id = try XCTUnwrap(model.acceptFinding(finding))
        let mark = try XCTUnwrap(model.mark(id))
        XCTAssertEqual(mark.kind, .melody)
        XCTAssertEqual(mark.pitch, 64)
        XCTAssertNil(mark.stem)
        XCTAssertEqual(MarkDetail.entryMode(model, mark), .outside(.melody))

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        final class SectionsBox { var sections: Set<MarkDetailSectionTag> = [] }
        let sectionsBox = SectionsBox()
        let host = NSHostingView(rootView: HostedMarkDetail(model: model, markID: id) { sectionsBox.sections = $0 }.frame(width: 344, height: 800))
        host.frame = NSRect(x: 0, y: 0, width: 344, height: 800)
        win.contentView = host
        win.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(sectionsBox.sections.contains(.askClaude), "Missing AskClaude in outside pitch marker: \(sectionsBox.sections)")
        XCTAssertTrue(sectionsBox.sections.contains(.directEditLink), "Missing directEditLink in outside pitch marker: \(sectionsBox.sections)")
        XCTAssertTrue(sectionsBox.sections.contains(.vocalRetake), "Missing vocalRetake in outside pitch marker: \(sectionsBox.sections)")

        // P2-4: late chainless AI fix arriving while .outside is open must keep the direct-edit link visible.
        try writeFixes(d, [("ai-pitch", 1, id)])
        model.poll()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(sectionsBox.sections.contains(.directEditLink), "Late AI fix hid directEditLink in outside pitch marker: \(sectionsBox.sections)")
        XCTAssertTrue(sectionsBox.sections.contains(.askClaude))

        let chainBefore = model.mark(id)?.chain
        model.openDirectEditSubpage(for: id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(sectionsBox.sections.contains(.cardsSection), "Missing CardsSection in direct-edit subpage: \(sectionsBox.sections)")
        XCTAssertTrue(model.isDirectEditSubpageOpen(for: try XCTUnwrap(model.mark(id))))
        XCTAssertEqual(model.mark(id)?.kind, .melody)
        XCTAssertEqual(model.mark(id)?.pitch, 64)
        XCTAssertNil(model.mark(id)?.stem)
        XCTAssertEqual(model.mark(id)?.chain, chainBefore)
    }

    func testCancellingRequestOnReopenedMarkerRestoresReadyActions() throws {
        let d = try makeProject("cancel-reopened-request")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        let model = AppModel()
        model.open(d)
        wait { model.marks.count == 1 }

        model.request("m1")
        model.closeMark()
        model.selectMark("m1")
        let requestedMark = try XCTUnwrap(model.mark("m1"))
        XCTAssertEqual(MarkDetail.entryMode(model, requestedMark), .working)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        final class SectionsBox { var sections: Set<MarkDetailSectionTag> = [] }
        let sectionsBox = SectionsBox()
        let host = NSHostingView(rootView: HostedMarkDetail(model: model, markID: "m1") { sectionsBox.sections = $0 }.frame(width: 344, height: 800))
        host.frame = NSRect(x: 0, y: 0, width: 344, height: 800)
        win.contentView = host
        win.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        model.cancelRequest("m1")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        let cancelled = try XCTUnwrap(model.mark("m1"))
        XCTAssertNil(cancelled.requested)
        XCTAssertEqual(MarkDetail.entryMode(model, cancelled), .ask)
        XCTAssertTrue(sectionsBox.sections.contains(.askClaude), "Missing AskClaude after cancel: \(sectionsBox.sections)")
        XCTAssertTrue(sectionsBox.sections.contains(.directEditLink), "Missing directEditLink after cancel: \(sectionsBox.sections)")
    }

    func testUnlinkedAskClaudeAllowsCopyWithoutSettingRequested() throws {
        let d = try makeProject("unlinked-copy")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        let model = AppModel()
        model.open(d)
        model.mcpStatus = .notConnected
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        model.requestPasteboard = pb
        let mark = try XCTUnwrap(model.mark("m1"))
        XCTAssertNil(mark.requested)

        final class ButtonFrameBox { var frames: [AskClaudeButtonTag: CGRect] = [:] }
        let frameBox = ButtonFrameBox()
        var nextEventNumber = 1

        func clickCopy(width: CGFloat, verticalFallback: Bool) throws {
            pb.clearContents()
            frameBox.frames = [:]
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: 320),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            defer { win.orderOut(nil) }

            let host = NSHostingView(
                rootView: AskClaude(
                    model: model,
                    mark: mark,
                    hasFixes: false,
                    resolved: false,
                    note: .constant(mark.note)
                )
                .frame(width: width, height: 320, alignment: .topLeading)
                .onPreferenceChange(AskClaudeButtonFramesKey.self) { frameBox.frames = $0 }
            )
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: width, height: 320)
            win.contentView = host
            win.setContentSize(NSSize(width: width, height: 320))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 320)
            win.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()

            XCTAssertEqual(host.bounds.width, width, accuracy: 0.5)
            let guide = try XCTUnwrap(frameBox.frames[.setupGuide], "Missing setupGuide frame at width \(width)")
            let copy = try XCTUnwrap(frameBox.frames[.copyRequest], "Missing copyRequest frame at width \(width)")
            XCTAssertTrue(host.bounds.contains(CGPoint(x: copy.midX, y: copy.midY)), "Copy button outside host bounds at width \(width): copy=\(copy) bounds=\(host.bounds)")
            if verticalFallback {
                XCTAssertGreaterThan(copy.minY, guide.maxY, "Expected vertical fallback at width \(width): guide=\(guide) copy=\(copy)")
            } else {
                XCTAssertLessThan(abs(copy.midY - guide.midY), 4, "Expected horizontal row at width \(width): guide=\(guide) copy=\(copy)")
            }

            let pt = NSPoint(x: copy.midX, y: host.isFlipped ? copy.midY : host.bounds.height - copy.midY)
            let winPt = host.convert(pt, to: nil)
            let t0 = ProcessInfo.processInfo.systemUptime
            let eDown = nextEventNumber; nextEventNumber += 1
            let eUp = nextEventNumber; nextEventNumber += 1
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: winPt, modifierFlags: [], timestamp: t0,
                windowNumber: win.windowNumber, context: nil, eventNumber: eDown, clickCount: 1, pressure: 1
            ))
            let up = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: winPt, modifierFlags: [], timestamp: t0 + 0.02,
                windowNumber: win.windowNumber, context: nil, eventNumber: eUp, clickCount: 1, pressure: 0
            ))
            win.sendEvent(down)
            win.sendEvent(up)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            XCTAssertNil(model.mark("m1")?.requested)
            let pasted = pb.string(forType: .string) ?? ""
            XCTAssertTrue(pasted.contains("m1"), "Copy button did not write request text at width \(width): \(pasted)")
        }

        try clickCopy(width: 344, verticalFallback: false)
        try clickCopy(width: 220, verticalFallback: true)
        try clickCopy(width: 180, verticalFallback: true)
    }

    func testBatchRestoreRedoSkipsExternallyUpdatedMarkerAfterMerge() throws {
        let d = try makeProject("batch-redo-merge")
        try writeMarks(d, [
            markRow("mA", 0.1, 0.2),
            markRow("mB", 0.3, 0.4),
            markRow("mC", 0.5, 0.6),
        ])
        let undo = UndoManager()
        let model = AppModel()
        model.undoManager = undo
        model.open(d)
        wait { model.marks.count == 3 }

        // Batch-delete mA and mC before the 0.25s save debounce fires.
        undo.beginUndoGrouping()
        model.deleteMarks(["mA", "mC"])
        undo.endUndoGrouping()
        XCTAssertEqual(model.marks.map(\.id), ["mB"])

        // External edit modifies mA on disk while leaving mB and mC untouched.
        try writeMarks(d, [
            #"{"id":"mA","start":0.1,"end":0.2,"kind":"noise","note":"외부 편집","amount":"normal","keep":["melody","timing"],"status":"resolved","chosen_candidate_id":"original","created":"2026-11-22T10:00:00.000+09:00","updated":"2026-11-22T10:00:01.000+09:00"}"#,
            markRow("mB", 0.3, 0.4),
            markRow("mC", 0.5, 0.6),
        ])
        model.reloadMarks()
        XCTAssertEqual(model.marks.map(\.id), ["mA", "mB"])
        XCTAssertEqual(model.mark("mA")?.note, "외부 편집")
        XCTAssertEqual(model.mark("mA")?.status, "resolved")

        // Undo inserts only mC; Redo must delete only mC and preserve externally updated mA.
        undo.undo()
        XCTAssertEqual(model.marks.map(\.id), ["mA", "mB", "mC"])
        XCTAssertEqual(model.mark("mA")?.note, "외부 편집")
        undo.redo()
        XCTAssertEqual(model.marks.map(\.id), ["mA", "mB"])
        XCTAssertEqual(model.mark("mA")?.note, "외부 편집")
        XCTAssertEqual(model.mark("mA")?.status, "resolved")

        model.flush()
        let reopened = AppModel()
        reopened.open(d)
        wait { reopened.marks.count == 2 }
        XCTAssertEqual(reopened.marks.map(\.id), ["mA", "mB"])
        XCTAssertEqual(reopened.mark("mA")?.note, "외부 편집")
        XCTAssertEqual(reopened.mark("mA")?.status, "resolved")
    }

    func testDeletedMarkerLateRenderDoesNotClearActiveRenderOrAllowPrematureMaster() throws {
        let d = try makeProject("late-render-slot")
        try writeMarks(d, [markRow("mA", 0.1, 0.2), markRow("mB", 0.3, 0.4)])
        let model = AppModel()
        model.open(d)
        wait { model.marks.count == 2 }

        let jobA = UUID()
        model.renderingMarkID = "mA"
        model.renderingJobID = jobA
        model.deleteMark("mA")

        let jobB = UUID()
        model.renderingMarkID = "mB"
        model.renderingJobID = jobB
        XCTAssertFalse(model.buildMaster())

        model.renderFinished("mA", jobID: jobA, generation: 0, ok: false, text: "boom")
        model.renderFinished("mA", ok: false, text: "late-nil-job")
        XCTAssertTrue(model.isRenderPending(for: "mB"))
        XCTAssertEqual(model.renderingMarkID, "mB")
        XCTAssertEqual(model.renderingJobID, jobB)
        XCTAssertNil(model.renderFailed["mA"])
        XCTAssertNil(model.activeError)

        // Undo mA and re-edit with out-of-order callbacks: older jobA1 must not clear newer jobA2.
        model.undoDelete()
        model.renderingMarkID = "mA"
        let jobA1 = UUID()
        let jobA2 = UUID()
        model.renderingJobID = jobA2
        model.renderFinished("mA", jobID: jobA1, generation: model.renderGeneration["mA"] ?? 0, ok: false, text: "stale")
        XCTAssertEqual(model.renderingMarkID, "mA")
        XCTAssertEqual(model.renderingJobID, jobA2)
        XCTAssertNil(model.renderFailed["mA"])
    }

    func testDeleteMarksPromptInvalidatesOnPartialListRefreshOrRenumber() throws {
        let d = try makeProject("prompt-invalidate")
        try writeMarks(d, [markRow("m1", 0.1, 0.2), markRow("m2", 0.3, 0.4), markRow("m3", 0.5, 0.6)])
        let model = AppModel()
        model.open(d)
        wait { model.marks.count == 3 }

        model.enterMarkSelectionMode()
        model.toggleSelectAllMarksForDeletion()
        model.requestDeleteMarks(model.selectedMarkIDsForDeletion)
        XCTAssertEqual(model.pendingDeleteMarksPrompt?.count, 3)

        model.marks = model.marks.filter { $0.id == "m2" }
        XCTAssertNil(model.pendingDeleteMarksPrompt)
        XCTAssertEqual(model.selectedMarkIDsForDeletion, ["m2"])

        model.requestDeleteMarks(["m2"])
        XCTAssertEqual(model.pendingDeleteMarksPrompt?.singleNumber, 1)
        let early = Mark(id: "m0", start: 0.05, end: 0.08, kind: .noise, note: "", amount: .normal,
                         keep: ["melody", "timing"], anchor: nil, status: "open", chosen_candidate_id: nil,
                         created: "", updated: "")
        model.marks.insert(early, at: 0)
        XCTAssertNil(model.pendingDeleteMarksPrompt)
    }

    func testButtonFocusForwardsDeleteOnlyDuringActiveMarkerListSelection() throws {
        let d = try makeProject("btn-focus-delete")
        try writeMarks(d, [markRow("m1", 0.1, 0.2), markRow("m2", 0.3, 0.4)])
        let model = AppModel()
        model.open(d)
        wait { model.marks.count == 2 }

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                           backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let button = NSButton(title: "편집", target: nil, action: nil)
        let field = NSTextField(string: "메모")
        let timeline = TimelineContentView(model: model)
        root.addSubview(button)
        root.addSubview(field)
        root.addSubview(timeline)
        win.contentView = root
        win.orderFront(nil)
        defer { win.orderOut(nil) }

        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: win.windowNumber, context: nil, characters: "\u{7f}",
                             charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: code)!
        }

        XCTAssertTrue(win.makeFirstResponder(button))
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(51), model: model))
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(117), model: model))

        model.enterMarkSelectionMode()
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(51), model: model))

        model.toggleMarkForDeletion("m1")
        for flags: NSEvent.ModifierFlags in [.command, .option, .control] {
            XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(51, flags), model: model))
        }
        XCTAssertTrue(win.makeFirstResponder(field))
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(51), model: model))

        XCTAssertTrue(win.makeFirstResponder(button))
        let target = try XCTUnwrap(AppDelegate.timelineKeyTarget(for: key(51), model: model))
        XCTAssertTrue(target === timeline)
        XCTAssertTrue(AppDelegate.timelineKeyTarget(for: key(117), model: model) === timeline)
        target.keyDown(with: key(51))
        XCTAssertEqual(model.pendingDeleteMarksPrompt?.ids, ["m1"])
        XCTAssertNil(AppDelegate.timelineKeyTarget(for: key(51), model: model))

        model.cancelPendingDeleteMarks()
        model.exitMarkSelectionMode()
        model.selectMark("m1")
        XCTAssertTrue(model.markFocused)
        timeline.keyDown(with: key(51))
        XCTAssertEqual(model.marks.map(\.id), ["m2"])
    }

    func testUndoDeleteRestoresPendingRenderIntentAndSkipsAlreadyFreshFix() throws {
        let d = try makeProject("undo-pending-render")
        try writeMarks(d, [
            markRow("m1", 0.1, 0.2),
            markRow("m2", 0.3, 0.4),
            markRow("m3", 0.5, 0.6),
            markRow("m4", 0.7, 0.8),
        ])
        try writeFixes(d, [("cards-m4", 1, "m4")])
        let undo = UndoManager()
        let model = AppModel()
        model.undoManager = undo
        model.open(d)
        wait { model.marks.count == 4 && model.candidates.count == 1 }
        defer {
            model.renderWork.values.forEach { $0.cancel() }
            model.renderWork = [:]
        }

        for id in ["m1", "m2", "m3", "m4"] {
            model.setCard(id, .denoise, on: true)
            model.renderWork.removeValue(forKey: id)?.cancel()
        }
        // Make m4's candidate match m4's exact current card settings (so needsCardRender("m4") == false).
        let m4 = try XCTUnwrap(model.mark("m4"))
        let c4 = try XCTUnwrap(model.candidates.first { $0.id == "cards-m4" })
        let rm = RenderedMark(
            start: m4.start,
            end: m4.end,
            fmin: m4.fmin,
            fmax: m4.fmax,
            stem: m4.stem,
            harmonics: m4.harmonics,
            chain: m4.chain ?? []
        )
        var freshCand = c4
        freshCand.region = [m4.start, m4.end]
        freshCand.rendered_mark = rm
        model.candidates = [freshCand]
        XCTAssertFalse(model.needsCardRender(m4))

        model.renderAgain = ["m1"]
        model.renderAfterStop = ["m2"]
        model.renderWork["m3"] = DispatchWorkItem {}

        undo.beginUndoGrouping()
        model.deleteMarks(["m1", "m2", "m3", "m4"])
        undo.endUndoGrouping()
        undo.undo()

        XCTAssertEqual(
            ["m1", "m2", "m3", "m4"].map { model.isRenderPending(for: $0) },
            [true, true, true, false]
        )

        // When marks.json is unreadable, undo queues pending markers in renderAfterStop instead of starting render.
        model.renderWork.values.forEach { $0.cancel() }
        model.renderWork = [:]
        model.renderAgain = ["m1"]
        model.renderAfterStop = ["m2"]
        model.renderWork["m3"] = DispatchWorkItem {}
        undo.beginUndoGrouping()
        model.deleteMarks(["m1", "m2", "m3", "m4"])
        undo.endUndoGrouping()
        model.marksUnreadable = true
        undo.undo()
        XCTAssertEqual(model.renderAfterStop, ["m1", "m2", "m3"])
    }

    func testDirectDeselectionClearsDirectEditSubpageBeforeEscape() throws {
        let d = try makeProject("direct-deselect-esc")
        try writeMarks(d, [markRow("m1", 0.2, 0.5)])
        let model = AppModel()
        model.open(d)
        model.selectMark("m1")
        model.openDirectEditSubpage(for: "m1")
        XCTAssertEqual(model.markDirectSubpageID, "m1")

        model.selectedMarkID = nil
        XCTAssertNil(model.markDirectSubpageID)

        model.selection = 0.2...0.5
        let timeline = TimelineContentView(model: model)
        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        timeline.keyDown(with: esc)
        XCTAssertNil(model.selection)
    }

    func testOpenBeatResetsTransientSongFlags() throws {
        let d = try makeProject("song-to-beat-reset")
        let beatDir = try makeProject("beat-target")
        try #"{"kind":"beat","title":"Beat"}"#.write(to: beatDir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        let model = AppModel()
        model.open(d)
        model.markDirectSubpageID = "m1"
        model.checkupNotice = .running
        model.checkingUp = true
        model.localSplitMode = "vocals"
        model.localModelSplitRunning = true
        model.isSelectingMarks = true
        model.selectedMarkIDsForDeletion = ["m1"]

        XCTAssertTrue(model.openBeat(beatDir, title: "Beat", force: true, betaNotice: false))
        XCTAssertNil(model.markDirectSubpageID)
        XCTAssertNil(model.checkupNotice)
        XCTAssertFalse(model.checkingUp)
        XCTAssertNil(model.localSplitMode)
        XCTAssertFalse(model.localModelSplitRunning)
        XCTAssertFalse(model.isSelectingMarks)
        XCTAssertTrue(model.selectedMarkIDsForDeletion.isEmpty)
    }

    func testMarksHeadingEditButtonAffordanceSpacingAndClickFlow() throws {
        let d = try makeProject("marks-heading-edit")
        let rows = (1...12).map { i in
            let start = Double(i) * 0.05
            return markRow("m\(i)", start, start + 0.03)
        }
        try writeMarks(d, rows)
        try writeFixes(d, [("fix-1", 1, "m1"), ("fix-2", 2, "m2")])
        let model = AppModel()
        model.open(d)
        wait { model.marks.count == 12 && model.markCounts.toChoose >= 2 }

        final class FrameBox { var frames: [MarksHeadingControlTag: CGRect] = [:] }
        let frameBox = FrameBox()
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 344, height: 44),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }

        let host = NSHostingView(
            rootView: MarksHeading(model: model)
                .frame(width: 344, height: 44, alignment: .topLeading)
                .onPreferenceChange(MarksHeadingFramesKey.self) { frameBox.frames = $0 }
        )
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 344, height: 44)
        win.contentView = host
        win.setContentSize(NSSize(width: 344, height: 44))
        host.frame = NSRect(x: 0, y: 0, width: 344, height: 44)
        win.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()

        var nextEventNumber = 1
        func click(_ rect: CGRect) throws {
            let pt = NSPoint(x: rect.midX, y: host.isFlipped ? rect.midY : host.bounds.height - rect.midY)
            let winPt = host.convert(pt, to: nil)
            let t0 = ProcessInfo.processInfo.systemUptime
            let eDown = nextEventNumber; nextEventNumber += 1
            let eUp = nextEventNumber; nextEventNumber += 1
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: winPt, modifierFlags: [], timestamp: t0,
                windowNumber: win.windowNumber, context: nil, eventNumber: eDown, clickCount: 1, pressure: 1
            ))
            let up = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: winPt, modifierFlags: [], timestamp: t0 + 0.02,
                windowNumber: win.windowNumber, context: nil, eventNumber: eUp, clickCount: 1, pressure: 0
            ))
            win.sendEvent(down)
            win.sendEvent(up)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
        }

        let title = try XCTUnwrap(frameBox.frames[.title], "Missing title frame: \(frameBox.frames)")
        let toChoose = try XCTUnwrap(frameBox.frames[.toChoose], "Missing toChoose frame: \(frameBox.frames)")
        let edit = try XCTUnwrap(frameBox.frames[.editMode], "Missing editMode frame: \(frameBox.frames)")
        let addMark = try XCTUnwrap(frameBox.frames[.addMark], "Missing addMark frame: \(frameBox.frames)")
        XCTAssertGreaterThanOrEqual(edit.height, 24, "Edit button should have pill height: \(edit)")
        XCTAssertGreaterThanOrEqual(edit.width, 40, "Edit button should have pill width: \(edit)")
        XCTAssertEqual(edit.height, addMark.height, accuracy: 1.0, "Edit height \(edit) should match Add height \(addMark)")
        XCTAssertGreaterThanOrEqual(addMark.minX - edit.maxX, 9.5, "Expected >=10pt gap between Edit and Add: edit=\(edit) add=\(addMark)")
        XCTAssertGreaterThanOrEqual(edit.minX - toChoose.maxX, 11.5, "Expected >=12pt separation from toChoose: toChoose=\(toChoose) edit=\(edit)")
        for (name, rect) in [("title", title), ("toChoose", toChoose), ("edit", edit), ("addMark", addMark)] {
            XCTAssertGreaterThanOrEqual(rect.minX, 0, "\(name) clipped on left: \(rect)")
            XCTAssertLessThanOrEqual(rect.maxX, 344.5, "\(name) overflowed 344pt: \(rect)")
        }

        frameBox.frames = [:]
        try click(edit)
        XCTAssertTrue(model.isSelectingMarks)

        let selectAll = try XCTUnwrap(frameBox.frames[.selectAll], "Missing selectAll frame: \(frameBox.frames)")
        let deleteSelected = try XCTUnwrap(frameBox.frames[.deleteSelected], "Missing deleteSelected frame: \(frameBox.frames)")
        let doneEditing = try XCTUnwrap(frameBox.frames[.doneEditing], "Missing doneEditing frame: \(frameBox.frames)")
        for (name, rect) in [("selectAll", selectAll), ("deleteSelected", deleteSelected), ("doneEditing", doneEditing)] {
            XCTAssertGreaterThanOrEqual(rect.height, 24, "\(name) should have pill height: \(rect)")
            XCTAssertLessThanOrEqual(rect.maxX, 344.5, "\(name) overflowed 344pt: \(rect)")
        }
        XCTAssertGreaterThanOrEqual(doneEditing.minX - deleteSelected.maxX, 9.5, "Expected >=10pt gap between Delete and Done: del=\(deleteSelected) done=\(doneEditing)")

        try click(doneEditing)
        XCTAssertFalse(model.isSelectingMarks)
    }

    func testReleaseNotesLaunchEvaluationCoversFreshInstallUpgradeAndRepeatLaunch() {
        let suiteName = "aftertake-release-notes-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(ReleaseNotesCatalog.compareVersions("0.10.0", "0.2.0"), .orderedDescending)
        XCTAssertEqual(ReleaseNotesCatalog.compareVersions("v0.2.0", "0.2.0"), .orderedSame)
        XCTAssertEqual(ReleaseNotesCatalog.compareVersions("0.1.0", "0.1.1"), .orderedAscending)

        // Fresh install records silently without interrupting onboarding.
        XCTAssertEqual(
            ReleaseNotesCatalog.evaluateLaunch(
                currentVersion: "0.2.0",
                lastSeenVersion: nil,
                hasExistingUserHistory: false,
                isShowingFirstLaunchLanguage: true,
                isDebugRun: false,
                isRunningTests: false,
                isScriptedRun: false
            ),
            .recordSilently("0.2.0")
        )

        // Test / debug / scripted runs never pop release notes.
        XCTAssertEqual(
            ReleaseNotesCatalog.evaluateLaunch(
                currentVersion: "0.2.0",
                lastSeenVersion: "0.1.0",
                hasExistingUserHistory: true,
                isShowingFirstLaunchLanguage: false,
                isDebugRun: false,
                isRunningTests: true,
                isScriptedRun: false
            ),
            .none
        )

        // Existing v0.1.0 user launching v0.2.0 gets the popup once, then never again for v0.2.0.
        let model = AppModel()
        let first = model.evaluateLaunchReleaseNotes(
            infoDictionary: ["CFBundleShortVersionString": "0.2.0"],
            defaults: defaults,
            hasExistingUserHistory: true,
            isShowingFirstLaunchLanguage: false,
            isDebugRun: false,
            isRunningTests: false,
            isScriptedRun: false
        )
        XCTAssertEqual(first, .presentAndRecord("0.2.0"))
        XCTAssertTrue(model.showReleaseNotesSheet)
        XCTAssertTrue(model.releaseNotesOpenedFromUpdate)
        XCTAssertTrue(model.anyModalOrAlertOpen)
        XCTAssertEqual(defaults.string(forKey: ReleaseNotesCatalog.lastSeenDefaultsKey), "0.2.0")

        model.showReleaseNotesSheet = false
        let repeatLaunch = model.evaluateLaunchReleaseNotes(
            infoDictionary: ["CFBundleShortVersionString": "0.2.0"],
            defaults: defaults,
            hasExistingUserHistory: true,
            isShowingFirstLaunchLanguage: false,
            isDebugRun: false,
            isRunningTests: false,
            isScriptedRun: false
        )
        XCTAssertEqual(repeatLaunch, .none)
        XCTAssertFalse(model.showReleaseNotesSheet)

        // Manual open uses non-update header mode.
        model.presentReleaseNotes()
        XCTAssertTrue(model.showReleaseNotesSheet)
        XCTAssertFalse(model.releaseNotesOpenedFromUpdate)
    }

    func testReleaseNotesCatalogCoversVersionOrderAndV020Highlights() {
        XCTAssertEqual(ReleaseNotesCatalog.latestNotesVersion, "0.2.2")
        XCTAssertTrue(ReleaseNotesCatalog.hasNotes(for: "0.2.2"))
        XCTAssertTrue(ReleaseNotesCatalog.hasNotes(for: "0.2.1"))
        XCTAssertTrue(ReleaseNotesCatalog.hasNotes(for: "0.2.0"))
        XCTAssertTrue(ReleaseNotesCatalog.hasNotes(for: "v0.1.0"))
        XCTAssertFalse(ReleaseNotesCatalog.hasNotes(for: "9.9.9"))

        let all = ReleaseNotesCatalog.catalogEntries()
        var seenIDs = Set<String>()
        for entry in all {
            XCTAssertFalse(entry.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            for item in entry.items {
                XCTAssertFalse(item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                XCTAssertTrue(seenIDs.insert(item.id).inserted, "duplicate id \(item.id)")
                XCTAssertFalse(item.symbol.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                XCTAssertFalse(item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                XCTAssertFalse(item.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }

        let v022 = ReleaseNotesCatalog.entries(currentVersion: "0.2.2")
        XCTAssertEqual(v022.primary.version, "0.2.2")
        XCTAssertEqual(
            v022.primary.items.map(\.id),
            ["v022-workbench-v3", "v022-six-axis-resize", "v022-onboarding-coachmarks", "v022-stem-fission"]
        )
        XCTAssertEqual(v022.previous.map(\.version), ["0.2.1", "0.2.0", "0.1.0"])

        let v021 = ReleaseNotesCatalog.entries(currentVersion: "0.2.1")
        XCTAssertEqual(v021.primary.version, "0.2.1")
        XCTAssertEqual(
            v021.primary.items.map(\.id),
            ["v021-loudness-peaks", "v021-codec-summary", "v021-lyrics-archive", "v021-stability"]
        )
        XCTAssertEqual(v021.previous.map(\.version), ["0.2.0", "0.1.0"])

        let v020 = ReleaseNotesCatalog.entries(currentVersion: "0.2.0")
        XCTAssertEqual(v020.primary.version, "0.2.0")
        XCTAssertEqual(
            v020.primary.items.map(\.id),
            ["right-panel", "bulk-and-band", "checkup-stems", "stems-hud-eta", "deformer-mps-runner", "consent-save-stage"]
        )
        XCTAssertFalse(v020.primary.items.first(where: { $0.id == "stems-hud-eta" })?.detail.contains("상단") ?? true)
        XCTAssertEqual(v020.previous.map(\.version), ["0.1.0"])

        let devFallback = ReleaseNotesCatalog.entries(currentVersion: "0.1.0")
        XCTAssertEqual(devFallback.primary.version, "0.2.2")

        // Never stamp an unauthored future bundle version onto 0.2.2's notes.
        let futureFallback = ReleaseNotesCatalog.entries(currentVersion: "9.9.9")
        XCTAssertEqual(futureFallback.primary.version, "0.2.2")

        // Viewing an older version must list only entries after it, never future updates.
        let futureEntry = ReleaseNoteEntry(version: "0.3.0", summary: "future", items: [])
        let sliced = ReleaseNotesCatalog.entries(currentVersion: "0.2.0", catalog: [futureEntry] + all)
        XCTAssertEqual(sliced.primary.version, "0.2.0")
        XCTAssertEqual(sliced.previous.map(\.version), ["0.1.0"])
    }

    func testStemSeparationConsentSheetSpecsAndHostedRendering() {
        let model = AppModel()
        XCTAssertNil(StemConsentSpec.spec(for: .restoreBackup, fourStemModel: "subroformer"))

        let vocals = StemConsentSpec.spec(for: .localVocals, fourStemModel: "subroformer")
        XCTAssertEqual(vocals?.engineMode, "vocals")
        XCTAssertFalse(vocals?.isResearchOnly ?? true)
        XCTAssertEqual(vocals?.sizeLabel, "~435 MB")

        for (fourID, expectedModel, expectedResearch) in [
            ("subroformer", "SubRoformer 48k", false),
            ("scnet", "SCNet Base", false),
            ("hybrid", "Kim + SCNet-large", false),
            ("htdemucs", "HTDemucs", true),
        ] {
            let spec = StemConsentSpec.spec(for: .localFourStems, fourStemModel: fourID)
            XCTAssertEqual(spec?.modelName, expectedModel)
            XCTAssertEqual(spec?.isResearchOnly, expectedResearch)
            XCTAssertEqual(spec?.engineMode, "4stems")
        }

        let six = StemConsentSpec.spec(for: .localSixStems, fourStemModel: "subroformer")
        XCTAssertTrue(six?.isResearchOnly ?? false)
        XCTAssertEqual(six?.engineMode, "6stems")
        XCTAssertEqual(ContentView.sixStemNoticeText, StemConsentSpec.sixStemDetailNotice)

        let consentHost = NSHostingView(
            rootView: StemSeparationConsentSheet(
                model: model,
                action: .localFourStems,
                onConfirm: {},
                onOpenNotices: {},
                onCancel: {}
            )
        )
        consentHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(consentHost.fittingSize.width, 400)

        let notesHost = NSHostingView(rootView: ReleaseNotesSheet(model: model, openedFromUpdate: true))
        notesHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(notesHost.fittingSize.width, 400)
    }

    func testCustomStemRunnersPresentationAndHostedRendering() {
        let deformerM = ManagedStemRunnerStatus(
            id: "deformer-m",
            name: "DeFormer-M 12스템 (비상업·연구용)",
            stems_label: "12스템 → 최대 10레인 · 고품질",
            code_license: "CC-BY-NC-4.0",
            weights_license: "CC-BY-NC-4.0",
            license_tier: "author_restricted",
            non_commercial_only: true,
            approx_size_mb: 1350,
            venv_group: "deformer",
            entrypoint: "deformer-separate",
            terms_url: "https://huggingface.co/facebook/DeFormer",
            source_url: "https://github.com/facebookresearch/DeFormer",
            summary: "summary",
            installed: false,
            registered: false
        )
        let p = CustomStemRunnersSheet.presentation(for: deformerM)
        XCTAssertEqual(p.title, "DeFormer-M")
        XCTAssertTrue(p.isRestricted)
        XCTAssertNotNil(p.footnote)

        let model = AppModel()
        model.managedStemRunners = [deformerM]
        let runnersHost = NSHostingView(rootView: CustomStemRunnersSheet(model: model))
        runnersHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(runnersHost.fittingSize.width, 500)

        let installHost = NSHostingView(
            rootView: ManagedRunnerInstallConsentSheet(
                runner: deformerM,
                confirmTitle: "비상업 조건 동의하고 설치",
                onConfirm: {},
                onOpenTerms: {},
                onCancel: {}
            )
        )
        installHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(installHost.fittingSize.width, 400)

        let saveHost = NSHostingView(rootView: SaveSongSheet(model: model))
        saveHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(saveHost.fittingSize.width, 400)
    }

    func testCustomStemRunnersFooterButtonsHaveUniformHeightAndAlignment() throws {
        let exe = "/tmp/fake-deformer-separate"
        let installedM = ManagedStemRunnerStatus(
            id: "deformer-m",
            name: "DeFormer-M 12스템 (비상업·연구용)",
            stems_label: "12스템 → 최대 10레인 · 고품질",
            code_license: "CC-BY-NC-4.0",
            weights_license: "CC-BY-NC-4.0",
            license_tier: "author_restricted",
            non_commercial_only: true,
            approx_size_mb: 1350,
            venv_group: "deformer",
            entrypoint: "deformer-separate",
            terms_url: "https://huggingface.co/facebook/DeFormer",
            source_url: "https://github.com/facebookresearch/DeFormer",
            summary: "summary",
            installed: true,
            registered: true,
            executable: exe,
            installed_bytes: 1_167 * 1024 * 1024,
            registered_id: "deformer-m"
        )
        let partialS = ManagedStemRunnerStatus(
            id: "deformer-s",
            name: "DeFormer-S 12스템 (비상업·경량)",
            stems_label: "12스템 → 최대 10레인 · 경량",
            code_license: "CC-BY-NC-4.0",
            weights_license: "CC-BY-NC-4.0",
            license_tier: "author_restricted",
            non_commercial_only: true,
            approx_size_mb: 900,
            venv_group: "deformer",
            entrypoint: "deformer-separate",
            terms_url: "https://huggingface.co/facebook/DeFormer",
            source_url: "https://github.com/facebookresearch/DeFormer",
            summary: "summary",
            installed: false,
            registered: false,
            partial: true
        )
        let model = AppModel()
        model.managedStemRunners = [installedM, partialS]
        model.customStemRunners = [
            CustomStemRunner(
                id: "deformer-m",
                name: "DeFormer-M",
                executable: exe,
                args: ["-o", "{output_dir}", "{input}"],
                sample_locked: "off",
                terms_url: "https://huggingface.co/facebook/DeFormer",
                commercial_cleared: false
            ),
        ]

        var captured: [String: CGRect] = [:]
        let view = CustomStemRunnersSheet(model: model)
            .onPreferenceChange(RunnerCardButtonFramesKey.self) { frames in
                captured.merge(frames, uniquingKeysWith: { _, new in new })
            }
        let host = NSHostingView(rootView: view)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        win.contentView = host
        win.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        // `onAppear` resets runners from disk; re-seed after initial appear if needed.
        model.managedStemRunners = [installedM, partialS]
        model.customStemRunners = [
            CustomStemRunner(
                id: "deformer-m",
                name: "DeFormer-M",
                executable: exe,
                args: ["-o", "{output_dir}", "{input}"],
                sample_locked: "off",
                terms_url: "https://huggingface.co/facebook/DeFormer",
                commercial_cleared: false
            ),
        ]
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()

        let installedKeys = ["deformer-m.remove", "deformer-m.edit", "deformer-m.run"]
        let partialKeys = ["deformer-s.cleanPartial", "deformer-s.reinstall"]
        let installedFrames = try installedKeys.map { key in
            try XCTUnwrap(captured[key], "Missing frame for \(key)")
        }
        let partialFrames = try partialKeys.map { key in
            try XCTUnwrap(captured[key], "Missing frame for \(key)")
        }
        for (key, frame) in zip(installedKeys + partialKeys, installedFrames + partialFrames) {
            XCTAssertEqual(frame.height, 30.0, accuracy: 1.0, "\(key) height should be ~30pt")
        }
        let mMidY = installedFrames[0].midY
        for f in installedFrames.dropFirst() {
            XCTAssertEqual(f.midY, mMidY, accuracy: 0.5, "Installed footer buttons should align on midY")
        }
        let sMidY = partialFrames[0].midY
        for f in partialFrames.dropFirst() {
            XCTAssertEqual(f.midY, sMidY, accuracy: 0.5, "Partial footer buttons should align on midY")
        }
    }

    func testSpectrogramBoxSelectionShowsFloatingBandBarAndCreatesBandMarker() throws {
        let d = try makeProject("spectro-band-bar")
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(0) }
        model.showDetailStage = true
        model.showSpectrum = true

        let container = TimelineContainer(model: model)
        container.frame = NSRect(x: 0, y: 0, width: 860, height: 560)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 560),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        win.contentView = container
        win.orderFront(nil)
        container.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        container.layoutSubtreeIfNeeded()

        let L = container.content.layout
        let lane = try XCTUnwrap(L.spectroLanes.first, "Expected visible spectrogram lane")
        let startPt = NSPoint(x: max(container.content.detailGutter + 40, lane.minX + 40), y: lane.minY + lane.height * 0.25)
        let endPt = NSPoint(x: min(lane.maxX - 40, startPt.x + 140), y: lane.minY + lane.height * 0.72)

        func mouse(_ type: NSEvent.EventType, _ pt: NSPoint, _ num: Int) throws -> NSEvent {
            let winPt = container.content.convert(pt, to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: winPt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: win.windowNumber, context: nil, eventNumber: num, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
            ))
        }

        container.content.mouseDown(with: try mouse(.leftMouseDown, startPt, 1))
        container.content.mouseDragged(with: try mouse(.leftMouseDragged, endPt, 2))
        XCTAssertTrue(container.content.isDraggingSpectrogramBox)
        XCTAssertTrue(container.bandBar.isHidden, "Floating bar should stay hidden while dragging")

        container.content.mouseUp(with: try mouse(.leftMouseUp, endPt, 3))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        container.layoutSubtreeIfNeeded()

        XCTAssertFalse(container.content.isDraggingSpectrogramBox)
        XCTAssertNotNil(model.selectionBand)
        XCTAssertFalse(container.bandBar.isHidden, "Floating bar should appear after dragging a spectrogram box")
        XCTAssertGreaterThan(container.bandBar.frame.width, 180)
        XCTAssertGreaterThan(container.bandBar.frame.height, 30)

        let countBefore = model.marks.count
        model.addMark()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        container.layoutSubtreeIfNeeded()

        XCTAssertEqual(model.marks.count, countBefore + 1)
        let created = try XCTUnwrap(model.selectedMark)
        XCTAssertNotNil(created.fmin)
        XCTAssertNotNil(created.fmax)
        XCTAssertNil(model.selectionBand)
        XCTAssertTrue(container.bandBar.isHidden, "Floating bar should hide after creating the band marker")
    }

    func testTogglingDetailStageLeavesNoOverviewPlayheadGhostInEitherDrawOrder() throws {
        let d = try makeProject("detail-stage-no-ghost")
        try #"{"source":"suno","lines":[{"text":"첫 가사 줄","start":0.1,"end":0.8,"section":"1절","words":[{"w":"첫","s":0.1,"e":0.4,"est":false},{"w":"가사","s":0.4,"e":0.8,"est":false}]}]}"#
            .write(to: d.appendingPathComponent("lyrics.json"), atomically: true, encoding: .utf8)
        try writeMarks(d, [markRow("m1", 0.25, 0.55)])
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(0) }
        model.showDetailStage = false
        model.seek(model.duration * 0.55)

        let size = NSSize(width: 860, height: 560)
        let container = TimelineContainer(model: model)
        container.frame = NSRect(origin: .zero, size: size)
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer { win.orderOut(nil) }
        win.contentView = container
        win.orderFront(nil)
        container.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        container.layoutSubtreeIfNeeded()

        func renderView(_ view: NSView) throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(size.width),
                pixelsHigh: Int(size.height),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ))
            rep.size = size
            let rawCtx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            let cg = rawCtx.cgContext
            cg.clear(CGRect(origin: .zero, size: size))
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: 1, y: -1)
            let flippedCtx = NSGraphicsContext(cgContext: cg, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = flippedCtx
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }

        // Seed full-stage layout & pixels.
        _ = try renderView(container.content)
        XCTAssertTrue(container.content.easyBars.contains { $0.rect.minX < container.content.detailGutter })
        XCTAssertTrue(container.content.easyBars.contains { $0.rect.maxY > TimelineLayout.overviewIdeal + 20 })

        // Switch closed -> open without yielding the run loop: easyBars must still be stale full-stage geometry
        // right before PlayheadOverlay.draw runs so we genuinely reproduce the overlay-first ghost race.
        model.setDetailStage(true)
        container.layout()
        XCTAssertTrue(container.content.easyBars.contains { $0.rect.minX < container.content.detailGutter },
                      "Precondition: content has not redrawn yet, so easyBars still holds the old full-stage geometry")
        let openOverlayRep = try renderView(container.overlay)
        let L = container.content.layout
        XCTAssertFalse(container.content.easyBars.isEmpty)
        XCTAssertTrue(container.content.easyBars.allSatisfy {
            $0.rect.minX >= container.content.detailGutter - 0.5 && $0.rect.maxY <= L.overviewHeight
        })
        let playX = Int(container.content.x(model.cursor).rounded())
        let lowerFloor = Int(max(L.pinnedHeight, L.lyricsLane.maxY)) + 2
        var gutterHits = 0
        var lowerGhostHits = 0
        for y in 0..<Int(size.height) {
            for x in 0..<(Int(container.content.detailGutter) - 2) {
                if (openOverlayRep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { gutterHits += 1 }
            }
            if y > lowerFloor {
                for x in 0..<Int(size.width) where abs(x - playX) > 8 {
                    if (openOverlayRep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { lowerGhostHits += 1 }
                }
            }
        }
        XCTAssertEqual(gutterHits, 0, "Compact overview overlay must not paint into the detail gutter")
        XCTAssertEqual(lowerGhostHits, 0, "Compact overview overlay must not leave old full-stage bars below lyricsLane")

        // Verify reverse draw order (content first, then overlay) stays clean in open mode.
        _ = try renderView(container.content)
        let openAfterContentRep = try renderView(container.overlay)
        XCTAssertEqual(
            (0..<Int(container.content.detailGutter) - 2).reduce(0) { acc, x in
                acc + (0..<Int(size.height)).filter { (openAfterContentRep.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.05 }.count
            },
            0
        )

        // Switch open -> closed without yielding the run loop: easyBars must still hold compact geometry right before overlay draws.
        model.setDetailStage(false)
        container.layout()
        XCTAssertTrue(container.content.easyBars.allSatisfy { $0.rect.minX >= container.content.detailGutter - 0.5 },
                      "Precondition: content has not redrawn yet, so easyBars still holds the old compact geometry")
        let closedOverlayRep = try renderView(container.overlay)
        XCTAssertTrue(container.content.easyBars.contains { $0.rect.minX < container.content.detailGutter })
        XCTAssertTrue(container.content.easyBars.contains { $0.rect.maxY > TimelineLayout.overviewIdeal + 20 })
        XCTAssertFalse(container.content.easyLyricRow.isEmpty)
        let rulerFloor = max(0, Int(container.content.easyStage.wave.minY) - 14)
        var rulerGhostHits = 0
        for y in 0..<rulerFloor {
            for x in 0..<Int(size.width) {
                if (closedOverlayRep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { rulerGhostHits += 1 }
            }
        }
        XCTAssertEqual(rulerGhostHits, 0, "Full overview overlay must not leave compact bars in the top ruler region")

        // Reverse draw order (content first, then overlay) in closed mode.
        _ = try renderView(container.content)
        let closedAfterContentRep = try renderView(container.overlay)
        var closedRulerAfterContentHits = 0
        for y in 0..<rulerFloor {
            for x in 0..<Int(size.width) {
                if (closedAfterContentRep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { closedRulerAfterContentHits += 1 }
            }
        }
        XCTAssertEqual(closedRulerAfterContentHits, 0)
    }

    func testOverviewLayoutRefreshesOnLyricsNudgeReloadSameShapePeaksAndPitchEdit() throws {
        let d = try makeProject("overview-cache-refresh")
        try #"{"source":"suno","lines":[{"text":"lineA","start":0.1,"end":0.5,"section":"1절","words":[{"w":"lineA","s":0.1,"e":0.5,"est":false}]}]}"#
            .write(to: d.appendingPathComponent("lyrics.json"), atomically: true, encoding: .utf8)
        try writeMarks(d, [markRow("m1", 0.25, 0.55)])
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(0) }
        model.showDetailStage = false

        let container = TimelineContainer(model: model)
        container.frame = NSRect(x: 0, y: 0, width: 860, height: 560)
        container.layout()

        // 1) Initial layout and lyrics offset nudge (+0.2 s) without resizing.
        container.content.ensureOverviewLayout(model)
        let initialLyric = try XCTUnwrap(container.content.easyLyricRow.first)
        XCTAssertEqual(initialLyric.line.text, "lineA")
        let xBeforeNudge = initialLyric.x

        model.nudgeLyrics(0.2)
        container.content.ensureOverviewLayout(model)
        let nudgedLyric = try XCTUnwrap(container.content.easyLyricRow.first)
        XCTAssertGreaterThan(nudgedLyric.x, xBeforeNudge + 50, "Lyric x coordinate must update after offset nudge")

        // 2) Same-count lyrics.json reload replacing lineA -> lineB.
        try #"{"source":"suno","lines":[{"text":"lineB","start":0.1,"end":0.5,"section":"1절","words":[{"w":"lineB","s":0.1,"e":0.5,"est":false}]}]}"#
            .write(to: d.appendingPathComponent("lyrics.json"), atomically: true, encoding: .utf8)
        model.reloadLyrics()
        container.content.ensureOverviewLayout(model)
        let reloadedLyric = try XCTUnwrap(container.content.easyLyricRow.first)
        XCTAssertEqual(reloadedLyric.line.text, "lineB", "Same-count lyrics reload must replace cached text")

        // 3) Same-shape Peaks replacement (identical frames, blockSize, mins.count, and top).
        let origPeaks = try XCTUnwrap(model.peaks[0])
        let n = origPeaks.frames
        var samplesA = [Float](repeating: 0, count: n)
        samplesA[0] = 0.8
        let peaksA = samplesA.withUnsafeBufferPointer { Peaks(interleaved: $0.baseAddress!, frames: n, channels: 1, blockSize: origPeaks.blockSize) }
        var samplesB = [Float](repeating: 0, count: n)
        samplesB[n - 1] = 0.8
        let peaksB = samplesB.withUnsafeBufferPointer { Peaks(interleaved: $0.baseAddress!, frames: n, channels: 1, blockSize: origPeaks.blockSize) }
        XCTAssertEqual(peaksA.mins.count, peaksB.mins.count)
        XCTAssertEqual(peaksA.top, peaksB.top)

        model.peaks[0] = peaksA
        model.analysisVersion += 1
        container.content.ensureOverviewLayout(model)
        let firstBarTall = try XCTUnwrap(container.content.easyBars.first?.rect.height)

        model.peaks[0] = peaksB
        model.analysisVersion += 1
        container.content.ensureOverviewLayout(model)
        let firstBarFlat = try XCTUnwrap(container.content.easyBars.first?.rect.height)
        XCTAssertLessThan(firstBarFlat, firstBarTall * 0.25, "Same-shape peaks replacement must rebuild overview bars")

        // 4) Updating a mark's pitch updates accessibilityChildren immediately without a draw call.
        model.updateMark("m1") { $0.pitch = 67 }
        let children = (container.content.accessibilityChildren() as? [NSAccessibilityElement]) ?? []
        XCTAssertTrue(children.contains { ($0.accessibilityLabel() ?? "").contains("G4") },
                      "Accessible mark label must include G4 immediately after setting pitch 67")
    }

    func testSubpagePreviewSelectionMatchesActualPlayingSource() {
        XCTAssertEqual(
            MarkDetail.subpagePreviewSelection(activeSlot: 0, activeCandidateID: nil, previewCandidateID: "cards-m1", hearingRemoved: false),
            0
        )
        XCTAssertEqual(
            MarkDetail.subpagePreviewSelection(activeSlot: 1, activeCandidateID: "cards-m1", previewCandidateID: "cards-m1", hearingRemoved: false),
            1
        )
        XCTAssertNil(
            MarkDetail.subpagePreviewSelection(activeSlot: 2, activeCandidateID: "ai-1", previewCandidateID: "cards-m1", hearingRemoved: false)
        )
        XCTAssertNil(
            MarkDetail.subpagePreviewSelection(activeSlot: Player.masterSlot, activeCandidateID: nil, previewCandidateID: "cards-m1", hearingRemoved: false)
        )
        XCTAssertNil(
            MarkDetail.subpagePreviewSelection(activeSlot: 1, activeCandidateID: "cards-m1", previewCandidateID: "cards-m1", hearingRemoved: true)
        )
    }
}

private struct HostedMarkDetail: View {
    @ObservedObject var model: AppModel
    let markID: String
    let onSections: (Set<MarkDetailSectionTag>) -> Void

    var body: some View {
        if let m = model.marks.first(where: { $0.id == markID }) {
            ScrollView {
                MarkDetail(model: model, mark: m)
                    .padding(16)
            }
            .onPreferenceChange(MarkDetailSectionsKey.self, perform: onSections)
        }
    }
}

private extension AppModel {
    func mark(_ id: String) -> Mark? { marks.first { $0.id == id } }
}
