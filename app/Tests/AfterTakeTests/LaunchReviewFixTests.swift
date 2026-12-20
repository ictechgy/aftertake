import Foundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// The P0 fixes from the launch reviews (2026-12-20): a card fix made at a marker's old place or settings is
/// never silently saved, a waiting render does not run after ⌘Z or a newer change, the easy panel keeps the
/// user's own memo, the phone cannot choose a fix it did not hear, and the setup guides say the right thing.
@MainActor
final class LaunchReviewFixTests: ProjectTestCase {
    // MARK: stale card fixes

    /// marks.json with one chosen card fix, and candidates.json with that fix as the engine writes it.
    private func writeChosenCardFix(_ d: URL, start: Double, end: Double, fmax: Int = 2500,
                                    rendered: String?, region: String = "[0.0,1.0]") throws {
        let mark = #"{"id":"m1","start":\#(start),"end":\#(end),"fmin":800,"fmax":\#(fmax),"stem":"vocals","harmonics":"partials","kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"resolved","chosen_candidate_id":"cards-m1","created":"2026-12-20T10:00:00.000+09:00","updated":"2026-12-20T10:00:00.000+09:00"}"#
        try writeMarks(d, [mark])
        let dir = d.appendingPathComponent("candidates")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("cards-m1.wav")
        if !FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: file)
        }
        let record = rendered.map { #","rendered_mark":\#($0)"# } ?? ""
        let row = #"{"id":"cards-m1","number":1,"label":"이펙트","file":"candidates/cards-m1.wav","mark_id":"m1","region":\#(region),"cards":true,"created":"2026-12-20T10:00:00.000+09:00"\#(record)}"#
        try #"{"schema_version":1,"candidates":[\#(row)]}"#
            .write(to: d.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
    }

    private let record = #"{"start":0.2,"end":0.6,"fmin":800.0,"fmax":2500.0,"stem":"vocals","harmonics":"partials"}"#

    func testAFixWhoseRenderedMarkMatchesIsNotStale() throws {
        let d = try makeProject("stale-match")
        try writeChosenCardFix(d, start: 0.2, end: 0.6, rendered: record)
        let model = AppModel()
        model.open(d)
        defer { model.closeProject() }
        XCTAssertNotNil(model.candidates.first?.rendered_mark)
        XCTAssertTrue(model.persistentStaleMarkIDs.isEmpty)
        XCTAssertTrue(model.staleChosenMarkNumbers.isEmpty)
    }

    func testAFixMadeAtTheOldPlaceIsStaleAfterReopeningAndStaysStaleWhenChosenAgain() throws {
        let d = try makeProject("stale-moved")
        try writeChosenCardFix(d, start: 0.3, end: 0.7, rendered: record)
        let model = AppModel()
        model.open(d)
        defer { model.closeProject() }
        // nothing changed in this session: the files say it
        XCTAssertTrue(model.staleChosenMarks.isEmpty)
        XCTAssertEqual(model.persistentStaleMarkIDs, ["m1"])
        XCTAssertEqual(model.staleChosenMarkNumbers, [1])
        // choosing the same fix again does not make it fit the new place
        model.choose(model.cardCandidate(for: "m1"), for: "m1")
        XCTAssertEqual(model.staleChosenMarkIDs, ["m1"])
        // a band or setting changed since the render counts too
        let band = try makeProject("stale-band")
        try writeChosenCardFix(band, start: 0.2, end: 0.6, fmax: 4000, rendered: record)
        let other = AppModel()
        other.open(band)
        defer { other.closeProject() }
        XCTAssertEqual(other.staleChosenMarkIDs, ["m1"])
    }

    func testReChoosingTheSameCardFixKeepsTheSessionStaleFlag() throws {
        let d = try makeProject("stale-rechoose")
        try writeMarks(d, [markRow("m1", 0.2, 0.6)])
        try writeFixes(d, [("cards-m1", 1, "m1"), ("c2", 2, "m1")])
        let model = AppModel()
        model.open(d)
        defer { model.closeProject() }
        model.selectMark("m1")
        model.choose(model.cardCandidate(for: "m1"), for: "m1")
        model.nudgeSelectedMark(0.1)
        XCTAssertTrue(model.staleChosenMarks.contains("m1"))
        model.choose(model.cardCandidate(for: "m1"), for: "m1")
        XCTAssertTrue(model.staleChosenMarks.contains("m1"), "the same render chosen again is still the old one")
        // another fix is not the stale render
        model.choose(model.candidates.first { $0.id == "c2" }, for: "m1")
        XCTAssertFalse(model.staleChosenMarkIDs.contains("m1"))
    }

    func testRenderedMarkReasonsMatchTheEngine() {
        let chain = [ChainCard(kind: "deess", on: true, amount: 0.6), ChainCard(kind: "eq", on: false, amount: 0.4)]
        let rm = RenderedMark(start: 1.0, end: 2.0, fmin: 800, fmax: 2500, stem: "vocals", harmonics: "partials", chain: chain)
        func reasons(start: Double = 1.0, end: Double = 2.0, fmin: Double? = 800, fmax: Double? = 2500,
                     stem: String? = "vocals", harmonics: String? = "partials", now: [ChainCard]? = nil) -> [String] {
            RenderedMark.staleReasons(record: rm, region: [0.25, 2.75], start: start, end: end, fmin: fmin, fmax: fmax,
                                      stem: stem, harmonics: harmonics, currentChain: now ?? chain)
        }
        XCTAssertEqual(reasons(), [])
        XCTAssertEqual(reasons(start: 1.005, fmax: 2500.3), [], "inside the tolerances")
        // an off card dropped or a missing card does nothing
        XCTAssertEqual(reasons(now: [ChainCard(kind: "deess", on: true, amount: 0.6)]), [])
        XCTAssertEqual(reasons(start: 1.2), ["span"])
        XCTAssertEqual(reasons(fmin: nil, fmax: nil), ["band"])
        XCTAssertEqual(reasons(stem: nil), ["stem"])
        XCTAssertEqual(reasons(harmonics: "gaps"), ["harmonics"])
        XCTAssertEqual(reasons(now: [ChainCard(kind: "deess", on: true, amount: 0.9)]), ["chain"])
        // an older fix without a record: only the mark reaching outside the padded region is stale
        func legacy(_ s: Double, _ e: Double) -> [String] {
            RenderedMark.staleReasons(record: nil, region: [0.25, 2.75], start: s, end: e, fmin: nil, fmax: nil,
                                      stem: nil, harmonics: nil, currentChain: [])
        }
        XCTAssertEqual(legacy(1.0, 2.0), [])
        XCTAssertEqual(legacy(0.26, 2.74), [])
        XCTAssertEqual(legacy(2.5, 3.0), ["outside"])
        // the record round-trips and a broken one reads as none
        let data = try! JSONEncoder().encode(rm)
        XCTAssertEqual(try JSONDecoder().decode(RenderedMark.self, from: data), rm)
        let broken = try! JSONDecoder().decode([String: RenderedMark].self, from: Data(#"{"r":"no"}"#.utf8))
        XCTAssertEqual(broken["r"]?.isRecord, false)
    }

    // MARK: easy panel and render scheduling

    func testClearingWhatSunoHasToRedoKeepsTheUsersOwnMemo() throws {
        let d = try makeProject("clear-keeps-memo")
        try writeMarks(d, [#"{"id":"m1","start":0.2,"end":0.4,"kind":"other","note":"2절 숨소리 직접 메모","amount":"normal","keep":["melody","timing"],"status":"open","created":"2026-12-20T10:00:00.000+09:00","updated":"2026-12-20T10:00:00.000+09:00"}"#,
                           markRow("m2", 0.6, 0.9)])
        let model = AppModel()
        model.open(d)
        defer { model.closeProject() }
        func note(_ id: String) -> String? { model.marks.first(where: { $0.id == id })?.note }
        XCTAssertEqual(note("m1"), "2절 숨소리 직접 메모")
        model.clearEasyOutside("m1")
        let m = try XCTUnwrap(model.marks.first(where: { $0.id == "m1" }))
        XCTAssertEqual(m.kind, .noise)
        XCTAssertEqual(m.note, "2절 숨소리 직접 메모", "a memo the user wrote stays")
        // the label the easy panel wrote itself (on a marker without a memo) is cleared
        model.easyFix("m2", .lyrics)
        model.cancelPendingRender("m2")
        XCTAssertEqual(note("m2"), EasySound.lyrics.label)
        model.clearEasyOutside("m2")
        XCTAssertEqual(note("m2"), "")
    }

    func testUndoBackToNoEffectsCancelsTheRenderStillWaiting() throws {
        let d = try makeProject("undo-cancels-render")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        let model = AppModel()
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        model.open(d)
        defer { model.closeProject() }
        undo.beginUndoGrouping(); model.easyFix("m1", .hiss); undo.endUndoGrouping()
        XCTAssertNotNil(model.renderWork["m1"], "a render waits for the debounce")
        model.renderAgain.insert("m1")
        model.renderAfterStop.insert("m1")
        undo.undo()
        XCTAssertNil(model.marks.first(where: { $0.id == "m1" })?.chain)
        XCTAssertNil(model.renderWork["m1"])
        XCTAssertFalse(model.renderAgain.contains("m1"))
        XCTAssertFalse(model.renderAfterStop.contains("m1"))
        settle(0.5)
        XCTAssertNil(model.renderingMarkID, "the undone step's render never starts")
        XCTAssertNil(model.cardCandidate(for: "m1"))
    }

    func testAWaitingRenderSkipsWhenTheMarkChangedMeanwhile() throws {
        let d = try makeProject("render-gen-guard")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        let model = AppModel()
        model.open(d)
        defer { model.closeProject() }
        model.scheduleRender("m1")
        XCTAssertNotNil(model.renderWork["m1"])
        model.renderGeneration["m1", default: 0] &+= 1
        settle(0.5)
        XCTAssertNil(model.renderWork["m1"])
        XCTAssertNil(model.renderingMarkID)
    }

    // MARK: iPhone Link

    func testChooseCandidateRefusesAFixMadeAgainSinceThePhoneHeardIt() throws {
        let d = try makeProject("link-version")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        try writeFixes(d, [("c1", 1, "m1")])
        let files = ProjectFiles(root: d)
        let heard = try XCTUnwrap(AppModel.linkFileStats(in: files, relPath: "candidates/c1.wav")?.cacheKey)
        let model = AppModel()
        let slug = d.lastPathComponent
        let old = LinkOp(op_id: "op-old", type: .chooseCandidate, mark_id: "m1", candidate_id: "c1",
                         expected_cache_key: "0123456789abcdef01234567")
        let same = LinkOp(op_id: "op-same", type: .chooseCandidate, mark_id: "m1", candidate_id: "c1",
                          expected_cache_key: heard)
        let noKey = LinkOp(op_id: "op-none", type: .chooseCandidate, mark_id: "m1", candidate_id: "c1")
        // a project that is not open
        let closed = try XCTUnwrap(model.applyMobileOps(LinkOpBatchRequest(client_id: "dev-test", ops: [old, same, noKey]),
                                                        forSlug: slug, inDir: d))
        XCTAssertEqual(closed.receipts.map(\.status), ["rejected", "applied", "applied"])
        XCTAssertEqual(closed.receipts[0].reason, "candidate_version_changed")
        // the open project answers the same
        model.open(d)
        defer { model.closeProject() }
        let reopen = LinkOp(op_id: "op-old-open", type: .chooseCandidate, mark_id: "m1", candidate_id: "c1",
                            expected_cache_key: "fedcba9876543210fedcba98")
        let open = try XCTUnwrap(model.applyMobileOps(LinkOpBatchRequest(client_id: "dev-test", ops: [reopen]),
                                                      forSlug: slug, inDir: d))
        XCTAssertEqual(open.receipts.first?.reason, "candidate_version_changed")
        // the key rides along in the op, and an op without one writes none
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(same), encoding: .utf8))
        XCTAssertTrue(json.contains(#""expected_cache_key":"\#(heard)""#))
        XCTAssertFalse(try XCTUnwrap(String(data: JSONEncoder().encode(noKey), encoding: .utf8)).contains("expected_cache_key"))
        let back = try JSONDecoder().decode(LinkOp.self, from: Data(json.utf8))
        XCTAssertEqual(back.expected_cache_key, heard)
    }

    // MARK: setup guides and status

    func testTheAISetupSpotlightTellsAUserWithUVToPutTheAppBack() {
        let missing = AISetupSpotlightOverlay.copy(engineReady: false, uvInstalled: false)
        let moved = AISetupSpotlightOverlay.copy(engineReady: false, uvInstalled: true)
        XCTAssertNotEqual(missing.title, moved.title)
        XCTAssertNotEqual(missing.message, moved.message)
        XCTAssertTrue(moved.message.contains("build"), moved.message)
        XCTAssertTrue(moved.title.contains("AfterTake.app"), moved.title)
        // with the engine ready, uv makes no difference
        let a = AISetupSpotlightOverlay.copy(engineReady: true, uvInstalled: true)
        let b = AISetupSpotlightOverlay.copy(engineReady: true, uvInstalled: false)
        XCTAssertEqual([a.badge, a.title, a.message], [b.badge, b.title, b.message])
    }

    func testTheMLExtraCommandPicksThePackageForTheMac() {
        XCTAssertEqual(SetupGuideSheet.mlExtraCommand(enginePath: "/x/engine", uv: "uv", appleSilicon: true),
                       #"cd "/x/engine" && uv sync --extra ml-mlx"#)
        XCTAssertEqual(SetupGuideSheet.mlExtraCommand(enginePath: "/x/my engine", uv: "/opt/my tools/uv", appleSilicon: false),
                       #"cd "/x/my engine" && "/opt/my tools/uv" sync --extra ml-onnx"#)
    }

    func testAIConnectedTurnsIntoSeenBeforeAfterThirtyMinutesWithoutAFileChange() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-mcp-expiry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mcp_seen.json")
        let seen = Date()
        try Data(#"{"schema_version":1,"last_seen":"\#(ISO.formatter.string(from: seen))","profile":"full"}"#.utf8).write(to: url)
        let model = AppModel()
        model.refreshEnvironmentStatus(force: true, mcpURL: url, now: seen.addingTimeInterval(60))
        guard case .connected = model.mcpStatus else { return XCTFail("expected connected, got \(model.mcpStatus)") }
        // the same file, 29 minutes later: still connected
        model.refreshEnvironmentStatus(mcpURL: url, now: seen.addingTimeInterval(29 * 60))
        guard case .connected = model.mcpStatus else { return XCTFail("expected connected, got \(model.mcpStatus)") }
        // 31 minutes later, nothing written: seen before
        model.refreshEnvironmentStatus(mcpURL: url, now: seen.addingTimeInterval(31 * 60))
        guard case .seenBefore(_, let profile) = model.mcpStatus else { return XCTFail("expected seenBefore, got \(model.mcpStatus)") }
        XCTAssertEqual(profile, "full")
        XCTAssertEqual(AppModel.mcpConnectedWindow, 1800)
    }

    func testTheEmptyMarkerHintAnimatesOnlyWhenItIsShown() throws {
        let d = try makeProject("hint-lottie")
        try writeMarks(d, [markRow("m1", 0.2, 0.7)])
        let model = AppModel()
        model.open(d)
        defer { model.closeProject() }
        model.selectMark(nil)
        model.activePanePage = nil
        XCTAssertTrue(MarksPanel.emptyHintAnimates(model))
        model.selectMark("m1")
        XCTAssertFalse(MarksPanel.emptyHintAnimates(model))
    }
}
