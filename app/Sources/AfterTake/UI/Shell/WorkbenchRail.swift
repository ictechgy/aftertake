import AppKit
import SwiftUI

/// Dedicated 64pt left workbench rail (Hybrid v3, Option C).
/// Top group toggles timeline layers (never duplicating right-panel tabs).
/// Bottom group hosts app utilities (AI connection, feedback, settings).
struct WorkbenchRail: View {
    @ObservedObject var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @State private var showStemsPopover = false

    static let railWidth: CGFloat = 64

    var body: some View {
        let parts = model.stems?.present ?? []
        let hasLyrics = !model.words.isEmpty
        let lyricsActive = model.showDetailStage && model.showLyrics && hasLyrics
        VStack(spacing: 0) {
            VStack(spacing: 5) {
                railButton(
                    symbol: model.showDetailStage ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
                    title: String(localized: "정밀"),
                    active: model.showDetailStage,
                    help: model.showDetailStage
                        ? String(localized: "정밀 보기를 닫고 곡 전체 파형만 크게 봐요 (⌘0)")
                        : String(localized: "확대 파형, 수정본 비교 줄, 스펙트로그램과 스템을 아래에 열어요 (⌘0)"),
                    accessibilityID: "stage.detailToggle",
                    smokeHookID: "rail.detailToggle"
                ) {
                    model.setDetailStage(!model.showDetailStage)
                }
                .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.detailButton: $0] }

                railButton(
                    symbol: "waveform.path.ecg",
                    title: String(localized: "스펙트럼"),
                    active: model.spectrumShown,
                    help: model.spectrumShown
                        ? String(localized: "스펙트로그램 레인 숨기기 (⌘2)")
                        : String(localized: "스펙트로그램 레인 표시 (⌘2)"),
                    accessibilityID: "stage.spectrumToggle",
                    smokeHookID: "rail.spectrumToggle"
                ) {
                    model.setSpectrumVisible(!model.spectrumShown)
                }

                railButton(
                    symbol: "square.stack.3d.up",
                    title: String(localized: "스템"),
                    active: model.showDetailStage && model.showStems && !parts.isEmpty,
                    badge: parts.isEmpty ? nil : "\(parts.count)",
                    busy: model.splittingStems,
                    help: String(localized: "보컬·악기 스템 분리 및 관리"),
                    accessibilityID: "stage.stemsToggle",
                    accessibilityValue: parts.isEmpty ? nil : "\(parts.count)",
                    smokeHookID: "rail.stemsToggle"
                ) {
                    showStemsPopover.toggle()
                }
                .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.stemsButton: $0] }
                .popover(isPresented: $showStemsPopover, arrowEdge: .trailing) {
                    StemsQuickPopover(model: model) { showStemsPopover = false }
                }

                railButton(
                    symbol: "text.alignleft",
                    title: String(localized: "가사"),
                    active: lyricsActive,
                    enabled: hasLyrics,
                    help: hasLyrics
                        ? (lyricsActive ? String(localized: "가사 레인 숨기기") : String(localized: "가사 레인 표시"))
                        : String(localized: "불러온 가사가 없어요"),
                    accessibilityID: "stage.lyricsToggle",
                    smokeHookID: "rail.lyricsToggle"
                ) {
                    if !model.showDetailStage {
                        model.setDetailStage(true)
                        model.showLyrics = true
                    } else {
                        model.showLyrics.toggle()
                    }
                }
            }
            .padding(.top, 10)
            .padding(.horizontal, 6)
            .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.stageControls: $0] }

            Spacer(minLength: 10)

            VStack(spacing: 5) {
                Rectangle()
                    .fill(Color(Theme.edge).opacity(0.6))
                    .frame(width: 28, height: 1)
                    .padding(.bottom, 4)

                railButton(
                    symbol: "cpu",
                    title: String(localized: "AI"),
                    active: false,
                    statusDot: aiDotColor,
                    help: aiHelpText,
                    accessibilityID: "rail.aiButton",
                    accessibilityValue: aiHelpText,
                    smokeHookID: "rail.aiButton"
                ) {
                    model.refreshEnvironmentStatus(force: true)
                    model.showSetupGuide = true
                }
                .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.aiStatus: $0] }

                railButton(
                    symbol: "bubble.left.and.exclamationmark.bubble.right",
                    title: String(localized: "문의"),
                    active: false,
                    help: String(localized: "문의 · 버그 제보…"),
                    accessibilityID: "rail.feedbackButton",
                    smokeHookID: "rail.feedbackButton"
                ) {
                    model.showFeedbackSheet = true
                }
                .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.feedbackButton: $0] }

                railButton(
                    symbol: "gearshape",
                    title: String(localized: "설정"),
                    active: false,
                    help: String(localized: "설정 (⌘,)"),
                    accessibilityID: "rail.settingsButton",
                    smokeHookID: "rail.settingsButton"
                ) {
                    openSettings()
                }
            }
            .padding(.bottom, 12)
            .padding(.horizontal, 6)
        }
        .frame(width: Self.railWidth)
        .frame(maxHeight: .infinity)
        .background(Color(Theme.railBg))
        .overlay(alignment: .trailing) {
            Rectangle().fill(Color(Theme.hairline)).frame(width: 1)
        }
    }

    private var aiDotColor: NSColor? {
        if !model.engineReady { return Theme.accentText }
        if model.mcpStatus.isConnected { return Theme.positive }
        return nil
    }

    private var aiHelpText: String {
        if !model.engineReady { return String(localized: "엔진 설정 필요") }
        switch model.mcpStatus {
        case .connected: return String(localized: "AI 연결됨")
        case .seenBefore: return String(localized: "AI 재연결 필요")
        case .notConnected: return String(localized: "AI 미연결 · 연결 방법")
        }
    }

    private func railButton(
        symbol: String,
        title: String,
        active: Bool,
        badge: String? = nil,
        busy: Bool = false,
        statusDot: NSColor? = nil,
        enabled: Bool = true,
        help: String,
        accessibilityID: String,
        accessibilityValue: String? = nil,
        smokeHookID: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let base = WorkbenchRailButton(
            symbol: symbol,
            title: title,
            active: active,
            badge: badge,
            busy: busy,
            statusDot: statusDot,
            help: help,
            accessibilityID: accessibilityID,
            accessibilityValue: accessibilityValue,
            action: action
        )
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        if let smokeHookID {
            return AnyView(base.smokeHook(smokeHookID))
        }
        return AnyView(base)
    }
}

