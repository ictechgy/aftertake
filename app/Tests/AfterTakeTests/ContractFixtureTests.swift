import CoreGraphics
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// The file contract, checked against the same fixtures the engine (Python) and the Windows core (Rust)
/// check: `contract/fixtures/*.json`, one made-up example of every file a project holds and of every Link
/// message. Each side reads them with its own types, writes them back, and compares.
///
/// What this side can promise differs by who owns the file:
/// - a file the app writes (`marks.json`, `app.json`, `session.json`, `beat.json`) must come back whole: every field of
///   the fixture, with the same value;
/// - a file the engine writes holds fields the app does not read; those are dropped here (the app never
///   writes these files), so what comes back must be a part of the fixture, value for value.
///
/// The second half makes `contract/golden/analysis.json`: what this app's own waveform and spectrogram code
/// (Accelerate) gives for a fixed test signal. The Windows core computes the same with its own FFT and
/// compares. Run with `AFTERTAKE_WRITE_GOLDEN=1` to write the file again after a deliberate change.
final class ContractFixtureTests: XCTestCase {
    private static let contract = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("contract")

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: Self.contract.appendingPathComponent("fixtures/\(name).json"))
    }

    private func tree(_ data: Data) throws -> Any {
        try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private func encoded<T: Encodable>(_ value: T) throws -> Any {
        try tree(JSONEncoder().encode(value))
    }

    private static func isBool(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }

    /// Where `ours` (what Swift wrote back) differs from `theirs` (the fixture). A null is the same as no
    /// field, numbers are compared by value (3.0 is 3). With `whole` false, a field only the fixture has is
    /// fine (the app does not read it); a field only Swift has never is.
    private func differences(_ ours: Any, _ theirs: Any, whole: Bool, at path: String = "$") -> [String] {
        switch (ours, theirs) {
        case let (a as [String: Any], b as [String: Any]):
            var out: [String] = []
            for key in Set(a.keys).union(b.keys).sorted() {
                let x = a[key].flatMap { $0 is NSNull ? nil : $0 }, y = b[key].flatMap { $0 is NSNull ? nil : $0 }
                switch (x, y) {
                case (nil, nil): break
                case let (x?, y?): out += differences(x, y, whole: whole, at: "\(path).\(key)")
                case (_?, nil): out.append("\(path).\(key): written by Swift, not in the fixture")
                case (nil, _?): if whole { out.append("\(path).\(key): in the fixture, lost by Swift") }
                }
            }
            return out
        case let (a as [Any], b as [Any]):
            guard a.count == b.count else { return ["\(path): \(a.count) items, the fixture has \(b.count)"] }
            return zip(a, b).enumerated().flatMap { differences($1.0, $1.1, whole: whole, at: "\(path)[\($0)]") }
        case let (a as NSNumber, b as NSNumber):
            if Self.isBool(a) != Self.isBool(b) { return ["\(path): \(a) against \(b) (a number against a true/false)"] }
            return a.doubleValue == b.doubleValue ? [] : ["\(path): \(a) against \(b)"]
        case let (a as String, b as String):
            return a == b ? [] : ["\(path): \(a) against \(b)"]
        case (is NSNull, is NSNull):
            return []
        default:
            return ["\(path): \(type(of: ours)) against \(type(of: theirs))"]
        }
    }

    /// Reads a fixture as `T`, writes it back, and compares.
    @discardableResult
    private func roundTrip<T: Codable>(_ type: T.Type, _ name: String, whole: Bool = false,
                                       file: StaticString = #filePath, line: UInt = #line) throws -> T {
        let data = try fixture(name)
        let value = try JSONDecoder().decode(T.self, from: data)
        let diffs = differences(try encoded(value), try tree(data), whole: whole)
        XCTAssertEqual(diffs, [], "\(name).json", file: file, line: line)
        // and what Swift wrote reads back as the same value (written twice, it is the same bytes)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let again = try JSONDecoder().decode(T.self, from: enc.encode(value))
        XCTAssertEqual(try enc.encode(again), try enc.encode(value), "\(name).json, second pass", file: file, line: line)
        return value
    }

    // MARK: - the app's own files: nothing may be lost

    func testMarksComeBackWhole() throws {
        let f = try roundTrip(MarksFile.self, "marks", whole: true)
        XCTAssertEqual(f.schema_version, 1)
        XCTAssertGreaterThanOrEqual(f.marks.count, 4)
        XCTAssertEqual(Set(f.marks.map(\.kind)), Set(MarkKind.allCases), "every kind of mark is in the fixture")
        XCTAssertTrue(f.marks.contains { $0.fmin != nil && $0.fmax != nil })
        XCTAssertTrue(f.marks.contains { $0.anchor != nil })
    }

    func testAppSettingsComeBackWhole() throws {
        let f = try roundTrip(AppSettingsFile.self, "app", whole: true)
        XCTAssertNotNil(f.master)
        XCTAssertNotNil(f.linked_beat)
    }

    func testSessionComesBackWhole() throws {
        let f = try roundTrip(SessionFile.self, "session", whole: true)
        XCTAssertNotNil(f.selection)
        XCTAssertNotNil(f.open_mark_chain)
    }

    /// beat.json with every optional part filled in: the instruments, the mixer, automation, recordings with their
    /// takes, the MIDI knobs. It comes back whole, and tidying a beat whose values are all in range changes nothing.
    func testBeatDocumentComesBackWhole() throws {
        let doc = try roundTrip(BeatDocument.self, "beat", whole: true)
        XCTAssertEqual(doc.tracks.count, 4)
        XCTAssertEqual(doc.sections.first?.chords.count, 4)
        XCTAssertTrue(doc.sections.contains { $0.chords.contains { $0 == nil } }, "a bar that holds the chord before it")
        XCTAssertTrue(doc.sections.contains { !$0.effectiveFills.isEmpty })
        XCTAssertNotNil(doc.effectiveInstruments.last?.au_instrument?.state_b64)
        XCTAssertNotNil(doc.effectiveAudioClips.first?.comp)
        XCTAssertNotNil(doc.master)
        XCTAssertNotNil(doc.midi_mappings)
        XCTAssertEqual(differences(try encoded(doc.sanitized()), try tree(try fixture("beat")), whole: true), [])
    }

    // MARK: - the engine's files: what the app reads is what the engine wrote

    func testBeatProposals() throws {
        let f = try roundTrip(BeatProposalsFile.self, "beat_proposals", whole: true)
        let rows = try XCTUnwrap((try tree(try fixture("beat_proposals")) as? [String: Any])?["proposals"] as? [Any])
        XCTAssertEqual(f.proposals.count, rows.count, "no proposal was skipped as broken")
        XCTAssertTrue(f.proposals.contains { $0.audio_base != nil })
        let doc = try JSONDecoder().decode(BeatDocument.self, from: try fixture("beat"))
        XCTAssertTrue(f.proposals.allSatisfy { $0.base_updated == doc.updated })
    }

    func testSongProjectMeta() throws {
        let p = try roundTrip(ProjectMeta.self, "project-song")
        XCTAssertEqual(p.slug, "가상의-노래")
        let made = try roundTrip(ProjectMeta.self, "project-song-from-beat")
        XCTAssertNotNil(made.source)
    }

    /// A beat's project.json is not a song's: it has no audio and no duration. The app tells them apart by
    /// `kind` before it reads the rest.
    func testBeatProjectIsToldApartByKind() throws {
        struct Kind: Decodable { var kind: String?; var title: String? }
        let data = try fixture("project-beat")
        XCTAssertEqual(try JSONDecoder().decode(Kind.self, from: data).kind, "beat")
        XCTAssertThrowsError(try JSONDecoder().decode(ProjectMeta.self, from: data))
        XCTAssertNil(try JSONDecoder().decode(Kind.self, from: try fixture("project-song")).kind)
    }

    func testLyrics() throws {
        let f = try roundTrip(LyricsFile.self, "lyrics")
        XCTAssertFalse(f.lines.isEmpty)
        XCTAssertTrue(f.lines.contains { $0.words.contains { $0.est } })
    }

    func testCandidates() throws {
        let f = try roundTrip(CandidatesFile.self, "candidates")
        // whole numbers written as 3.0 and 2e0 are read as 3 and 2 (the engine's json_int reads them so too)
        XCTAssertEqual(f.numbering?["m3f9a2c"]?.wrappedValue, 3)
        XCTAssertTrue(f.candidates.contains { $0.number == 2 })
        XCTAssertTrue(f.candidates.contains { $0.chain != nil })
        XCTAssertTrue(f.candidates.contains { $0.melody?.pitch_fix != nil })
        XCTAssertFalse(f.numbers.isEmpty)
    }

    /// ai_marks.json is read entry by entry (a broken one is skipped) and never written by the app.
    func testAIMarks() throws {
        let data = try fixture("ai_marks")
        let f = try JSONDecoder().decode(AIMarksFile.self, from: data)
        let raw = try XCTUnwrap(try tree(data) as? [String: Any])
        let rows = try XCTUnwrap(raw["marks"] as? [[String: Any]])
        XCTAssertEqual(f.marks.map(\.id), rows.compactMap { $0["id"] as? String })
        XCTAssertFalse(f.marks.isEmpty)
    }

    func testStemsMelodyAndTempo() throws {
        let stems = try roundTrip(StemsFile.self, "stems")
        XCTAssertLessThan(stems.present.count, stems.parts.count, "the fixture has parts that cannot be played")
        XCTAssertFalse(stems.present.isEmpty)
        XCTAssertEqual(stems.source?.execution_provider, "DmlExecutionProvider")
        XCTAssertEqual(stems.source?.cpu_fallback, false)
        let melody = try roundTrip(MelodyFile.self, "melody")
        XCTAssertTrue(melody.tracks.contains { $0.contour?.contains { $0 == nil } == true })
        let tempo = try roundTrip(TempoFile.self, "tempo")
        XCTAssertNotNil(tempo.key)
        XCTAssertFalse((tempo.bars ?? []).isEmpty)
    }

    func testMasterAndCodec() throws {
        let master = try roundTrip(MasterFile.self, "master")
        XCTAssertFalse(master.file.isEmpty)
        let codec = try roundTrip(CodecFile.self, "codec")
        XCTAssertFalse(codec.versions.isEmpty)
    }

    func testCheckupSuggestionsAndDonors() throws {
        let checkup = try roundTrip(CheckupFile.self, "checkup")
        XCTAssertTrue(checkup.findings.contains { $0.msg != nil })
        XCTAssertTrue(checkup.findings.contains { !$0.isPlace })
        // an argument the engine wrote as null stays "nothing", and is written back as null
        XCTAssertTrue(checkup.findings.contains { $0.msg?.args.values.contains(.none) == true })
        let suggestions = try roundTrip(SuggestionsFile.self, "suggestions")
        XCTAssertTrue(suggestions.searches.contains { $0.isTone })
        let donors = try roundTrip(DonorsFile.self, "donors")
        XCTAssertTrue(donors.searches.contains { $0.donors.contains { $0.isFlagged } })
    }

    // MARK: - Link messages

    func testLinkMessages() throws {
        let all = try XCTUnwrap(try tree(try fixture("link-messages")) as? [String: Any])

        @discardableResult
        func check<T: Codable>(_ type: T.Type, _ key: String, whole: Bool = true, line: UInt = #line) throws -> T {
            let node = try XCTUnwrap(all[key], key, line: line)
            let data = try JSONSerialization.data(withJSONObject: node, options: [.fragmentsAllowed])
            let value = try JSONDecoder().decode(T.self, from: data)
            XCTAssertEqual(differences(try encoded(value), node, whole: whole), [], key, line: line)
            return value
        }

        try check(LinkServerInfo.self, "server_info")
        try check(LinkPairRequest.self, "pair_request")
        try check(LinkPairResponse.self, "pair_response")
        try check(LinkPairedDevice.self, "paired_device")
        try check(LinkProjectSummary.self, "project_summary")
        try check([LinkProjectSummary].self, "project_summaries")
        try check(LinkAsset.self, "asset")
        try check(LinkPeaks.self, "peaks")
        // the state carries the engine's files inside it, so it is a part of the fixture like they are
        let state = try check(LinkProjectState.self, "project_state", whole: false)
        XCTAssertNotNil(state.lyrics)
        XCTAssertNotNil(state.master)
        XCTAssertNotNil(state.peaks)
        let minimal = try check(LinkProjectState.self, "project_state_minimal", whole: false)
        XCTAssertNil(minimal.lyrics)
        XCTAssertNil(minimal.peaks)
        let batch = try check(LinkOpBatchRequest.self, "op_batch_request")
        XCTAssertEqual(Set(batch.ops.map(\.type.rawValue)),
                       ["add_mark", "update_mark", "delete_mark", "choose_candidate", "reopen_mark", "archive_candidate",
                        "request_ai", "trigger_render", "trigger_master"], "every kind of op is in the fixture")
        let answer = try check(LinkOpBatchResponse.self, "op_batch_response")
        XCTAssertEqual(Set(answer.receipts.map(\.status)), ["applied", "duplicate", "rejected"])
        let events = try check([LinkEvent].self, "events")
        XCTAssertEqual(events.map(\.event), ["hello", "changed", "ping"])
        try check(MobileReceiptsFile.self, "mobile_receipts")

        let text = try XCTUnwrap(all["pairing_url"] as? String)
        let payload = try XCTUnwrap(LinkPairingPayload(url: try XCTUnwrap(URL(string: text))))
        XCTAssertEqual(payload.urlString, text)
        XCTAssertTrue(LinkValidation.isTailscaleHost(payload.host))
    }

    /// Every fixture is covered by a test above: a new file in the folder fails here until it is.
    func testEveryFixtureIsCovered() throws {
        let covered: Set<String> = [
            "marks", "app", "session", "project-song", "project-song-from-beat", "project-beat", "lyrics", "candidates",
            "ai_marks", "stems", "melody", "tempo", "master", "codec", "checkup", "suggestions", "donors", "link-messages",
            "beat", "beat_proposals",
        ]
        let dir = Self.contract.appendingPathComponent("fixtures")
        let found = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
        XCTAssertEqual(Set(found), covered)
    }

    // MARK: - analysis golden

    /// A test signal that is the same sample for sample in Swift and in Rust: integer steps and exact float32
    /// values only (no sin, whose last bit differs between maths libraries). Left: noise at 1/32 plus a 1 kHz
    /// square wave at 0.25; right: other noise at 1/32; one click on both.
    static func goldenSignal(frames: Int) -> [Float] {
        var state: UInt32 = 20_261_214
        func next() -> Float {
            state = state &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: state) >> 8) / 8_388_608
        }
        var out: [Float] = []
        out.reserveCapacity(frames * 2)
        for f in 0..<frames {
            let a = next(), b = next()
            let square: Float = (f / 24) % 2 == 0 ? 0.25 : -0.25
            let click: Float = f == 5000 ? 0.5 : 0
            out.append(a / 32 + square + click)
            out.append(b / 32 + click)
        }
        return out
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The colours the app really draws: a spectrogram of one row holding every level, drawn into sRGB pixels.
    private func drawnRamp(dark: Bool) throws -> [UInt8] {
        let sp = Spectrogram(levels: Data((0...255).map { UInt8($0) }), width: 256, hop: 256, sampleRate: 48000, rows: 1,
                             fMin: 40, fMax: 20000, timeOffset: 0)
        let image = try XCTUnwrap(sp.image(dark: dark))
        var pixels = [UInt8](repeating: 0, count: 256 * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try pixels.withUnsafeMutableBytes { buf in
            let ctx = try XCTUnwrap(CGContext(data: buf.baseAddress, width: 256, height: 1, bitsPerComponent: 8, bytesPerRow: 256 * 4,
                                              space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 256, height: 1))
        }
        var rgb: [UInt8] = []
        for i in 0..<256 {
            rgb.append(pixels[i * 4])
            rgb.append(pixels[i * 4 + 1])
            rgb.append(pixels[i * 4 + 2])
        }
        return rgb
    }

    /// The table `Spectrogram.image` builds, written out again here from the same stops and curve.
    private func rampTable(dark: Bool) -> [UInt8] {
        let stops = Spectrogram.defaultStops(dark: dark)
        var table: [UInt8] = []
        for i in 0..<256 {
            let t = pow(Double(i) / 255, dark ? 1.7 : 1.15) * Double(stops.count - 1)
            let k = min(Int(t), stops.count - 2), f = t - Double(k)
            let (a, b) = (stops[k], stops[k + 1])
            let mixed: [Double] = [a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f]
            for v in mixed { table.append(UInt8(max(0, min(255, v.rounded())))) }
        }
        return table
    }

    func testAnalysisGolden() throws {
        let frames = 8300, sampleRate = 48000.0
        let signal = Self.goldenSignal(frames: frames)
        let pcm = PCM(frames: frames, channels: 2, sampleRate: sampleRate,
                      data: signal.withUnsafeBufferPointer { Data(buffer: $0) })
        let peaks = Peaks(pcm)
        let sp = try XCTUnwrap(Spectrogram.compute(pcm))
        XCTAssertEqual(sp.width, (frames - 2048) / 256 + 1)
        XCTAssertEqual(sp.rows, 256)

        // the colours drawn are the table's, to the last bit: so the table is what the Windows core must match
        for dark in [true, false] {
            XCTAssertEqual(try drawnRamp(dark: dark), rampTable(dark: dark), dark ? "dark ramp" : "light ramp")
        }

        let about = "What the Mac app's own code gives for the test signal in ContractFixtureTests.goldenSignal. "
            + "Written by `AFTERTAKE_WRITE_GOLDEN=1 swift test --filter ContractFixtureTests`; do not edit by hand."
        let signalPart: [String: Any] = ["frames": frames, "channels": 2, "sample_rate": sampleRate, "seed": 20_261_214]
        let mins: [Double] = peaks.mins.map { Double($0) }
        let maxs: [Double] = peaks.maxs.map { Double($0) }
        let peaksPart: [String: Any] = [
            "frames": peaks.frames, "block_size": peaks.blockSize, "top": Double(peaks.top), "mins": mins, "maxs": maxs,
        ]
        let levels: String = Self.hex([UInt8](sp.levels))
        var spectrogramPart: [String: Any] = ["frames": frames, "sample_rate": sampleRate, "width": sp.width, "rows": sp.rows]
        spectrogramPart["hop"] = sp.hop
        spectrogramPart["f_min"] = sp.fMin
        spectrogramPart["f_max"] = sp.fMax
        spectrogramPart["time_offset"] = sp.timeOffset
        spectrogramPart["levels"] = levels
        let rampPart: [String: Any] = ["dark": Self.hex(rampTable(dark: true)), "light": Self.hex(rampTable(dark: false))]
        let made: [String: Any] = [
            "about": about, "signal": signalPart, "peaks": peaksPart, "spectrogram": spectrogramPart, "ramp": rampPart,
        ]
        let url = Self.contract.appendingPathComponent("golden/analysis.json")
        if ProcessInfo.processInfo.environment["AFTERTAKE_WRITE_GOLDEN"] == "1" {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = try JSONSerialization.data(withJSONObject: made, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            data.append(0x0A)
            try data.write(to: url, options: .atomic)
        }
        let kept = try tree(try Data(contentsOf: url))
        let now = try tree(try JSONSerialization.data(withJSONObject: made))
        XCTAssertEqual(differences(now, kept, whole: true), [], "contract/golden/analysis.json is not what this app computes")
    }
}
