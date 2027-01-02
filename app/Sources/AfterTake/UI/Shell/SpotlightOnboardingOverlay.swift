import AppKit
import SwiftUI

enum SpotlightTarget: Hashable {
    case waveform, stageControls, detailButton, stemsButton, rightPanel, saveButton, spectrogram, stemGutter
    case activityBanner, libraryStart, libraryList, aiStatus, feedbackButton
    case markerAI, markerQuickFix, checkupCard, masterPolish, masterHero
}

/// One row inside a real-UI coachmark card explaining a control and what happens when pressed.
struct CoachmarkRow: Identifiable, Equatable {
    let id: String
    let symbol: String
    let label: String
    let detail: String
}

/// One chip inside the 2×3 quick-fix legend mirroring the 6 real sound buttons.
struct CoachmarkChip: Identifiable, Equatable {
    let id: String
    let label: String
    let detail: String
}

/// One step of a single- or multi-step contextual coachmark tied to a real right-panel section.
struct CoachmarkStep: Identifiable, Equatable {
    let id: String
    let target: SpotlightTarget?
    let symbol: String
    let title: String
    let body: String
    let rows: [CoachmarkRow]
    let chips: [CoachmarkChip]
    let footnote: CoachmarkRow?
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

    var lottieName: String? {
        switch self {
        case .mark: "spotlight-drag"
        case .stage: "spotlight-stage"
        case .panel: nil
        case .save: "spotlight-save"
        }
    }

    /// The artwork's stage at the head of the card. nil: plays on the control itself, or uses a real-UI coachmark list.
    var showcase: CGSize? {
        switch self {
        case .mark, .panel, .save: nil
        case .stage: CGSize(width: 300, height: 164)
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
            String(localized: "왼쪽 경계선을 끌어 패널 너비를 조절할 수 있어요. 각 탭이나 마커를 처음 열면 화면에 맞는 안내가 이어져요.")
        case .save:
            String(localized: "마커를 고르기만 해서는 파일이 바뀌지 않아요. 마지막에 ‘고친 곡 저장…’을 누르면 원본은 그대로 두고 새 파일이 만들어져요.")
        }
    }

