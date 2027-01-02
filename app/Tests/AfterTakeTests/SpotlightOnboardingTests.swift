import SwiftUI
import XCTest
@testable import AfterTake

final class SpotlightOnboardingTests: XCTestCase {
    private let windows = [CGSize(width: 960, height: 540), CGSize(width: 1440, height: 900)]

    private func workbench(_ size: CGSize) -> [SpotlightTarget: CGRect] {
        let panelX = size.width - 344
        return [
            .stageControls: CGRect(x: 0, y: 52, width: 64, height: size.height - 52),
            .detailButton: CGRect(x: 6, y: 62, width: 52, height: 48),
            .stemsButton: CGRect(x: 6, y: 168, width: 52, height: 48),
            .waveform: CGRect(x: 64, y: 52, width: panelX - 65, height: size.height - 52),
            .rightPanel: CGRect(x: panelX, y: 52, width: 344, height: size.height - 52),
            .saveButton: CGRect(x: size.width - 122, y: 11, width: 106, height: 34),
        ]
    }

    /// The heights the words of a card are checked at: the estimate, and extra lines of localized copy.
    private let wordHeights = [SpotlightLayout.cardEstimatedHeight, 254]

    /// A card of this form around words of each height, the artwork's stage whole inside it.
    private func cards(_ form: SpotlightCardForm, width: CGFloat = SpotlightLayout.cardWidth, _ label: String,
                       heights: [CGFloat]? = nil) -> [CGSize] {
        (heights ?? wordHeights).map { height in
            let words = CGSize(width: width, height: height)
            let card = CGRect(origin: CGPoint(x: 30, y: 40), size: form.cardSize(words: words))
            switch form {
            case .words:
                XCTAssertNil(form.stageRect(in: card), label)
                XCTAssertEqual(card.size, words, label)
            case .stacked(let art), .beside(let art):
                let stage = form.stageRect(in: card)
                XCTAssertNotNil(stage, label)
                guard let stage else { break }
                XCTAssertTrue(card.insetBy(dx: SpotlightCardForm.inset, dy: 0).contains(stage), label)
                XCTAssertGreaterThanOrEqual(stage.minY, card.minY + SpotlightCardForm.inset, label)
                XCTAssertLessThanOrEqual(stage.maxY, card.maxY - SpotlightCardForm.inset, label)
                XCTAssertEqual(stage.width, art.width, label)
                XCTAssertGreaterThanOrEqual(stage.height, art.height, label)
                // The words keep their whole room under or beside the stage.
                if case .stacked = form { XCTAssertEqual(card.maxY - stage.maxY, height, accuracy: 0.001, label) }
                if case .beside = form { XCTAssertEqual(card.maxX - stage.maxX, width, accuracy: 0.001, label) }
            }
            return card.size
        }
    }

    /// A marker that only waits on AI, opens to 직접 수정 or needs Suno has none of what the guide points at.
    func testMarkerGuideWaitsForAMarkerToAskAboutOrCompare() {
        for mode in [MarkDetail.MarkEntryMode.working, .directEdit, .outside(.lyrics), .outside(.melody)] {
            XCTAssertFalse(SpotlightLayout.shouldTriggerMarkerDetailGuide(entryMode: mode), "\(mode)")
        }
        for mode in [MarkDetail.MarkEntryMode.ask, .compare] {
            XCTAssertTrue(SpotlightLayout.shouldTriggerMarkerDetailGuide(entryMode: mode), "\(mode)")
        }
    }

    func testCaptionsClearEveryCutoutAndGestureWithAndWithoutAnchors() {
        for size in windows {
            let window = CGRect(origin: .zero, size: size)
            for anchors in [workbench(size), [:]] {
                for step in SpotlightStep.allCases {
                    let label = "\(step), \(size), anchors: \(anchors.count)"
                    let cutout = SpotlightLayout.cutoutRect(for: step, anchors: anchors, in: size)
                    let gesture = SpotlightLayout.gestureRect(for: step, cutout: cutout, in: size)
                    XCTAssertFalse(cutout.isEmpty, label)
                    XCTAssertTrue(window.contains(cutout), label)
                    // Artwork plays on the control, in the card stage, or is replaced by a real-UI coachmark (.panel).
                    XCTAssertEqual(gesture == nil, step.showcase != nil || !step.coachmarkRows.isEmpty, label)
                    if let gesture {
                        XCTAssertFalse(gesture.isEmpty, label)
                        XCTAssertTrue(window.contains(gesture), label)
                    }

                    for card in cards(SpotlightLayout.form(for: step), label) {
                        let origin = SpotlightLayout.captionOrigin(for: step, cutout: cutout, gesture: gesture,
                                                                   cardSize: card, in: size)
                        let caption = CGRect(origin: origin, size: card)
                        XCTAssertTrue(window.insetBy(dx: 1, dy: 1).contains(caption), label)
                        XCTAssertFalse(caption.intersects(cutout), label)
                        if let gesture { XCTAssertFalse(caption.intersects(gesture), label) }
                    }
                }
            }
        }
    }

