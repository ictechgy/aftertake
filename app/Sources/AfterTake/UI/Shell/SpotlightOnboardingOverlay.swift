import AppKit
import SwiftUI

enum SpotlightTarget: Hashable {
    case waveform, stageControls, detailButton, stemsButton, rightPanel, saveButton, spectrogram, stemGutter
    case activityBanner, libraryStart, libraryList, aiStatus, feedbackButton
}

struct SpotlightAnchorKey: PreferenceKey {
    static var defaultValue: [SpotlightTarget: SwiftUI.Anchor<CGRect>] = [:]

    static func reduce(value: inout [SpotlightTarget: SwiftUI.Anchor<CGRect>],
                       nextValue: () -> [SpotlightTarget: SwiftUI.Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

enum SpotlightStep: Int, CaseIterable, Identifiable {
    case mark = 0, stage = 1, panel = 2, save = 3

    var id: Int { rawValue }

    var target: SpotlightTarget {
        switch self {
        case .mark: .waveform
        case .stage: .stageControls
        case .panel: .rightPanel
        case .save: .saveButton
        }
    }

    var lottieName: String {
        switch self {
        case .mark: "spotlight-drag"
        case .stage: "spotlight-stage"
        case .panel: "spotlight-panel"
        case .save: "spotlight-save"
        }
    }

    /// The artwork's stage at the head of the card. nil: it plays on the control itself (the drag, the save button).
    var showcase: CGSize? {
        switch self {
        case .mark, .save: nil
        case .stage, .panel: CGSize(width: 300, height: 164)
        }
    }

    var symbol: String {
        switch self {
        case .mark: "flag"
        case .stage: "sidebar.left"
        case .panel: "sidebar.right"
        case .save: "square.and.arrow.down"
        }
    }

    var accent: NSColor { self == .mark ? Theme.markTone : Theme.waveNow }

    var cutoutRadius: CGFloat {
        switch self {
        case .mark, .panel: 12
        case .stage, .save: 10
        }
    }

    var title: String {
        switch self {
        case .mark: String(localized: "어느 파형이든 끌어 마커를 표시해요")
        case .stage: String(localized: "왼쪽 레일에서 화면 구성과 도구를 켜고 꺼요")
        case .panel: String(localized: "오른쪽에서 마커·곡 점검·완성본을 오가요")
        case .save: String(localized: "다 골랐으면 여기서 새 파일로 저장해요")
        }
    }

    var body: String {
        switch self {
        case .mark:
            String(localized: "곡 전체·확대 원본·스템·스펙트로그램 어디든 거슬리는 구간을 마우스로 끌면 마커가 만들어져요. 스펙트로그램에서는 위아래로 네모 박스를 끌어 특정 주파수 대역만 콕 집을 수도 있어요.")
        case .stage:
            String(localized: "왼쪽 레일 위쪽에서 정밀(⌘0)·스펙트럼(⌘2)·스템·가사 레인을 바로 켜고 끄고, 아래쪽에서 AI 연결·문의·설정을 열어요. 각 레인 경계선을 끌면 너비와 높이를 조절하고, 더블클릭하면 원래 크기로 돌아와요.")
        case .panel:
            String(localized: "위 탭으로 마커·곡 점검·완성본을 바로 전환하고, 왼쪽 경계선을 끌어 패널 너비를 조절할 수 있어요. 각 탭이나 버튼을 처음 누르면 그 화면에 맞는 짧은 안내도 한 번씩 보여 드려요.")
        case .save:
            String(localized: "마커를 고르기만 해서는 파일이 바뀌지 않아요. 마지막에 ‘고친 곡 저장…’을 누르면 원본은 그대로 두고 새 파일이 만들어져요.")
        }
    }
}

enum ContextualGuide: String, CaseIterable, Identifiable {
    case detailClosed, detailOpened, stems, stemsDownload, markerDetail, checkupTab, masterTab, spectrogram

    var id: String { rawValue }

    fileprivate enum Placement { case detailButton, stemsButton, stemGutter, rightPanel, spectrogram, activityBanner }

    fileprivate func placement(stemsInGutter: Bool, downloadInBanner: Bool = false,
                               downloadInStageButton: Bool = false) -> Placement {
        switch self {
        case .detailClosed, .detailOpened: .detailButton
        case .stems: stemsInGutter ? .stemGutter : .rightPanel
        case .stemsDownload:
            downloadInBanner ? .activityBanner : (downloadInStageButton ? .stemsButton : .rightPanel)
        case .markerDetail, .checkupTab, .masterTab: .rightPanel
        case .spectrogram: .spectrogram
        }
    }

    var storageKey: String {
        switch self {
        case .detailClosed, .detailOpened: "guideSeen.detailToggle"
        case .stems: "guideSeen.stems"
        case .stemsDownload: "guideSeen.stemsDownload"
        case .markerDetail: "guideSeen.markerDetail"
        case .checkupTab: "guideSeen.checkupTab"
        case .masterTab: "guideSeen.masterTab"
        case .spectrogram: "guideSeen.spectrogram"
        }
    }

    var lottieName: String {
        switch self {
        case .detailClosed, .detailOpened: "guide-detail-toggle"
        case .stems: "guide-stems"
        case .stemsDownload: "guide-stems-download"
        case .markerDetail: "guide-marker"
        case .checkupTab: "guide-checkup"
        case .masterTab: "guide-master"
        case .spectrogram: "guide-spectrogram"
        }
    }

    var lottieSize: CGSize {
        switch self {
        case .detailClosed, .detailOpened: CGSize(width: 300, height: 156)
        case .stems: CGSize(width: 300, height: 168)
        case .stemsDownload, .spectrogram: CGSize(width: 300, height: 164)
        case .markerDetail, .checkupTab, .masterTab: CGSize(width: 300, height: 160)
        }
    }

    var symbol: String {
        switch self {
        case .detailClosed, .detailOpened: "rectangle.expand.vertical"
        case .stems: "square.stack.3d.up"
        case .stemsDownload: "arrow.down.circle"
        case .markerDetail: "flag"
        case .checkupTab: "magnifyingglass"
        case .masterTab: "opticaldisc"
        case .spectrogram: "waveform.path.ecg"
        }
    }

    var accent: NSColor {
        switch self {
        case .markerDetail, .checkupTab, .spectrogram: Theme.markTone
        case .detailClosed, .detailOpened, .stems, .stemsDownload, .masterTab: Theme.waveNow
        }
    }

    var badge: String {
        switch self {
        case .detailClosed, .detailOpened: String(localized: "정밀 보기 안내")
        case .stems: String(localized: "스템 분리 안내")
        case .stemsDownload: String(localized: "스템 다운로드 안내")
        case .markerDetail: String(localized: "마커 안내")
        case .checkupTab: String(localized: "곡 점검 안내")
        case .masterTab: String(localized: "완성본 안내")
        case .spectrogram: String(localized: "스펙트로그램 안내")
        }
    }

    var title: String {
        switch self {
        case .detailClosed: String(localized: "정밀 보기를 접어 곡 전체만 크게 봐요")
        case .detailOpened: String(localized: "정밀 보기가 열렸어요")
        case .stems: String(localized: "보컬과 악기를 나눠 따로 듣고 다듬어요")
        case .stemsDownload: String(localized: "처음 한 번만 모델을 받아 이 Mac에서 나눠요")
        case .markerDetail: String(localized: "마커에서 수정본을 만들고 골라요")
        case .checkupTab: String(localized: "곡 점검이 잡음·끊김 후보를 먼저 찾아요")
        case .masterTab: String(localized: "고른 수정본을 한 곡으로 합치고 마무리해요")
        case .spectrogram: String(localized: "스펙트로그램에서는 특정 주파수 대역만 골라요")
        }
    }

    var body: String {
        switch self {
        case .detailClosed:
            String(localized: "마커·수정본·스템 작업은 사라지지 않고 그대로 유지돼요. 왼쪽 레일의 ‘정밀’ 버튼이나 ⌘0을 다시 누르면 바로 되돌아와요.")
        case .detailOpened:
            String(localized: "아래에서 확대 파형·수정본 비교 줄·스펙트로그램·스템을 다뤄요. 왼쪽 레일의 ‘정밀(⌘0)’을 다시 누르면 작업은 유지한 채 곡 전체 화면으로 접혀요.")
        case .stems:
            String(localized: "왼쪽 스템 줄에서 솔로(S)로 한 악기만 듣거나 뮤트(M)로 끌 수 있어요. 음표(♪)로 음정·박자를 다듬고, 왼쪽 레일 ‘스템’ 메뉴에서 다른 모델로 다시 나눌 수도 있어요.")
        case .stemsDownload:
            String(localized: "처음 분리할 때 AI 모델(약 13~480 MB)을 한 번 내려받고, 다음부터는 저장된 모델로 바로 나눠요. 모델과 품질은 ‘스템 설정’에서 바꾸고, 외부 WAV는 왼쪽 레일 ‘스템’의 ‘스템 가져오기…’로 가져와요.")
        case .markerDetail:
            String(localized: "AI에게 요청하거나 소리를 골라 수정본을 만들어요. 들어 본 뒤 아래에서 ‘이걸로 선택’이나 ‘원본 유지’를 누르세요.")
        case .checkupTab:
            String(localized: "앱이 곡 전체를 훑어 튀는 소리나 끊김을 정리해 둬요. 항목을 눌러 바로 들어 보고, 고칠 곳만 ‘수정본 만들기’나 ‘마커로 남기기’로 넘기세요.")
        case .masterTab:
            String(localized: "선택한 마커들을 원곡에 자연스럽게 이어 붙이고, 음량·고음 다듬기와 스트리밍 코덱 미리듣기까지 여기서 확인한 뒤 저장할 수 있어요.")
        case .spectrogram:
            String(localized: "가로로 끌면 시간 구간, 위아래로 네모 박스를 끌면 삐 소리·치찰음 같은 특정 주파수 대역만 콕 집어 마킹해요. 원본·스템·스펙트로그램 어느 줄에서나 드래그로 마커를 만들 수 있어요.")
        }
    }
}

// MARK: - Window coordinates

/// How a card's artwork and its words share one surface.
enum SpotlightCardForm: Equatable {
    /// Words only: the artwork plays on the control the card is about.
    case words
    /// The artwork's stage above the words.
    case stacked(CGSize)
    /// The stage to the left of the words, for a card that lies under a wide target.
    case beside(CGSize)

    static let inset: CGFloat = 12

    /// The card around words of this size (their own padding included).
    func cardSize(words: CGSize) -> CGSize {
        switch self {
        case .words: words
        case .stacked(let art): CGSize(width: max(words.width, art.width + 2 * Self.inset),
                                       height: Self.inset + art.height + words.height)
        case .beside(let art): CGSize(width: Self.inset + art.width + words.width,
                                      height: max(art.height + 2 * Self.inset, words.height))
        }
    }

    /// Where the stage lies in a card.
    func stageRect(in card: CGRect) -> CGRect? {
        switch self {
        case .words: nil
        case .stacked(let art): CGRect(x: card.midX - art.width / 2, y: card.minY + Self.inset,
                                       width: art.width, height: art.height)
        case .beside(let art): CGRect(x: card.minX + Self.inset, y: card.minY + Self.inset,
                                      width: art.width, height: card.height - 2 * Self.inset)
        }
    }
}

enum SpotlightLayout {
    static let cardWidth: CGFloat = 324
    /// The words of a card before they are measured.
    static let cardEstimatedHeight: CGFloat = 178
    private static let captionGap: CGFloat = 14
    private static let sideGap: CGFloat = 16
    private static let bottomMargin: CGFloat = 24

    static func form(for step: SpotlightStep) -> SpotlightCardForm { step.showcase.map { .stacked($0) } ?? .words }

    static func guideForm(for guide: ContextualGuide, downloadInBanner: Bool = false) -> SpotlightCardForm {
        guide == .stemsDownload && downloadInBanner ? .beside(guide.lottieSize) : .stacked(guide.lottieSize)
    }

    private static func waveformRect(_ anchors: [SpotlightTarget: CGRect], in size: CGSize) -> CGRect {
        anchors[.waveform] ?? CGRect(x: 64, y: 52, width: max(200, size.width - 64 - 344),
                                     height: max(200, size.height - 52))
    }

    private static func panelRect(_ anchors: [SpotlightTarget: CGRect], in size: CGSize) -> CGRect {
        anchors[.rightPanel] ?? CGRect(x: max(0, size.width - 344), y: 52, width: min(344, size.width),
                                       height: max(240, size.height - 52))
    }

    static func isLeftRailCutout(_ cutout: CGRect, in windowSize: CGSize) -> Bool {
        cutout.width <= 80 && cutout.midX < windowSize.width / 2
    }

    private static func clippedCutout(_ rect: CGRect, in size: CGSize) -> CGRect {
        let clipped = rect.intersection(CGRect(origin: .zero, size: size))
        return clipped.isNull ? .zero : clipped
    }

    static func cutoutRect(for step: SpotlightStep, anchors: [SpotlightTarget: CGRect],
                           in windowSize: CGSize) -> CGRect {
        let waveform = waveformRect(anchors, in: windowSize)
        let target = anchors[step.target]
        let rect: CGRect
        switch step {
        case .mark:
            // When stage controls sit in the left rail (or absent in fallback), include nearly the full waveform.
            if let stage = anchors[.stageControls], stage.maxX > waveform.minX + 4 {
                rect = CGRect(x: waveform.minX + 18, y: waveform.minY + 44,
                              width: waveform.width - 36, height: waveform.height - 62)
            } else {
                // Close to the lanes' own edges, so no lane name or section label is cut in half.
                rect = waveform.insetBy(dx: 4, dy: 4)
            }
        case .stage:
            if let target {
                rect = isLeftRailCutout(target, in: windowSize) ? target.insetBy(dx: 2, dy: 2) : target
            } else {
                rect = CGRect(x: 0, y: 52, width: 64, height: max(200, windowSize.height - 52)).insetBy(dx: 2, dy: 2)
            }
        case .panel:
            rect = panelRect(anchors, in: windowSize).insetBy(dx: 4, dy: 4)
        case .save:
            let button = target ?? CGRect(x: max(8, windowSize.width - 122), y: 11, width: 106, height: 34)
            rect = button.insetBy(dx: -6, dy: -5)
        }
        return clippedCutout(rect, in: windowSize)
    }

    private static let saveHalo = CGPoint(x: 160, y: 26)

    /// Where the artwork plays over the control itself; nil for a step whose artwork has a stage in the card.
    /// The drag goes over the middle of `lane`, the original's waveform, when enough of it shows to hold the drag.
    static func gestureRect(for step: SpotlightStep, cutout: CGRect, lane: CGRect? = nil, in windowSize: CGSize) -> CGRect? {
        switch step {
        case .mark:
            let width = min(360, max(180, cutout.width - 24))
            let height = min(140, max(96, cutout.height - 20))
            var middle = CGPoint(x: cutout.midX, y: cutout.midY)
            if let lane = lane?.intersection(cutout), lane.height >= 88 {
                middle = CGPoint(x: max(cutout.minX + width / 2, min(lane.midX, cutout.maxX - width / 2)),
                                 y: max(cutout.minY + height / 2, min(lane.midY, cutout.maxY - height / 2)))
            }
            // Move the whole composition at an edge so the renderer keeps its scale.
            return CGRect(x: max(0, min(middle.x - width / 2, windowSize.width - width)),
                          y: max(0, min(middle.y - height / 2, windowSize.height - height)),
                          width: min(width, windowSize.width), height: min(height, windowSize.height))
        case .stage, .panel:
            return nil
        case .save:
            return CGRect(x: min(max(8, cutout.midX - saveHalo.x), max(8, windowSize.width - 248)),
                          y: min(max(4, cutout.midY - saveHalo.y), max(4, windowSize.height - 124)),
                          width: 240, height: 120)
        }
    }

    /// The save button can be closer to the top/right edges than the artwork's transparent margins.
    /// Keep the frame inside the window but let those margins extend past it to center the halo.
    static func saveArtworkOffset(cutout: CGRect, gesture: CGRect) -> CGSize {
        CGSize(width: cutout.midX - (gesture.minX + saveHalo.x),
               height: cutout.midY - (gesture.minY + saveHalo.y))
    }

    static func captionOrigin(for step: SpotlightStep, cutout: CGRect, gesture: CGRect?,
                              cardSize: CGSize, in windowSize: CGSize) -> CGPoint {
        let right = windowSize.width - cardSize.width - 20
        let bottom = windowSize.height - cardSize.height - bottomMargin
        switch step {
        case .mark:
            return CGPoint(x: max(16, right), y: max(72, min(bottom, cutout.midY - cardSize.height / 2)))
        case .stage:
            return controlCaptionOrigin(cutout: cutout, cardSize: cardSize, in: windowSize)
        case .panel:
            return CGPoint(x: max(16, min(cutout.minX - cardSize.width - 24, right)),
                           y: max(16, min(bottom, cutout.minY + 16)))
        case .save:
            return CGPoint(x: max(20, min(right, cutout.maxX - cardSize.width)),
                           y: min(bottom, max((gesture?.maxY ?? cutout.maxY) + captionGap, cutout.maxY + 86)))
        }
    }

    /// The card for a control on the left rail: beside the rail. For one that sits elsewhere: the first side with room.
    private static func controlCaptionOrigin(cutout: CGRect, cardSize: CGSize, in windowSize: CGSize) -> CGPoint {
        let right = windowSize.width - cardSize.width - 16
        let bottom = windowSize.height - cardSize.height - bottomMargin
        let after = cutout.maxX + sideGap, before = cutout.minX - cardSize.width - sideGap
        if isLeftRailCutout(cutout, in: windowSize) {
            return CGPoint(x: max(16, min(right, after)), y: max(16, min(bottom, max(68, cutout.minY + 8))))
        }
        if cutout.maxY + captionGap <= bottom {
            return CGPoint(x: max(16, min(right, cutout.minX)), y: cutout.maxY + captionGap)
        }
        return CGPoint(x: after <= right ? after : max(16, before), y: max(16, min(bottom, cutout.minY)))
    }

    static func guideCutoutRect(for guide: ContextualGuide, anchors: [SpotlightTarget: CGRect],
                                stemsInGutter: Bool, downloadInBanner: Bool = false,
                                downloadInStageButton: Bool = false,
                                in windowSize: CGSize) -> CGRect {
        let wf = waveformRect(anchors, in: windowSize)
        let rect: CGRect
        switch guide.placement(stemsInGutter: stemsInGutter, downloadInBanner: downloadInBanner,
                               downloadInStageButton: downloadInStageButton) {
        case .detailButton:
            if let live = anchors[.detailButton], !live.isEmpty {
                rect = live.insetBy(dx: -3, dy: -3)
            } else {
                rect = CGRect(x: 6, y: 62, width: 52, height: 48)
            }
        case .stemsButton:
            if let live = anchors[.stemsButton], !live.isEmpty {
                rect = live.insetBy(dx: -3, dy: -3)
            } else {
                rect = CGRect(x: 6, y: 168, width: 52, height: 48)
            }
        case .stemGutter:
            if let live = anchors[.stemGutter], !live.isEmpty {
                rect = CGRect(x: live.minX + 2, y: live.minY + 2,
                              width: max(80, live.width - 4), height: max(28, live.height - 4))
            } else {
                rect = CGRect(x: wf.minX + 2, y: wf.minY + 116, width: 202,
                              height: min(260, max(140, wf.height - 128)))
            }
        case .rightPanel:
            rect = panelRect(anchors, in: windowSize).insetBy(dx: 4, dy: 4)
        case .spectrogram:
            if let live = anchors[.spectrogram], !live.isEmpty {
                // Keep +2 on the left so the fold chevron at Col.chevron (8pt) stays clear,
                // and -6 on the right so the halo clears the caption card over the right panel.
                rect = CGRect(x: live.minX + 2, y: live.minY + 2,
                              width: max(120, live.width - 8), height: max(48, live.height - 4))
            } else {
                rect = CGRect(x: wf.minX + 6, y: wf.minY + max(150, wf.height * 0.52),
                              width: max(120, wf.width - 12), height: max(120, wf.height * 0.48 - 6))
            }
        case .activityBanner:
            rect = anchors[.activityBanner]?.insetBy(dx: 6, dy: 2)
                ?? CGRect(x: 8, y: 4, width: max(200, windowSize.width - 16), height: 44)
        }
        return clippedCutout(rect, in: windowSize)
    }

    static func guideCaptionOrigin(for guide: ContextualGuide, cutout: CGRect, cardSize: CGSize,
                                   stemsInGutter: Bool, downloadInBanner: Bool = false,
                                   downloadInStageButton: Bool = false,
                                   in windowSize: CGSize) -> CGPoint {
        let right = windowSize.width - cardSize.width - 16
        let bottom = windowSize.height - cardSize.height - bottomMargin
        let x: CGFloat, y: CGFloat
        switch guide.placement(stemsInGutter: stemsInGutter, downloadInBanner: downloadInBanner,
                               downloadInStageButton: downloadInStageButton) {
        case .detailButton, .stemsButton:
            return controlCaptionOrigin(cutout: cutout, cardSize: cardSize, in: windowSize)
        case .stemGutter:
            x = cutout.maxX + 20
            y = max(68, cutout.midY - cardSize.height / 2)
        case .rightPanel:
            x = cutout.minX - cardSize.width - 24
            y = max(68, cutout.minY + 8)
        case .spectrogram:
            x = right
            y = max(68, cutout.minY)
        case .activityBanner:
            x = (windowSize.width - cardSize.width) / 2
            y = cutout.maxY + 20
        }
        return CGPoint(x: max(16, min(right, x)), y: max(16, min(bottom, y)))
    }
}

struct SpotlightScrimShape: Shape {
    var cutout: CGRect
    var cornerRadius: CGFloat
    /// How far the scrim goes on above its own area, to cover the title bar too.
    var above: CGFloat = 0

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(.init(cutout.origin.x, cutout.origin.y), .init(cutout.size.width, cutout.size.height)) }
        set {
            cutout = CGRect(x: newValue.first.first, y: newValue.first.second,
                            width: newValue.second.first, height: newValue.second.second)
        }
    }

    /// The window with the cutout as a hole. The hole is plain path elements wound against the window's rectangle, so
    /// it is cut out under the even-odd rule the backdrop fills with and under the non-zero rule too, whatever a SwiftUI
    /// release makes of a `.continuous` rounded rect added into a path that already holds another shape.
    func path(in rect: CGRect) -> Path {
        let hole = cutout.intersection(rect)
        let rect = CGRect(x: rect.minX, y: rect.minY - above, width: rect.width, height: rect.height + above)
        guard !hole.isEmpty else { return Path(rect) }
        let corners = CGSize(width: cornerRadius, height: cornerRadius)
        let holePath = Path(roundedRect: hole, cornerSize: corners, style: .continuous).cgPath
        let scrim = CGMutablePath()
        // the window's corners in the turn opposite to the hole's
        let window = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                      CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        scrim.addLines(between: Self.signedArea(holePath) > 0 ? window.reversed() : window)
        scrim.closeSubpath()
        scrim.addPath(holePath)
        return Path(scrim)
    }

    /// Twice the signed area of the polygon through a path's on-curve points: its sign is the path's turn (for the
    /// one convex subpath a rounded rect is).
    static func signedArea(_ path: CGPath) -> CGFloat {
        var points: [CGPoint] = []
        path.applyWithBlock { element in
            let e = element.pointee
            switch e.type {
            case .moveToPoint, .addLineToPoint: points.append(e.points[0])
            case .addQuadCurveToPoint: points.append(e.points[1])
            case .addCurveToPoint: points.append(e.points[2])
            case .closeSubpath: break
            @unknown default: break
            }
        }
        guard points.count > 2 else { return 0 }
        return zip(points, points.dropFirst() + [points[0]]).reduce(0) { $0 + $1.0.x * $1.1.y - $1.1.x * $1.0.y }
    }
}

private struct SpotlightBackdrop: View {
    let cutout: CGRect
    let radius: CGFloat
    let accent: NSColor
    /// The title bar over the workbench; nothing over a sheet.
    var above: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let scrim = SpotlightScrimShape(cutout: cutout, cornerRadius: radius, above: above)
        let dark = colorScheme == .dark
        scrim
            .fill(Color(red: 0.035, green: 0.043, blue: 0.065).opacity(dark ? 0.66 : 0.52), style: FillStyle(eoFill: true))
            // The visible hole is also modal. Do not forward a tap to the highlighted control.
            .contentShape(Rectangle())
            .onTapGesture {}
            .overlay {
                // The light falls on the scrim only: what is lit stays as it is.
                ZStack {
                    ring(outset: 0)
                        .stroke(Color(accent), lineWidth: 5)
                        .blur(radius: 9)
                        .opacity(dark ? 0.50 : 0.62)
                    ring(outset: 3.5)
                        .strokeBorder(Color(accent).opacity(0.26), lineWidth: 3.5)
                }
                .mask(scrim.fill(Color.black, style: FillStyle(eoFill: true)))
                .allowsHitTesting(false)
            }
            .overlay { ring(outset: 0).strokeBorder(Color(accent), lineWidth: 1.5).allowsHitTesting(false) }
            .accessibilityHidden(true)
    }

