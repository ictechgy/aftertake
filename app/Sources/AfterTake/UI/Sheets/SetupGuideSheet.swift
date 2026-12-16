import SwiftUI

struct SetupGuideSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    enum AITool: String, CaseIterable, Identifiable {
        case claude, codex, antigravity, grok, opencode
        var id: String { rawValue }
        var name: String {
            switch self {
            case .claude: return "Claude Code"
            case .codex: return "Codex"
            case .antigravity: return "Antigravity"
            case .grok: return "Grok"
            case .opencode: return "OpenCode"
            }
        }
    }

    @State private var tool: AITool = .claude

    private var uvCmd: String { model.engineUVPath ?? "uv" }
    private var enginePath: String { Paths.engineDir.path }

    private var registerCommand: String {
        let uv = uvCmd.contains(" ") ? "\"\(uvCmd)\"" : uvCmd
        let eng = enginePath.contains(" ") ? "\"\(enginePath)\"" : enginePath
        switch tool {
        case .claude:
            return "claude mcp add -s user aftertake -- \(uv) run --project \(eng) aftertake-engine mcp"
        case .codex:
            return "codex mcp add aftertake -- \(uv) run --project \(eng) aftertake-engine mcp"
        case .antigravity:
            return "agy mcp add aftertake \(uv) run --project \(eng) aftertake-engine mcp"
        case .grok:
            return "grok mcp add -s user aftertake -- \(uv) run --project \(eng) aftertake-engine mcp"
        case .opencode:
            return "opencode mcp add --global aftertake -- \(uv) run --project \(eng) aftertake-engine mcp"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("엔진 및 AI 연결 안내")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("상태 다시 확인") { model.refreshEnvironmentStatus(force: true) }
                    .buttonStyle(OutlineButtonStyle())
            }

            // 1. Engine check
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    LED(color: model.engineReady ? Theme.fixed : Theme.accent, on: true, size: 8)
                    Text(model.engineUVPath != nil && !model.engineReady ? String(localized: "오디오 처리 엔진 (engine 폴더)") : String(localized: "오디오 처리 엔진 (uv)"))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer()
                    Text(model.engineReady ? String(localized: "준비됨") : String(localized: "설정 필요"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(model.engineReady ? Theme.fixed : Theme.accentText))
                }
                if model.engineReady {
                    if let p = model.engineUVPath {
                        Text(verbatim: p)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else if model.engineUVPath != nil {
                    // uv is there and the engine folder is not: installing uv again would change nothing
                    Text("앱이 engine 폴더를 찾지 못했어요. AfterTake.app을 받은 폴더 밖으로 옮겼다면 원래 자리(build 폴더)에 두고 다시 열어 주세요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: enginePath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                } else {
                    Text("터미널에서 아래 명령으로 uv를 설치한 뒤 '상태 다시 확인'을 눌러 주세요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                    HStack {
                        Text(verbatim: "curl -LsSf https://astral.sh/uv/install.sh | sh")
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                        Button("복사") { copy("curl -LsSf https://astral.sh/uv/install.sh | sh") }
                            .buttonStyle(OutlineButtonStyle())
                    }
                    .padding(8)
                    .studioWell(radius: 7)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioCard()

            // 2. AI MCP setup
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    LED(color: Theme.fixed, on: model.mcpStatus.isConnected, size: 8)
                    Text("AI 도구 연결 (선택 사항)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer()
                    Text(mcpSummaryLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(model.mcpStatus.isConnected ? Theme.fixed : Theme.sub))
                }
                Text("AI를 연결하지 않아도 앱 안의 '직접 수정'과 스템 분리·완성본 만들기는 모두 바로 쓸 수 있어요. AI를 연결하면 대화로 다듬고, 비트에서 Suno로 곡을 뽑을 수 있어요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)

                if model.beat != nil, model.mcpStatus.profile == "core" {
                    Text("지금 AI가 'core' 프로파일로 연결돼 있어 비트 도구(get_beat · propose_beat)는 빠져 있어요. 기본(full) 프로파일로 등록하면 모두 쓸 수 있어요.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Segmented(items: AITool.allCases.map { ($0, $0.name) }, selection: $tool, compact: true)

                HStack(spacing: 8) {
                    Text(verbatim: registerCommand)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(Theme.ink))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("명령 복사") { copy(registerCommand) }
                        .buttonStyle(OutlineButtonStyle())
                }
                .padding(9)
                .studioWell(radius: 7)

                if tool == .codex {
                    Text("Codex를 쓸 때는 ~/.codex/config.toml의 [mcp_servers.aftertake] 아래에 tool_timeout_sec = 600을 넣어 두면 큰 곡 가져오기가 시간 초과로 끊기지 않아요.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("1. 터미널에 위 명령을 한 번 붙여넣어 등록하세요.")
                    Text("2. 이미 열어 둔 AI 창이 있다면 닫았다가 다시 여세요 (새로 열어야 연결돼요).")
                    Text("3. AI에게 \"AfterTake 프로젝트 목록 보여 줘\"라고 말하면 연결 상태가 초록색으로 바뀌어요.")
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Color(Theme.sub))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioCard()

            HStack {
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(20)
        .frame(width: 580)
        .background(Color(Theme.bg))
    }

    private var mcpSummaryLabel: String {
        switch model.mcpStatus {
        case .connected(let d, _):
            return String(localized: "연결됨 (\(Self.relativeTime(d)))")
        case .seenBefore(let d, _):
            return String(localized: "이전 기록 (\(Self.relativeTime(d)))")
        case .notConnected:
            return String(localized: "아직 연결 안 됨")
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        model.status = String(localized: "명령을 복사했어요")
    }

    private static func relativeTime(_ date: Date) -> String {
        let mins = max(0, Int(Date().timeIntervalSince(date) / 60))
        if mins < 1 { return String(localized: "방금") }
        if mins < 60 { return String(localized: "\(mins)분 전") }
        let hrs = mins / 60
        return String(localized: "\(hrs)시간 전")
    }
}
