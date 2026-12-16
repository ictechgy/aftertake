import XCTest
@testable import AfterTake

final class BeatScheduleContractTests: XCTestCase {
    private struct Golden: Decodable {
        struct Event: Decodable, Equatable {
            let row: String
            let step, frame: Int
        }

        struct Mix: Decodable {
            let gain_db, pan, room_send: Float
        }

        let document: BeatDocument
        let sample_rate, frames_per_step: Double
        let section_boundaries: [Int]
        let events: [Event]
        let mix: [String: Mix]
    }

    func testMultiBarPatternFillAndCanonicalMix() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("contract/golden/beat-schedule.json")
        let golden = try JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
        XCTAssertNil(golden.document.mixer)
        let snapshot = BeatScheduler().build(golden.document.sanitized())
        XCTAssertEqual(BeatScheduler.sampleRate, golden.sample_rate)
        XCTAssertEqual(snapshot.stepFrames, golden.frames_per_step)
        XCTAssertEqual(snapshot.sectionStarts, golden.section_boundaries)
        XCTAssertEqual(snapshot.lengthFrames, golden.section_boundaries.last)
        let events = snapshot.events.map { event in
            Golden.Event(row: snapshot.rowIDs[Int(event.row)], step: Int(event.step), frame: event.frame)
        }
        XCTAssertEqual(events, golden.events)

        // Check the compiled faders, including the keys and bass parts and the additional instrument.
        XCTAssertEqual(Set(snapshot.rowIDs), Set(golden.mix.keys))
        XCTAssertEqual(snapshot.renderPlan.rows.count, snapshot.rowIDs.count)
        for (index, id) in snapshot.rowIDs.enumerated() {
            let expected = try XCTUnwrap(golden.mix[id])
            let row = snapshot.renderPlan.rows[index]
            let (left, right) = beatPan(expected.pan)
            XCTAssertEqual(row.gain, beatLinearGain(expected.gain_db), accuracy: 1e-6, id)
            XCTAssertEqual(row.panL, left, accuracy: 1e-6, id)
            XCTAssertEqual(row.panR, right, accuracy: 1e-6, id)
            XCTAssertEqual(row.room, expected.room_send, accuracy: 1e-6, id)
        }
    }
}