    func testCutoutsFollowMovedAnchorsAndClipAtWindowEdges() {
        let size = windows[0]
        let anchors: [SpotlightTarget: CGRect] = [
            .waveform: CGRect(x: 12, y: 88, width: 550, height: 410),
            .stageControls: CGRect(x: 20, y: 92, width: 210, height: 40),
            .rightPanel: CGRect(x: 580, y: 88, width: 362, height: 290),
            .saveButton: CGRect(x: 860, y: 2, width: 99, height: 34),
        ]
        func cutout(_ step: SpotlightStep) -> CGRect {
            SpotlightLayout.cutoutRect(for: step, anchors: anchors, in: size)
        }
        XCTAssertEqual(cutout(.mark), CGRect(x: 30, y: 132, width: 514, height: 348))
        XCTAssertEqual(cutout(.stage), anchors[.stageControls])
        XCTAssertEqual(cutout(.panel), CGRect(x: 584, y: 92, width: 354, height: 282))
        XCTAssertEqual(cutout(.save), CGRect(x: 854, y: 0, width: 106, height: 41))
        for window in windows {
            let panel = SpotlightLayout.cutoutRect(for: .panel, anchors: workbench(window), in: window)
            // The whole panel is lit, not its upper two thirds.
            XCTAssertEqual(panel, workbench(window)[.rightPanel]?.insetBy(dx: 4, dy: 4))
        }
    }

    func testDragArtUsesNativeSizeAtItsIntendedCenter() throws {
        for size in windows {
            let anchors = workbench(size)
            let mark = SpotlightLayout.cutoutRect(for: .mark, anchors: anchors, in: size)
            // The whole lane area is lit: no lane name or section label is cut by the cutout's edge.
            XCTAssertEqual(mark, anchors[.waveform]?.insetBy(dx: 4, dy: 4))
            let drag = try XCTUnwrap(SpotlightLayout.gestureRect(for: .mark, cutout: mark, in: size))
            XCTAssertEqual(drag.size, CGSize(width: 360, height: 140))
            XCTAssertEqual(drag.midX, mark.midX)
            XCTAssertEqual(drag.midY, mark.midY)
            XCTAssertTrue(mark.contains(drag))

            // Over the original's lane where it shows, so the drag crosses no lane's edge.
            let lane = CGRect(x: mark.minX, y: mark.minY + 210, width: mark.width, height: 176)
            let onLane = try XCTUnwrap(SpotlightLayout.gestureRect(for: .mark, cutout: mark, lane: lane, in: size))
            XCTAssertEqual(onLane.size, drag.size)
            XCTAssertEqual(onLane.midY, lane.intersection(mark).midY)
            // Clear of the lane names, as far as the lit area lets the drag go.
            let waveform = CGRect(x: mark.minX + 192, y: lane.minY, width: mark.width - 192, height: lane.height)
            let clear = try XCTUnwrap(SpotlightLayout.gestureRect(for: .mark, cutout: mark, lane: waveform, in: size))
            XCTAssertEqual(clear.midX, min(waveform.midX, mark.maxX - clear.width / 2))
            XCTAssertTrue(mark.contains(clear))
            XCTAssertTrue(mark.contains(onLane))
            let sliver = CGRect(x: mark.minX, y: mark.minY, width: mark.width, height: 40)
            XCTAssertEqual(SpotlightLayout.gestureRect(for: .mark, cutout: mark, lane: sliver, in: size), drag)
        }
    }

    func testStageAndPanelArtworkPlayInTheirCardsAndNotOverTheWorkbench() {
        for size in windows {
            let anchors = workbench(size)
            for step in [SpotlightStep.stage, .panel] {
                let cutout = SpotlightLayout.cutoutRect(for: step, anchors: anchors, in: size)
                XCTAssertNil(SpotlightLayout.gestureRect(for: step, cutout: cutout, in: size))
                let form = SpotlightLayout.form(for: step)
                if step == .stage {
                    XCTAssertEqual(form, .stacked(CGSize(width: 300, height: 164)))
                    for card in cards(form, "\(step) \(size)") {
                        let origin = SpotlightLayout.captionOrigin(for: step, cutout: cutout, gesture: nil, cardSize: card, in: size)
                        let stage = form.stageRect(in: CGRect(origin: origin, size: card))
                        XCTAssertEqual(stage?.intersects(cutout), false, "\(step) \(size)")
                    }
                } else {
                    XCTAssertEqual(form, .words)
                    XCTAssertNil(step.lottieName)
                    XCTAssertEqual(step.coachmarkRows.count, 3)
                }
            }
        }
    }

    func testSaveHaloAlignsWithButtonWhenArtworkFits() throws {
        for size in windows {
            let button = CGRect(x: size.width - 154, y: 15, width: 106, height: 34)
            let cutout = SpotlightLayout.cutoutRect(for: .save, anchors: [.saveButton: button], in: size)
            let gesture = try XCTUnwrap(SpotlightLayout.gestureRect(for: .save, cutout: cutout, in: size))
            XCTAssertEqual(gesture.size, CGSize(width: 240, height: 120))
            XCTAssertEqual(gesture.minX + 160, cutout.midX)
            XCTAssertEqual(gesture.minY + 26, cutout.midY)
            XCTAssertEqual(SpotlightLayout.saveArtworkOffset(cutout: cutout, gesture: gesture), .zero)
        }
    }

    func testSaveHaloStaysCenteredWhenTopBarClampsTheFrame() throws {
        for size in windows {
            for buttonWidth: CGFloat in [64, 106] {
                let button = CGRect(x: size.width - 16 - buttonWidth, y: 11, width: buttonWidth, height: 34)
                let cutout = SpotlightLayout.cutoutRect(for: .save, anchors: [.saveButton: button], in: size)
                let gesture = try XCTUnwrap(SpotlightLayout.gestureRect(for: .save, cutout: cutout, in: size))
                XCTAssertEqual(gesture, CGRect(x: size.width - 248, y: 4, width: 240, height: 120))
                let offset = SpotlightLayout.saveArtworkOffset(cutout: cutout, gesture: gesture)
                XCTAssertEqual(gesture.minX + offset.width + 160, button.midX)
                XCTAssertEqual(gesture.minY + offset.height + 26, button.midY)
            }
        }
    }

