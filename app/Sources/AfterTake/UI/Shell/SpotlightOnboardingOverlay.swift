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

    var accent: NSColor { self == .mark ? Theme.markTone : Theme.waveNow }

    var cutoutRadius: CGFloat {
        switch self {
        case .mark: 14
        case .stage, .save: 10
        case .panel: 12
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

enum SpotlightLayout {
    static let cardWidth: CGFloat = 324
    static let cardEstimatedHeight: CGFloat = 178
    private static let tallCardHeight: CGFloat = 254
    private static let captionGap: CGFloat = 14
    private static let bottomMargin: CGFloat = 24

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
                rect = CGRect(x: waveform.minX + 18, y: waveform.minY + 12,
                              width: waveform.width - 36, height: waveform.height - 24)
            }
        case .stage:
            if let target {
                rect = isLeftRailCutout(target, in: windowSize) ? target.insetBy(dx: 2, dy: 2) : target
            } else {
                rect = CGRect(x: 0, y: 52, width: 64, height: max(200, windowSize.height - 52)).insetBy(dx: 2, dy: 2)
            }
        case .panel:
            let panel = panelRect(anchors, in: windowSize)
            rect = CGRect(x: panel.minX + 4, y: panel.minY + 4, width: panel.width - 8,
                          height: min(panel.height - 8, max(240, windowSize.height * 0.66)))
        case .save:
            let button = target ?? CGRect(x: max(8, windowSize.width - 122), y: 11, width: 106, height: 34)
            rect = button.insetBy(dx: -6, dy: -5)
        }
        return clippedCutout(rect, in: windowSize)
    }

    private static let saveHalo = CGPoint(x: 160, y: 26)

    // The AppKit bar starts at x = 4. Both artwork halos (54, 151) sit 2pt right of the button centers (52, 149).
    static let stageArtworkOffset = CGSize(width: -2, height: 0)

    static func gestureRect(for step: SpotlightStep, cutout: CGRect, in windowSize: CGSize) -> CGRect {
        let rect: CGRect
        switch step {
        case .mark:
            let width = min(360, max(180, cutout.width - 24))
            let height = min(140, max(96, cutout.height - 20))
            rect = CGRect(x: cutout.midX - width / 2, y: cutout.midY - height / 2, width: width, height: height)
        case .stage:
            if isLeftRailCutout(cutout, in: windowSize) {
                let maxTop = max(16, windowSize.height - 164 - tallCardHeight - captionGap - bottomMargin)
                rect = CGRect(x: cutout.maxX + 16, y: min(maxTop, max(68, cutout.minY + 8)), width: 300, height: 164)
            } else {
                rect = CGRect(x: cutout.minX - 2, y: cutout.minY - 2, width: 300, height: 164)
            }
        case .panel:
            let width = min(300, max(180, cutout.width - 16))
            rect = CGRect(x: cutout.midX - width / 2, y: cutout.minY + 12, width: width, height: 180)
        case .save:
            return CGRect(x: min(max(8, cutout.midX - saveHalo.x), max(8, windowSize.width - 248)),
                          y: min(max(4, cutout.midY - saveHalo.y), max(4, windowSize.height - 124)),
                          width: 240, height: 120)
        }
        return clampedGesture(rect, in: windowSize)
    }

    // Move the whole composition at an edge so the renderer keeps its scale.
    private static func clampedGesture(_ rect: CGRect, in windowSize: CGSize) -> CGRect {
        return CGRect(x: max(0, min(rect.minX, windowSize.width - rect.width)),
                      y: max(0, min(rect.minY, windowSize.height - rect.height)),
                      width: min(rect.width, windowSize.width), height: min(rect.height, windowSize.height))
    }

    /// The save button can be closer to the top/right edges than the artwork's transparent margins.
    /// Keep the frame inside the window but let those margins extend past it to center the halo.
    static func saveArtworkOffset(cutout: CGRect, gesture: CGRect) -> CGSize {
        CGSize(width: cutout.midX - (gesture.minX + saveHalo.x),
               height: cutout.midY - (gesture.minY + saveHalo.y))
    }

    static func captionOrigin(for step: SpotlightStep, cutout: CGRect, gesture: CGRect,
                              cardSize: CGSize, in windowSize: CGSize) -> CGPoint {
        let right = windowSize.width - cardSize.width - 20
        let bottom = windowSize.height - cardSize.height - bottomMargin
        switch step {
        case .mark:
            return CGPoint(x: max(16, right), y: max(72, min(bottom, cutout.midY - cardSize.height / 2)))
        case .stage:
            return stageCaptionOrigin(cutout: cutout, gesture: gesture, cardSize: cardSize, in: windowSize)
        case .panel:
            return CGPoint(x: max(20, min(cutout.minX - cardSize.width - 24, right)),
                           y: max(72, min(bottom, cutout.minY + 32)))
        case .save:
            return CGPoint(x: max(20, min(right, cutout.maxX - cardSize.width)),
                           y: min(bottom, max(gesture.maxY + 14, cutout.maxY + 86)))
        }
    }

    private static func stageCaptionOrigin(cutout: CGRect, gesture: CGRect, cardSize: CGSize,
                                           in windowSize: CGSize) -> CGPoint {
        let right = windowSize.width - cardSize.width - 16
        let bottom = windowSize.height - cardSize.height - bottomMargin
        if isLeftRailCutout(cutout, in: windowSize) {
            if gesture.maxY + captionGap + cardSize.height <= windowSize.height - bottomMargin {
                return CGPoint(x: max(16, min(right, gesture.minX)), y: gesture.maxY + captionGap)
            }
            let x = gesture.maxX + 16 <= right ? gesture.maxX + 16 : gesture.minX - cardSize.width - 16
            return CGPoint(x: max(16, x), y: max(16, min(bottom, gesture.minY)))
        }
        let target = gesture.union(cutout)
        // A lowered stage or taller translation may leave room only beside the artwork.
        if target.maxY >= bottom {
            let x = target.maxX + 16 <= right ? target.maxX + 16 : target.minX - cardSize.width - 16
            return CGPoint(x: max(16, x), y: max(16, min(bottom, gesture.minY)))
        }
        return CGPoint(x: max(16, min(right, cutout.minX)), y: min(bottom, target.maxY + captionGap))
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
            let panel = panelRect(anchors, in: windowSize).insetBy(dx: 4, dy: 4)
            rect = CGRect(x: panel.minX, y: panel.minY, width: panel.width,
                          height: min(panel.height, max(260, windowSize.height * 0.78)))
        case .spectrogram:
            if let live = anchors[.spectrogram], !live.isEmpty {
                // Keep +2 on the left so the fold chevron at Col.chevron (8pt) stays clear,
                // and -6 on the right so the 7pt coral glow clears the right-panel caption card.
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

    static func guideGestureRect(for guide: ContextualGuide, cutout: CGRect, stemsInGutter: Bool,
                                 downloadInBanner: Bool = false, downloadInStageButton: Bool = false,
                                 in windowSize: CGSize) -> CGRect {
        let size = guide.lottieSize
        let lowestTop = windowSize.height - size.height - tallCardHeight - bottomMargin
        let origin: CGPoint
        switch guide.placement(stemsInGutter: stemsInGutter, downloadInBanner: downloadInBanner,
                               downloadInStageButton: downloadInStageButton) {
        case .detailButton, .stemsButton:
            if isLeftRailCutout(cutout, in: windowSize) {
                let maxTop = max(16, windowSize.height - size.height - tallCardHeight - captionGap - bottomMargin)
                origin = CGPoint(x: cutout.maxX + 16, y: min(maxTop, max(68, cutout.minY + 8)))
            } else if case .detailButton = guide.placement(stemsInGutter: stemsInGutter, downloadInBanner: downloadInBanner,
                                                            downloadInStageButton: downloadInStageButton) {
                origin = CGPoint(x: cutout.minX - 2, y: cutout.minY - 2)
            } else {
                origin = CGPoint(x: cutout.minX, y: cutout.maxY + 8)
            }
        case .stemGutter:
            // Keep room for the longer caption as the window crosses the compact-height threshold.
            let y = windowSize.height < 640 ? 68 : max(68, min(cutout.midY - size.height / 2, lowestTop - captionGap))
            origin = CGPoint(x: min(cutout.maxX + 20, max(16, windowSize.width - size.width - 16)), y: y)
        case .rightPanel:
            origin = CGPoint(x: max(16, min(cutout.minX - size.width - 24, windowSize.width - size.width - 20)),
                             y: max(68, min(cutout.minY + 8, lowestTop)))
        case .spectrogram:
            let captionX = max(16, windowSize.width - cardWidth - 16)
            let x = captionX + (cardWidth - size.width) / 2
            let maxTop = max(16, windowSize.height - size.height - tallCardHeight - captionGap - bottomMargin)
            let y = min(maxTop, max(68, cutout.minY))
            origin = CGPoint(x: x, y: y)
        case .activityBanner:
            let totalW = size.width + 18 + cardWidth
            let startX = max(16, min(windowSize.width - totalW - 16, (windowSize.width - totalW) / 2))
            let y = min(windowSize.height - size.height - bottomMargin, cutout.maxY + 20)
            origin = CGPoint(x: startX, y: y)
        }
        return clampedGesture(CGRect(origin: origin, size: size), in: windowSize)
    }

    static func guideCaptionOrigin(for guide: ContextualGuide, cutout: CGRect, gesture: CGRect,
                                   cardSize: CGSize, stemsInGutter: Bool, downloadInBanner: Bool = false,
                                   downloadInStageButton: Bool = false,
                                   in windowSize: CGSize) -> CGPoint {
        let x: CGFloat
        switch guide.placement(stemsInGutter: stemsInGutter, downloadInBanner: downloadInBanner,
                               downloadInStageButton: downloadInStageButton) {
        case .detailButton, .stemsButton:
            return stageCaptionOrigin(cutout: cutout, gesture: gesture, cardSize: cardSize, in: windowSize)
        case .stemGutter:
            x = gesture.minX
        case .rightPanel:
            x = gesture.maxX - cardSize.width
        case .spectrogram:
            x = windowSize.width - cardSize.width - 16
        case .activityBanner:
            return CGPoint(x: max(16, min(windowSize.width - cardSize.width - 16, gesture.maxX + 18)),
                           y: max(16, min(windowSize.height - cardSize.height - bottomMargin, cutout.maxY + 20)))
        }
        return CGPoint(x: max(16, min(windowSize.width - cardSize.width - 16, x)),
                       y: max(16, min(windowSize.height - cardSize.height - bottomMargin, gesture.maxY + captionGap)))
    }
}

struct SpotlightScrimShape: Shape {
    var cutout: CGRect
    var cornerRadius: CGFloat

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
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SpotlightScrimShape(cutout: cutout, cornerRadius: radius)
            .fill(Color.black.opacity(colorScheme == .dark ? 0.72 : 0.58), style: FillStyle(eoFill: true))
            // The visible hole is also modal. Do not forward a tap to the highlighted control.
            .contentShape(Rectangle())
            .onTapGesture {}
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color(accent).opacity(0.92), lineWidth: 2)
                    .shadow(color: Color(accent).opacity(0.48), radius: 7)
                    .frame(width: cutout.width, height: cutout.height)
                    .position(x: cutout.midX, y: cutout.midY)
                    .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
    }
}

