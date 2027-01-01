import SwiftUI

struct ABSwitchAnchor: PreferenceKey {
    static var defaultValue: SwiftUI.Anchor<CGRect>? = nil
    static func reduce(value: inout SwiftUI.Anchor<CGRect>?, nextValue: () -> SwiftUI.Anchor<CGRect>?) { value = value ?? nextValue() }
}

struct CompareCardAnchor: PreferenceKey {
    static var defaultValue: SwiftUI.Anchor<CGRect>? = nil
    static func reduce(value: inout SwiftUI.Anchor<CGRect>?, nextValue: () -> SwiftUI.Anchor<CGRect>?) { value = value ?? nextValue() }
}

struct SaveButtonAnchor: PreferenceKey {
    static var defaultValue: SwiftUI.Anchor<CGRect>? = nil
    static func reduce(value: inout SwiftUI.Anchor<CGRect>?, nextValue: () -> SwiftUI.Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// Pure native mini waveform drag demonstration shown inside the Step 1 onboarding bubble (and in EasyHelpSheet).
/// Respects Reduce Motion with a static highlighted span and arrow.
struct MiniDragDemoView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let heights: [CGFloat] = [
        0.22, 0.35, 0.58, 0.42, 0.72, 0.50, 0.28, 0.40, 0.65, 0.88,
        0.74, 0.92, 0.62, 0.48, 0.80, 0.95, 0.70, 0.52, 0.36, 0.58,
        0.44, 0.68, 0.52, 0.30, 0.46, 0.38, 0.24, 0.18,
    ]

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let progress: CGFloat = {
                guard !reduceMotion else { return 1 }
                let cycle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2)
                if cycle < 1.3 { return CGFloat(cycle / 1.3) }
                return 1
            }()
            Canvas { ctx, size in
                let count = Self.heights.count
                let padX: CGFloat = 10
                let usableW = max(1, size.width - padX * 2)
                let step = usableW / CGFloat(count)
                let barW = max(2, step * 0.46)
                let startFrac: CGFloat = 0.28
                let endFrac: CGFloat = startFrac + 0.36 * progress
                let selX0 = padX + usableW * startFrac
                let selX1 = padX + usableW * endFrac

                let spanRect = CGRect(x: selX0, y: 4, width: max(2, selX1 - selX0), height: size.height - 8)
                let spanPath = Path(roundedRect: spanRect, cornerRadius: 4)
                ctx.fill(spanPath, with: .color(Color(Theme.markTone).opacity(0.24)))
                ctx.stroke(spanPath, with: .color(Color(Theme.markTone).opacity(0.85)), lineWidth: 1)

                for i in 0..<count {
                    let x = padX + CGFloat(i) * step + (step - barW) / 2
                    let h = max(3, (size.height - 12) * Self.heights[i])
                    let rect = CGRect(x: x, y: (size.height - h) / 2, width: barW, height: h)
                    let inside = rect.midX >= selX0 && rect.midX <= selX1
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1),
                             with: .color(Color(inside ? Theme.markTone : Theme.wave)))
                }

                // Pointer dot sliding across the highlighted region.
                let dot = CGRect(x: selX1 - 4.5, y: size.height / 2 - 4.5, width: 9, height: 9)
                ctx.fill(Path(ellipseIn: dot), with: .color(Color(Theme.hudInk)))
                ctx.stroke(Path(ellipseIn: dot), with: .color(Color(Theme.markTone)), lineWidth: 1.5)
            }
            .frame(width: 210, height: 38)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.08)))
            .accessibilityHidden(true)
        }
    }
}

/// Non-modal contextual speech bubble anchored to the active control.
struct CoachBubble: View {
    let text: String
    var showDemo: Bool = false
    var lottieName: String? = nil
    let dismiss: () -> Void
    let skipAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let lottieName {
                LottieView(name: lottieName)
                    .frame(width: 244, height: 106)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.canvas)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
            } else if showDemo {
                MiniDragDemoView()
            }
            Text(text)
                .font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("닫기", action: dismiss)
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.hudInk))
                Button("모두 건너뛰기", action: skipAll)
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.hudInk).opacity(0.72))
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 268, alignment: .leading)
        .studioHUD()
        .zIndex(10)
    }
}

/// A black speech bubble shown once; any click on it closes it for good.
struct Bubble: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        Text(text)
            .font(.system(size: 12.5))
            .padding(.horizontal, 12).padding(.vertical, 9)
            .studioHUD()
            .onTapGesture(perform: dismiss)
            .zIndex(10)
    }
}

/// A status line that shows for a few seconds at the bottom left of the window.
struct Toast: View {
    let text: String
    var serial: Int = 0
    @State private var shown = ""