    func testStageRailCutoutAndCardSitBesideLeftRailEvenWithoutExplicitAnchor() {
        for size in windows {
            var anchors = workbench(size)
            let explicit = anchors.removeValue(forKey: .stageControls)
            let cutout = SpotlightLayout.cutoutRect(for: .stage, anchors: anchors, in: size)
            XCTAssertEqual(cutout, explicit?.insetBy(dx: 2, dy: 2))
            XCTAssertTrue(SpotlightLayout.isLeftRailCutout(cutout, in: size))
            for card in cards(SpotlightLayout.form(for: .stage), "\(size)") {
                let origin = SpotlightLayout.captionOrigin(for: .stage, cutout: cutout, gesture: nil, cardSize: card, in: size)
                XCTAssertEqual(origin.x, cutout.maxX + 16)
                XCTAssertGreaterThanOrEqual(origin.y, 68)
            }
        }
    }

    func testStageCardStaysInsideWindowWithLowOrClippedControls() {
        let size = windows[0]
        let window = CGRect(origin: .zero, size: size)
        for point in [CGPoint(x: 14, y: 152), CGPoint(x: 820, y: 520)] {
            let controls = CGRect(origin: point, size: CGSize(width: 196, height: 38))
            let cutout = SpotlightLayout.cutoutRect(for: .stage, anchors: [.stageControls: controls], in: size)
            for card in cards(SpotlightLayout.form(for: .stage), "\(point)") {
                let origin = SpotlightLayout.captionOrigin(for: .stage, cutout: cutout, gesture: nil, cardSize: card, in: size)
                let caption = CGRect(origin: origin, size: card)
                XCTAssertTrue(window.insetBy(dx: 16, dy: 16).contains(caption))
                XCTAssertFalse(caption.intersects(cutout))
            }
        }
    }

    func testOnlyDetailGuidesShareAFirstClickAndArtwork() {
        let guides = ContextualGuide.allCases
        XCTAssertEqual(Set(guides.map(\.id)).count, 8)
        XCTAssertEqual(Set(guides.map(\.storageKey)).count, 7)
        XCTAssertEqual(Set(guides.compactMap(\.lottieName)).count, 4)
        for guide in guides {
            XCTAssertEqual(guide.id, guide.rawValue)
            XCTAssertFalse(guide.badge.isEmpty)
            XCTAssertFalse(guide.title.isEmpty)
            XCTAssertFalse(guide.body.isEmpty)
            if guide == .detailClosed || guide == .detailOpened {
                XCTAssertEqual(guide.storageKey, "guideSeen.detailToggle")
                XCTAssertEqual(guide.lottieName, "guide-detail-toggle")
                XCTAssertEqual(guide.lottieSize, CGSize(width: 300, height: 156))
            } else {
                XCTAssertEqual(guide.storageKey, "guideSeen.\(guide.rawValue)")
            }
            if guide == .markerDetail || guide == .checkupTab || guide == .masterTab {
                XCTAssertNil(guide.lottieName)
                XCTAssertEqual(guide.lottieSize, .zero)
            }
        }
        XCTAssertNotEqual(ContextualGuide.detailClosed.title, ContextualGuide.detailOpened.title)
        XCTAssertNotEqual(ContextualGuide.detailClosed.body, ContextualGuide.detailOpened.body)
    }

    func testContextualGuidesClearTargetsAndFitBothCaptionHeightsWithAndWithoutAnchors() {
        for size in windows + [CGSize(width: 960, height: 640)] {
            for anchors in [workbench(size), [:]] {
                for guide in ContextualGuide.allCases {
                    for gutter in [false, true] {
                        checkGuideLayout(guide, gutter: gutter, anchors: anchors, in: size)
                    }
                }
            }
        }
    }

