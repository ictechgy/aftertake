import AVFoundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

final class ReleaseChecklistTests: XCTestCase {
    private var master: MasterFile {
        let levels = MasterFile.Level(i: -14, tp: -1.2)
        let loudness = MasterFile.Loudness(on: true, target: -14, ceiling: -1, before: levels,
                                            gain_db: 0, after: levels, stopped_by_peak: false)
        return MasterFile(file: "master.wav", created: "", duration: 8, inputs: .init(fixes: [], settings: .init()),
                          changed: [], loudness: loudness, warnings: [])
    }

    private var codec: CodecFile {
        let services = [("apple", "AAC", 256), ("youtube", "Opus", 128), ("spotify", "Vorbis", 96)]
        return CodecFile(recipe: CodecFile.currentRecipe, created: "", master_file: master.file, sample_rate: 48000,
                         channels: 2, versions: services.map { id, name, rate in
            .init(preset: id, service: id, codec: name, kbps: rate, file: id + ".f32", tp: -0.4,
                  overs: .init(samples: 0, count: 0, places: []))
        })
    }

    private func summary(_ m: MasterFile?, _ c: CodecFile?, fix: Candidate? = nil, stale: Bool = false,
                         comparison: SimilarityResult? = nil) -> ReleaseChecklist {
        ReleaseChecklist(checkup: m == nil ? nil : .init(checks: [], findings: []), remaining: 0,
                         chosen: [fix], stale: false, master: m, outdated: stale, codec: c, comparison: comparison)
    }

    func testCleanMasterAndFix() throws {
        var fix = Candidate(id: "a", label: "", file: "a.wav", melody: .init(kept: true))
        fix.seams = []
        let s = summary(master, codec, fix: fix)
        XCTAssertEqual(s.checkup, .checked)
        XCTAssertEqual(s.quality, .checked)
        XCTAssertEqual(s.loudness, .checked)
        XCTAssertEqual(s.codec, .checked)
        XCTAssertEqual(s.license, .checked)
        XCTAssertEqual(s.comparison, .pending)
    }

    func testMissingOrOutdatedEvidence() {
        let s = ReleaseChecklist(checkup: nil, remaining: 0, chosen: [], stale: false, master: nil,
                                 outdated: false, codec: nil, comparison: nil)
        XCTAssertEqual([s.checkup, s.quality, s.loudness, s.codec, s.license, s.comparison],
                       Array(repeating: .pending, count: 6))
        let old = summary(master, codec, fix: Candidate(id: "old", label: "", file: "old.wav"), stale: true)
        XCTAssertEqual(old.quality, .pending)
        XCTAssertEqual(old.loudness, .pending)
        XCTAssertEqual(old.codec, .pending)
        XCTAssertEqual(old.license, .pending)
        var partial = codec
        partial.versions.removeLast()
        XCTAssertEqual(summary(master, partial).codec, .pending)
        partial = codec
        partial.master_file = "previous.wav"
        XCTAssertEqual(summary(master, partial).codec, .pending)
    }

    func testResearchWeightsAndFixWarnings() throws {
        var m = master
        let provenance = #"{"provider":"mlx","model":"htdemucs","weights_license":"research only (#327)","commercial_safe":false,"used_stems":["drums"]}"#
        m.stem_provenance = try JSONDecoder().decode(MasterFile.StemProvenance.self, from: Data(provenance.utf8))
        let loaded = try JSONDecoder().decode(MasterFile.self, from: JSONEncoder().encode(m))
        let data = #"{"id":"a","label":"fix","file":"fix.wav","melody":{"kept":false},"seams":[{"at":1,"kind":"drop","db":3}]}"#
        let fix = try JSONDecoder().decode(Candidate.self, from: Data(data.utf8))
        let s = summary(loaded, codec, fix: fix)
        XCTAssertEqual(s.license, .review)
        XCTAssertEqual(s.quality, .review)
        XCTAssertEqual(s.seamWarnings, 1)
        XCTAssertEqual(s.melodyWarnings, 1)
        m.stem_provenance?.commercial_safe = nil
        XCTAssertEqual(summary(m, codec).license, .review)
        // Wave B: the hybrid 4-stem split's SCNet-large (MIT weights, trained on MUSDB18-HQ) is named by its
        // licence alone, even when the record says nothing of commercial use
        m.stem_provenance?.model = "kim-melband-roformer+scnet-large"
        m.stem_provenance?.weights_license = "MIT (KimberleyJSN) + MIT/MUSDB18-HQ (SCNet)"
        XCTAssertEqual(summary(m, codec).license, .review)
        // Legacy Kim provenance without license_tier still classifies as dataset_notice (.review)
        m.stem_provenance?.weights_license = "MIT (KimberleyJSN)"
        m.stem_provenance?.model = "kim-melband-roformer"
        m.stem_provenance?.commercial_safe = true
        let kimSummary = summary(m, codec)
        XCTAssertEqual(kimSummary.license, .review)
        XCTAssertEqual(kimSummary.licenseTier, .datasetNotice)

        // Cleared external stems classify as .checked; unverified external classify as .pending
        m.stem_provenance = MasterFile.StemProvenance(
            provider: "external", model: nil, weights_license: nil,
            license_tier: "cleared", commercial_safe: true, used_stems: ["vocals"], used_in_master: true
        )
        XCTAssertEqual(summary(m, codec).license, .checked)
        m.stem_provenance?.license_tier = "unverified"
        m.stem_provenance?.commercial_safe = false
        XCTAssertEqual(summary(m, codec).license, .pending)
    }