    private func ring(outset: CGFloat) -> SpotlightRing {
        SpotlightRing(cutout: cutout.insetBy(dx: -outset, dy: -outset), cornerRadius: radius + outset)
    }
}

/// The cutout's outline in the window's own space, so it moves with the scrim's hole.
private struct SpotlightRing: InsettableShape {
    var cutout: CGRect
    var cornerRadius: CGFloat
    var inset: CGFloat = 0

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(.init(cutout.origin.x, cutout.origin.y), .init(cutout.size.width, cutout.size.height)) }
        set {
            cutout = CGRect(x: newValue.first.first, y: newValue.first.second,
                            width: newValue.second.first, height: newValue.second.second)
        }
    }

    func path(in rect: CGRect) -> Path {
        Path(roundedRect: cutout.insetBy(dx: inset, dy: inset), cornerRadius: max(0, cornerRadius - inset), style: .continuous)
    }

    func inset(by amount: CGFloat) -> SpotlightRing {
        var ring = self
        ring.inset += amount
        return ring
    }
}

/// The frame an animation plays in: a recess in the card, in the window shell's tone, so the artwork's own cards stand
/// out on it in both themes.
struct ShowcaseStage: View {
    let lottie: String
    let size: CGSize
    var radius: CGFloat = 10

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        LottieView(name: lottie)
            .id(lottie)
            .frame(width: size.width, height: size.height)
            .frame(maxHeight: .infinity)
            .background(shape.fill(Color(Theme.canvas)))
            .overlay(shape.strokeBorder(Color(Theme.hairline), lineWidth: 1))
            .allowsHitTesting(false)
    }
}

