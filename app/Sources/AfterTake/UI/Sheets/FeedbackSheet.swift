import AppKit
import SwiftUI

/// In-app feedback and bug-report composer that posts to `FeedbackClient.defaultEndpoint`
/// without requiring a GitHub account. GitHub Issues remains available as a fallback link.
struct FeedbackSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var category: FeedbackCategory = .bug
    @State private var message = ""
    @State private var contact = ""
    @State private var includeDiagnostics = true
    @State private var sending = false
    @State private var sentSuccess = false
    @State private var errorMessage: String? = nil
    @State private var copiedFeedback = false
    @State private var sendTask: Task<Void, Never>? = nil

    private var messageCount: Int {
        FeedbackClient.scalarCount(message.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var draftPayload: FeedbackSubmission? {
        FeedbackClient.makePayload(
            category: category,
            message: message,
            contact: contact,
            includeDiagnostics: includeDiagnostics
        )
    }

    private var payloadTooLarge: Bool {
        guard let payload = draftPayload else { return false }
        return !FeedbackClient.fitsPayloadBudget(payload)
    }

    private var canSend: Bool {
        guard !sending, let payload = draftPayload else { return false }
        return FeedbackClient.fitsPayloadBudget(payload)
    }

    private var diagnosticsLine: String {
        FeedbackClient.diagnosticsPreview(locale: AppLanguage.active)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if sentSuccess {
                successBody
            } else {
                formBody
            }
            footer
        }
        .padding(22)
        .frame(width: 480)
        .background(Color(Theme.canvas))
        .onDisappear {
            sendTask?.cancel()
            sendTask = nil
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            ToolIconBadge(symbol: "bubble.left.and.exclamationmark.bubble.right")
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text("문의 · 버그 제보")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                Text("GitHub 계정 없이도 바로 의견을 보낼 수 있어요.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private var formBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Segmented(
                items: FeedbackCategory.allCases.map { ($0, $0.label) },
                selection: $category,
                compact: true
            )
            .disabled(sending)

            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $message)
                        .font(.system(size: 13))
                        .foregroundStyle(Color(Theme.ink))
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(height: 140)
                        .disabled(sending)
                        .accessibilityLabel(String(localized: "내용"))
                    if message.isEmpty {
                        Text("어떤 점이 불편했거나 바라는 점이 있는지 편하게 적어 주세요. (최소 5자)")
                            .font(.system(size: 13))
                            .foregroundStyle(Color(Theme.sub).opacity(0.75))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 10)
                            .allowsHitTesting(false)
                    }
                }
                .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.panel)))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).strokeBorder(Color(Theme.edge), lineWidth: 1))

                HStack {
                    if payloadTooLarge {
                        Text("내용이 너무 길어요. 글자 수를 조금 줄인 뒤 다시 보내 주세요.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.accentText))
                    }
                    Spacer()
                    Text(verbatim: "\(messageCount) / \(FeedbackClient.maxMessageLength)")
                        .font(Theme.digits(11.5))
                        .foregroundStyle(Color(messageCount > FeedbackClient.maxMessageLength || payloadTooLarge ? Theme.accentText : Theme.sub))
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                TextField(String(localized: "답변 받을 이메일 (선택)"), text: $contact)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(Color(Theme.ink))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.panel)))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).strokeBorder(Color(Theme.edge), lineWidth: 1))
                    .disabled(sending)
                    .accessibilityLabel(String(localized: "답변 받을 이메일 (선택)"))
                if FeedbackClient.scalarCount(contact.trimmingCharacters(in: .whitespacesAndNewlines)) > FeedbackClient.maxContactLength {
                    Text("연락처는 최대 200자까지 입력할 수 있어요.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.accentText))
                }
            }

            EasyGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: $includeDiagnostics) {
                        Text("앱 버전 및 OS 정보 함께 보내기")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                    }
                    .toggleStyle(.checkbox)
                    .disabled(sending)

                    if includeDiagnostics {
                        Text(verbatim: diagnosticsLine)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Color(Theme.sub))
                            .padding(.leading, 22)
                    }
                    Text("곡 파일·경로·프로젝트 이름은 절대 보내지 않아요.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .padding(.leading, 22)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let errorMessage {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.accentText))
                    Text(verbatim: errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button(copiedFeedback ? String(localized: "복사됨") : String(localized: "내용 복사")) {
                        copyDraft()
                    }
                    .buttonStyle(OutlineButtonStyle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.accent).opacity(0.09)))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.32), lineWidth: 1))
            }
        }
    }

    private var successBody: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 36, weight: .medium))
                .foregroundStyle(Color(Theme.waveNow))
            Text("소중한 의견이 전달됐어요. 감사합니다!")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(Color(Theme.panel)))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !sentSuccess {
                Button("GitHub Issues 열기…") {
                    NSWorkspace.shared.open(AppLinks.issues)
                }
                .buttonStyle(TextButtonStyle(size: 12.5))
            }
            Spacer(minLength: 8)
            if sentSuccess {
                Button("확인") { dismiss() }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("취소") {
                    sendTask?.cancel()
                    sendTask = nil
                    dismiss()
                }
                .buttonStyle(OutlineButtonStyle(tall: true))
                .keyboardShortcut(.cancelAction)

                Button {
                    submit()
                } label: {
                    HStack(spacing: 6) {
                        if sending {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(sending ? String(localized: "보내는 중…") : String(localized: "보내기"))
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!canSend)
            }
        }
    }

    private func submit() {
        guard let payload = FeedbackClient.makePayload(
            category: category,
            message: message,
            contact: contact,
            includeDiagnostics: includeDiagnostics
        ) else {
            return
        }
        sending = true
        errorMessage = nil
        copiedFeedback = false
        sendTask?.cancel()
        sendTask = Task {
            let result = await FeedbackClient.submit(payload)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                sending = false
                sendTask = nil
                switch result {
                case .sent:
                    sentSuccess = true
                case .payloadTooLarge:
                    errorMessage = String(localized: "내용이 너무 길어요. 글자 수를 조금 줄인 뒤 다시 보내 주세요.")
                case .rateLimited:
                    errorMessage = String(localized: "잠시 후 다시 시도해 주세요. (시간당 전송 횟수 초과)")
                case .networkError, .serverError, .invalidInput, .rejectedEndpoint:
                    errorMessage = String(localized: "전송하지 못했어요. 네트워크 연결을 확인하거나 내용을 복사해 GitHub Issues로 남겨 주세요. (복사 시 답변 이메일은 제외돼요)")
                }
            }
        }
    }

    private func copyDraft() {
        let text = FeedbackClient.publicCopyText(
            category: category,
            message: message,
            includeDiagnostics: includeDiagnostics,
            diagnostics: diagnosticsLine
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedFeedback = true
    }
}