    private func checkGuideLayout(_ guide: ContextualGuide, gutter: Bool,
                                  anchors: [SpotlightTarget: CGRect], in size: CGSize) {
        let window = CGRect(origin: .zero, size: size)
        let label = "\(guide), \(size), gutter: \(gutter), anchors: \(anchors.count)"
        let cutout = SpotlightLayout.guideCutoutRect(for: guide, anchors: anchors,
                                                     stemsInGutter: gutter, in: size)
        let form = SpotlightLayout.guideForm(for: guide)
        let expectedForm: SpotlightCardForm = guide.lottieName == nil ? .words : .stacked(guide.lottieSize)
        XCTAssertEqual(form, expectedForm, label)
        XCTAssertFalse(cutout.isEmpty, label)
        XCTAssertTrue(window.contains(cutout), label)
        switch guide {
        case .detailClosed, .detailOpened:
            let expected = anchors[.detailButton] != nil
                ? CGRect(x: 3, y: 59, width: 58, height: 54)
                : CGRect(x: 6, y: 62, width: 52, height: 48)
            XCTAssertEqual(cutout, expected, label)
            XCTAssertTrue(SpotlightLayout.isLeftRailCutout(cutout, in: size), label)
        case .stems where gutter:
            let wf = anchors[.waveform] ?? CGRect(x: 64, y: 52, width: size.width - 64 - 344, height: size.height - 52)
            XCTAssertEqual(cutout, CGRect(x: wf.minX + 2, y: wf.minY + 116, width: 202, height: 260), label)
        case .stems, .stemsDownload, .markerDetail, .checkupTab, .masterTab:
            // The whole panel under the top bar.
            XCTAssertEqual(cutout, CGRect(x: size.width - 340, y: 56, width: 336, height: size.height - 60), label)
        case .spectrogram:
            let wf = anchors[.waveform] ?? CGRect(x: 64, y: 52, width: size.width - 64 - 344, height: size.height - 52)
            let expectedY = wf.minY + max(150, wf.height * 0.52)
            let expectedH = max(120, wf.height * 0.48 - 6)
            XCTAssertEqual(cutout.minX, wf.minX + 6, label)
            XCTAssertEqual(cutout.minY, expectedY, accuracy: 0.001, label)
            XCTAssertEqual(cutout.width, wf.width - 12, label)
            XCTAssertEqual(cutout.height, expectedH, accuracy: 0.001, label)
        }
        for card in cards(form, label) {
            let origin = SpotlightLayout.guideCaptionOrigin(for: guide, cutout: cutout, cardSize: card,
                                                            stemsInGutter: gutter, in: size)
            let caption = CGRect(origin: origin, size: card)
            let bottom = size.height - card.height - 24
            XCTAssertTrue(window.insetBy(dx: 16, dy: 16).contains(caption), label)
            XCTAssertLessThanOrEqual(caption.maxY, size.height - 24, label)
            XCTAssertFalse(caption.intersects(cutout), label)
            switch guide {
            case .detailClosed, .detailOpened:
                XCTAssertEqual(caption.minX, cutout.maxX + 16, label)
                XCTAssertGreaterThanOrEqual(caption.minY, 68, label)
            case .stems where gutter:
                XCTAssertEqual(caption.minX, cutout.maxX + 20, label)
                XCTAssertEqual(caption.minY, min(bottom, max(68, cutout.midY - card.height / 2)), accuracy: 0.001, label)
            case .stems, .stemsDownload, .markerDetail, .checkupTab, .masterTab:
                XCTAssertEqual(caption.maxX, cutout.minX - 24, label)
                XCTAssertEqual(caption.minY, min(bottom, max(68, cutout.minY)), accuracy: 0.001, label)
            case .spectrogram:
                XCTAssertEqual(caption.maxX, size.width - 16, label)
                XCTAssertEqual(caption.minY, min(bottom, max(68, cutout.minY)), accuracy: 0.001, label)
                XCTAssertGreaterThanOrEqual(caption.minX - cutout.maxX, 10, label)
            }
        }
    }

    func testGuideCutoutsFollowMovedAnchorsAndClipAtWindowEdges() {
        let size = windows[0]
        let anchors: [SpotlightTarget: CGRect] = [
            .waveform: CGRect(x: -10, y: 90, width: 550, height: 230),
            .rightPanel: CGRect(x: 580, y: 88, width: 400, height: 290)
        ]
        func cutout(_ guide: ContextualGuide, gutter: Bool = false) -> CGRect {
            SpotlightLayout.guideCutoutRect(for: guide, anchors: anchors, stemsInGutter: gutter, in: size)
        }
        XCTAssertEqual(cutout(.detailOpened), CGRect(x: 6, y: 62, width: 52, height: 48))
        XCTAssertEqual(cutout(.detailClosed), cutout(.detailOpened))
        XCTAssertEqual(cutout(.stems, gutter: true), CGRect(x: 0, y: 206, width: 194, height: 140))
        XCTAssertEqual(cutout(.stems), CGRect(x: 584, y: 92, width: 376, height: 282))
        XCTAssertEqual(cutout(.markerDetail), cutout(.stems))
        XCTAssertEqual(cutout(.checkupTab, gutter: true), cutout(.stems))
        XCTAssertEqual(cutout(.masterTab), cutout(.stems))
        XCTAssertEqual(cutout(.spectrogram), CGRect(x: 0, y: 240, width: 534, height: 120))
        let lowered = CGRect(x: 12, y: 220, width: 615, height: 400)
        let clipped = SpotlightLayout.guideCutoutRect(for: .spectrogram, anchors: [.waveform: lowered],
                                                      stemsInGutter: false, in: size)
        XCTAssertEqual(clipped, CGRect(x: 18, y: 428, width: 603, height: 112))
    }

    func testSpectrogramAndStemGutterGuidesTrackLiveTimelineAnchorsAcrossWindowSizes() {
        let cases: [(size: CGSize, liveSpectro: CGRect)] = [
            (CGSize(width: 960, height: 540), CGRect(x: 0, y: 310, width: 615, height: 228)),
            (CGSize(width: 1440, height: 900), CGRect(x: 0, y: 460, width: 1095, height: 438)),
            (CGSize(width: 2000, height: 950), CGRect(x: 0, y: 590, width: 1655, height: 358)),
            (CGSize(width: 2100, height: 1360), CGRect(x: 0, y: 610, width: 1755, height: 748)),
            (CGSize(width: 2100, height: 1360), CGRect(x: 0, y: 340, width: 1755, height: 280)),
        ]
        for (size, liveSpectro) in cases {
            let window = CGRect(origin: .zero, size: size)
            let label = "\(size) spectro=\(liveSpectro)"
            var anchors = workbench(size)
            anchors[.spectrogram] = liveSpectro
            let cutout = SpotlightLayout.guideCutoutRect(for: .spectrogram, anchors: anchors,
                                                         stemsInGutter: false, in: size)
            XCTAssertEqual(cutout, CGRect(x: liveSpectro.minX + 2, y: liveSpectro.minY + 2,
                                          width: liveSpectro.width - 8, height: liveSpectro.height - 4), label)
            for card in cards(SpotlightLayout.guideForm(for: .spectrogram), label) {
                let origin = SpotlightLayout.guideCaptionOrigin(for: .spectrogram, cutout: cutout, cardSize: card,
                                                                stemsInGutter: false, in: size)
                let caption = CGRect(origin: origin, size: card)
                XCTAssertTrue(window.insetBy(dx: 16, dy: 16).contains(caption), label)
                XCTAssertEqual(caption.maxX, size.width - 16, accuracy: 0.001, label)
                // Level with the spectrogram's top, or as low as the window lets the card go.
                XCTAssertEqual(caption.minY, min(size.height - card.height - 24, max(68, cutout.minY)), accuracy: 0.001, label)
                XCTAssertFalse(caption.intersects(cutout), label)
            }
        }

        let size = CGSize(width: 2000, height: 950)
        var anchors = workbench(size)
        let liveStems = CGRect(x: 0, y: 310, width: 196, height: 124)
        anchors[.stemGutter] = liveStems
        let stemCutout = SpotlightLayout.guideCutoutRect(for: .stems, anchors: anchors,
                                                         stemsInGutter: true, in: size)
        XCTAssertEqual(stemCutout, CGRect(x: 2, y: 312, width: 192, height: 120))
        for card in cards(SpotlightLayout.guideForm(for: .stems), "live gutter") {
            let origin = SpotlightLayout.guideCaptionOrigin(for: .stems, cutout: stemCutout, cardSize: card,
                                                            stemsInGutter: true, in: size)
            XCTAssertEqual(origin.x, stemCutout.maxX + 20)
            XCTAssertEqual(origin.y + card.height / 2, stemCutout.midY, accuracy: 0.001)
        }
    }