private struct SpotlightCard<Close: View, Controls: View>: View {
    let badge: String
    let accent: NSColor
    let title: String
    let message: String
    var width: CGFloat = SpotlightLayout.cardWidth
    @ViewBuilder let close: () -> Close
    @ViewBuilder let controls: () -> Controls

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: badge)
                    .font(Theme.digits(12, weight: .bold))
                    .foregroundStyle(Color(accent == Theme.markTone ? Theme.accentText : Theme.waveNow))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(accent).opacity(0.14), in: Capsule())
                Spacer()
                close()
            }
            Text(title)
                .font(.system(size: 16, weight: .bold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(Color(Theme.sub))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) { controls() }
        }
        .foregroundStyle(Color(Theme.ink))
        .padding(16)
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .studioCard(fill: Theme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).strokeBorder(Color(Theme.cardEdge), lineWidth: 1))
        .shadow(color: Color(Theme.shadow).opacity(2.2), radius: 14, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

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
    @State private var cardHeight = SpotlightLayout.cardEstimatedHeight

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
            let gesture = SpotlightLayout.guideGestureRect(for: guide, cutout: cutout,
                                                           stemsInGutter: stemsInGutter,
                                                           downloadInBanner: downloadInBanner,
                                                           downloadInStageButton: downloadInStageButton, in: size)
            let cardSize = CGSize(width: SpotlightLayout.cardWidth, height: cardHeight)
            let origin = SpotlightLayout.guideCaptionOrigin(for: guide, cutout: cutout, gesture: gesture,
                                                             cardSize: cardSize, stemsInGutter: stemsInGutter,
                                                             downloadInBanner: downloadInBanner,
                                                             downloadInStageButton: downloadInStageButton, in: size)
            let placement = guide.placement(stemsInGutter: stemsInGutter, downloadInBanner: downloadInBanner,
                                            downloadInStageButton: downloadInStageButton)
            let isDetail = placement == .detailButton
            let useStageOffset = isDetail && !SpotlightLayout.isLeftRailCutout(cutout, in: size)

            SpotlightBackdrop(cutout: cutout,
                              radius: isDetail || placement == .stemsButton || placement == .activityBanner ? 10 : 12,
                              accent: guide.accent)

            LottieView(name: guide.lottieName)
                .id(guide)
                .frame(width: gesture.width, height: gesture.height)
                .offset(useStageOffset ? SpotlightLayout.stageArtworkOffset : .zero)
                .position(x: gesture.midX, y: gesture.midY)
                .allowsHitTesting(false)

            SpotlightCard(badge: guide.badge, accent: guide.accent, title: guide.title, message: guide.body) {
                Button(action: onDismiss) {
                    Label("닫기", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TextButtonStyle())
                .keyboardShortcut(.cancelAction)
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

// MARK: - Tour

struct SpotlightOnboardingOverlay: View {
    @Binding var step: SpotlightStep?
    let anchors: [SpotlightTarget: SwiftUI.Anchor<CGRect>]
    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var cardHeight = SpotlightLayout.cardEstimatedHeight

    var body: some View {
        if let current = step {
            GeometryReader { geometry in
                let size = geometry.size
                let rects = anchors.mapValues { geometry[$0] }
                let cutout = SpotlightLayout.cutoutRect(for: current, anchors: rects, in: size)
                let gesture = SpotlightLayout.gestureRect(for: current, cutout: cutout, in: size)
                let cardSize = CGSize(width: SpotlightLayout.cardWidth, height: cardHeight)
                let origin = SpotlightLayout.captionOrigin(for: current, cutout: cutout, gesture: gesture,
                                                           cardSize: cardSize, in: size)

                SpotlightBackdrop(cutout: cutout, radius: current.cutoutRadius, accent: current.accent)

                LottieView(name: current.lottieName)
                    .id(current)
                    .frame(width: gesture.width, height: gesture.height)
                    .offset(artworkOffset(for: current, cutout: cutout, gesture: gesture, in: size))
                    .position(x: gesture.midX, y: gesture.midY)
                    .allowsHitTesting(false)

                caption(for: current)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
                    .offset(x: origin.x, y: origin.y)
            }
            .clipped()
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

    private func artworkOffset(for current: SpotlightStep, cutout: CGRect, gesture: CGRect, in size: CGSize) -> CGSize {
        switch current {
        case .stage: SpotlightLayout.isLeftRailCutout(cutout, in: size) ? .zero : SpotlightLayout.stageArtworkOffset
        case .save: SpotlightLayout.saveArtworkOffset(cutout: cutout, gesture: gesture)
        case .mark, .panel: .zero
        }
    }

    private func caption(for current: SpotlightStep) -> some View {
        SpotlightCard(badge: "\(current.rawValue + 1) / \(SpotlightStep.allCases.count)", accent: current.accent,
                      title: current.title, message: current.body) {
            Button("건너뛰기", action: onFinish)
                .buttonStyle(TextButtonStyle())
                .keyboardShortcut(.cancelAction)
        } controls: {
            progressDots(current)
            Spacer(minLength: 4)
            Button("이전") { previous(from: current) }
                .buttonStyle(TextButtonStyle(size: 13))
                .disabled(current == .mark)
            Button(current == .save ? String(localized: "시작하기") : String(localized: "다음")) {
                advance(from: current)
            }
            .buttonStyle(PrimaryButtonStyle())
            .keyboardShortcut(.defaultAction)
        }
    }

    private func progressDots(_ current: SpotlightStep) -> some View {
        HStack(spacing: 0) {
            ForEach(SpotlightStep.allCases) { item in
                let selected = item == current
                Button { show(item) } label: {
                    Circle()
                        .fill(Color(selected ? current.accent : Theme.faint))
                        .frame(width: selected ? 9 : 7, height: selected ? 9 : 7)
                        .frame(width: 22, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func show(_ destination: SpotlightStep) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) {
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
    private static let tallCardHeight: CGFloat = 254
    private static let captionGap: CGFloat = 14
    private static let sideGap: CGFloat = 18
    private static let bottomMargin: CGFloat = 24

    private static func clipped(_ rect: CGRect, in size: CGSize) -> CGRect {
        let out = rect.intersection(CGRect(origin: .zero, size: size))
        return out.isNull ? .zero : out
    }

    private static func clampedGesture(_ rect: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: max(0, min(rect.minX, size.width - rect.width)),
               y: max(0, min(rect.minY, size.height - rect.height)),
               width: min(rect.width, size.width), height: min(rect.height, size.height))
    }

    static func cutoutRect(for step: LibrarySpotlightStep, anchors: [SpotlightTarget: CGRect],
                           in windowSize: CGSize) -> CGRect {
        let raw: CGRect
        switch step {
        case .importSong:
            let target = anchors[.libraryStart] ?? CGRect(x: max(28, windowSize.width - 320), y: 74, width: 280, height: 40)
            raw = target.insetBy(dx: -6, dy: -6)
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

    static func gestureRect(for step: LibrarySpotlightStep, cutout: CGRect, in windowSize: CGSize) -> CGRect {
        let size = step.lottieSize
        let maxTop = max(16, windowSize.height - size.height - tallCardHeight - captionGap - bottomMargin)
        let rect: CGRect
        switch step {
        case .aiStatus:
            let captionX = max(16, windowSize.width - cardWidth - 16)
            let x = captionX + (cardWidth - size.width) / 2
            let y = min(maxTop, max(56, cutout.maxY + 14))
            rect = CGRect(origin: CGPoint(x: x, y: y), size: size)
        case .projectList:
            let totalW = size.width + sideGap + cardWidth
            let startX = max(16, min(windowSize.width - totalW - 16, (windowSize.width - totalW) / 2))
            let y = min(windowSize.height - size.height - bottomMargin, cutout.maxY + 18)
            rect = CGRect(origin: CGPoint(x: startX, y: y), size: size)
        case .importSong:
            if windowSize.height - cutout.maxY - bottomMargin >= tallCardHeight + 18 {
                let totalW = size.width + sideGap + cardWidth
                let startX = max(16, min(windowSize.width - totalW - 16, (windowSize.width - totalW) / 2))
                let y = min(windowSize.height - size.height - bottomMargin, cutout.maxY + 18)
                rect = CGRect(origin: CGPoint(x: startX, y: y), size: size)
            } else {
                let captionX = windowSize.width - cutout.maxX >= cardWidth + 32
                    ? min(windowSize.width - cardWidth - 16, cutout.maxX + 20)
                    : max(16, cutout.minX - cardWidth - 20)
                let x = captionX + (cardWidth - size.width) / 2
                let y = min(maxTop, max(56, cutout.minY))
                rect = CGRect(origin: CGPoint(x: x, y: y), size: size)
            }
        }
        return clampedGesture(rect, in: windowSize)
    }

    static func captionOrigin(for step: LibrarySpotlightStep, cutout: CGRect, gesture: CGRect,
                              cardSize: CGSize, in windowSize: CGSize) -> CGPoint {
        let maxX = windowSize.width - cardSize.width - 16
        let maxY = windowSize.height - cardSize.height - bottomMargin
        switch step {
        case .aiStatus:
            return CGPoint(x: max(16, maxX),
                           y: max(16, min(maxY, gesture.maxY + captionGap)))
        case .projectList:
            return CGPoint(x: max(16, min(maxX, gesture.maxX + sideGap)),
                           y: max(16, min(maxY, cutout.maxY + 18)))
        case .importSong:
            if windowSize.height - cutout.maxY - bottomMargin >= tallCardHeight + 18 {
                return CGPoint(x: max(16, min(maxX, gesture.maxX + sideGap)),
                               y: max(16, min(maxY, cutout.maxY + 18)))
            }
            let captionX = windowSize.width - cutout.maxX >= cardWidth + 32
                ? min(maxX, cutout.maxX + 20)
                : max(16, cutout.minX - cardSize.width - 20)
            return CGPoint(x: max(16, captionX),
                           y: max(16, min(maxY, gesture.maxY + captionGap)))
        }
    }
}

struct LibrarySpotlightOverlay: View {
    @Binding var step: LibrarySpotlightStep?
    let anchors: [SpotlightTarget: SwiftUI.Anchor<CGRect>]
    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var cardHeight = SpotlightLayout.cardEstimatedHeight

    var body: some View {
        if let current = step {
            GeometryReader { geometry in
                let size = geometry.size
                let rects = anchors.mapValues { geometry[$0] }
                let cutout = LibrarySpotlightLayout.cutoutRect(for: current, anchors: rects, in: size)
                let gesture = LibrarySpotlightLayout.gestureRect(for: current, cutout: cutout, in: size)
                let cardSize = CGSize(width: LibrarySpotlightLayout.cardWidth, height: cardHeight)
                let origin = LibrarySpotlightLayout.captionOrigin(for: current, cutout: cutout, gesture: gesture,
                                                                  cardSize: cardSize, in: size)

                SpotlightBackdrop(cutout: cutout, radius: current.cutoutRadius, accent: current.accent)

                LottieView(name: current.lottieName)
                    .id(current)
                    .frame(width: gesture.width, height: gesture.height)
                    .position(x: gesture.midX, y: gesture.midY)
                    .allowsHitTesting(false)

                SpotlightCard(badge: "\(current.rawValue + 1) / \(LibrarySpotlightStep.allCases.count)",
                              accent: current.accent, title: current.title, message: current.body) {
                    Button("건너뛰기", action: onFinish)
                        .buttonStyle(TextButtonStyle())
                        .keyboardShortcut(.cancelAction)
                } controls: {
                    progressDots(current)
                    Spacer(minLength: 4)
                    Button("이전") { previous(from: current) }
                        .buttonStyle(TextButtonStyle(size: 13))
                        .disabled(current == .importSong)
                    Button(current == .aiStatus ? String(localized: "시작하기") : String(localized: "다음")) {
                        advance(from: current)
                    }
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

    private func progressDots(_ current: LibrarySpotlightStep) -> some View {
        HStack(spacing: 0) {
            ForEach(LibrarySpotlightStep.allCases) { item in
                let selected = item == current
                Button { show(item) } label: {
                    Circle()
                        .fill(Color(selected ? current.accent : Theme.faint))
                        .frame(width: selected ? 9 : 7, height: selected ? 9 : 7)
                        .frame(width: 22, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func show(_ destination: LibrarySpotlightStep) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) {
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
    static let gap: CGFloat = 14
    static let margin: CGFloat = 16
    static let cutoutGap: CGFloat = 12

    static func cutoutRect(engineReady: Bool, anchors: [AISetupTarget: CGRect], in sheetSize: CGSize) -> CGRect {
        let target: CGRect = engineReady
            ? (anchors[.aiCommandBlock] ?? CGRect(x: 34, y: 244, width: max(120, sheetSize.width - 68), height: 112))
            : (anchors[.engineCard] ?? CGRect(x: 20, y: 68, width: max(120, sheetSize.width - 40), height: 130))
        let out = target.insetBy(dx: -4, dy: -4).intersection(CGRect(origin: .zero, size: sheetSize))
        return out.isNull ? .zero : out
    }

    static func placement(cutout: CGRect, cardSize: CGSize,
                          in sheetSize: CGSize) -> (gesture: CGRect, captionOrigin: CGPoint) {
        let totalW = lottieSize.width + gap + cardSize.width
        let startX = max(margin, min(sheetSize.width - totalW - margin, (sheetSize.width - totalW) / 2))
        let bandH = max(lottieSize.height, cardSize.height)
        let spaceAbove = cutout.minY - margin
        let spaceBelow = sheetSize.height - cutout.maxY - margin
        let rawY: CGFloat
        if spaceAbove >= spaceBelow {
            rawY = cutout.minY - cutoutGap - bandH
        } else {
            rawY = cutout.maxY + cutoutGap
        }
        let maxY = max(margin, sheetSize.height - margin - bandH)
        let bandTop = max(margin, min(maxY, rawY))
        let gesture = CGRect(x: startX, y: bandTop + (bandH - lottieSize.height) / 2,
                             width: lottieSize.width, height: lottieSize.height)
        let captionOrigin = CGPoint(x: startX + lottieSize.width + gap,
                                    y: bandTop + (bandH - cardSize.height) / 2)
        return (gesture, captionOrigin)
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
    @State private var cardHeight = SpotlightLayout.cardEstimatedHeight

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
            let cardSize = CGSize(width: AISetupSpotlightLayout.cardWidth, height: cardHeight)
            let placed = AISetupSpotlightLayout.placement(cutout: cutout, cardSize: cardSize, in: size)

            SpotlightBackdrop(cutout: cutout, radius: 10, accent: accent)

            LottieView(name: "guide-ai-connect")
                .frame(width: placed.gesture.width, height: placed.gesture.height)
                .position(x: placed.gesture.midX, y: placed.gesture.midY)
                .allowsHitTesting(false)

            SpotlightCard(badge: badge, accent: accent, title: title, message: message,
                          width: AISetupSpotlightLayout.cardWidth) {
                Button(action: onDismiss) {
                    Label("닫기", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TextButtonStyle())
                .keyboardShortcut(.cancelAction)
            } controls: {
                Button("모든 안내 끄기", action: onDisableAll)
                    .buttonStyle(TextButtonStyle())
                Spacer()
                Button("알겠어요", action: onDismiss)
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
            .offset(x: placed.captionOrigin.x, y: placed.captionOrigin.y)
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