    private struct Trigger: Equatable {
        let text: String
        let serial: Int
    }

    var body: some View {
        Group {
            if !shown.isEmpty {
                Text(shown)
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .studioHUD(radius: 9)
                    .padding(12)
                    .transition(.opacity)
            }
        }
        .task(id: Trigger(text: text, serial: serial)) {
            withAnimation(.easeOut(duration: 0.15)) { shown = text }
            guard !text.isEmpty else { return }
            let duration = min(6.0, max(3.0, Double(text.count) * 0.08))
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.3)) { shown = "" }
        }
        .allowsHitTesting(false)
    }
}

/// Quiet top-bar button for opening the in-app feedback & bug-report sheet (pill on Library, icon on Song/Beat).
struct FeedbackTopBarButton: View {
    var compact: Bool = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Group {
            if compact {
                IconButton(symbol: "bubble.left.and.exclamationmark.bubble.right",
                           help: String(localized: "문의 · 버그 제보"),
                           action: action)
            } else {
                let shape = Capsule()
                Button(action: action) {
                    HStack(spacing: 6) {
                        Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(hover ? Theme.ink : Theme.sub))
                        Text("문의 · 버그 제보")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(shape.fill(Color(hover ? Theme.well : Theme.lane)))
                    .overlay(shape.strokeBorder(Color(hover ? Theme.ink.withAlphaComponent(0.24) : Theme.edge), lineWidth: 1))
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .onHover { hover = $0 }
                .help(String(localized: "문의 · 버그 제보"))
                .accessibilityLabel(String(localized: "문의 · 버그 제보"))
            }
        }
        .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.feedbackButton: $0] }
    }
}

/// Non-modal one-time speech bubble anchored to the feedback button (below on top-right Library, beside on bottom-left Rail).
struct FeedbackTipCallout: View {
    let targetRect: CGRect
    let containerSize: CGSize
    let dismiss: () -> Void
    @State private var cardHeight: CGFloat = 92

    private struct CardHeightKey: PreferenceKey {
        static var defaultValue: CGFloat = 92
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
    }

    var body: some View {
        let width = min(272, max(200, containerSize.width - 24))
        let besideLeftRail = targetRect.midX < 100 || targetRect.maxY + 120 > containerSize.height
        let bubbleLeft = besideLeftRail
            ? min(max(12, targetRect.maxX + 10), max(12, containerSize.width - width - 12))
            : min(max(12, targetRect.midX - width * 0.72), max(12, containerSize.width - width - 12))
        let caretX = min(max(20, targetRect.midX - bubbleLeft), width - 20)
        let halfH = cardHeight / 2
        let top = besideLeftRail
            ? max(64, min(targetRect.midY - halfH, containerSize.height - cardHeight - 16))
            : targetRect.maxY + 6

        Group {
            if besideLeftRail {
                HStack(alignment: .center, spacing: 0) {
                    Path { path in
                        path.move(to: CGPoint(x: 7, y: 0))
                        path.addLine(to: CGPoint(x: 0, y: 7))
                        path.addLine(to: CGPoint(x: 7, y: 14))
                        path.closeSubpath()
                    }
                    .fill(Color(Theme.hud))
                    .frame(width: 7, height: 14)
                    .padding(.trailing, -1)
                    .offset(y: max(-halfH + 14, min(halfH - 14, targetRect.midY - (top + halfH))))

                    card(width: width)
                        .background(GeometryReader { proxy in
                            Color.clear.preference(key: CardHeightKey.self, value: proxy.size.height)
                        })
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Path { path in
                        path.move(to: CGPoint(x: caretX - 7, y: 7))
                        path.addLine(to: CGPoint(x: caretX, y: 0))
                        path.addLine(to: CGPoint(x: caretX + 7, y: 7))
                        path.closeSubpath()
                    }
                    .fill(Color(Theme.hud))
                    .frame(width: width, height: 7)
                    .padding(.bottom, -1)

                    card(width: width)
                }
            }
        }
        .onPreferenceChange(CardHeightKey.self) { cardHeight = $0 }
        .offset(x: bubbleLeft, y: top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .zIndex(12)
    }

    private func card(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.waveNow))
                    .padding(.top, 1)
                Text("사용 중 버그나 불편한 점, 의견이 있으면 여기에서 바로 제보해 주세요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.hudInk))
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer(minLength: 0)
                Button("알겠어요", action: dismiss)
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.waveNow))
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(width: width, alignment: .leading)
        .studioHUD(radius: 10)
    }
}

