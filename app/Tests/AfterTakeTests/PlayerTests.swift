import AVFoundation
import XCTest
@testable import AfterTake

final class ModelTests: XCTestCase {
    func testMarkRoundTripKeepsEngineFields() throws {
        let json = """
        {"schema_version":1,"marks":[{"id":"m1","start":1.5,"end":1.5,"kind":"noise","note":"칙","amount":"soft",
        "keep":["melody"],"status":"open","created":"x","updated":"y","harmonics":"gaps",
        "chain":[{"kind":"attenuate","on":true,"amount":0.5,"ref":"repeat","offset":62.29}],
        "anchor":{"line":9,"word":0,"text":"어느새","word_start":1.58,"offset":-0.08,"est":false}}]}
        """
        let f = try JSONDecoder().decode(MarksFile.self, from: Data(json.utf8))
        XCTAssertTrue(f.marks[0].isPoint)
        XCTAssertEqual(f.marks[0].anchor?.offset, -0.08)
        XCTAssertEqual(f.marks[0].harmonics, "gaps")
        XCTAssertEqual(f.marks[0].chain?.first?.offset, 62.29)
        let back = try JSONDecoder().decode(MarksFile.self, from: JSONEncoder().encode(f))
        XCTAssertEqual(back.marks, f.marks)
    }

    func testCandidatesDecodeWithEngineExtras() throws {
        let json = """
        {"schema_version":1,"candidates":[{"id":"a-1","slot":1,"label":"약하게","file":"candidates/a-1.wav",
        "mark_id":null,"note":"","base":null,"region":[1.0,1.5],"changed":[[0.95,1.55]],
        "aligned_by_samples":1200,"duration":6.0,"created":"t"}]}
        """
        let f = try JSONDecoder().decode(CandidatesFile.self, from: Data(json.utf8))
        XCTAssertEqual(f.candidates[0].slot, 1)
        XCTAssertEqual(f.candidates[0].changed?.first, [0.95, 1.55])
    }

    func testCandidateStrengthAndMelodyCheckDecode() throws {
        let json = """
        {"candidates":[{"id":"a","slot":1,"label":"칙 줄임","file":"c/a.wav","group":"g","strength":"hard",
        "melody":{"kept":false,"similarity":0.41,"differs":[[33.1,33.5]]}},
        {"id":"b","slot":2,"label":"x","file":"c/b.wav","strength":"loudest","melody":{"kept":null,"similarity":null,"differs":[]}}]}
        """
        let f = try JSONDecoder().decode(CandidatesFile.self, from: Data(json.utf8))
        XCTAssertEqual(f.candidates[0].strengthLevel, .hard)
        XCTAssertTrue(f.candidates[0].melodyChanged)
        XCTAssertEqual(f.candidates[0].melody?.differs?.first, [33.1, 33.5])
        XCTAssertNil(f.candidates[1].strengthLevel, "an unknown strength does not drop the whole list")
        XCTAssertFalse(f.candidates[1].melodyChanged)
    }

    func testPCMCacheAndRMS() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tone.wav")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
        buf.frameLength = 48000
        for c in 0..<2 { for i in 0..<48000 { buf.floatChannelData![c][i] = 0.5 * sinf(Float(i) * 2 * .pi * 440 / 48000) } }
        try file.write(from: buf)
        file.close()
        let pcm = try PCM.load(url, cacheDir: dir.appendingPathComponent(".cache"))
        XCTAssertEqual(pcm.frames, 48000)
        XCTAssertEqual(pcm.channels, 2)
        XCTAssertEqual(pcm.rms(0, 48000), 0.5 / 2.0.squareRoot(), accuracy: 1e-3)
        let again = try PCM.load(url, cacheDir: dir.appendingPathComponent(".cache"))   // from cache
        XCTAssertEqual(again.sample(1000, 1), pcm.sample(1000, 1))
        XCTAssertNotNil(Spectrogram.compute(pcm))
    }

    /// Loads of one file not cached yet, at the same time: each decodes into a temp file of its own, so every load
    /// gets the whole audio and one cache file is left. They used to share one temp file and move or delete each
    /// other's half-written audio (a load failed, or mapped a cut-short file, and the cache was gone).
    func testLoadsOfOneFileAtOnceAllGetTheWholeAudio() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appendingPathComponent(".cache")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 96000)!
        buf.frameLength = 96000
        for c in 0..<2 { for i in 0..<96000 { buf.floatChannelData![c][i] = 0.25 } }
        let lock = NSLock()
        var problems: [String] = []
        for run in 0..<12 {
            let url = dir.appendingPathComponent("fix\(run).wav")
            let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
            try file.write(from: buf)
            file.close()
            DispatchQueue.concurrentPerform(iterations: 3) { _ in
                do {
                    let pcm = try PCM.load(url, cacheDir: cache)
                    if pcm.frames != 96000 || pcm.sample(95_999, 1) != 0.25 {
                        lock.lock(); problems.append("run \(run): \(pcm.frames) frames"); lock.unlock()
                    }
                } catch {
                    lock.lock(); problems.append("run \(run): \(error)"); lock.unlock()
                }
            }
        }
        XCTAssertEqual(problems, [])
        let left = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        XCTAssertEqual(left.filter { $0.hasSuffix(".f32") }.count, 12, "one cache file per audio file: \(left)")
        XCTAssertEqual(left.filter { $0.hasSuffix(".part") }, [], "no temp file left")
    }
}
