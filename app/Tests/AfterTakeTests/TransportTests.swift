import XCTest
@testable import AfterTake
@testable import AfterTakeCore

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

    func testTimelineLayoutKeepsSpectrogramAnd12StemsAccessibleOnSmallWindows() {
        let sizes = [
            CGSize(width: 960, height: 540),
            CGSize(width: 1100, height: 760),
        ]
        for size in sizes {
            for noteRows in [0, 16] {
                var layout = TimelineLayout(
                    bounds: CGRect(origin: .zero, size: size),
                    showSpectrum: true,
                    stemCount: 12,
                    gutter: TimelineLayout.gutterStems,
                    noteRows: noteRows
                )
                XCTAssertGreaterThanOrEqual(layout.spectro.height, TimelineLayout.spectroMin)
                XCTAssertGreaterThanOrEqual(layout.wave.height, TimelineLayout.waveMin)
                if size.height == 540 || noteRows > 0 {
                    XCTAssertGreaterThan(layout.maxScrollY, 0)
                }
                XCTAssertEqual(layout.rulerLane.minY, 0)
                XCTAssertEqual(layout.lyricsLane.minY, TimelineLayout.ruler)

                // Every stem has easy-to-hit height and is reachable between pinned lyrics and window bottom
                for i in 0..<12 {
                    layout.scrollY = 0
                    let stem = layout.stemRect(i)
                    XCTAssertGreaterThanOrEqual(stem.height, 26)
                    layout.scrollY = min(layout.maxScrollY, max(0, stem.minY - layout.lyricsLane.maxY))
                    let scrolledStem = layout.stemRect(i)
                    XCTAssertGreaterThanOrEqual(scrolledStem.minY, layout.lyricsLane.maxY - 0.5)
                    XCTAssertLessThanOrEqual(scrolledStem.maxY, size.height + 0.5)
                }

                // Scrolling to bottom reveals the entire spectrogram below pinned lanes
                layout.scrollY = layout.maxScrollY
                XCTAssertEqual(layout.rulerLane.minY, 0)
                XCTAssertEqual(layout.lyricsLane.minY, TimelineLayout.ruler)
                XCTAssertGreaterThanOrEqual(layout.spectro.minY, layout.lyricsLane.maxY)
                XCTAssertLessThanOrEqual(layout.spectro.maxY, size.height + 0.5)
            }
        }
    }
}
