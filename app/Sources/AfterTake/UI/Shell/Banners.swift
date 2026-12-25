import SwiftUI

struct ConnectionStatusPill: View {
    @ObservedObject var model: AppModel
    var compact: Bool = false

    var body: some View {
        Button {
            model.refreshEnvironmentStatus(force: true)
            model.showSetupGuide = true
        } label: {
            HStack(spacing: 6) {
                LED(color: dotColor, on: !model.engineReady || model.mcpStatus.isConnected)
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(textColor))
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(helpText)
        .accessibilityLabel(label)
    }

    private var dotColor: NSColor {
        if !model.engineReady { return Theme.accentText }
        return model.mcpStatus.isConnected ? Theme.fixed : Theme.sub
    }

    private var textColor: NSColor {
        !model.engineReady ? Theme.accentText : Theme.ink
    }

    private var label: String {
        if !model.engineReady {
            return compact ? String(localized: "엔진") : String(localized: "엔진 설정 필요")
        }
        switch model.mcpStatus {
        case .connected:
            return String(localized: "AI 연결됨")
        case .seenBefore:
            return compact ? String(localized: "AI 대기") : String(localized: "AI 재연결 필요")
        case .notConnected:
            return compact ? String(localized: "AI 연결") : String(localized: "AI 미연결 · 연결 방법")
        }
    }

    private var helpText: String {
        if !model.engineReady {
            return String(localized: "오디오 처리와 곡 가져오기에 필요한 uv 엔진 설정을 확인해요")
        }
        switch model.mcpStatus {
        case .connected:
            return String(localized: "AI 도구(Claude Code, Codex 등)가 최근에 연결됐어요. 클릭해서 상태를 확인해요")
        case .seenBefore:
            return String(localized: "이전에 AI가 연결됐어요. 새 창에서 쓰려면 AI 세션을 다시 열거나 상태를 확인해요")
        case .notConnected:
            return String(localized: "AI를 연결하지 않아도 직접 수정은 바로 쓸 수 있어요. 클릭하면 연결 방법을 보여 줘요")
        }
    }
}

struct GlobalActivityBanner: View {
    @ObservedObject var model: AppModel

    /// Show only workbench-level jobs that block or download assets; stems/checkup/master/export/retake show progress without shifting layout.
    static func showsInGlobalBanner(_ kind: AppModel.AppJob.Kind) -> Bool {
        switch kind {
        case .importing, .creatingBeat, .midi, .beats:
            return true
        case .stems, .checkup, .master, .export, .codec, .similar, .donors, .compare, .retake:
            return false
        }
    }

    var body: some View {
        if let job = model.activeJobs.last(where: { Self.showsInGlobalBanner($0.kind) }) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    if let detail = job.detail, !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if job.cancellable {
                    Button("취소") { model.cancelJob(job.id) }
                        .buttonStyle(OutlineButtonStyle())
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(alignment: .leading) { Rectangle().fill(Color(Theme.loop)).frame(width: 3) }
            .studioBar()
            .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.activityBanner: $0] }
        }
    }
}

/// The app runs from the disk image or App Translocation's temporary copy (`Paths.appIsTranslocated`): one line
/// asking to move it to 응용 프로그램 first, closable for this run.
struct TranslocationBanner: View {
    @State private var dismissed = false

    var body: some View {
        if !dismissed {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.app")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(Theme.accentText))
                Text("응용 프로그램 폴더로 옮긴 뒤 다시 여세요. 지금은 디스크 이미지나 임시 위치에서 실행 중이라 AI 연결과 업데이트가 제대로 동작하지 않을 수 있어요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("응용 프로그램 폴더 열기") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
                }
                .buttonStyle(OutlineButtonStyle())
                Button {
                    dismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(Theme.sub))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "닫기"))
                .accessibilityLabel(String(localized: "닫기"))
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(alignment: .leading) { Rectangle().fill(Color(Theme.accent)).frame(width: 3) }
            .studioBar()
        }
    }
}

struct GlobalErrorBanner: View {
    @ObservedObject var model: AppModel
    let error: AppModel.AppError

    var body: some View {
        ErrorCardView(model: model, error: error)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Color(Theme.canvas))
            .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.hairline)).frame(height: 1) }
    }
}

struct ErrorCardView: View {
    @ObservedObject var model: AppModel
    let error: AppModel.AppError
    @State private var showDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(Theme.accentText))
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(error.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    // a line limit, not fixedSize: this banner sits above the window's minimum-size frame, so a
                    // text that must show whole is measured at no width (one letter a line) and the window's
                    // minimum height grew past the screen (1440 × 2227 for a one-line error)
                    // selectable: a summary that names a terminal command (uv sync --extra …) can be copied
                    Text(error.summary)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 8)
                Button("닫기") { model.dismissError() }
                    .buttonStyle(TextButtonStyle(size: 11.5))
            }
            if !error.actions.isEmpty || error.detail != nil {
                HStack(spacing: 8) {
                    ForEach(error.actions) { action in
                        if action.primary {
                            Button(action.label) { model.performErrorAction(action) }
                                .buttonStyle(PrimaryButtonStyle())
                        } else {
                            Button(action.label) { model.performErrorAction(action) }
                                .buttonStyle(OutlineButtonStyle())
                        }
                    }
                    Spacer(minLength: 4)
                    if error.detail != nil {
                        Button(showDetail ? String(localized: "자세히 접기") : String(localized: "자세히")) {
                            showDetail.toggle()
                        }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                    }
                }
            }
            if showDetail, let detail = error.detail {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView {
                        Text(verbatim: detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color(Theme.ink))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 96)
                    .padding(8)
                    .studioWell(radius: 7)
                    Button("로그 복사") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(detail, forType: .string)
                        model.status = String(localized: "오류 내용을 복사했어요")
                    }
                    .buttonStyle(TextButtonStyle(size: 11))
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous).fill(Color(Theme.accent).opacity(0.06)))
        .studioCard(radius: Theme.Radius.tile)
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous)
            .strokeBorder(Color(Theme.accent).opacity(0.5), lineWidth: 1))
    }
}