/// What a card or the help sheet is about: a sign and a few words (or "2 / 4") in the colour of its highlight.
struct SpotlightBadge: View {
    let symbol: String
    let text: String
    let accent: NSColor

    var body: some View {
        let red = accent == Theme.markTone
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(Theme.digits(12, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(Color(red ? Theme.accentText : Theme.waveNow))
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Color(red ? Theme.markSoft : Theme.waveFill), in: Capsule())
    }
}

/// Where a tour is: one short bar per step, the current one long. Each can be pressed.
struct StepProgress: View {
    let titles: [String]
    let current: Int
    let accent: NSColor
    let show: (Int) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(titles.indices, id: \.self) { index in
                let selected = index == current
                Button { show(index) } label: {
                    Capsule()
                        .fill(Color(selected ? accent : Theme.faint))
                        .frame(width: selected ? 20 : 6, height: 6)
                        .padding(.horizontal, index == 0 ? 0 : 4)
                        .padding(.trailing, index == 0 ? 4 : 0)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(titles[index])
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

/// The round close key of a card or a sheet.
struct RoundCloseButton: View {
    var size: CGFloat = 24
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("닫기", systemImage: "xmark")
                .labelStyle(.iconOnly)
                .font(.system(size: size * 0.4, weight: .bold))
                .foregroundStyle(Color(Theme.sub))
                .frame(width: size, height: size)
                .background(Circle().fill(Color(Theme.well)))
                .overlay(Circle().strokeBorder(Color(Theme.cardEdge), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
    }
}

/// A raised card over the scrim: the card surface, a hairline, light on its top edge and a soft shadow under it.
private struct SpotlightCard<Close: View, Controls: View>: View {
    let symbol: String
    let badge: String
    let accent: NSColor
    let title: String
    let message: String
    var form: SpotlightCardForm = .words
    var lottie = ""
    var width: CGFloat = SpotlightLayout.cardWidth
    @ViewBuilder let close: () -> Close
    @ViewBuilder let controls: () -> Controls
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let dark = colorScheme == .dark
        Group {
            switch form {
            case .words:
                words
            case .stacked(let art):
                VStack(spacing: 0) {
                    ShowcaseStage(lottie: lottie, size: art).padding(.top, SpotlightCardForm.inset)
                    words
                }
            case .beside(let art):
                HStack(spacing: 0) {
                    ShowcaseStage(lottie: lottie, size: art)
                        .padding(.vertical, SpotlightCardForm.inset)
                        .padding(.leading, SpotlightCardForm.inset)
                    words
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background {
            shape.fill(Color(Theme.cardBg))
                .shadow(color: .black.opacity(dark ? 0.50 : 0.24), radius: 26, y: 14)
                .shadow(color: .black.opacity(dark ? 0.35 : 0.12), radius: 3, y: 1)
        }
        .overlay(shape.strokeBorder(Color(Theme.cardEdge), lineWidth: 1))
        .overlay {
            shape.inset(by: 1).strokeBorder(
                LinearGradient(colors: [.white.opacity(dark ? 0.10 : 0.8), .white.opacity(0)], startPoint: .top,
                               endPoint: UnitPoint(x: 0.5, y: 0.3)), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                SpotlightBadge(symbol: symbol, text: badge, accent: accent)
                Spacer(minLength: 8)
                close()
            }
            Text(title)
                .font(.system(size: 16, weight: .bold))
                .tracking(-0.2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 11)
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(Color(Theme.soft))
                .lineSpacing(3.5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            HStack(spacing: 8) { controls() }
                .padding(.top, 15)
        }
        .foregroundStyle(Color(Theme.ink))
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 16)
        .frame(width: width)
    }
}

/// A tour card's buttons: where it is and the arrow keys on the left, back and on at the right.
private struct TourControls: View {
    let titles: [String]
    let current: Int
    let accent: NSColor
    let show: (Int) -> Void
    let finish: () -> Void

    var body: some View {
        let last = current == titles.count - 1
        let progress = StepProgress(titles: titles, current: current, accent: accent, show: show)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                progress
                HStack(spacing: 3) {
                    KeyCap(key: "←")
                    KeyCap(key: "→")
                }
                .accessibilityHidden(true)
            }
            progress
        }
        Spacer(minLength: 4)
        if current > 0 {
            Button("이전") { show(current - 1) }
                .buttonStyle(OutlineButtonStyle(tall: true))
                .fixedSize()
        }
        Button(last ? String(localized: "시작하기") : String(localized: "다음")) {
            if last { finish() } else { show(current + 1) }
        }
        .buttonStyle(PrimaryButtonStyle())
        .keyboardShortcut(.defaultAction)
        .fixedSize()
    }
}

/// "건너뛰기" with the key that does it.
private struct SkipButton: View {
    let action: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Button("건너뛰기", action: action)
                .buttonStyle(TextButtonStyle())
                .keyboardShortcut(.cancelAction)
            KeyCap(key: "esc").accessibilityHidden(true)
        }
    }
}

/// How a tour moves from one step to the next.
private let spotlightMotion = Animation.smooth(duration: 0.36)

// MARK: - First-click guides

struct ContextualSpotlightOverlay: View {
    let guide: ContextualGuide
    let stemsInGutter: Bool
    var downloadInBanner: Bool = false
    var downloadInStageButton: Bool = false
    let anchors: [SpotlightTarget: SwiftUI.Anchor<CGRect>]
    let onDismiss: () -> Void
    let onDisableAll: () -> Void
    var timelineSpectroRect: CGRect = .zero
    var timelineStemsGutterRect: CGRect = .zero

    @FocusState private var focused: Bool
    @State private var cardHeight: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let rects: [SpotlightTarget: CGRect] = {
                var merged = anchors.mapValues { geometry[$0] }
                if let wf = merged[.waveform] {
                    if !timelineSpectroRect.isEmpty {
                        merged[.spectrogram] = timelineSpectroRect.offsetBy(dx: wf.minX, dy: wf.minY)
                    }
                    if !timelineStemsGutterRect.isEmpty {
                        merged[.stemGutter] = timelineStemsGutterRect.offsetBy(dx: wf.minX, dy: wf.minY)
                    }
                }
                return merged
            }()
            let cutout = SpotlightLayout.guideCutoutRect(for: guide, anchors: rects,
                                                         stemsInGutter: stemsInGutter,
                                                         downloadInBanner: downloadInBanner,
                                                         downloadInStageButton: downloadInStageButton, in: size)
            let placement = guide.placement(stemsInGutter: stemsInGutter, downloadInBanner: downloadInBanner,
                                            downloadInStageButton: downloadInStageButton)
            let form = SpotlightLayout.guideForm(for: guide, downloadInBanner: downloadInBanner)
            let words = CGSize(width: SpotlightLayout.cardWidth, height: SpotlightLayout.cardEstimatedHeight)
            let estimate = form.cardSize(words: words)
            let cardSize = CGSize(width: estimate.width, height: cardHeight ?? estimate.height)
            let origin = SpotlightLayout.guideCaptionOrigin(for: guide, cutout: cutout, cardSize: cardSize,
                                                            stemsInGutter: stemsInGutter,
                                                            downloadInBanner: downloadInBanner,
                                                            downloadInStageButton: downloadInStageButton, in: size)
            let onButton = placement == .detailButton || placement == .stemsButton || placement == .activityBanner

            SpotlightBackdrop(cutout: cutout, radius: onButton ? 10 : 12, accent: guide.accent,
                              above: geometry.safeAreaInsets.top)

            SpotlightCard(symbol: guide.symbol, badge: guide.badge, accent: guide.accent, title: guide.title,
                          message: guide.body, form: form, lottie: guide.lottieName) {
                RoundCloseButton(action: onDismiss)
            } controls: {
                Button("모든 안내 끄기", action: onDisableAll)
                    .buttonStyle(TextButtonStyle())
                Spacer()
                Button("알겠어요", action: onDismiss)
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
            .offset(x: origin.x, y: origin.y)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(keys: [.return, .space, .escape], phases: .down) { _ in
            onDismiss()
            return .handled
        }
    }
}

// MARK: - Tour

struct SpotlightOnboardingOverlay: View {
    @Binding var step: SpotlightStep?
    let anchors: [SpotlightTarget: SwiftUI.Anchor<CGRect>]
    var timelineWaveRect: CGRect = .zero
    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var cardHeight: CGFloat?

    var body: some View {
        if let current = step {
            GeometryReader { geometry in
                let size = geometry.size
                let rects = anchors.mapValues { geometry[$0] }
                let cutout = SpotlightLayout.cutoutRect(for: current, anchors: rects, in: size)
                let lane = timelineWaveRect.isEmpty ? nil : rects[.waveform].map {
                    timelineWaveRect.offsetBy(dx: $0.minX, dy: $0.minY)
                }
                let gesture = SpotlightLayout.gestureRect(for: current, cutout: cutout, lane: lane, in: size)
                let form = SpotlightLayout.form(for: current)
                let words = CGSize(width: SpotlightLayout.cardWidth, height: SpotlightLayout.cardEstimatedHeight)
                let estimate = form.cardSize(words: words)
                let cardSize = CGSize(width: estimate.width, height: cardHeight ?? estimate.height)
                let origin = SpotlightLayout.captionOrigin(for: current, cutout: cutout, gesture: gesture,
                                                           cardSize: cardSize, in: size)

                SpotlightBackdrop(cutout: cutout, radius: current.cutoutRadius, accent: current.accent,
                              above: geometry.safeAreaInsets.top)

                if let gesture {
                    LottieView(name: current.lottieName)
                        .id(current)
                        .frame(width: gesture.width, height: gesture.height)
                        .offset(current == .save ? SpotlightLayout.saveArtworkOffset(cutout: cutout, gesture: gesture) : .zero)
                        .position(x: gesture.midX, y: gesture.midY)
                        .allowsHitTesting(false)
                }

                caption(for: current, form: form)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        withAnimation(reduceMotion || cardHeight == nil ? nil : spotlightMotion) { cardHeight = height }
                    }
                    .offset(x: origin.x, y: origin.y)
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(keys: [.rightArrow, .space, .return], phases: .down) { _ in
                advance(from: current)
                return .handled
            }
            .onKeyPress(.leftArrow, phases: .down) { _ in
                previous(from: current)
                return .handled
            }
            .onKeyPress(.escape, phases: .down) { _ in
                onFinish()
                return .handled
            }
        }
    }

    private func caption(for current: SpotlightStep, form: SpotlightCardForm) -> some View {
        let steps = SpotlightStep.allCases
        return SpotlightCard(symbol: current.symbol, badge: "\(current.rawValue + 1) / \(steps.count)", accent: current.accent,
                             title: current.title, message: current.body, form: form, lottie: current.lottieName) {
            SkipButton(action: onFinish)
        } controls: {
            TourControls(titles: steps.map(\.title), current: current.rawValue, accent: current.accent,
                         show: { show(steps[$0]) }, finish: onFinish)
        }
    }

    private func show(_ destination: SpotlightStep) {
        withAnimation(reduceMotion ? nil : spotlightMotion) {
            step = destination
        }
    }

    private func previous(from current: SpotlightStep) {
        if let previous = SpotlightStep(rawValue: current.rawValue - 1) { show(previous) }
    }

    private func advance(from current: SpotlightStep) {
        if let next = SpotlightStep(rawValue: current.rawValue + 1) {
            show(next)
        } else {
            onFinish()
        }
    }
}

// MARK: - Library Tour

enum LibrarySpotlightStep: Int, CaseIterable, Identifiable {
    case importSong = 0, projectList = 1, aiStatus = 2

    var id: Int { rawValue }

    var target: SpotlightTarget {
        switch self {
        case .importSong: .libraryStart
        case .projectList: .libraryList
        case .aiStatus: .aiStatus
        }
    }

    var lottieName: String {
        switch self {
        case .importSong: "library-import"
        case .projectList: "library-list"
        case .aiStatus: "guide-ai-connect"
        }
    }

    var lottieSize: CGSize {
        switch self {
        case .importSong, .projectList: CGSize(width: 300, height: 160)
        case .aiStatus: CGSize(width: 300, height: 164)
        }
    }

    var symbol: String {
        switch self {
        case .importSong: "music.note"
        case .projectList: "music.note.list"
        case .aiStatus: "cpu"
        }
    }

    var accent: NSColor {
        self == .projectList ? Theme.markTone : Theme.waveNow
    }

    var cutoutRadius: CGFloat {
        self == .aiStatus ? 10 : 12
    }

    var title: String {
        switch self {
        case .importSong: String(localized: "노래를 불러오거나 새 비트로 시작해요")
        case .projectList: String(localized: "작업하던 곡과 남은 선택을 한눈에 봐요")
        case .aiStatus: String(localized: "AI 연결은 선택 사항 · 오른쪽 위에서 확인해요")
        }
    }

    var body: String {
        switch self {
        case .importSong:
            String(localized: "‘노래 파일 가져오기…’로 .mp3·.wav·ZIP이나 곡 폴더를 열거나 창에 바로 끌어다 놓으세요. 원본은 건드리지 않고 사본으로 작업하며, 새 반주(비트)를 만들어 곡을 뽑을 수도 있어요.")
        case .projectList:
            String(localized: "목록에서 각 곡의 진행 상태(고를 것·마커·끝남)를 확인하고 눌러 이어서 작업해요. 곡이 많아지면 검색으로 찾고, ‘다른 프로젝트 열기…’로 폴더를 고를 수도 있어요.")
        case .aiStatus:
            String(localized: "AI를 연결하지 않아도 직접 수정·스템 분리·완성본 저장을 모두 쓸 수 있어요. Claude Code·Codex 같은 AI를 연결하면 대화로 곡을 다듬고 Suno 반주 작업도 함께할 수 있어요.")
        }
    }
}

enum LibrarySpotlightLayout {
    static let cardWidth: CGFloat = SpotlightLayout.cardWidth
    /// Words in the longest translation; the room a card needs under its target.
    private static let tallCardHeight: CGFloat = 254
    private static let gap: CGFloat = 18
    private static let bottomMargin: CGFloat = 24

    private static func clipped(_ rect: CGRect, in size: CGSize) -> CGRect {
        let out = rect.intersection(CGRect(origin: .zero, size: size))
        return out.isNull ? .zero : out
    }

    static func cutoutRect(for step: LibrarySpotlightStep, anchors: [SpotlightTarget: CGRect],
                           in windowSize: CGSize) -> CGRect {
        let raw: CGRect
        switch step {
        case .importSong:
            let target = anchors[.libraryStart] ?? CGRect(x: max(28, windowSize.width - 320), y: 74, width: 280, height: 40)
            raw = besideCard(target.insetBy(dx: -6, dy: -6), art: step.lottieSize, in: windowSize)
        case .projectList:
            let target = anchors[.libraryList] ?? CGRect(x: max(28, (windowSize.width - 684) / 2), y: 124,
                                                         width: min(684, windowSize.width - 56), height: 120)
            let maxBottom = max(target.minY + 96, windowSize.height - tallCardHeight - bottomMargin - 20)
            raw = CGRect(x: target.minX - 6, y: target.minY - 6, width: target.width + 12,
                         height: min(target.height + 12, max(96, maxBottom - (target.minY - 6))))
        case .aiStatus:
            let target = anchors[.aiStatus] ?? CGRect(x: max(16, windowSize.width - 156), y: 10, width: 136, height: 28)
            raw = target.insetBy(dx: -6, dy: -4)
        }
        return clipped(raw, in: windowSize)
    }

    /// A card under a wide target lies down; one beside its target stands up.
    static func form(for step: LibrarySpotlightStep, cutout: CGRect, in windowSize: CGSize) -> SpotlightCardForm {
        switch step {
        case .aiStatus: .stacked(step.lottieSize)
        case .projectList: .beside(step.lottieSize)
        case .importSong: fitsUnder(cutout, in: windowSize) ? .beside(step.lottieSize) : .stacked(step.lottieSize)
        }
    }

    /// A wide target in a small window has no room under it or beside it: light as much of it, from its leading edge
    /// where its button is, as leaves the card its place.
    private static func besideCard(_ target: CGRect, art: CGSize, in windowSize: CGSize) -> CGRect {
        let words = CGSize(width: cardWidth, height: tallCardHeight)
        let card = SpotlightCardForm.stacked(art).cardSize(words: words).width
        guard !fitsUnder(target, in: windowSize), target.minX < card + 36,
              windowSize.width - target.maxX < card + 36 else { return target }
        var lit = target
        lit.size.width = max(120, windowSize.width - card - 36 - target.minX)
        return lit
    }

    private static func fitsUnder(_ cutout: CGRect, in windowSize: CGSize) -> Bool {
        windowSize.height - cutout.maxY - bottomMargin >= tallCardHeight + gap
    }

    static func captionOrigin(for step: LibrarySpotlightStep, cutout: CGRect, cardSize: CGSize,
                              in windowSize: CGSize) -> CGPoint {
        let right = windowSize.width - cardSize.width - 16
        let bottom = windowSize.height - cardSize.height - bottomMargin
        let x: CGFloat, y: CGFloat
        switch step {
        case .aiStatus:
            x = right
            y = max(56, cutout.maxY + 14)
        case .importSong where !fitsUnder(cutout, in: windowSize):
            x = windowSize.width - cutout.maxX >= cardSize.width + 32 ? cutout.maxX + 20 : cutout.minX - cardSize.width - 20
            y = max(56, cutout.minY)
        case .projectList, .importSong:
            x = (windowSize.width - cardSize.width) / 2
            y = cutout.maxY + gap
        }
        return CGPoint(x: max(16, min(right, x)), y: max(16, min(bottom, y)))
    }
}

struct LibrarySpotlightOverlay: View {
    @Binding var step: LibrarySpotlightStep?
    let anchors: [SpotlightTarget: SwiftUI.Anchor<CGRect>]
    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var cardHeight: CGFloat?

    var body: some View {
        if let current = step {
            GeometryReader { geometry in
                let size = geometry.size
                let rects = anchors.mapValues { geometry[$0] }
                let cutout = LibrarySpotlightLayout.cutoutRect(for: current, anchors: rects, in: size)
                let form = LibrarySpotlightLayout.form(for: current, cutout: cutout, in: size)
                let words = CGSize(width: LibrarySpotlightLayout.cardWidth, height: SpotlightLayout.cardEstimatedHeight)
                let estimate = form.cardSize(words: words)
                let cardSize = CGSize(width: estimate.width, height: cardHeight ?? estimate.height)
                let origin = LibrarySpotlightLayout.captionOrigin(for: current, cutout: cutout, cardSize: cardSize, in: size)
                let steps = LibrarySpotlightStep.allCases

                SpotlightBackdrop(cutout: cutout, radius: current.cutoutRadius, accent: current.accent,
                              above: geometry.safeAreaInsets.top)

                SpotlightCard(symbol: current.symbol, badge: "\(current.rawValue + 1) / \(steps.count)",
                              accent: current.accent, title: current.title, message: current.body,
                              form: form, lottie: current.lottieName) {
                    SkipButton(action: onFinish)
                } controls: {
                    TourControls(titles: steps.map(\.title), current: current.rawValue, accent: current.accent,
                                 show: { show(steps[$0]) }, finish: onFinish)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    withAnimation(reduceMotion || cardHeight == nil ? nil : spotlightMotion) { cardHeight = height }
                }
                .offset(x: origin.x, y: origin.y)
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(keys: [.rightArrow, .space, .return], phases: .down) { _ in
                advance(from: current)
                return .handled
            }
            .onKeyPress(.leftArrow, phases: .down) { _ in
                previous(from: current)
                return .handled
            }
            .onKeyPress(.escape, phases: .down) { _ in
                onFinish()
                return .handled
            }
        }
    }

    private func show(_ destination: LibrarySpotlightStep) {
        withAnimation(reduceMotion ? nil : spotlightMotion) {
            step = destination
        }
    }

    private func previous(from current: LibrarySpotlightStep) {
        if let previous = LibrarySpotlightStep(rawValue: current.rawValue - 1) { show(previous) }
    }

    private func advance(from current: LibrarySpotlightStep) {
        if let next = LibrarySpotlightStep(rawValue: current.rawValue + 1) {
            show(next)
        } else {
            onFinish()
        }
    }
}

// MARK: - AI Setup Sheet Spotlight

enum AISetupTarget: Hashable {
    case engineCard, aiCommandBlock
}

struct AISetupAnchorKey: PreferenceKey {
    static var defaultValue: [AISetupTarget: SwiftUI.Anchor<CGRect>] = [:]

    static func reduce(value: inout [AISetupTarget: SwiftUI.Anchor<CGRect>],
                       nextValue: () -> [AISetupTarget: SwiftUI.Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

enum AISetupSpotlightLayout {
    static let lottieSize = CGSize(width: 248, height: 136)
    static let cardWidth: CGFloat = 314
    static let form = SpotlightCardForm.beside(lottieSize)
    static let margin: CGFloat = 16
    static let cutoutGap: CGFloat = 12

    static func cutoutRect(engineReady: Bool, anchors: [AISetupTarget: CGRect], in sheetSize: CGSize) -> CGRect {
        let target: CGRect = engineReady
            ? (anchors[.aiCommandBlock] ?? CGRect(x: 34, y: 244, width: max(120, sheetSize.width - 68), height: 112))
            : (anchors[.engineCard] ?? CGRect(x: 20, y: 68, width: max(120, sheetSize.width - 40), height: 130))
        let out = target.insetBy(dx: -4, dy: -4).intersection(CGRect(origin: .zero, size: sheetSize))
        return out.isNull ? .zero : out
    }

    /// The card over or under the highlighted block, on the side with more room.
    static func captionOrigin(cutout: CGRect, cardSize: CGSize, in sheetSize: CGSize) -> CGPoint {
        let above = cutout.minY - margin, below = sheetSize.height - cutout.maxY - margin
        let y = above >= below ? cutout.minY - cutoutGap - cardSize.height : cutout.maxY + cutoutGap
        return CGPoint(x: max(margin, (sheetSize.width - cardSize.width) / 2),
                       y: max(margin, min(sheetSize.height - margin - cardSize.height, y)))
    }
}

struct AISetupSpotlightOverlay: View {
    let engineReady: Bool
    /// uv is installed (only the engine folder is missing): installing uv again changes nothing, the app has to
    /// go back next to its engine folder. Defaults to false (the uv step) for callers that do not know.
    var uvInstalled: Bool = false
    let anchors: [AISetupTarget: SwiftUI.Anchor<CGRect>]
    let onDismiss: () -> Void
    let onDisableAll: () -> Void

    @FocusState private var focused: Bool
    @State private var cardHeight: CGFloat?

    /// The card's words for the setup state: AI connection when the engine is ready; with uv but no engine
    /// folder, put AfterTake.app back in its build folder; with neither, install uv.
    static func copy(engineReady: Bool, uvInstalled: Bool) -> (badge: String, title: String, message: String) {
        if engineReady {
            return (String(localized: "AI 연결 안내"),
                    String(localized: "명령을 한 번만 등록하면 AI와 함께 다듬어요"),
                    String(localized: "쓰는 AI 도구를 골라 ‘명령 복사’ 후 터미널에 붙여넣고, AI 창을 다시 여세요. AI 없이도 앱의 기본 수정과 스템 분리는 바로 쓸 수 있어요."))
        }
        if uvInstalled {
            return (String(localized: "엔진 · AI 설정 안내"),
                    String(localized: "AfterTake.app을 원래 build 폴더로 되돌려 주세요"),
                    String(localized: "uv는 이미 설치돼 있어요. 앱이 engine 폴더를 찾지 못한 것이니 uv를 다시 설치하지 말고, AfterTake.app을 처음 만든 build 폴더(engine 폴더 옆)로 옮긴 뒤 다시 열고 ‘상태 다시 확인’을 눌러 주세요."))
        }
        return (String(localized: "엔진 · AI 설정 안내"),
                String(localized: "먼저 오디오 처리 엔진(uv)을 준비해 주세요"),
                String(localized: "강조된 안내대로 uv를 설치한 뒤 ‘상태 다시 확인’을 누르면 오디오 수정과 AI 연결을 모두 쓸 수 있어요."))
    }

    var body: some View {
        let accent = engineReady ? Theme.waveNow : Theme.markTone
        let (badge, title, message) = Self.copy(engineReady: engineReady, uvInstalled: uvInstalled)

        GeometryReader { geometry in
            let size = geometry.size
            let rects = anchors.mapValues { geometry[$0] }
            let cutout = AISetupSpotlightLayout.cutoutRect(engineReady: engineReady, anchors: rects, in: size)
            let form = AISetupSpotlightLayout.form
            let words = CGSize(width: AISetupSpotlightLayout.cardWidth, height: SpotlightLayout.cardEstimatedHeight)
            let estimate = form.cardSize(words: words)
            let cardSize = CGSize(width: estimate.width, height: cardHeight ?? estimate.height)
            let origin = AISetupSpotlightLayout.captionOrigin(cutout: cutout, cardSize: cardSize, in: size)

            SpotlightBackdrop(cutout: cutout, radius: 10, accent: accent)

            SpotlightCard(symbol: engineReady ? "cpu" : "gearshape", badge: badge, accent: accent, title: title,
                          message: message, form: form, lottie: "guide-ai-connect",
                          width: AISetupSpotlightLayout.cardWidth) {
                RoundCloseButton(action: onDismiss)
            } controls: {
                Button("모든 안내 끄기", action: onDisableAll)
                    .buttonStyle(TextButtonStyle())
                Spacer()
                Button("알겠어요", action: onDismiss)
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
            .offset(x: origin.x, y: origin.y)
        }
        .clipped()
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(keys: [.return, .space, .escape], phases: .down) { _ in
            onDismiss()
            return .handled
        }
    }
}