/// A quiet bottom-right pill shown when Sparkle finds a scheduled update without interrupting the user.
struct UpdateAvailableBadge: View {
    let version: String
    let onUpdate: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Color(Theme.waveNow))
            Text(version.isEmpty ? String(localized: "새 업데이트 있음") : String(localized: "새 버전 \(version)"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(Theme.hudInk))
                .lineLimit(1)
            Button(String(localized: "업데이트하기"), action: onUpdate)
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color(Theme.waveNow), in: Capsule())
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(Theme.hudInk).opacity(0.65))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "나중에 보기"))
            .accessibilityLabel(String(localized: "닫기"))
        }
        .padding(.leading, 11)
        .padding(.trailing, 7)
        .padding(.vertical, 7)
        .studioHUD(radius: 11)
    }
}

struct DropTargetOverlay: View {
    let beat: Bool

    var body: some View {
        ZStack {
            Color(Theme.canvas).opacity(0.86)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(Theme.loop).opacity(0.06))
                .padding(18)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                .foregroundStyle(Color(Theme.loop).opacity(0.8))
                .padding(18)
            VStack(spacing: 8) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(Color(Theme.loop))
                Text("여기에 놓으면 사본으로 가져와요")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text(beat ? String(localized: "MIDI 파일이나 폴더를 놓으면 클립과 드럼을 추가해요.")
                     : String(localized: "오디오, 스템, MIDI 파일이나 Suno ZIP, 곡 폴더를 놓아 주세요."))
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
            }
        }
        .allowsHitTesting(false)
    }
}

/// Centered non-modal checkup HUD card (`340pt`) shown over the workbench without shifting layout.
struct CheckupHUD: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private struct DismissKey: Equatable {
        let notice: AppModel.CheckupNotice?
        let hovering: Bool
    }

    static func autoDismiss(_ n: AppModel.CheckupNotice?) -> Double? {
        switch n {
        case .clean: return 4
        case .found: return 10
        case .running, nil: return nil
        }
    }

    var body: some View {
        ZStack {
            if let notice = model.checkupNotice, model.root != nil, model.beat == nil,
               !model.anyModalOrAlertOpen, !model.keyCapturingOverlayOpen {
                card(notice)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.18), value: model.checkupNotice)
        .task(id: DismissKey(notice: model.checkupNotice, hovering: hovering)) {
            guard let delay = Self.autoDismiss(model.checkupNotice), !hovering,
                  !NSWorkspace.shared.isVoiceOverEnabled else { return }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            model.checkupNotice = nil
        }
    }

    @ViewBuilder
    private func card(_ notice: AppModel.CheckupNotice) -> some View {
        let hasButtons: Bool = {
            switch notice {
            case .clean: return false
            case .found: return true
            case .running:
                return model.activeJobs.first(where: { $0.kind == .checkup })?.cancellable == true
            }
        }()
        VStack(spacing: 0) {
            Group {
                switch notice {
                case .running:
                    ProgressView().controlSize(.regular)
                case .clean:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Color(Theme.waveNow))
                case .found:
                    Image(systemName: "waveform.badge.magnifyingglass")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Color(Theme.waveNow))
                }
            }
            .frame(height: 36)
            .padding(.bottom, 12)

            Text(title(for: notice))
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 6)

            Text(subtitle(for: notice))
                .font(.system(size: 13))
                .foregroundStyle(Color(Theme.sub))
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            switch notice {
            case .running:
                if let job = model.activeJobs.first(where: { $0.kind == .checkup }), job.cancellable {
                    Button("점검 취소") { model.cancelJob(job.id) }
                        .buttonStyle(PanelActionButtonStyle(kind: .plain))
                        .padding(.top, 18)
                }
            case .clean:
                EmptyView()
            case .found:
                HStack(spacing: 8) {
                    Button("닫기") { model.checkupNotice = nil }
                        .buttonStyle(PanelActionButtonStyle(kind: .plain, wide: true))
                    Button("결과 보기") {
                        model.checkupNotice = nil
                        model.showTool(.checkup)
                    }
                    .buttonStyle(PanelActionButtonStyle(kind: .primary, wide: true))
                }
                .padding(.top, 18)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, hasButtons ? 20 : 26)
        .frame(width: 340)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(Theme.elevated))
                .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.18), radius: 24, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(Theme.edge), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture {
            if notice == .clean { model.checkupNotice = nil }
        }
        .onHover { hovering = $0 }
        .onDisappear { hovering = false }
        .accessibilityElement(children: .contain)
    }

    private func title(for notice: AppModel.CheckupNotice) -> String {
        switch notice {
        case .running: return String(localized: "곡 전체를 점검하고 있어요")
        case .clean: return String(localized: "찾은 문제가 없어요")
        case .found(let n): return String(localized: "확인할 곳 \(n)개를 찾았어요")
        }
    }

    private func subtitle(for notice: AppModel.CheckupNotice) -> String {
        switch notice {
        case .running: return String(localized: "계속 듣거나 작업해도 돼요")
        case .clean: return String(localized: "거슬리는 곳은 파형을 끌어 표시하세요")
        case .found: return String(localized: "하나씩 들어 보고 고칠지 정하세요")
        }
    }
}

