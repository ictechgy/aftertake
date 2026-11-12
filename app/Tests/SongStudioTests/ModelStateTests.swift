import AVFoundation
import XCTest
@testable import SongStudio

@MainActor
final class ModelStateTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() async throws {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
    }

    private func makeProject(_ name: String) throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("ss-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try AVAudioFile(forWriting: d.appendingPathComponent("audio.wav"), settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        b.frameLength = 48000
        try f.write(from: b)
        f.close()
        let meta = #"{"schema_version":1,"title":"\#(name)","slug":"\#(name)","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":1.0}"#
        try meta.write(to: d.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)
        try #"{"schema_version":1,"marks":[]}"#.write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
        return d
    }

    private func marks(_ d: URL) throws -> [Mark] {
        try JSONDecoder().decode(MarksFile.self, from: Data(contentsOf: d.appendingPathComponent("marks.json"))).marks
    }

    func testSwitchingProjectsKeepsMarksInTheirOwnProject() throws {
        let a = try makeProject("a"), b = try makeProject("b")
        let model = AppModel()
        model.open(a)
        model.cursor = 0.5
        model.addMark()                 // debounced write still pending
        model.open(b)                   // must finish A's write, not move it to B
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(try marks(a).count, 1)
        XCTAssertEqual(try marks(b).count, 0)
    }

    func testAddingAMarkClearsTheSessionSelection() throws {
        let a = try makeProject("c")
        let model = AppModel()
        model.open(a)
        model.selection = 0.2...0.4
        model.selectionChanged()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        model.addMark()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let s = try JSONDecoder().decode(SessionFile.self, from: Data(contentsOf: a.appendingPathComponent("session.json")))
        XCTAssertNil(s.selection)
        XCTAssertEqual(try marks(a).first?.start ?? -1, 0.2, accuracy: 1e-6)
    }

    func testAskingChoosingAndUndoing() throws {
        let a = try makeProject("d")
        let model = AppModel()
        model.open(a)
        model.cursor = 0.5
        model.addMark()
        let id = try XCTUnwrap(model.selectedMarkID)
        XCTAssertEqual(model.state(of: model.marks[0]), .fresh)

        model.request(id)
        XCTAssertEqual(model.state(of: model.marks[0]), .requested)
        XCTAssertTrue(model.requestText(for: model.marks[0]).contains(id))

        model.clickTo(0.9)              // moving the playhead keeps the spot open, but keys no longer act on it
        XCTAssertEqual(model.selectedMarkID, id)
        XCTAssertFalse(model.markFocused)
        model.selectMark(id)
        XCTAssertTrue(model.markFocused)

        model.choose(nil, for: id)      // keep the original
        XCTAssertEqual(model.state(of: model.marks[0]), .keptOriginal)
        model.reopen(id)
        XCTAssertEqual(model.state(of: model.marks[0]), .requested)

        model.flush()
        let saved = try XCTUnwrap(try marks(a).first)
        XCTAssertNotNil(saved.requested)
        XCTAssertEqual(saved.status, "open")
    }

    func testClickInsidePausedLoopStaysWhereClicked() throws {
        let a = try makeProject("e")
        let model = AppModel()
        model.open(a)
        model.selection = 0.2...0.8
        model.looping = true            // paused: jumps to the loop start
        XCTAssertEqual(model.cursor, 0.2, accuracy: 1e-9)
        model.seek(0.5)                 // a click inside the loop must not snap back to 0.2
        model.selectionChanged()
        XCTAssertEqual(model.cursor, 0.5, accuracy: 1e-9)
    }

    func testISOKeepsMilliseconds() {
        let a = ISO.now()
        XCTAssertTrue(a.contains("."), a)
        XCTAssertNotNil(ISO.parse("2026-11-12T10:00:00.123+09:00"))
        XCTAssertLessThan(ISO.parse("2026-11-12T10:00:00.100+09:00")!, ISO.parse("2026-11-12T10:00:00.900+09:00")!)
    }

    func testISOParsesAppAndEngineOffsets() {
        XCTAssertEqual(ISO.parse("2026-11-12T10:00:00+09:00"), ISO.parse("2026-11-12T10:00:00+0900"))
        XCTAssertNotNil(ISO.parse("2026-11-12T10:00:00+0900"))
    }

    private func cand(_ id: String, mark: String? = "m1", group: String? = nil, strength: String? = nil) -> Candidate {
        Candidate(id: id, slot: nil, label: "칙 줄임", file: "candidates/\(id).wav", mark_id: mark, note: nil, base: nil,
                  region: nil, changed: nil, duration: nil, created: nil, group: group, strength: strength)
    }

    func testStrengthsFoldIntoOneRowInSoftNormalHardOrder() {
        let items = AppModel.listenItems([
            cand("a"),
            cand("h", group: "g", strength: "hard"),
            cand("s", group: "g", strength: "soft"),
            cand("n", group: "g", strength: "normal"),
            cand("n2", group: "g", strength: "normal"),          // made again: the newer 보통 wins
            cand("x", group: "lonely", strength: "soft"),       // a group of one is a plain row
            cand("o", mark: "m2", group: "g", strength: "soft"),  // same group name at another mark: separate
        ])
        XCTAssertEqual(items.map { $0.members.map(\.id) }, [["a"], ["s", "n2", "h"], ["n"], ["x"], ["o"]])
    }

    func testStrengthIsPartOfTheTitleOnlyOutsideItsGroupRow() {
        let m = AppModel()
        XCTAssertEqual(m.title(of: cand("s", group: "g", strength: "soft")), "칙 줄임 · 약하게")
        XCTAssertEqual(m.title(of: cand("a")), "칙 줄임")
        XCTAssertEqual(m.title(of: cand("q", strength: "soft")), "칙 줄임", "no group: the engine would have refused it")
    }
}

