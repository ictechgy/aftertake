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
}
