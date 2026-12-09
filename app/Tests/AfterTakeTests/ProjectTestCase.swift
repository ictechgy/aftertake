import AVFoundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// Model tests on throwaway project folders: a one-second silent song, with marks, fixes and AI marks written as
/// the app and the engine write them.
@MainActor
class ProjectTestCase: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() async throws {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
    }

    func makeProject(_ name: String) throws -> URL {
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

    /// One mark as marks.json holds it.
    func markRow(_ id: String, _ start: Double, _ end: Double, extra: String = "") -> String {
        #"{"id":"\#(id)","start":\#(start),"end":\#(end),"kind":"noise","note":"","amount":"normal","keep":["melody","timing"],"status":"open","created":"2026-11-22T10:00:00.000+09:00","updated":"2026-11-22T10:00:00.000+09:00"\#(extra)}"#
    }

    func writeMarks(_ d: URL, _ rows: [String]) throws {
        try #"{"schema_version":1,"marks":[\#(rows.joined(separator: ","))]}"#
            .write(to: d.appendingPathComponent("marks.json"), atomically: true, encoding: .utf8)
    }

    /// Fixes copied from the song's audio, as the engine writes them: (id, fix number or nil, mark id or nil).
    func writeFixes(_ d: URL, _ items: [(id: String, number: Int?, mark: String?)]) throws {
        let dir = d.appendingPathComponent("candidates")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rows = try items.map { it -> String in
            let file = dir.appendingPathComponent("\(it.id).wav")
            if !FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.copyItem(at: d.appendingPathComponent("audio.wav"), to: file)
            }
            let number = it.number.map { #","number":\#($0)"# } ?? ""
            let mark = it.mark.map { "\"\($0)\"" } ?? "null"
            return #"{"id":"\#(it.id)"\#(number),"label":"\#(it.id)","file":"candidates/\#(it.id).wav","mark_id":\#(mark),"created":"2026-11-23T10:00:00.000+09:00"}"#
        }
        try #"{"schema_version":1,"candidates":[\#(rows.joined(separator: ","))]}"#
            .write(to: d.appendingPathComponent("candidates.json"), atomically: true, encoding: .utf8)
    }

    /// One AI mark as the engine's add_marks writes it into ai_marks.json.
    func aiRow(_ id: String, _ start: String, _ end: Double, kind: String = "noise", extra: String = "") -> String {
        #"{"id":"\#(id)","start":\#(start),"end":\#(end),"kind":"\#(kind)","note":"AI가 들은 칙 소리","amount":"normal","keep":["melody","timing"],"created":"2026-11-23T10:00:00.000+09:00"\#(extra)}"#
    }

    func writeAIMarks(_ d: URL, _ rows: [String]) throws {
        try #"{"schema_version":1,"marks":[\#(rows.joined(separator: ","))]}"#
            .write(to: d.appendingPathComponent("ai_marks.json"), atomically: true, encoding: .utf8)
    }

    func savedMarks(_ d: URL) throws -> MarksFile {
        try JSONDecoder().decode(MarksFile.self, from: Data(contentsOf: d.appendingPathComponent("marks.json")))
    }

    func session(_ d: URL) throws -> SessionFile {
        try JSONDecoder().decode(SessionFile.self, from: Data(contentsOf: d.appendingPathComponent("session.json")))
    }

    func wait(_ timeout: Double = 3, until done: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func settle(_ seconds: Double = 0.4) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// A key pressed on the timeline (key codes: 29 is 0, 18 is 1, 19 is 2, 20 is 3, 50 is `, 15 is R, 53 Esc).
    func press(_ code: UInt16, on timeline: TimelineContentView) {
        timeline.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                                                keyCode: code)!)
    }
}