    func testTimelineLayoutVisibleSpectroAndStemsRectsClipToDetailViewport() {
        let closed = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1656, height: 894),
                                    showSpectrum: true, stemCount: 2, detailOpen: false,
                                    hasSections: false, hasLyrics: false)
        XCTAssertEqual(closed.visibleDetailViewport, .zero)
        XCTAssertEqual(closed.visibleSpectroRect, .zero)
        XCTAssertEqual(closed.visibleStemsGutterRect, .zero)
        XCTAssertEqual(closed.visibleWaveRect, .zero)

        let openNoTakes = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1656, height: 894),
                                         showSpectrum: true, stemCount: 2, detailOpen: true,
                                         hasSections: false, hasLyrics: false)
        XCTAssertEqual(openNoTakes.visibleDetailViewport, CGRect(x: 0, y: 172, width: 1656, height: 722))
        XCTAssertEqual(openNoTakes.visibleStemsGutterRect, CGRect(x: 0, y: 308, width: 196, height: 124))
        XCTAssertEqual(openNoTakes.visibleSpectroRect, CGRect(x: 0, y: 432, width: 1656, height: 462))

        let midScroll = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 960, height: 484),
                                       showSpectrum: true, stemCount: 2, scrollY: 160,
                                       takeCount: 2, pairedSpectrum: true, detailOpen: true,
                                       hasSections: false, hasLyrics: false)
        XCTAssertEqual(midScroll.takeHeaderRect, CGRect(x: 0, y: 172, width: 960, height: 36))
        XCTAssertEqual(midScroll.visibleDetailViewport, CGRect(x: 0, y: 208, width: 960, height: 276))
        XCTAssertEqual(midScroll.visibleSpectroRect, CGRect(x: 0, y: 272, width: 960, height: 212))

        let bottomScroll = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 960, height: 484),
                                          showSpectrum: true, stemCount: 2, scrollY: 296,
                                          takeCount: 2, pairedSpectrum: true, detailOpen: true,
                                          hasSections: false, hasLyrics: false)
        XCTAssertEqual(bottomScroll.visibleSpectroRect, CGRect(x: 0, y: 208, width: 960, height: 152))
        XCTAssertEqual(bottomScroll.visibleStemsGutterRect, CGRect(x: 0, y: 360, width: 196, height: 124))

        let folded = TimelineLayout(bounds: CGRect(x: 0, y: 0, width: 1200, height: 700),
                                    showSpectrum: false, stemCount: 0, detailOpen: true,
                                    stemsFolded: true, hasSections: false, hasLyrics: false)
        XCTAssertEqual(folded.visibleSpectroRect, .zero)
        XCTAssertEqual(folded.visibleStemsGutterRect, CGRect(x: 0, y: 432, width: 196, height: 28))
    }

    /// Whether the scrim covers a point, under both fill rules (the hole is cut out under either), asked of CoreGraphics:
    /// the path the renderer fills. SwiftUI's own `Path.contains(_:eoFill:)` on macOS 15 (the CI runner) said the
    /// hole's centre was covered under either rule while the same path's `cgPath` said it was not.
    private func covers(_ path: Path, _ point: CGPoint, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let evenOdd = path.cgPath.contains(point, using: .evenOdd)
        XCTAssertEqual(evenOdd, path.cgPath.contains(point, using: .winding), "\(point)", file: file, line: line)
        return evenOdd
    }

    func testScrimAnimatesTheEvenOddHoleAndClipsItToTheWindow() {
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)
        var scrim = SpotlightScrimShape(cutout: CGRect(x: 10, y: 20, width: 200, height: 100), cornerRadius: 10)
        let start = scrim.path(in: bounds)
        XCTAssertFalse(start.isEmpty)
        XCTAssertTrue(covers(start, CGPoint(x: 11, y: 21)))
        XCTAssertFalse(covers(start, CGPoint(x: 110, y: 70)))

        let end = SpotlightScrimShape(cutout: CGRect(x: 490, y: 300, width: 140, height: 120), cornerRadius: 10)
        var delta = end.animatableData - scrim.animatableData
        delta.scale(by: 0.5)
        scrim.animatableData += delta
        XCTAssertEqual(scrim.cutout, CGRect(x: 250, y: 160, width: 170, height: 110))
        let middle = scrim.path(in: bounds)
        XCTAssertTrue(covers(middle, CGPoint(x: 110, y: 70)))
        XCTAssertFalse(covers(middle, CGPoint(x: 335, y: 215)))

        scrim.animatableData = end.animatableData
        XCTAssertEqual(scrim.cutout, end.cutout)
        XCTAssertEqual(scrim.path(in: bounds).boundingRect, bounds)
    }

    /// The scrim as SwiftUI draws it (even-odd fill, as the backdrop does): the hole is clear and the rest is dark.
    @MainActor
    func testScrimIsDrawnWithItsHoleClear() throws {
        let scrim = SpotlightScrimShape(cutout: CGRect(x: 10, y: 20, width: 200, height: 100), cornerRadius: 10)
            .fill(Color.black, style: FillStyle(eoFill: true))
            .frame(width: 600, height: 400)
        let renderer = ImageRenderer(content: scrim)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        let (width, height) = (image.width, image.height)
        XCTAssertEqual([width, height], [600, 400])
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { rgba[(y * width + x) * 4 + 3] }   // rows top down, as laid out
        XCTAssertEqual(alpha(110, 70), 0, "the hole's centre")
        XCTAssertEqual(alpha(20, 60), 0, "inside the hole by its left edge")
        XCTAssertEqual(alpha(110, 200), 255, "below the hole")
        XCTAssertEqual(alpha(400, 300), 255, "the far side of the window")
        XCTAssertEqual(alpha(5, 70), 255, "left of the hole")
    }

    private func checkArtwork(_ name: String, width: Int, height: Int, expectedHero: Double? = nil) throws {
        let path = "Lottie/\(name).json"
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/\(path)")
        if !FileManager.default.fileExists(atPath: source.path), Paths.resourceFileURL(path) == nil {
            throw XCTSkip("\(path) has not been generated yet.")
        }
        let animation = try XCTUnwrap(LottieAnimation.load(name: name), path)
        XCTAssertEqual(animation.width, Double(width))
        XCTAssertEqual(animation.height, Double(height))
        XCTAssertEqual(animation.frameRate, 60)
        XCTAssertEqual(animation.inPoint, 0)
        XCTAssertEqual(animation.outPoint, 180)
        XCTAssertTrue(animation.layers.allSatisfy { $0.ty == 4 })
        let hero = try XCTUnwrap(animation.markers.first { $0.cm == "hero" })
        XCTAssertEqual(animation.heroFrame, hero.tm)
        if let expectedHero { XCTAssertEqual(hero.tm, expectedHero, name) }
        XCTAssertTrue((animation.inPoint..<animation.outPoint).contains(hero.tm))
        XCTAssertLessThanOrEqual(hero.tm + 36, animation.outPoint)

        func render(_ frame: Double, dark: Bool) -> [UInt8] {
            let pixels = LottieRenderer.renderRGBA(animation, frame: frame, width: width, height: height, dark: dark)
            XCTAssertEqual(pixels.count, width * height * 4)
            let alpha = stride(from: 3, to: pixels.count, by: 4)
            XCTAssertTrue(alpha.contains { pixels[$0] > 0 }, "\(name) has no visible artwork")
            XCTAssertTrue(alpha.contains { pixels[$0] == 0 }, "\(name) has no transparent background")
            return pixels
        }
        let light = render(hero.tm, dark: false)
        let dark = render(hero.tm, dark: true)
        XCTAssertTrue(light != dark, "\(name) should adapt to appearance")
        if expectedHero != nil || name.hasPrefix("guide-") {
            XCTAssertTrue(light == render(hero.tm + 35, dark: false), "\(name) should hold its hero for 36 frames")
        }
    }

    func testDragArtwork() throws {
        let name = try XCTUnwrap(SpotlightStep.mark.lottieName)
        XCTAssertEqual(name, "spotlight-drag")
        try checkArtwork(name, width: 360, height: 140)
    }

    func testStageArtwork() throws {
        let name = try XCTUnwrap(SpotlightStep.stage.lottieName)
        XCTAssertEqual(name, "spotlight-stage")
        try checkArtwork(name, width: 300, height: 164, expectedHero: 112)
    }

    func testPanelArtwork() throws {
        XCTAssertNil(SpotlightStep.panel.lottieName)
        XCTAssertNil(SpotlightStep.panel.showcase)
        XCTAssertEqual(SpotlightLayout.form(for: .panel), .words)
        XCTAssertEqual(SpotlightStep.panel.coachmarkRows.count, 3)
    }

    func testSaveArtwork() throws {
        let name = try XCTUnwrap(SpotlightStep.save.lottieName)
        XCTAssertEqual(name, "spotlight-save")
        try checkArtwork(name, width: 240, height: 120)
    }

    private func checkGuide(_ guide: ContextualGuide, name: String, height: Int, hero: Double? = nil) throws {
        XCTAssertEqual(guide.lottieName, name)
        XCTAssertEqual(guide.lottieSize, CGSize(width: 300, height: height))
        try checkArtwork(name, width: 300, height: height, expectedHero: hero)
    }

    func testDetailToggleGuideArtwork() throws {
        try checkGuide(.detailOpened, name: "guide-detail-toggle", height: 156, hero: 112)
    }

    func testStemsGuideArtwork() throws {
        try checkGuide(.stems, name: "guide-stems", height: 168, hero: 114)
    }

    func testMarkerGuideArtwork() throws {
        XCTAssertNil(ContextualGuide.markerDetail.lottieName)
        XCTAssertEqual(ContextualGuide.markerDetail.lottieSize, .zero)
        XCTAssertEqual(SpotlightLayout.guideForm(for: .markerDetail), .words)
        let fresh = ContextualGuide.markerDetail.coachmarkSteps(anchors: [
            .markerAI: CGRect(x: 940, y: 120, width: 312, height: 160),
            .markerQuickFix: CGRect(x: 940, y: 300, width: 312, height: 220),
        ])
        XCTAssertEqual(fresh.count, 2)
        XCTAssertEqual(fresh[0].target, .markerAI)
        XCTAssertEqual(fresh[0].rows.count, 2)
        XCTAssertEqual(fresh[1].target, .markerQuickFix)
        XCTAssertEqual(fresh[1].chips.count, 6)
        XCTAssertNotNil(fresh[1].footnote)
        let fallback = ContextualGuide.markerDetail.coachmarkSteps(anchors: [:])
        XCTAssertEqual(fallback.count, 1)
        XCTAssertNil(fallback[0].target)
    }

    func testCheckupGuideArtwork() throws {
        XCTAssertNil(ContextualGuide.checkupTab.lottieName)
        XCTAssertEqual(ContextualGuide.checkupTab.lottieSize, .zero)
        XCTAssertEqual(SpotlightLayout.guideForm(for: .checkupTab), .words)
        let steps = ContextualGuide.checkupTab.coachmarkSteps(anchors: [:])
        XCTAssertEqual(steps.count, 1)
        XCTAssertEqual(steps[0].target, .checkupCard)
        XCTAssertEqual(steps[0].rows.count, 3)
    }

    func testMasterGuideArtwork() throws {
        XCTAssertNil(ContextualGuide.masterTab.lottieName)
        XCTAssertEqual(ContextualGuide.masterTab.lottieSize, .zero)
        XCTAssertEqual(SpotlightLayout.guideForm(for: .masterTab), .words)
        let steps = ContextualGuide.masterTab.coachmarkSteps(anchors: [:])
        XCTAssertEqual(steps.count, 2)
        XCTAssertEqual(steps[0].target, .masterPolish)
        XCTAssertEqual(steps[0].rows.count, 2)
        XCTAssertEqual(steps[1].target, .masterHero)
        XCTAssertEqual(steps[1].rows.count, 3)
    }

    func testSectionFocusCutoutClipsToPanelAndFallsBackWhenMissingOrTiny() {
        let size = CGSize(width: 1280, height: 720)
        let panel = CGRect(x: 936, y: 52, width: 344, height: 668)
        let full = panel.insetBy(dx: 4, dy: 4)
        let section = CGRect(x: 952, y: 180, width: 312, height: 150)
        let focused = SpotlightLayout.guideCutoutRect(
            for: .markerDetail,
            anchors: [.rightPanel: panel, .markerAI: section],
            stemsInGutter: false, stepTarget: .markerAI, in: size
        )
        XCTAssertEqual(focused, section.insetBy(dx: -6, dy: -6))
        XCTAssertTrue(full.contains(focused))
        let clipped = SpotlightLayout.guideCutoutRect(
            for: .masterTab,
            anchors: [.rightPanel: panel, .masterPolish: CGRect(x: 952, y: 650, width: 312, height: 180)],
            stemsInGutter: false, stepTarget: .masterPolish, in: size
        )
        XCTAssertEqual(clipped, CGRect(x: 946, y: 644, width: 324, height: 72))
        let missing = SpotlightLayout.guideCutoutRect(
            for: .checkupTab,
            anchors: [.rightPanel: panel],
            stemsInGutter: false, stepTarget: .checkupCard, in: size
        )
        XCTAssertEqual(missing, full)
        let tiny = SpotlightLayout.guideCutoutRect(
            for: .markerDetail,
            anchors: [.rightPanel: panel, .markerAI: CGRect(x: 952, y: 180, width: 312, height: 20)],
            stemsInGutter: false, stepTarget: .markerAI, in: size
        )
        XCTAssertEqual(tiny, full)
    }

    func testSpectrogramGuideArtwork() throws {
        try checkGuide(.spectrogram, name: "guide-spectrogram", height: 164)
    }

    func testStemsDownloadGuideArtwork() throws {
        try checkGuide(.stemsDownload, name: "guide-stems-download", height: 164, hero: 115)
    }

    func testAIConnectGuideArtwork() throws {
        try checkArtwork("guide-ai-connect", width: 300, height: 164, expectedHero: 115)
    }

    func testLibraryImportArtwork() throws {
        try checkArtwork("library-import", width: 300, height: 160, expectedHero: 115)
    }

    func testLibraryListArtwork() throws {
        try checkArtwork("library-list", width: 300, height: 160, expectedHero: 115)
    }

    func testStemsDownloadGuideClearsActivityBannerAndPanel() {
        let sizes = windows + [CGSize(width: 2000, height: 950)]
        for size in sizes {
            let window = CGRect(origin: .zero, size: size)
            var withBanner = workbench(size)
            withBanner[.activityBanner] = CGRect(x: 0, y: 0, width: size.width, height: 48)
            for anchors in [withBanner, [:]] {
                for (banner, stage) in [(true, false), (false, false), (false, true)] {
                    let label = "stemsDownload \(size) banner=\(banner) stage=\(stage) anchors=\(anchors.count)"
                    let cutout = SpotlightLayout.guideCutoutRect(for: .stemsDownload, anchors: anchors,
                                                                 stemsInGutter: false, downloadInBanner: banner,
                                                                 downloadInStageButton: stage, in: size)
                    let form = SpotlightLayout.guideForm(for: .stemsDownload, downloadInBanner: banner)
                    XCTAssertEqual(form, banner ? .beside(CGSize(width: 300, height: 164)) : .stacked(CGSize(width: 300, height: 164)))
                    XCTAssertFalse(cutout.isEmpty, label)
                    XCTAssertTrue(window.contains(cutout), label)
                    if stage {
                        let wf = anchors[.waveform] ?? CGRect(x: 64, y: 52, width: size.width - 64 - 344, height: size.height - 52)
                        XCTAssertLessThanOrEqual(cutout.maxX, wf.minX + 1, "\(label) should target left rail stems button, not right panel")
                        XCTAssertTrue(SpotlightLayout.isLeftRailCutout(cutout, in: size), label)
                    }
                    for card in cards(form, label) {
                        let origin = SpotlightLayout.guideCaptionOrigin(for: .stemsDownload, cutout: cutout, cardSize: card,
                                                                        stemsInGutter: false, downloadInBanner: banner,
                                                                        downloadInStageButton: stage, in: size)
                        let caption = CGRect(origin: origin, size: card)
                        XCTAssertTrue(window.insetBy(dx: 16, dy: 16).contains(caption), label)
                        XCTAssertFalse(caption.intersects(cutout), label)
                        if stage { XCTAssertGreaterThanOrEqual(caption.minX, cutout.maxX + 16, label) }
                    }
                }
            }
        }
    }

    @MainActor
    func testStemsDownloadEntryRoutingMatchesOpenPane() {
        XCTAssertTrue(ContentView.stemsDownloadTargetsStageButton(activePanePage: nil))
        XCTAssertTrue(ContentView.stemsDownloadTargetsStageButton(activePanePage: .checkup))
        XCTAssertTrue(ContentView.stemsDownloadTargetsStageButton(activePanePage: .master))
        XCTAssertFalse(ContentView.stemsDownloadTargetsStageButton(activePanePage: .stems))
    }

    func testLibrarySpotlightTourClearsCutoutsInEmptyAndPopulatedStates() {
        let sizes = windows + [CGSize(width: 2000, height: 950)]
        for size in sizes {
            let window = CGRect(origin: .zero, size: size)
            let emptyAnchors: [SpotlightTarget: CGRect] = [
                .libraryStart: CGRect(x: max(28, (size.width - 740) / 2 + 28), y: 176, width: 330, height: 186),
                .libraryList: CGRect(x: max(28, (size.width - 740) / 2 + 28), y: 80, width: 684, height: 76),
                .aiStatus: CGRect(x: size.width - 156, y: 11, width: 136, height: 28),
            ]
            let populatedAnchors: [SpotlightTarget: CGRect] = [
                .libraryStart: CGRect(x: min(size.width - 300, (size.width + 740) / 2 - 308), y: 78, width: 280, height: 36),
                .libraryList: CGRect(x: max(28, (size.width - 740) / 2 + 28), y: 132, width: 684, height: min(460, size.height - 160)),
                .aiStatus: CGRect(x: size.width - 156, y: 11, width: 136, height: 28),
            ]
            // The start card at the page's full width, under the page's title.
            var wideAnchors = emptyAnchors
            wideAnchors[.libraryStart] = CGRect(x: (size.width - 724) / 2, y: 249, width: 724, height: 230)
            for (state, anchors) in [("empty", emptyAnchors), ("populated", populatedAnchors), ("wide", wideAnchors),
                                     ("fallback", [:])] {
                for step in LibrarySpotlightStep.allCases {
                    let label = "\(state) \(step) \(size)"
                    let cutout = LibrarySpotlightLayout.cutoutRect(for: step, anchors: anchors, in: size)
                    let form = LibrarySpotlightLayout.form(for: step, cutout: cutout, in: size)
                    XCTAssertFalse(cutout.isEmpty, label)
                    XCTAssertTrue(window.contains(cutout), label)
                    for card in cards(form, label) {
                        let origin = LibrarySpotlightLayout.captionOrigin(for: step, cutout: cutout, cardSize: card, in: size)
                        let caption = CGRect(origin: origin, size: card)
                        XCTAssertTrue(window.insetBy(dx: 16, dy: 16).contains(caption), label)
                        XCTAssertFalse(caption.intersects(cutout), label)
                    }
                }
            }
        }
    }

    func testAISetupSpotlightFitsInsideSheetForBothEngineStates() {
        let sheetSize = CGSize(width: 620, height: 520)
        let sheet = CGRect(origin: .zero, size: sheetSize)
        let anchors: [AISetupTarget: CGRect] = [
            .engineCard: CGRect(x: 20, y: 68, width: 580, height: 130),
            .aiCommandBlock: CGRect(x: 34, y: 244, width: 552, height: 112),
        ]
        for engineReady in [true, false] {
            for map in [anchors, [:]] {
                let cutout = AISetupSpotlightLayout.cutoutRect(engineReady: engineReady, anchors: map, in: sheetSize)
                XCTAssertFalse(cutout.isEmpty)
                XCTAssertTrue(sheet.contains(cutout))
                let label = "engineReady=\(engineReady) anchors=\(map.count)"
                for card in cards(AISetupSpotlightLayout.form, width: AISetupSpotlightLayout.cardWidth, label,
                                  heights: [SpotlightLayout.cardEstimatedHeight, 204]) {
                    let origin = AISetupSpotlightLayout.captionOrigin(cutout: cutout, cardSize: card, in: sheetSize)
                    let caption = CGRect(origin: origin, size: card)
                    XCTAssertTrue(sheet.insetBy(dx: 15, dy: 15).contains(caption), label)
                    XCTAssertFalse(caption.intersects(cutout), label)
                }
            }
        }
    }
}