private struct WorkbenchRailButton: View {
    let symbol: String
    let title: String
    let active: Bool
    var badge: String? = nil
    var busy: Bool = false
    var statusDot: NSColor? = nil
    let help: String
    let accessibilityID: String
    var accessibilityValue: String? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 3) {
                    if busy {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                            .frame(width: 16, height: 16)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 14, weight: active ? .semibold : .medium))
                            .frame(width: 16, height: 16)
                    }
                    Text(title)
                        .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(Color(active ? Theme.waveNow : (hover ? Theme.ink : Theme.sub)))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .padding(.horizontal, 2)
                .background {
                    if active {
                        shape.fill(Color(Theme.cardBg))
                            .shadow(color: Color(Theme.shadow), radius: 2, x: 0, y: 1)
                    } else if hover {
                        shape.fill(Color(Theme.ink).opacity(0.05))
                    }
                }
                .overlay {
                    if active {
                        shape.strokeBorder(Color(Theme.cardEdge), lineWidth: 1)
                    }
                }
                .contentShape(Rectangle())

                if let badge {
                    Text(verbatim: badge)
                        .font(Theme.digits(9.5, weight: .bold))
                        .foregroundStyle(Color(Theme.primaryInk))
                        .padding(.horizontal, 4)
                        .frame(minWidth: 15, minHeight: 15)
                        .background(Capsule().fill(Color(Theme.waveNow)))
                        .offset(x: -2, y: 2)
                        .accessibilityHidden(true)
                } else if let statusDot {
                    Circle()
                        .fill(Color(statusDot))
                        .frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(Color(Theme.railBg), lineWidth: 1.5))
                        .offset(x: -10, y: 5)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityValue ?? "")
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(accessibilityID)
    }
}

