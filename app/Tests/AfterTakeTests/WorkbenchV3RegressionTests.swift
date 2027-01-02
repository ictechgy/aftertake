import AppKit
import SwiftUI
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

final class WorkbenchV3RegressionTests: XCTestCase {
    private func luminance(_ c: NSColor) -> Double {
        let s = c.usingColorSpace(.sRGB) ?? c
        func ch(_ v: CGFloat) -> Double {
            let d = Double(v)
            return d <= 0.03928 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * ch(s.redComponent) + 0.7152 * ch(s.greenComponent) + 0.0722 * ch(s.blueComponent)
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let l1 = luminance(a), l2 = luminance(b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func resolved(_ c: NSColor, dark: Bool) -> NSColor {
        let ap = NSAppearance(named: dark ? .darkAqua : .aqua)!
        var out = c
        ap.performAsCurrentDrawingAppearance { out = c.usingColorSpace(.sRGB) ?? c }
        return out
    }

    func testThemeClearTokenAndContrast() {
        for dark in [false, true] {
            XCTAssertEqual(resolved(Theme.clear, dark: dark).alphaComponent, 0, accuracy: 0.0001)
        }
        // Light secondary text must clear WCAG AA (>= 4.5:1) on every light surface.
        let lightSub = resolved(Theme.sub, dark: false)
        for (name, bg) in [
            ("lcd", Theme.lcd),
            ("well", Theme.well),
            ("surface", Theme.surface),
            ("railBg", Theme.railBg),
            ("canvas", Theme.canvas),
        ] {
            let ratio = contrast(lightSub, resolved(bg, dark: false))
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "light sub on \(name) contrast \(ratio)")
        }
        // Dark badge ink (primaryInk) on waveNow clears WCAG AA.
        let badgeRatio = contrast(resolved(Theme.primaryInk, dark: true), resolved(Theme.waveNow, dark: true))
        XCTAssertGreaterThanOrEqual(badgeRatio, 4.5, "dark primaryInk on waveNow contrast \(badgeRatio)")
    }

    func testLayoutAxisBoundsAndMonotonicStemDragAndTallSpectrogram() {
        XCTAssertEqual(TimelineLayout.gutterMin, 148)
        XCTAssertEqual(TimelineLayout.inspectorMin, 328)

        let h650 = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1200, height: 650), showSpectrum: true, stemCount: 4)
        var h650Grow = h650
        h650Grow.stemRowOverride = 38
        XCTAssertEqual(h650Grow.wave.height, h650.wave.height, accuracy: 0.001)
        XCTAssertGreaterThan(h650Grow.stemRect(0).maxY, h650.stemRect(0).maxY)

        let h900 = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1200, height: 900), showSpectrum: true)
        let autoSpec = h900.spectro.height
        XCTAssertGreaterThan(autoSpec, TimelineLayout.spectroDragMax)
        var h900Drag = h900
        h900Drag.spectroOverride = autoSpec - 1
        XCTAssertEqual(h900Drag.spectro.height, autoSpec - 1, accuracy: 0.001)

        let paired = TimelineLayout(
            bounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
            showSpectrum: true,
            takeCount: 1,
            pairedSpectrum: true,
            spectroOverride: 90
        )
        XCTAssertEqual(paired.spectro.height, 180, accuracy: 0.001)

        let nonFinite = TimelineLayout(
            bounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
            showSpectrum: true,
            stemCount: 4,
            overviewOverride: .nan,
            waveOverride: .infinity,
            spectroOverride: -.infinity,
            stemRowOverride: .nan
        )
        let base = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1200, height: 800), showSpectrum: true, stemCount: 4)
        XCTAssertEqual(nonFinite.overviewHeight, base.overviewHeight)
        XCTAssertEqual(nonFinite.wave.height, base.wave.height)
        XCTAssertEqual(nonFinite.spectro.height, base.spectro.height)
        XCTAssertEqual(nonFinite.stemRow, base.stemRow)
    }

    func testEasyStageCompactAt48ptStaysInsideBounds() {
        let stage = EasyStage(bounds: CGRect(x: 0, y: 0, width: 960, height: 48), left: 196, width: 764, compact: true)
        XCTAssertEqual(stage.header, .zero)
        XCTAssertGreaterThanOrEqual(stage.wave.minY, 0)
        XCTAssertLessThanOrEqual(stage.wave.maxY, 48)
        XCTAssertGreaterThan(stage.wave.height, 20)
    }

    @MainActor
    func testTimelineResizeHitZonesStayHeaderScoped() {
        let model = AppModel()
        model.showDetailStage = true
        model.showSpectrum = true
        let view = TimelineContentView(model: model)
        view.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let L = view.layout
        let g = view.detailGutter

        // Time-axis side right past gutter must NOT arm gutter resize (0:00 markers remain editable).
        XCTAssertNil(view.hitResizeAxis(CGPoint(x: g + 2, y: L.markersLane.midY), L))
        // Header side of gutter DOES arm gutter resize.
        XCTAssertEqual(view.hitResizeAxis(CGPoint(x: g - 3, y: L.markersLane.midY), L)?.kind, .gutter)
        // Wave horizontal divider in time axis must NOT arm resize; inside gutter it DOES.
        XCTAssertNil(view.hitResizeAxis(CGPoint(x: g + 40, y: L.wave.maxY), L))
        XCTAssertEqual(view.hitResizeAxis(CGPoint(x: 40, y: L.wave.maxY), L)?.kind, .wave)
        // Spectro horizontal divider in time axis must NOT arm resize; inside gutter it DOES.
        XCTAssertNil(view.hitResizeAxis(CGPoint(x: g + 40, y: L.spectro.maxY), L))
        XCTAssertEqual(view.hitResizeAxis(CGPoint(x: 40, y: L.spectro.maxY), L)?.kind, .spectro)
        // Overview horizontal divider spans full width.
        XCTAssertEqual(view.hitResizeAxis(CGPoint(x: g + 80, y: L.overviewLane.maxY), L)?.kind, .overview)
    }

    @MainActor
    func testSavedSpectrogramHeightKeepsATallDragOverAReload() throws {
        let suite = "aftertake-workbench-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(AppModel.savedSpectroHeight(in: defaults))
        for (saved, loaded) in [(500.0, 500.0), (5000, 4096), (4096, 4096), (20, 90)] {
            defaults.set(saved, forKey: "workbench.spectroHeight")
            XCTAssertEqual(AppModel.savedSpectroHeight(in: defaults), CGFloat(loaded), "saved \(saved)")
        }
        for broken in [-1, -500, Double.nan, .infinity, -.infinity] {
            defaults.set(broken, forKey: "workbench.spectroHeight")
            XCTAssertNil(AppModel.savedSpectroHeight(in: defaults), "saved \(broken)")
        }
        // The window still has the last word on what was loaded.
        let low = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1200, height: 500), showSpectrum: true, spectroOverride: 4096)
        XCTAssertEqual(low.spectro.height, low.spectroDragMaxBound)
    }

    @MainActor
    func testWaveDividerAndTourRectWithTakesOpen() {
        let model = AppModel()
        model.showDetailStage = true
        let view = TimelineContentView(model: model)
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        view.frame = bounds
        var L = TimelineLayout(bounds: bounds, showSpectrum: true, stemCount: 2, takeCount: 2)
        func hit(_ y: CGFloat, x: CGFloat = 40) -> TimelineContentView.AxisResizeKind? {
            view.hitResizeAxis(CGPoint(x: x, y: y), L)?.kind
        }

        // At rest the fixed versions' header starts right at the waveform's bottom edge.
        XCTAssertEqual(L.takeHeaderRect.minY, L.wave.maxY)
        for y in [L.wave.maxY - 4, L.wave.maxY - 2, L.wave.maxY, L.wave.maxY + 2] { XCTAssertEqual(hit(y), .wave, "y \(y)") }
        XCTAssertNil(hit(L.wave.maxY, x: view.detailGutter + 40))
        for y in [L.wave.maxY + 3, L.takeHeaderRect.midY, L.takeHeaderRect.maxY - 1] { XCTAssertNil(hit(y), "header y \(y)") }
        XCTAssertEqual(L.visibleWaveRect, CGRect(x: L.gutter, y: L.wave.minY, width: 1000 - L.gutter, height: L.wave.height))

        // Scrolled a little: the waveform is cut off by the pinned lanes, its divider still moves with it.
        L.scrollY = 30
        XCTAssertEqual(L.clampedScrollY, 30)
        XCTAssertEqual(hit(L.wave.maxY), .wave)
        XCTAssertGreaterThanOrEqual(L.visibleWaveRect.minY, L.pinnedHeight)
        XCTAssertEqual(L.visibleWaveRect.maxY, L.takeHeaderRect.minY)

        // Stuck under the pinned lanes, the header covers what scrolls by: nothing is taken through its body.
        L = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1000, height: 420), showSpectrum: true, stemCount: 12, takeCount: 2)
        view.frame = L.bounds
        var stuck = 0
        for scroll in stride(from: CGFloat(0), through: L.maxScrollY, by: 3) {
            L.scrollY = scroll
            let header = L.takeHeaderRect
            if L.isTakeHeaderStuck {
                stuck += 1
                XCTAssertEqual(L.visibleWaveRect, .zero)
            }
            for y in stride(from: max(L.pinnedHeight, header.minY) + 2.5, to: header.maxY, by: 1) where y <= 420 {
                XCTAssertNil(hit(y), "scroll \(scroll), y \(y)")
            }
        }
        XCTAssertGreaterThan(stuck, 50)
        // The spectrogram's edge as it goes under the header: its upper half is the header's, its lower half a handle.
        L.scrollY = 0
        L.scrollY = L.spectro.maxY - L.pinnedHeight - TimelineLayout.takeHeader
        XCTAssertEqual(L.takeHeaderRect.maxY, L.spectro.maxY, accuracy: 0.001)
        XCTAssertNil(hit(L.spectro.maxY - 2))
        XCTAssertEqual(hit(L.spectro.maxY + 2), .spectro)
        XCTAssertEqual(hit(L.stemRect(0).maxY), .stemRow)
    }

    @MainActor
    func testSpotlightRailAnchorsPlaceCardBesideRail() {
        let size = CGSize(width: 1280, height: 800)
        let railDetail = CGRect(x: 6, y: 66, width: 52, height: 48)
        let railStems = CGRect(x: 6, y: 172, width: 52, height: 48)
        let anchors: [SpotlightTarget: CGRect] = [
            .stageControls: CGRect(x: 0, y: 56, width: 64, height: 220),
            .detailButton: railDetail,
            .stemsButton: railStems,
            .waveform: CGRect(x: 64, y: 56, width: 850, height: 744),
            .rightPanel: CGRect(x: 916, y: 56, width: 364, height: 744),
        ]
        let mark = SpotlightLayout.cutoutRect(for: .mark, anchors: anchors, in: size)
        XCTAssertEqual(mark.minY, 60, accuracy: 0.001)

        let detailCutout = SpotlightLayout.guideCutoutRect(for: .detailOpened, anchors: anchors, stemsInGutter: false, in: size)
        XCTAssertLessThanOrEqual(detailCutout.maxX, 70)
        let words = CGSize(width: SpotlightLayout.cardWidth, height: SpotlightLayout.cardEstimatedHeight)
        let detailOrigin = SpotlightLayout.guideCaptionOrigin(
            for: .detailOpened, cutout: detailCutout,
            cardSize: SpotlightLayout.guideForm(for: .detailOpened).cardSize(words: words), stemsInGutter: false, in: size)
        XCTAssertGreaterThanOrEqual(detailOrigin.x, detailCutout.maxX)

        let stageCutout = SpotlightLayout.cutoutRect(for: .stage, anchors: anchors, in: size)
        let stageOrigin = SpotlightLayout.captionOrigin(
            for: .stage, cutout: stageCutout, gesture: nil,
            cardSize: SpotlightLayout.form(for: .stage).cardSize(words: words), in: size)
        XCTAssertGreaterThanOrEqual(stageOrigin.x, stageCutout.maxX)
    }

    @MainActor
    func testSpectrogramBandBarFitsNarrowDetailWidths() {
        let model = AppModel()
        model.selection = 1.0...2.0
        model.selectionBand = 5000.0...9000.0
        let bar = SpectrogramBandBar(model: model)
        let compactHosting = NSHostingView(rootView: bar.bandBar(band: 5000.0...9000.0, compact: true))
        compactHosting.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(compactHosting.fittingSize.width, 220, "compact SpectrogramBandBar overflowed 220pt")
        let fullHosting = NSHostingView(rootView: bar.bandBar(band: 5000.0...9000.0, compact: false))
        fullHosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(fullHosting.fittingSize.width, compactHosting.fittingSize.width)
    }

    @MainActor
    func testTopBarRendersWithSpeedControlAt960pt() {
        let model = AppModel()
        let hosting = NSHostingView(rootView: TopBar(model: model))
        hosting.frame = CGRect(x: 0, y: 0, width: 960, height: 56)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(TopBar.speedMenuWidth, 64)
        XCTAssertLessThanOrEqual(hosting.frame.width, 960)
    }

    @MainActor
    func testTopBarFormatMetaHandlesValidAndOutOfRangeBpm() throws {
        XCTAssertEqual(TopBar.formatMeta(sampleRate: 48_000, duration: 185, bpm: 120.2), "48 kHz · 3:05 · 120 BPM")
        XCTAssertEqual(TopBar.formatMeta(sampleRate: 44_100, duration: 60, bpm: 128.6), "44.1 kHz · 1:00 · 129 BPM")

        // A BPM that is not a positive, Int-representable number is left out instead of trapping.
        for bpm in [1e20, Double(Int.max), .infinity, -.infinity, .nan, -120, 0, 0.2] {
            XCTAssertEqual(TopBar.formatMeta(sampleRate: 48_000, duration: 185, bpm: bpm), "48 kHz · 3:05", "bpm \(bpm)")
            XCTAssertNil(TopBar.formatMeta(sampleRate: nil, duration: 0, bpm: bpm), "bpm \(bpm)")
        }

        for duration in [Double.infinity, .nan] {
            XCTAssertEqual(TopBar.formatMeta(sampleRate: 48_000, duration: duration, bpm: 120), "48 kHz · 120 BPM")
            XCTAssertNil(TopBar.formatMeta(sampleRate: nil, duration: duration, bpm: nil))
        }

        // The live bar lays out with a tempo.json value no Int can hold.
        let model = AppModel()
        model.root = URL(fileURLWithPath: "/tmp/synthetic-bpm-test")
        model.meta = ProjectMeta(title: "Synthetic", slug: "synthetic-bpm-test", audio: "audio.wav",
                                 sample_rate: 48_000, channels: 2, duration: 185)
        XCTAssertEqual(model.duration, 185)
        model.tempo = try JSONDecoder().decode(TempoFile.self, from: Data(#"{"bpm":1e20}"#.utf8))
        let hosting = NSHostingView(rootView: TopBar(model: model))
        hosting.frame = CGRect(x: 0, y: 0, width: 960, height: 56)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(hosting.frame.width, 960)
    }

    @MainActor
    func testInspectorSplitterMouseViewSlopDragAndDoubleClickReset() throws {
        let model = AppModel()
        model.rightPanelWidth = TimelineLayout.inspectorDefault
        let view = InspectorSplitterMouseView(frame: CGRect(x: 0, y: 0, width: 9, height: 400))
        view.model = model

        func event(_ type: NSEvent.EventType, x: CGFloat, clicks: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: NSPoint(x: x, y: 100),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: clicks,
                pressure: type == .leftMouseUp ? 0 : 1
            ))
        }

        // Sub-2pt drag stays ignored.
        view.mouseDown(with: try event(.leftMouseDown, x: 500))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 499))
        view.mouseUp(with: try event(.leftMouseUp, x: 499))
        XCTAssertEqual(model.rightPanelWidth, TimelineLayout.inspectorDefault)

        // 40pt drag left widens the right panel from 364 to 404.
        view.mouseDown(with: try event(.leftMouseDown, x: 500))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 460))
        view.mouseUp(with: try event(.leftMouseUp, x: 460))
        XCTAssertEqual(model.rightPanelWidth, 404)

        // Double-click resets back to inspectorDefault (364).
        view.mouseDown(with: try event(.leftMouseDown, x: 460, clicks: 2))
        view.mouseUp(with: try event(.leftMouseUp, x: 460, clicks: 2))
        XCTAssertEqual(model.rightPanelWidth, TimelineLayout.inspectorDefault)
    }

    func testSungPlateRectClipsToNextPhraseAndWindowBounds() {
        // Adjacent phrase forces plate right edge to stop at nextStartX - 6.
        let clipped = PlayheadOverlay.sungPlateRect(
            lineStartX: 220,
            lineEndX: 340,
            nextStartX: 300,
            gutter: 196,
            boundsWidth: 600,
            top: 8,
            height: 22
        )
        XCTAssertEqual(clipped, CGRect(x: 220, y: 8, width: 74, height: 22))

        // No next phrase still clamps cleanly to boundsWidth - 4.
        let trailing = PlayheadOverlay.sungPlateRect(
            lineStartX: 500,
            lineEndX: 650,
            nextStartX: nil,
            gutter: 196,
            boundsWidth: 600,
            top: 8,
            height: 22
        )
        XCTAssertEqual(trailing, CGRect(x: 500, y: 8, width: 96, height: 22))

        // Collapsed/off-gutter span returns nil so nothing draws over the gutter or next chip.
        let hidden = PlayheadOverlay.sungPlateRect(
            lineStartX: 120,
            lineEndX: 197,
            nextStartX: 200,
            gutter: 196,
            boundsWidth: 600,
            top: 8,
            height: 22
        )
        XCTAssertNil(hidden)
    }
}
