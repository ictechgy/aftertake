import AppKit
import SwiftUI

enum AskClaudeButtonTag: Hashable {
    case setupGuide, copyRequest
}

struct AskClaudeButtonFramesKey: PreferenceKey {
    static var defaultValue: [AskClaudeButtonTag: CGRect] = [:]
    static func reduce(value: inout [AskClaudeButtonTag: CGRect], nextValue: () -> [AskClaudeButtonTag: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Compact 36pt action button matching the right panel's Typography & Spacing recipe (`시안 A`).
struct PanelActionButtonStyle: ButtonStyle {
    enum Kind { case primary, plain }
    var kind: Kind = .plain
    var wide = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.72) {
            configuration.label
                .font(.system(size: 14, weight: kind == .primary ? .semibold : .medium))
                .foregroundStyle(Color(kind == .primary ? Theme.primaryInk : Theme.ink))
                .lineLimit(1)
                .minimumScaleFactor(0.88)
                .padding(.horizontal, 12)
                .frame(maxWidth: wide ? .infinity : nil)
                .frame(height: 36)
                .background {
                    shape.fill(Color(kind == .primary ? Theme.ink : Theme.lane))
                }
                .overlay {
                    if kind == .plain {
                        shape.strokeBorder(Color(Theme.edge), lineWidth: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .opacity(enabled ? 1 : 0.4)
    }
}

/// Two ways to ask: put the spot on the request list (an AI reads it with get_requests when the user tells it
/// "요청한 곳 고쳐 줘"), or copy a sentence to paste. Nothing is sent from here, and the words say so.
struct AskClaude: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let hasFixes: Bool
    let resolved: Bool
    var note: Binding<String>? = nil
    var memoFocused: FocusState<Bool>.Binding? = nil
    var flat = false
    var primaryAction = true
    var showCardHeader = true

    /// Hide the AI strength menu once an app effect chain exists so `mark.amount` never shifts preset detection.
    static func showsStrengthMenu(for mark: Mark) -> Bool {
        mark.chain == nil
    }

    var body: some View {
        Group {
            if flat {
                content
            } else {
                content
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(Theme.well)))
            }
        }
        .preference(key: MarkDetailSectionsKey.self, value: [.askClaude])
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if resolved {
                Text("선택을 취소하면 다시 요청할 수 있어요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            } else if mark.requested == nil {
                readyBody
            } else {
                requestedBody
            }
        }
    }

    @ViewBuilder
    private var readyBody: some View {
        if showCardHeader {
            HStack(spacing: 8) {
                Text("AI에게 요청")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer(minLength: 6)
                if model.hasSeenMCP && Self.showsStrengthMenu(for: mark) {
                    strengthMenu
                }
            }
        }

        if !model.hasSeenMCP {
            Text("Claude Code나 Codex를 연결하면 이 마커를 맡길 수 있어요.")
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            // Keep memo input mounted even when empty or unlinked so clearing text never drops focus.
            if let note {
                memoInput(note)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    unlinkedSetupButton
                    unlinkedQueueFirstButton
                    unlinkedCopyButton
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 8) {
                    unlinkedSetupButton
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            unlinkedQueueFirstButton
                            unlinkedCopyButton
                            Spacer(minLength: 0)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            unlinkedQueueFirstButton
                            unlinkedCopyButton
                        }
                    }
                }
            }
        } else {
            Text("목록에 담고, 연결한 AI에게 고쳐 달라고 말하면 돼요.")
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if let note {
                memoInput(note)
            }
            if !showCardHeader && Self.showsStrengthMenu(for: mark) {
                HStack(spacing: 8) {
                    Text("강도")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                    strengthMenu
                    Spacer(minLength: 0)
                }
            }
            requestActionButtons(title: hasFixes ? String(localized: "다시 요청") : String(localized: "요청 목록에 추가"))
        }
    }

    @ViewBuilder
    private var requestedBody: some View {
        let waiting = model.answers(to: mark) == 0
        let seenByAI = waiting && model.markRequestSeenByAI(mark)

        if showCardHeader {
            HStack(spacing: 8) {
                Text("AI에게 요청")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer(minLength: 6)
                statusIndicator(waiting: waiting, seenByAI: seenByAI)
            }
        } else {
            HStack(spacing: 8) {
                statusIndicator(waiting: waiting, seenByAI: seenByAI)
                Spacer(minLength: 6)
                if Self.showsStrengthMenu(for: mark) {
                    strengthMenu
                }
            }
        }

        if !waiting {
            Text("원하는 변경을 덧붙여 목록에 다시 올릴 수 있어요.")
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if let note {
                memoInput(note, placeholder: String(localized: "예: 1번보다 조금 더 약하게"))
            }
            requestActionButtons(title: String(localized: "다시 요청"))
            Button("목록에서 빼기") { model.cancelRequest(mark.id) }
                .buttonStyle(TextButtonStyle(size: 12.5))
        } else {
            if !mark.note.isEmpty || Self.showsStrengthMenu(for: mark) {
                VStack(alignment: .leading, spacing: 3) {
                    if !mark.note.isEmpty {
                        Text(mark.note)
                            .font(.system(size: 13.5))
                            .foregroundStyle(Color(Theme.ink))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if Self.showsStrengthMenu(for: mark) {
                        Text(String(localized: "강도 \(mark.amount.label)"))
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.lane)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
            }

            Text(!model.hasSeenMCP
                 ? String(localized: "Claude Code나 Codex를 연결하면 AI가 이 요청을 가져갈 수 있어요.")
                 : seenByAI
                   ? String(localized: "수정본이 도착하면 이 자리에서 바로 비교할 수 있어요.")
                   : String(localized: "이제 연결한 AI 창에 이 말을 붙여 넣으세요."))
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)

            if !model.hasSeenMCP {
                Button("연결 방법") { model.showSetupGuide = true }
                    .buttonStyle(PanelActionButtonStyle(kind: primaryAction ? .primary : .plain, wide: true))
            } else {
                Button("\"요청한 곳 고쳐 줘\" 복사") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(String(localized: "요청한 곳 고쳐 줘"), forType: .string)
                    model.status = String(localized: "명령을 복사했어요. AI 창에 붙여 넣으세요")
                }
                .buttonStyle(PanelActionButtonStyle(kind: (primaryAction && !seenByAI) ? .primary : .plain, wide: true))
            }

            HStack(spacing: 14) {
                Button("요청문 복사") { model.copyRequest(mark) }
                    .buttonStyle(TextButtonStyle(size: 12.5))
                Button("목록에서 빼기") { model.cancelRequest(mark.id) }
                    .buttonStyle(TextButtonStyle(size: 12.5))
                Spacer(minLength: 0)
            }
        }
    }

    private func requestActionButtons(title: String) -> some View {
        let isPrimary = primaryAction && !hasFixes
        let addBtn = Button(title) { model.request(mark.id) }
            .buttonStyle(PanelActionButtonStyle(kind: isPrimary ? .primary : .plain, wide: true))
            .help("이 마커를 요청 목록에 올려요. 연결한 AI(Claude Code, Codex 등)에 \"요청한 곳 고쳐 줘\"라고 하면 목록을 가져가 수정해요")
        let copyBtn = Button("요청문 복사") { model.copyRequest(mark) }
            .buttonStyle(PanelActionButtonStyle(kind: .plain))
            .fixedSize()
            .help("AI 대화창에 붙여 넣을 요청문 복사")

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                addBtn
                copyBtn
            }
            VStack(alignment: .leading, spacing: 8) {
                addBtn
                Button("요청문 복사") { model.copyRequest(mark) }
                    .buttonStyle(PanelActionButtonStyle(kind: .plain, wide: true))
                    .help("AI 대화창에 붙여 넣을 요청문 복사")
            }
        }
    }

    private var unlinkedSetupButton: some View {
        Button("연결 방법") { model.showSetupGuide = true }
            .buttonStyle(PanelActionButtonStyle(kind: .plain))
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: AskClaudeButtonFramesKey.self,
                        value: [.setupGuide: proxy.frame(in: .global)]
                    )
                }
            )
    }

    private var unlinkedQueueFirstButton: some View {
        Button("목록에 먼저 담기") { model.request(mark.id) }
            .buttonStyle(TextButtonStyle(size: 12.5))
            .help("AI 연결 전에도 이 마커를 요청 목록에 먼저 올려 둘 수 있어요")
    }

    private var unlinkedCopyButton: some View {
        Button("요청문 복사") { model.copyRequest(mark) }
            .buttonStyle(TextButtonStyle(size: 12.5))
            .help("AI 대화창에 붙여 넣을 요청문 복사")
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: AskClaudeButtonFramesKey.self,
                        value: [.copyRequest: proxy.frame(in: .global)]
                    )
                }
            )
    }

    private func statusIndicator(waiting: Bool, seenByAI: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(Color((!waiting || seenByAI) ? Theme.waveNow : Theme.markTone))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(!waiting
                 ? String(localized: "수정본 도착")
                 : seenByAI
                   ? String(localized: "AI가 읽었어요")
                   : String(localized: "요청 대기"))
                .font(.system(size: 12, weight: (!waiting || seenByAI) ? .medium : .semibold))
                .foregroundStyle(Color((!waiting || seenByAI) ? Theme.sub : Theme.ink))
                .lineLimit(1)
        }
        .fixedSize()
    }

    private var strengthMenu: some View {
        Menu {
            Picker("강도", selection: Binding(
                get: { mark.amount },
                set: { v in model.updateMark(mark.id) { $0.amount = v } }
            )) {
                ForEach(MarkAmount.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 3) {
                Text(String(localized: "강도 \(mark.amount.label)"))
                    .font(.system(size: 12.5, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(Color(Theme.sub))
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("AI가 얼마나 강하게 수정할지")
    }

    @ViewBuilder
    private func memoInput(_ binding: Binding<String>, placeholder: String? = nil) -> some View {
        let prompt = placeholder ?? String(localized: "무엇이 거슬리나요? (비워 두어도 돼요)")
        let base = TextField(prompt, text: binding, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .foregroundStyle(Color(Theme.ink))
            .lineSpacing(3)
            .lineLimit(1...5)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.lane)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(memoFocused?.wrappedValue == true ? Theme.ink : Theme.edge), lineWidth: 1))
        if let memoFocused {
            base.focused(memoFocused)
        } else {
            base
        }
    }
}
