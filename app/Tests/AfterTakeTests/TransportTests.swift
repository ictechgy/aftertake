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

    /// An open marker: its fixed versions sit under the original, 차이 under them, then the two spectrograms
    /// (원본 over the compared one); 음표 and the instruments follow and are reached by scrolling.
    func testTimelineLayoutStacksAnOpenMarkersLanes() {
        for size in [CGSize(width: 960, height: 540), CGSize(width: 1440, height: 850)] {
            var layout = TimelineLayout(bounds: CGRect(origin: .zero, size: size), showSpectrum: true, stemCount: 4,
                                        gutter: TimelineLayout.gutterStems, noteRows: 16, takeCount: 4, pairedSpectrum: true)
            XCTAssertEqual(layout.overviewLane.minY, 0)
            XCTAssertEqual(layout.overviewLane.height, TimelineLayout.overviewIdeal)
            XCTAssertEqual(layout.rulerLane.minY, TimelineLayout.overviewIdeal)
            XCTAssertEqual(layout.markersLane.minY, TimelineLayout.overviewIdeal + TimelineLayout.ruler)
            XCTAssertEqual(layout.sectionsLane.minY, TimelineLayout.pinned)
            XCTAssertEqual(layout.lyricsLane.minY, TimelineLayout.pinned + TimelineLayout.sections)
            XCTAssertEqual(layout.wave.minY, TimelineLayout.pinned + TimelineLayout.sections + TimelineLayout.lyrics)
            XCTAssertGreaterThanOrEqual(layout.wave.height, TimelineLayout.waveMin)
            XCTAssertEqual(layout.takeHeaderRect.minY, layout.wave.maxY)
            for i in 0..<4 {
                XCTAssertEqual(layout.takeRect(i).height, TimelineLayout.takeRow)
                XCTAssertEqual(layout.takeRect(i).minY, layout.takeHeaderRect.maxY + CGFloat(i) * TimelineLayout.takeRow)
            }
            XCTAssertEqual(layout.diffRect.minY, layout.takeRect(3).maxY)
            let lanes = layout.spectroLanes
            XCTAssertEqual(lanes.count, 2)
            XCTAssertEqual(lanes[0].minY, layout.diffRect.maxY)
            XCTAssertEqual(lanes[1].minY, lanes[0].maxY)
            XCTAssertGreaterThanOrEqual(lanes[0].height, 100)
            XCTAssertEqual(layout.notesLane.minY, lanes[1].maxY)
            XCTAssertGreaterThan(layout.stemRect(0).minY, layout.notesLane.maxY - 0.5)
            // the instruments are below the fold, and scrolling to the bottom brings the last one in
            XCTAssertGreaterThan(layout.maxScrollY, 0)
            layout.scrollY = layout.maxScrollY
            XCTAssertLessThanOrEqual(layout.stemRect(3).maxY, size.height + 0.5)
        }
        // one spectrogram while nothing is compared, folded to a strip when it is off
        let single = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1440, height: 850), showSpectrum: true, stemCount: 0,
                                    gutter: TimelineLayout.gutterStems, noteRows: 0, takeCount: 0, pairedSpectrum: false)
        XCTAssertEqual(single.spectroLanes.count, 1)
        let folded = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1440, height: 850), showSpectrum: false, stemCount: 0,
                                    gutter: TimelineLayout.gutterStems, noteRows: 0)
        XCTAssertTrue(folded.spectroLanes.isEmpty)
        XCTAssertEqual(folded.spectroFoldLane.height, TimelineLayout.spectroFold)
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
                // the pinned top area: overview, ruler, markers (sections & lyrics scroll below)
                XCTAssertEqual(layout.overviewLane.minY, 0)
                XCTAssertEqual(layout.rulerLane.minY, TimelineLayout.overviewIdeal)
                XCTAssertEqual(layout.markersLane.maxY, TimelineLayout.pinned)
                XCTAssertEqual(layout.wave.minY, TimelineLayout.pinned + TimelineLayout.sections + TimelineLayout.lyrics)

                // Every stem has easy-to-hit height and is reachable between pinned markers and window bottom
                for i in 0..<12 {
                    layout.scrollY = 0
                    let stem = layout.stemRect(i)
                    XCTAssertGreaterThanOrEqual(stem.height, 26)
                    layout.scrollY = min(layout.maxScrollY, max(0, stem.minY - layout.pinnedHeight))
                    let scrolledStem = layout.stemRect(i)
                    XCTAssertGreaterThanOrEqual(scrolledStem.minY, layout.pinnedHeight - 0.5)
                    XCTAssertLessThanOrEqual(scrolledStem.maxY, size.height + 0.5)
                }

                // Scrolling to bottom reveals the entire spectrogram below pinned lanes
                layout.scrollY = layout.maxScrollY
                XCTAssertEqual(layout.overviewLane.minY, 0)
                XCTAssertEqual(layout.markersLane.maxY, TimelineLayout.pinned)
                XCTAssertGreaterThanOrEqual(layout.spectro.minY, layout.pinnedHeight)
                XCTAssertLessThanOrEqual(layout.spectro.maxY, size.height + 0.5)
            }
        }
    }

    func testLoudnessReferenceRangeCentersShortLoopsAndClamps() {
        // 1. Long loop stays unchanged.
        XCTAssertEqual(
            AppModel.loudnessReferenceRange(loopRange: 5.0...10.0, cursor: 6.0, duration: 30.0),
            5.0...10.0
        )
        // 2. Short loop expands centered to 3.0 s.
        let mid = AppModel.loudnessReferenceRange(loopRange: 10.0...10.2, cursor: 10.0, duration: 30.0)
        XCTAssertEqual(mid.lowerBound, 8.6, accuracy: 1e-9)
        XCTAssertEqual(mid.upperBound, 11.6, accuracy: 1e-9)
        // 3. Short loop near start clamps to 0...3.0.
        let start = AppModel.loudnessReferenceRange(loopRange: 0.2...0.4, cursor: 0.2, duration: 30.0)
        XCTAssertEqual(start.lowerBound, 0.0, accuracy: 1e-9)
        XCTAssertEqual(start.upperBound, 3.0, accuracy: 1e-9)
        // 4. Short loop near end clamps to (duration - 3.0)...duration.
        let end = AppModel.loudnessReferenceRange(loopRange: 29.4...29.8, cursor: 29.5, duration: 30.0)
        XCTAssertEqual(end.lowerBound, 27.0, accuracy: 1e-9)
        XCTAssertEqual(end.upperBound, 30.0, accuracy: 1e-9)
        // 5. No loop keeps ±2 s fallback; song shorter than 3.0 s returns 0...duration.
        let fallback = AppModel.loudnessReferenceRange(loopRange: nil, cursor: 5.0, duration: 30.0)
        XCTAssertEqual(fallback.lowerBound, 3.0, accuracy: 1e-9)
        XCTAssertEqual(fallback.upperBound, 7.0, accuracy: 1e-9)
        let shortSong = AppModel.loudnessReferenceRange(loopRange: 0.5...0.7, cursor: 0.5, duration: 2.0)
        XCTAssertEqual(shortSong.lowerBound, 0.0, accuracy: 1e-9)
        XCTAssertEqual(shortSong.upperBound, 2.0, accuracy: 1e-9)
        // 6. Out-of-range and non-finite cursor clamp safely inside duration.
        let pastEnd = AppModel.loudnessReferenceRange(loopRange: nil, cursor: 40.0, duration: 30.0)
        XCTAssertEqual(pastEnd.lowerBound, 28.0, accuracy: 1e-9)
        XCTAssertEqual(pastEnd.upperBound, 30.0, accuracy: 1e-9)
        let infCursor = AppModel.loudnessReferenceRange(loopRange: nil, cursor: .infinity, duration: 30.0)
        XCTAssertEqual(infCursor.lowerBound, 0.0, accuracy: 1e-9)
        XCTAssertEqual(infCursor.upperBound, 2.0, accuracy: 1e-9)
        let nanCursor = AppModel.loudnessReferenceRange(loopRange: nil, cursor: .nan, duration: 30.0)
        XCTAssertEqual(nanCursor.lowerBound, 0.0, accuracy: 1e-9)
        XCTAssertEqual(nanCursor.upperBound, 2.0, accuracy: 1e-9)
    }

    func testTimelineLayoutAxisOverridesClampAndIgnoreNonFinite() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let base = TimelineLayout(bounds: bounds, showSpectrum: true, stemCount: 4)
        let nonFinite = TimelineLayout(
            bounds: bounds,
            showSpectrum: true,
            stemCount: 4,
            overviewOverride: .nan,
            waveOverride: .infinity,
            spectroOverride: -.infinity,
            stemRowOverride: .nan
        )
        XCTAssertEqual(nonFinite.overviewHeight, base.overviewHeight)
        XCTAssertEqual(nonFinite.wave.height, base.wave.height)
        XCTAssertEqual(nonFinite.spectro.height, base.spectro.height)
        XCTAssertEqual(nonFinite.stemRow, base.stemRow)

        let low = TimelineLayout(
            bounds: bounds,
            showSpectrum: true,
            stemCount: 4,
            overviewOverride: 10,
            waveOverride: 10,
            spectroOverride: 10,
            stemRowOverride: 5
        )
        XCTAssertEqual(low.overviewHeight, TimelineLayout.overviewDragMin)
        XCTAssertEqual(low.wave.height, TimelineLayout.waveDragMin)
        XCTAssertEqual(low.spectro.height, TimelineLayout.spectroDragMin)
        XCTAssertEqual(low.stemRow, TimelineLayout.stemRowDragMin)

        let high = TimelineLayout(
            bounds: bounds,
            showSpectrum: true,
            stemCount: 4,
            overviewOverride: 999,
            waveOverride: 999,
            spectroOverride: 999,
            stemRowOverride: 999
        )
        XCTAssertEqual(high.overviewHeight, TimelineLayout.overviewDragMax)
        XCTAssertEqual(high.wave.height, TimelineLayout.waveDragMax)
        XCTAssertEqual(high.spectro.height, TimelineLayout.spectroDragMax)
        XCTAssertEqual(high.stemRow, TimelineLayout.stemRowDragMax)

        let lowWin = TimelineLayout(
            bounds: CGRect(x: 0, y: 0, width: 960, height: 460),
            showSpectrum: true,
            overviewOverride: 220
        )
        XCTAssertEqual(lowWin.overviewHeight, 460 - TimelineLayout.detailMinRoom)
    }

    @MainActor
    func testWorkbenchLayoutResetAndDefaultsIsolation() {
        let keys = [
            "showLyrics",
            "workbench.gutterWidth",
            "workbench.inspectorWidth",
            "workbench.overviewHeight",
            "workbench.waveHeight",
            "workbench.spectroHeight",
            "workbench.stemRowHeight",
        ]
        let before = keys.map { UserDefaults.standard.object(forKey: $0) }
        let model = AppModel()
        XCTAssertTrue(model.showLyrics)
        XCTAssertFalse(model.hasCustomWorkbenchLayout)

        model.showLyrics = false
        model.timelineGutterWidth = 999
        XCTAssertEqual(model.timelineGutterWidth, TimelineLayout.gutterMax)
        model.rightPanelWidth = 100
        XCTAssertEqual(model.rightPanelWidth, TimelineLayout.inspectorMin)
        model.overviewHeightOverride = 140
        model.waveHeightOverride = 180
        model.spectroHeightOverride = 240
        model.stemRowHeightOverride = 48
        XCTAssertTrue(model.hasCustomWorkbenchLayout)

        model.resetWorkbenchLayoutSizes()
        XCTAssertFalse(model.hasCustomWorkbenchLayout)
        XCTAssertEqual(model.timelineGutterWidth, TimelineLayout.gutterPlain)
        XCTAssertEqual(model.rightPanelWidth, TimelineLayout.inspectorDefault)
        XCTAssertNil(model.overviewHeightOverride)
        XCTAssertNil(model.waveHeightOverride)
        XCTAssertNil(model.spectroHeightOverride)
        XCTAssertNil(model.stemRowHeightOverride)

        let after = keys.map { UserDefaults.standard.object(forKey: $0) }
        for (idx, key) in keys.enumerated() {
            XCTAssertEqual(after[idx] as? NSObject, before[idx] as? NSObject, "UserDefaults key \(key) changed under test")
        }
    }
}