    func testCodecOverAndMissedCeiling() {
        var c = codec, m = master
        m.loudness.after.tp = -0.1
        c.versions[0].overs.samples = 1
        XCTAssertEqual(summary(m, c).loudness, .review)
        XCTAssertEqual(summary(m, c).codec, .review)
        c.versions[0].overs.samples = 0
        c.versions[2].tp = 0.3
        XCTAssertEqual(summary(master, c).codec, .review)
    }

    func testDecodeListeningSpansAndRejectReplacedReference() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ref.wav")
        let json = #"""
        {"note":"후보 구간을 귀로 확인하는 도구예요. 표절·권리 판정을 대신하지 않아요.","candidates":[
          {"target_kind":"file","target_label":"ref","target_path":"\#(url.path)","self_start":1,"self_end":9,
           "ref_start":0.2,"ref_end":7.34,"duration":8,"transpose_semitones":3,"tempo_ratio":1.12,
           "melody_score":0.96,"harmony_score":0.8,"rhythm_score":0.7,"overall_score":0.865,"reason":"멜로디 윤곽 유사"}]}
        """#
        let result = try JSONDecoder().decode(SimilarityResult.self, from: Data(json.utf8))
        let hit = try XCTUnwrap(result.candidates.first)
        XCTAssertEqual(summary(master, codec, comparison: result).comparison, .review)
        XCTAssertEqual(hit.transpose_semitones, 3)
        XCTAssertEqual(hit.tempo_ratio, 1.12)
        XCTAssertEqual(hit.melody_score, 0.96)
        let fmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 64000))
        buf.frameLength = buf.frameCapacity
        try file.write(from: buf)
        file.close()
        XCTAssertEqual(try ReferenceAudio.player(for: hit).duration, 8, accuracy: 0.01)
        let other = root.appendingPathComponent("other.wav")
        try FileManager.default.moveItem(at: url, to: other)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
        XCTAssertThrowsError(try ReferenceAudio.player(for: hit))
    }

    func testLegacyBeatHashIsUnchanged() throws {
        let json = """
        {"schema_version":1,"tempo":120,"swing":0.5,"key":{"root":0,"mode":"major"},
        "tracks":[{"id":"kick","name":"Kick","sound":"kick","gain_db":0,"pan":0}],
        "sections":[{"id":"a","name":"One","bars":1,"pattern":{"bars":1,"hits":{}},"chords":[null],"mute":[]}],
        "keys":{"sound":"ep","rhythm":"comp","gain_db":0},"bass":{"sound":"808","rhythm":"kick","gain_db":0},
        "humanize":false,"seed":7,"updated":"old"}
        """
        let doc = try JSONDecoder().decode(BeatDocument.self, from: Data(json.utf8))
        XCTAssertEqual(BeatModel.hash(doc), "159074523662")
    }
}

@MainActor
final class ReleaseComparisonJobTests: ProjectTestCase {
    func testProjectJobReadsOnlyTheSelectedTargetAndCancels() throws {
        let project = try makeProject("query")
        let target = try makeProject("selected")
        let engine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("engine")
        let model = AppModel(engineDirectory: engine)
        model.open(project)
        defer { model.closeProject() }
        var received: SimilarityResult?
        model.compareSimilarity(projects: [target], audio: []) { result, error in
            XCTAssertNil(error)
            received = result
        }
        XCTAssertTrue(try XCTUnwrap(model.comparisonJob).cancellable)
        wait(15) { model.comparisonJob == nil }
        // The one-second synthetic songs are too short for any window, but still produce a report.
        XCTAssertTrue(try XCTUnwrap(received).candidates.isEmpty)
        XCTAssertTrue(received?.note.contains("귀로") == true)
        var cancelled = false
        model.compareSimilarity(projects: [], audio: [target.appendingPathComponent("audio.wav")]) { result, error in
            cancelled = result == nil && error == nil
        }
        model.cancelJob(try XCTUnwrap(model.comparisonJob).id)
        wait(10) { model.comparisonJob == nil }
        XCTAssertTrue(cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("suggestions.json").path))
    }
}
