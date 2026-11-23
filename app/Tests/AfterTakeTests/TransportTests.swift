import XCTest
@testable import AfterTake

/// The transport: 처음으로 (the button and Home).
final class TransportTests: ProjectTestCase {
    func testHomeGoesBackToTheStartAndEndsALoopElsewhere() throws {
        let d = try makeProject("home")
        let model = AppModel()
        model.open(d)
        let timeline = TimelineContentView(model: model)
        model.seek(0.6)
        XCTAssertEqual(model.cursor, 0.6, accuracy: 1e-9)
        press(115, on: timeline)                                     // Home
        XCTAssertEqual(model.cursor, 0, accuracy: 1e-9)
        // looping a stretch that does not hold 0:00: going to the start ends the loop, as any move outside it does
        model.selection = 0.5...0.8
        model.looping = true
        model.goToStart()
        XCTAssertEqual(model.cursor, 0, accuracy: 1e-9)
        XCTAssertFalse(model.looping)
    }

    func testGoingToTheStartScrollsTheTimelineThereAtTheSameZoom() throws {
        let d = try makeProject("home-view")
        let model = AppModel()
        model.open(d)
        wait { model.loadedSlots.contains(0) }                   // the song read: the view fits it once, then not again
        let view = TimelineContainer(model: model)
        view.frame = NSRect(x: 0, y: 0, width: 1200, height: 400)
        view.layout()
        settle()
        let c = view.content
        c.zoom(by: 4, around: c.x(0.9))                          // zoomed in near the end
        XCTAssertGreaterThan(c.viewStart, 0.1)
        let zoom = c.pps
        model.goToStart()
        settle()
        XCTAssertEqual(c.viewStart, 0, accuracy: 1e-9)
        XCTAssertEqual(c.pps, zoom, accuracy: 1e-9, "the zoom stays")
    }
}