/// Interactive vertical splitter resizing the right inspector panel (Hybrid v3).
/// Double-clicking resets `model.rightPanelWidth` back to `TimelineLayout.inspectorDefault`.
struct InspectorSplitter: View {
    @ObservedObject var model: AppModel
    @State private var hover = false
    @State private var isDragging = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color(Theme.hairline))
                .frame(width: 1)
                .allowsHitTesting(false)
            if hover || isDragging {
                Rectangle()
                    .fill(Color(Theme.waveNow))
                    .frame(width: 2)
                    .allowsHitTesting(false)
            }
            InspectorSplitterHandler(model: model, hover: $hover, isDragging: $isDragging)
        }
        .frame(width: 9)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .smokeHook("workbench.inspectorSplitter")
        .help(String(localized: "드래그해 우측 패널 너비 조절 · 더블클릭 초기화"))
        .accessibilityLabel(String(localized: "우측 패널 너비 조절선"))
        .accessibilityValue(Text(verbatim: "\(Int(model.rightPanelWidth)) pt"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                model.rightPanelWidth = min(TimelineLayout.inspectorMax, model.rightPanelWidth + 20)
            case .decrement:
                model.rightPanelWidth = max(TimelineLayout.inspectorMin, model.rightPanelWidth - 20)
            @unknown default:
                break
            }
        }
    }
}

final class InspectorSplitterMouseView: NSView {
    var model: AppModel?
    var onHoverChanged: ((Bool) -> Void)?
    var onDraggingChanged: ((Bool) -> Void)?

    private var tracking: NSTrackingArea?
    private var hover = false
    private var dragging = false
    private var moved = false
    private var startScreenX: CGFloat = 0
    private var startWidth: CGFloat = TimelineLayout.inspectorDefault

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hover = true
        onHoverChanged?(true)
        NSCursor.resizeLeftRight.set()
    }

    override func mouseExited(with event: NSEvent) {
        hover = false
        onHoverChanged?(false)
        if !dragging { NSCursor.arrow.set() }
    }

    private func screenX(of event: NSEvent) -> CGFloat {
        event.window?.convertPoint(toScreen: event.locationInWindow).x ?? event.locationInWindow.x
    }

    override func mouseDown(with event: NSEvent) {
        guard let model else { return }
        if event.clickCount >= 2 {
            dragging = false
            moved = false
            onDraggingChanged?(false)
            model.rightPanelWidth = TimelineLayout.inspectorDefault
            return
        }
        startScreenX = screenX(of: event)
        startWidth = model.rightPanelWidth
        moved = false
        dragging = true
        onDraggingChanged?(true)
        NSCursor.resizeLeftRight.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let model else { return }
        let dx = screenX(of: event) - startScreenX
        if !moved && abs(dx) < 2 { return }
        moved = true
        let next = (startWidth - dx).rounded()
        model.rightPanelWidth = min(TimelineLayout.inspectorMax, max(TimelineLayout.inspectorMin, next))
        NSCursor.resizeLeftRight.set()
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        moved = false
        onDraggingChanged?(false)
        if hover { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            if hover || dragging { NSCursor.arrow.set() }
            hover = false
            dragging = false
            moved = false
            onHoverChanged?(false)
            onDraggingChanged?(false)
        }
    }
}

private struct InspectorSplitterHandler: NSViewRepresentable {
    @ObservedObject var model: AppModel
    @Binding var hover: Bool
    @Binding var isDragging: Bool

    func makeNSView(context: Context) -> InspectorSplitterMouseView {
        let view = InspectorSplitterMouseView()
        view.setAccessibilityHidden(true)
        view.model = model
        view.onHoverChanged = { value in hover = value }
        view.onDraggingChanged = { value in isDragging = value }
        return view
    }

    func updateNSView(_ nsView: InspectorSplitterMouseView, context: Context) {
        nsView.model = model
        nsView.onHoverChanged = { value in hover = value }
        nsView.onDraggingChanged = { value in isDragging = value }
    }
}