    var coachmarkRows: [CoachmarkRow] {
        guard self == .panel else { return [] }
        return [
            CoachmarkRow(
                id: "panel.marks", symbol: "flag",
                label: String(localized: "마커"),
                detail: String(localized: "표시한 구간을 눌러 AI에게 맡기거나, 6가지 소리를 골라 바로 수정본을 만들어요.")
            ),
            CoachmarkRow(
                id: "panel.checkup", symbol: "magnifyingglass",
                label: String(localized: "곡 점검"),
                detail: String(localized: "곡 전체에서 치찰음·공진음·음량 차이·클리핑·엔딩 후보를 먼저 찾아요.")
            ),
            CoachmarkRow(
                id: "panel.master", symbol: "opticaldisc",
                label: String(localized: "완성본"),
                detail: String(localized: "고른 수정본을 합치고 전체 다듬기·음량 맞추기·점검 후 저장해요.")
            ),
        ]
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

    var lottieName: String? {
        switch self {
        case .detailClosed, .detailOpened: "guide-detail-toggle"
        case .stems: "guide-stems"
        case .stemsDownload: "guide-stems-download"
        case .markerDetail, .checkupTab, .masterTab: nil
        case .spectrogram: "guide-spectrogram"
        }
    }

    var lottieSize: CGSize {
        guard lottieName != nil else { return .zero }
        return switch self {
        case .detailClosed, .detailOpened: CGSize(width: 300, height: 156)
        case .stems: CGSize(width: 300, height: 168)
        case .stemsDownload, .spectrogram: CGSize(width: 300, height: 164)
        case .markerDetail, .checkupTab, .masterTab: .zero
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

    func coachmarkSteps(anchors: [SpotlightTarget: CGRect]) -> [CoachmarkStep] {
        switch self {
        case .markerDetail:
            if anchors[.markerAI] != nil || anchors[.markerQuickFix] != nil {
                return [
                    CoachmarkStep(
                        id: "marker.ai", target: .markerAI, symbol: "sparkles",
                        title: String(localized: "AI에게 수정을 맡기거나 목록에 담아요"),
                        body: String(localized: "Claude Code·Codex를 연결하면 메모를 적어 이 마커 수정을 바로 맡길 수 있어요."),
                        rows: [
                            CoachmarkRow(
                                id: "marker.ai.connect", symbol: "link",
                                label: String(localized: "연결 방법"),
                                detail: String(localized: "AI 도구를 한 번 연결하면 대화로 구간을 다듬어요.")
                            ),
                            CoachmarkRow(
                                id: "marker.ai.queue", symbol: "doc.on.clipboard",
                                label: String(localized: "목록에 먼저 담기 · 요청문 복사"),
                                detail: String(localized: "여러 마커를 모아 한꺼번에 맡기거나 요청문을 복사해요.")
                            ),
                        ],
                        chips: [], footnote: nil
                    ),
                    CoachmarkStep(
                        id: "marker.quickfix", target: .markerQuickFix, symbol: "wand.and.stars",
                        title: String(localized: "AI 없이도 6가지 소리를 누르면 바로 고쳐요"),
                        body: String(localized: "거슬리는 소리를 하나 고르면 앱이 즉시 수정본을 만들어요. 원본과 번갈아 들어 본 뒤 ‘이걸로 선택’ 또는 ‘원본 유지’를 누르세요."),
                        rows: [],
                        chips: [
                            CoachmarkChip(id: "chip.hiss", label: String(localized: "쉬— 하는 잡음"), detail: String(localized: "배경 잡음 제거")),
                            CoachmarkChip(id: "chip.click", label: String(localized: "톡, 틱 튀는 소리"), detail: String(localized: "클릭·팝 제거")),
                            CoachmarkChip(id: "chip.tone", label: String(localized: "삐— 하고 울리는 소리"), detail: String(localized: "공진·삐 소리 제거")),
                            CoachmarkChip(id: "chip.sibilant", label: String(localized: "ㅅ 소리가 따가워요"), detail: String(localized: "치찰음 완화")),
                            CoachmarkChip(id: "chip.metallic", label: String(localized: "차갑고 쇳소리 같아요"), detail: String(localized: "쇠맛·고역 완화")),
                            CoachmarkChip(id: "chip.unsure", label: String(localized: "잘 모르겠어요"), detail: String(localized: "기본 정리로 시험")),
                        ],
                        footnote: CoachmarkRow(
                            id: "marker.direct", symbol: "slider.horizontal.3",
                            label: String(localized: "이펙트로 직접 고치기"),
                            detail: String(localized: "세부 이펙트와 강도를 직접 조절할 수도 있어요.")
                        )
                    ),
                ]
            }
            return [
                CoachmarkStep(
                    id: "marker.compare", target: nil, symbol: "flag",
                    title: String(localized: "마커에서 수정본을 비교하고 골라요"),
                    body: String(localized: "원본과 수정본을 번갈아 들어 본 뒤 아래에서 ‘이걸로 선택’이나 ‘원본 유지’를 누르세요."),
                    rows: [
                        CoachmarkRow(
                            id: "marker.repick", symbol: "waveform",
                            label: String(localized: "다른 소리 다시 고르기"),
                            detail: String(localized: "6가지 소리 선택지로 새 수정본을 바로 만들 수 있어요.")
                        ),
                        CoachmarkRow(
                            id: "marker.compare.direct", symbol: "slider.horizontal.3",
                            label: String(localized: "이펙트로 직접 고치기"),
                            detail: String(localized: "세부 이펙트와 강도를 직접 조절해 비교해요.")
                        ),
                    ],
                    chips: [], footnote: nil
                ),
            ]
        case .checkupTab:
            return [
                CoachmarkStep(
                    id: "checkup.card", target: .checkupCard, symbol: "magnifyingglass",
                    title: String(localized: "곡 전체에서 문제 구간을 먼저 찾아요"),
                    body: String(localized: "오디오를 바꾸지 않고 튀는 소리나 끊김 후보만 찾아 정리해 둬요."),
                    rows: [
                        CoachmarkRow(
                            id: "checkup.start", symbol: "waveform.badge.magnifyingglass",
                            label: String(localized: "점검 시작"),
                            detail: String(localized: "치찰음·공진음·음량 차이·클리핑·엔딩 5가지를 자동으로 훑어요.")
                        ),
                        CoachmarkRow(
                            id: "checkup.listen", symbol: "play.circle",
                            label: String(localized: "항목 눌러 바로 듣기"),
                            detail: String(localized: "발견된 항목을 누르면 그 구간으로 바로 이동해 들어 봐요.")
                        ),
                        CoachmarkRow(
                            id: "checkup.action", symbol: "checkmark.circle",
                            label: String(localized: "고쳐 보기 · 괜찮아요"),
                            detail: String(localized: "고칠 곳만 마커와 수정본으로 넘기고, 괜찮은 곳은 숨겨요.")
                        ),
                    ],
                    chips: [], footnote: nil
                ),
            ]
        case .masterTab:
            return [
                CoachmarkStep(
                    id: "master.polish", target: .masterPolish, symbol: "switch.2",
                    title: String(localized: "곡 전체 다듬기와 목표 음량을 맞춰요"),
                    body: String(localized: "마커 수정본을 합칠 때 곡 전체에 함께 적용할 마무리를 여기서 켜고 골라요."),
                    rows: [
                        CoachmarkRow(
                            id: "master.switches", symbol: "sparkles",
                            label: String(localized: "곡 전체 다듬기 (스위치 3개)"),
                            detail: String(localized: "배경 잡음·날카로운 고음·쇠맛·기계음 정리를 필요에 맞게 켜요.")
                        ),
                        CoachmarkRow(
                            id: "master.loudness", symbol: "speaker.wave.3",
                            label: String(localized: "전체 음량 맞추기 (-14.0 LUFS)"),
                            detail: String(localized: "크기만 조절·피크 넘침 방지·스트리밍 표준 중 원하는 방식을 골라요.")
                        ),
                    ],
                    chips: [], footnote: nil
                ),
                CoachmarkStep(
                    id: "master.hero", target: .masterHero, symbol: "opticaldisc",
                    title: String(localized: "미리듣기로 확인한 뒤 새 파일로 저장해요"),
                    body: String(localized: "고른 마커들과 위 설정을 한 곡으로 합쳐 들어 본 뒤 최종 저장하세요."),
                    rows: [
                        CoachmarkRow(
                            id: "master.preview", symbol: "play.circle",
                            label: String(localized: "미리듣기 만들기"),
                            detail: String(localized: "완성본을 만들고 ` 키로 원본과 비교하며 스트리밍 코덱 미리듣기까지 확인해요.")
                        ),
                        CoachmarkRow(
                            id: "master.checklist", symbol: "checklist",
                            label: String(localized: "발매 전 점검표…"),
                            detail: String(localized: "음량·라이선스·클리핑을 저장 전에 마지막으로 확인해요.")
                        ),
                        CoachmarkRow(
                            id: "master.save", symbol: "square.and.arrow.down",
                            label: String(localized: "고친 곡 저장…"),
                            detail: String(localized: "원본 파일은 그대로 두고 완성된 새 파일로 저장해요.")
                        ),
                    ],
                    chips: [], footnote: nil
                ),
            ]
        default:
            return []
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

    /// The marker guide explains asking, the sound buttons and the decision: a marker that shows none of them yet
    /// (waiting on AI, 직접 수정, only Suno can fix it) leaves the guide for a later one.
    static func shouldTriggerMarkerDetailGuide(entryMode: MarkDetail.MarkEntryMode) -> Bool {
        entryMode == .ask || entryMode == .compare
    }

    static func form(for step: SpotlightStep) -> SpotlightCardForm { step.showcase.map { .stacked($0) } ?? .words }

    static func guideForm(for guide: ContextualGuide, downloadInBanner: Bool = false) -> SpotlightCardForm {
        guard guide.lottieName != nil else { return .words }
        return guide == .stemsDownload && downloadInBanner ? .beside(guide.lottieSize) : .stacked(guide.lottieSize)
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
                                stepTarget: SpotlightTarget? = nil,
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
            let fullPanel = panelRect(anchors, in: windowSize).insetBy(dx: 4, dy: 4)
            if let stepTarget, let section = anchors[stepTarget], !section.isEmpty {
                let padded = section.insetBy(dx: -6, dy: -6).intersection(fullPanel)
                if !padded.isNull && padded.height >= 48 && padded.width >= 120 {
                    rect = padded
                } else {
                    rect = fullPanel
                }
            } else {
                rect = fullPanel
            }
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
            y = max(68, min(bottom, cutout.minY))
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

/// A sleek triangular beak attached to a card's right edge, pointing at a highlighted right-panel section.
private struct CalloutBeakRight: View {
    let y: CGFloat
    let cardHeight: CGFloat

    var body: some View {
        let clampedY = max(32, min(max(32, cardHeight - 36), y))
        ZStack {
            Path { p in
                p.move(to: CGPoint(x: -1, y: -8.5))
                p.addLine(to: CGPoint(x: 8.5, y: 0))
                p.addLine(to: CGPoint(x: -1, y: 8.5))
                p.closeSubpath()
            }
            .fill(Color(Theme.cardBg))
            Path { p in
                p.move(to: CGPoint(x: 0, y: -8))
                p.addLine(to: CGPoint(x: 8.5, y: 0))
                p.addLine(to: CGPoint(x: 0, y: 8))
            }
            .stroke(Color(Theme.cardEdge), style: StrokeStyle(lineWidth: 1, lineJoin: .round))
        }
        .frame(width: 9, height: 17)
        .position(x: 4.5, y: clampedY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Recessed structured legend of real UI controls inside a coachmark card.
private struct CoachmarkRowsView: View {
    let rows: [CoachmarkRow]
    let accent: NSColor

    var body: some View {
        let red = accent == Theme.markTone
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 {
                    Rectangle().fill(Color(Theme.hairline)).frame(height: 1)
                }
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: row.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red ? Theme.accentText : Theme.waveNow))
                        .frame(width: 22, height: 22)
                        .background(Color(red ? Theme.markSoft : Theme.waveFill), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(verbatim: row.label)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: row.detail)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.sub))
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .background(Color(Theme.canvas), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
    }
}

/// Compact 2×3 chip grid mirroring the 6 real quick-fix sound buttons.
private struct CoachmarkChipsView: View {
    let chips: [CoachmarkChip]
    let footnote: CoachmarkRow?
    let accent: NSColor

    private let columns = [
        GridItem(.flexible(), spacing: 6),
        GridItem(.flexible(), spacing: 6),
    ]

    var body: some View {
        let red = accent == Theme.markTone
        VStack(alignment: .leading, spacing: 7) {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(chips) { chip in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: chip.label)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Text(verbatim: chip.detail)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color(Theme.canvas), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
                }
            }
            if let footnote {
                HStack(spacing: 6) {
                    Image(systemName: footnote.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red ? Theme.accentText : Theme.waveNow))
                        .accessibilityHidden(true)
                    Text(verbatim: "\(footnote.label) — \(footnote.detail)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 2)
            }
        }
    }
}

/// A raised card over the scrim: the card surface, a hairline, light on its top edge and a soft shadow under it.
private struct SpotlightCard<Close: View, Controls: View>: View {
    let symbol: String
    let badge: String
    var stepBadgeSuffix: String? = nil
    let accent: NSColor
    let title: String
    let message: String
    var form: SpotlightCardForm = .words
    var lottie: String? = nil
    var coachmarkRows: [CoachmarkRow] = []
    var coachmarkChips: [CoachmarkChip] = []
    var coachmarkFootnote: CoachmarkRow? = nil
    var calloutRightY: CGFloat? = nil
    var cardHeight: CGFloat = SpotlightLayout.cardEstimatedHeight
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
                    if let lottie {
                        ShowcaseStage(lottie: lottie, size: art).padding(.top, SpotlightCardForm.inset)
                    }
                    words
                }
            case .beside(let art):
                HStack(spacing: 0) {
                    if let lottie {
                        ShowcaseStage(lottie: lottie, size: art)
                            .padding(.vertical, SpotlightCardForm.inset)
                            .padding(.leading, SpotlightCardForm.inset)
                    }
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
        .overlay(alignment: .trailing) {
            if let calloutRightY {
                CalloutBeakRight(y: calloutRightY, cardHeight: cardHeight)
                    .frame(width: 9, height: cardHeight)
                    .offset(x: 8)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                SpotlightBadge(symbol: symbol, text: badge, accent: accent)
                if let stepBadgeSuffix {
                    Text(verbatim: stepBadgeSuffix)
                        .font(Theme.digits(11.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.sub))
                }
                Spacer(minLength: 8)
                close()
            }
            Text(title)
                .font(.system(size: 15.5, weight: .bold))
                .tracking(-0.2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 10)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.soft))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 5)
            if !coachmarkRows.isEmpty {
                CoachmarkRowsView(rows: coachmarkRows, accent: accent)
                    .padding(.top, 10)
            }
            if !coachmarkChips.isEmpty {
                CoachmarkChipsView(chips: coachmarkChips, footnote: coachmarkFootnote, accent: accent)
                    .padding(.top, 10)
            }
            HStack(spacing: 8) { controls() }
                .padding(.top, 13)
        }
        .foregroundStyle(Color(Theme.ink))
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 15)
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var cardHeight: CGFloat?
    @State private var stepIndex = 0
    @State private var liveStepCount = 1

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
            let steps = guide.coachmarkSteps(anchors: rects)
            let clampedIndex = steps.isEmpty ? 0 : max(0, min(stepIndex, steps.count - 1))
            let activeStep = steps.isEmpty ? nil : steps[clampedIndex]
            let isLastStep = steps.isEmpty || clampedIndex == steps.count - 1
            let cutout = SpotlightLayout.guideCutoutRect(for: guide, anchors: rects,
                                                         stemsInGutter: stemsInGutter,
                                                         downloadInBanner: downloadInBanner,
                                                         downloadInStageButton: downloadInStageButton,
                                                         stepTarget: activeStep?.target, in: size)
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
            let pointsRight = placement == .rightPanel && activeStep != nil
            let beakY: CGFloat? = pointsRight ? (cutout.midY - origin.y) : nil

            SpotlightBackdrop(cutout: cutout, radius: onButton ? 10 : 12, accent: guide.accent,
                              above: geometry.safeAreaInsets.top)

            SpotlightCard(
                symbol: activeStep?.symbol ?? guide.symbol,
                badge: guide.badge,
                stepBadgeSuffix: steps.count > 1 ? "\(clampedIndex + 1) / \(steps.count)" : nil,
                accent: guide.accent,
                title: activeStep?.title ?? guide.title,
                message: activeStep?.body ?? guide.body,
                form: form,
                lottie: guide.lottieName,
                coachmarkRows: activeStep?.rows ?? [],
                coachmarkChips: activeStep?.chips ?? [],
                coachmarkFootnote: activeStep?.footnote,
                calloutRightY: beakY,
                cardHeight: cardSize.height
            ) {
                RoundCloseButton(action: onDismiss)
            } controls: {
                if steps.count > 1 {
                    StepProgress(titles: steps.map(\.title), current: clampedIndex, accent: guide.accent) { next in
                        withAnimation(reduceMotion ? nil : spotlightMotion) { stepIndex = next }
                    }
                    Spacer(minLength: 4)
                    if clampedIndex > 0 {
                        Button("이전") {
                            withAnimation(reduceMotion ? nil : spotlightMotion) { stepIndex = clampedIndex - 1 }
                        }
                        .buttonStyle(OutlineButtonStyle(tall: true))
                        .fixedSize()
                    }
                    Button(isLastStep ? String(localized: "알겠어요") : String(localized: "다음")) {
                        if isLastStep {
                            onDismiss()
                        } else {
                            withAnimation(reduceMotion ? nil : spotlightMotion) { stepIndex = clampedIndex + 1 }
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
                } else {
                    Button("모든 안내 끄기", action: onDisableAll)
                        .buttonStyle(TextButtonStyle())
                    Spacer()
                    Button("알겠어요", action: onDismiss)
                        .buttonStyle(PrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
            .offset(x: origin.x, y: origin.y)
            .background {
                Color.clear
                    .onAppear { liveStepCount = max(1, steps.count) }
                    .onChange(of: steps.count) { _, count in liveStepCount = max(1, count) }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onChange(of: guide) { _, _ in stepIndex = 0 }
        .onKeyPress(keys: [.leftArrow], phases: .down) { _ in
            guard liveStepCount > 1, stepIndex > 0 else { return .ignored }
            withAnimation(reduceMotion ? nil : spotlightMotion) { stepIndex = max(0, stepIndex - 1) }
            return .handled
        }
        .onKeyPress(keys: [.rightArrow, .return, .space], phases: .down) { _ in
            let last = max(0, liveStepCount - 1)
            if liveStepCount > 1, stepIndex < last {
                withAnimation(reduceMotion ? nil : spotlightMotion) { stepIndex = min(last, stepIndex + 1) }
            } else {
                onDismiss()
            }
            return .handled
        }
        .onKeyPress(keys: [.escape], phases: .down) { _ in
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

                if let gesture, let lottie = current.lottieName {
                    LottieView(name: lottie)
                        .id(current)
                        .frame(width: gesture.width, height: gesture.height)
                        .offset(current == .save ? SpotlightLayout.saveArtworkOffset(cutout: cutout, gesture: gesture) : .zero)
                        .position(x: gesture.midX, y: gesture.midY)
                        .allowsHitTesting(false)
                }

                caption(for: current, form: form,
                        calloutRightY: current == .panel ? (cutout.midY - origin.y) : nil)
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

    private func caption(for current: SpotlightStep, form: SpotlightCardForm, calloutRightY: CGFloat?) -> some View {
        let steps = SpotlightStep.allCases
        return SpotlightCard(symbol: current.symbol, badge: "\(current.rawValue + 1) / \(steps.count)", accent: current.accent,
                             title: current.title, message: current.body, form: form, lottie: current.lottieName,
                             coachmarkRows: current.coachmarkRows, calloutRightY: calloutRightY,
                             cardHeight: cardHeight ?? SpotlightLayout.cardEstimatedHeight) {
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
