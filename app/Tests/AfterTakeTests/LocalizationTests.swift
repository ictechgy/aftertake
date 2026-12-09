import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// The app speaks Korean, English, Japanese and Chinese (Simplified). These tests read the String Catalog itself
/// (the test bundle has no translations, so lookups would just return the Korean key).
final class LocalizationTests: XCTestCase {
    private var catalog: [String: Any] {
        get throws {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Localizable.xcstrings")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        }
    }

    func testEveryStringHasEveryLanguage() throws {
        let strings = try XCTUnwrap(try catalog["strings"] as? [String: [String: Any]])
        XCTAssertGreaterThan(strings.count, 300)
        for (key, entry) in strings where entry["extractionState"] as? String != "stale" && entry["shouldTranslate"] as? Bool != false {
            let locs = entry["localizations"] as? [String: [String: Any]] ?? [:]
            for lang in ["en", "ja", "zh-Hans"] {
                let unit = locs[lang]?["stringUnit"] as? [String: String]
                XCTAssertEqual(unit?["state"], "translated", "\(lang) missing for \(key)")
                XCTAssertFalse((unit?["value"] ?? "").contains(where: { ("가"..."힣").contains($0) }), "\(lang) still Korean: \(key)")
            }
        }
    }

    /// Every key the engine writes into a finding has text here; an unknown one falls back to the engine's Korean.
    func testFindingsAreWordedFromTheirKeys() throws {
        let keys = ["sibilance", "level.louder", "level.quieter", "stereo", "clipping", "clipping.song", "resonance",
                    "top", "ending.word", "ending.abrupt", "pitch.low", "pitch.high"]
        for k in keys { XCTAssertNotNil(FindingText.text(FindingMsg(key: k)), k) }
        let json = #"""
        {"id":"pitch-11.8","check":"pitch","scope":"place","start":11.7,"end":12.0,"score":64,"kind":"melody",
         "title":"「부계정으로」 음정이 조금 낮음","detail":"G3보다 64센트 낮음 (반음 = 100센트)",
         "msg":{"key":"pitch.low","args":{"word":"부계정으로","note":"G3","cents":64,"tuning":0}}}
        """#
        let f = try JSONDecoder().decode(Finding.self, from: Data(json.utf8))
        XCTAssertEqual(f.shownTitle, f.title)              // in Korean the app says what the engine says
        XCTAssertEqual(f.shownDetail, f.detail)
        var unknown = f
        unknown.msg = FindingMsg(key: "something.new")
        XCTAssertEqual(unknown.shownTitle, f.title)         // a newer engine's key: its Korean text
        // a section the importer named is translated, a name of the song's own passes through
        XCTAssertEqual(Names.section("2절"), "2절")
        XCTAssertEqual(Names.section("[Rap]"), "[Rap]")
        XCTAssertEqual(Names.part("guitar", fallback: "?"), "기타")
    }
}