/// Fixed-height (`5pt`) linear progress track for stem separation so switching between indeterminate
/// setup/save phases and determinate `0...100%` phases never shifts card height.
struct StemProgressBar: View {
    let fraction: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let w = max(0, geo.size.width)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(Theme.rail))
                if let fraction {
                    let clamped = min(1.0, max(0.0, fraction))
                    let fillW = clamped > 0 ? max(6, w * CGFloat(clamped)) : 0
                    Capsule()
                        .fill(Color(Theme.waveNow))
                        .frame(width: fillW)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: clamped)
                } else {
                    TimelineView(.animation(paused: reduceMotion)) { context in
                        let barW = w * 0.28
                        let travel = max(0, w - barW)
                        let phase: CGFloat = {
                            guard !reduceMotion, travel > 0 else { return 0 }
                            let cycle = context.date.timeIntervalSinceReferenceDate
                                .truncatingRemainder(dividingBy: 1.6) / 1.6
                            let wave = 0.5 - 0.5 * cos(cycle * 2.0 * .pi)
                            return CGFloat(wave)
                        }()
                        Capsule()
                            .fill(Color(Theme.waveNow).opacity(0.45))
                            .frame(width: barW)
                            .offset(x: travel * phase)
                    }
                }
            }
        }
        .frame(height: 5)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? String(localized: "나누는 중"))
    }
}

/// Non-shifting floating progress card shown in the bottom-right corner of the timeline while stems separate.
struct StemsActivityHUD: View {
    @ObservedObject var model: AppModel
    @State private var dismissedJobID: UUID? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let job = model.activeStemsJob
        let visible: AppModel.AppJob? = {
            guard let job, model.splittingStems, dismissedJobID != job.id,
                  model.activePanePage != .stems, model.root != nil, model.beat == nil,
                  !model.anyModalOrAlertOpen, !model.keyCapturingOverlayOpen else {
                return nil
            }
            return job
        }()
        ZStack {
            if let visible {
                card(visible)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.18), value: visible?.id)
        .onChange(of: job?.id) { _, newID in
            if newID == nil || newID != dismissedJobID {
                dismissedJobID = nil
            }
        }
    }

    private func card(_ job: AppModel.AppJob) -> some View {
        let fraction = model.activeStemsProgress
        let pctLabel = model.activeStemsPercentLabel
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(verbatim: job.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let pctLabel {
                    Text(verbatim: pctLabel)
                        .font(Theme.digits(12, weight: .semibold))
                        .foregroundStyle(Color(Theme.waveNow))
                        .lineLimit(1)
                        .fixedSize()
                }
                Button {
                    dismissedJobID = job.id
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(Theme.sub))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "닫기"))
                .accessibilityLabel(String(localized: "닫기"))
            }

            StemProgressBar(fraction: fraction)

            Text(verbatim: (job.detail?.isEmpty == false ? job.detail! : " "))
                .font(.system(size: 11.5))
                .foregroundStyle(Color(Theme.sub))
                .lineLimit(1)
                .truncationMode(.middle)
                .opacity((job.detail?.isEmpty == false) ? 1 : 0)

            if job.cancellable || model.activeStemsTimeHintLabel != nil {
                HStack(spacing: 8) {
                    if let timeHint = model.activeStemsTimeHintLabel {
                        HStack(spacing: 4) {
                            Image(systemName: "clock")
                                .font(.system(size: 10.5, weight: .medium))
                            Text(verbatim: timeHint)
                                .font(Theme.digits(11.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color(Theme.sub))
                    }
                    Spacer(minLength: 8)
                    if job.cancellable {
                        hudCancelButton(String(localized: "분리 취소")) {
                            model.cancelJob(job.id)
                        }
                    }
                }
                .frame(height: 28)
            }
        }
        .padding(13)
        .frame(width: 316, alignment: .leading)
        .background(
            shape.fill(Color(Theme.elevated))
                .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.16), radius: 18, y: 8)
        )
        .overlay(shape.strokeBorder(Color(Theme.edge), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private func hudCancelButton(_ title: String, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        return Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1)
                .minimumScaleFactor(0.88)
                .padding(.horizontal, 14)
                .frame(minWidth: 88)
                .frame(height: 28)
                .background(shape.fill(Color(Theme.lane)))
                .overlay(shape.strokeBorder(Color(Theme.edge), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
