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
    @AppStorage("guideSeen.aiConnect") private var guideSeenAIConnect = false
    @AppStorage("onboardingSkipped") private var onboardingSkipped = false
    @State private var showGuideOverlay = false

    private var uvCmd: String { model.engineUVPath ?? "uv" }
    private var enginePath: String { Paths.engineDir.path }
    /// The bundled engine's MCP launcher (`…/AfterTake.app/Contents/Resources/engine/aftertake-mcp`), when the app has one.
    private var bundledMCPPath: String? { model.engineBundled ? Paths.bundledMCPPath : nil }

    private var registerCommand: String {
        Self.registerCommand(tool: tool, server: Self.mcpServerCommand(bundledMCP: bundledMCPPath, uv: uvCmd,
                                                                         enginePath: enginePath))
    }

    /// A word for the shell: as it is when it holds only plain path characters, else in single quotes (a space, Hangul,
    /// `$` or a quote in an app folder's name stays one argument).
    static func shellQuoted(_ word: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+:@%,=~")
        if !word.isEmpty, word.unicodeScalars.allSatisfy({ plain.contains($0) }) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// What the AI tool starts: the bundled launcher, or `uv run --project <engine> aftertake-engine mcp` (development).
    static func mcpServerCommand(bundledMCP: String?, uv: String, enginePath: String) -> String {
        if let bundledMCP { return shellQuoted(bundledMCP) }
        let quotedUV = uv.contains(" ") ? "\"\(uv)\"" : uv
        let eng = enginePath.contains(" ") ? "\"\(enginePath)\"" : enginePath
        return "\(quotedUV) run --project \(eng) aftertake-engine mcp"
    }

    static func registerCommand(tool: AITool, server: String) -> String {
        switch tool {
        case .claude: return "claude mcp add -s user aftertake -- \(server)"
        case .codex: return "codex mcp add aftertake -- \(server)"
        case .antigravity: return "agy mcp add aftertake \(server)"
        case .grok: return "grok mcp add -s user aftertake -- \(server)"
        case .opencode: return "opencode mcp add --global aftertake -- \(server)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("엔진 및 AI 연결 안내")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { showGuideOverlay = true }
                } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "AI 연결 안내 다시 보기"))
                .accessibilityLabel(String(localized: "AI 연결 안내 다시 보기"))
                Button("상태 다시 확인") { model.refreshEnvironmentStatus(force: true) }
                    .buttonStyle(OutlineButtonStyle())
            }

            if Paths.appIsTranslocated {
                InstallPlaceNotice()
            }

            // 1. Engine check
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    LED(color: model.engineReady ? Theme.fixed : Theme.accent, on: true, size: 8)
                    Text(model.engineBundled ? String(localized: "내장 오디오 처리 엔진")
                         : model.engineUVPath != nil && !model.engineReady ? String(localized: "오디오 처리 엔진 (engine 폴더)")
                         : String(localized: "오디오 처리 엔진 (uv)"))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer()
                    Text(model.engineReady ? String(localized: "준비됨") : String(localized: "설정 필요"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(model.engineReady ? Theme.fixed : Theme.accentText))
                }
                if model.engineBundled {
                    Text("앱 안에 들어 있어 uv나 다른 설치 없이 바로 써요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                } else if Paths.isBundledRelease {
                    // the DMG's app lost its engine (copied without it, or damaged): uv is no help here
                    Text("AfterTake 안의 오디오 처리 엔진이 없거나 손상됐어요. 응용 프로그램 폴더의 AfterTake를 지우고 DMG에서 앱을 다시 설치하세요. 곡과 프로젝트는 그대로 남아요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                } else if model.engineReady {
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
            .anchorPreference(key: AISetupAnchorKey.self, value: .bounds) { [.engineCard: $0] }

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

                VStack(alignment: .leading, spacing: 10) {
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
                }
                .anchorPreference(key: AISetupAnchorKey.self, value: .bounds) { [.aiCommandBlock: $0] }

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

            // 3. Optional local AI packages (local stem split, pitch, search): where 설치 안내 on a missing
            // stem runtime lands, so it is never a dead end. The bundled engine either carries them or cannot take them.
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("로컬 AI 선택 패키지 (스템 분리용)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer()
                    if model.engineBundled, mlExtraBundled {
                        Text("내장됨")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(Theme.fixed))
                    } else {
                        Text(Self.isAppleSilicon ? "ml-mlx" : "ml-onnx")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Color(Theme.sub))
                    }
                }
                if model.engineBundled || Paths.isBundledRelease {
                    Text(model.engineBundled && mlExtraBundled
                         ? String(localized: "로컬 스템 분리에 필요한 패키지가 앱에 함께 들어 있어 따로 설치하지 않아도 돼요.")
                         : String(localized: "이 앱에는 로컬 AI 패키지가 들어 있지 않아요. 로컬 AI 패키지가 포함된 AfterTake를 받아 주세요."))
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    mlExtraInstallGuide
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioCard()

            if let root = model.root, Paths.isOutsideProjectsRoot(root) {
                ProjectPlaceNotice(project: root)
            }

            HStack {
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(20)
        .frame(width: 620)
        .frame(minHeight: 500, alignment: .topLeading)
        .background(Color(Theme.bg))
        .overlayPreferenceValue(AISetupAnchorKey.self) { anchors in
            if showGuideOverlay {
                AISetupSpotlightOverlay(
                    engineReady: model.engineReady,
                    uvInstalled: model.engineUVPath != nil || model.engineBundled,
                    anchors: anchors,
                    onDismiss: {
                        guideSeenAIConnect = true
                        withAnimation(.easeOut(duration: 0.18)) { showGuideOverlay = false }
                    },
                    onDisableAll: {
                        onboardingSkipped = true
                        guideSeenAIConnect = true
                        withAnimation(.easeOut(duration: 0.18)) { showGuideOverlay = false }
                    }
                )
                .transition(.opacity)
            }
        }
        .onAppear {
            guard AppModel.showsHints, NSClassFromString("XCTestCase") == nil,
                  !guideSeenAIConnect, !onboardingSkipped else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard !guideSeenAIConnect, !onboardingSkipped else { return }
                withAnimation(.easeOut(duration: 0.22)) { showGuideOverlay = true }
            }
        }
    }

    /// The bundled engine carries the AI extra this Mac uses (MLX on Apple silicon, ONNX Runtime on Intel).
    private var mlExtraBundled: Bool {
        Paths.bundledExtra(Paths.bundledMLExtra, covers: Self.isAppleSilicon ? "ml-mlx" : "ml-onnx")
    }

    /// The development engine's one-line install of the optional local AI packages (`uv sync --extra …`).
    @ViewBuilder private var mlExtraInstallGuide: some View {
        Text(Self.isAppleSilicon
             ? String(localized: "로컬 스템 분리가 “MLX 모듈이 없어요”로 멈추면 터미널에 아래 명령을 한 번 붙여넣고 다시 시도하세요. Apple Silicon Mac용 패키지예요.")
             : String(localized: "로컬 스템 분리가 “ONNX Runtime이 없어요”로 멈추면 터미널에 아래 명령을 한 번 붙여넣고 다시 시도하세요."))
            .font(.system(size: 12))
            .foregroundStyle(Color(Theme.sub))
            .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 8) {
            Text(verbatim: mlExtraCommand)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color(Theme.ink))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("명령 복사") { copy(mlExtraCommand) }
                .buttonStyle(OutlineButtonStyle())
        }
        .padding(9)
        .studioWell(radius: 7)
    }

    /// Apple silicon runs the MLX build of the local AI packages; an Intel Mac the ONNX Runtime one.
    static var isAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    /// The one-line install of the optional local AI packages for this Mac, in the engine folder.
    static func mlExtraCommand(enginePath: String, uv: String = "uv", appleSilicon: Bool = isAppleSilicon) -> String {
        let quotedUV = uv.contains(" ") ? "\"\(uv)\"" : uv
        return "cd \"\(enginePath)\" && \(quotedUV) sync --extra \(appleSilicon ? "ml-mlx" : "ml-onnx")"
    }

    private var mlExtraCommand: String { Self.mlExtraCommand(enginePath: enginePath, uv: uvCmd) }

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

/// The app runs from the disk image or from App Translocation's temporary copy: it works, but the AI tools would
/// register a path that goes away. Said plainly, with the one fix.
struct InstallPlaceNotice: View {
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "arrow.down.app")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(Theme.accentText))
            VStack(alignment: .leading, spacing: 3) {
                Text("응용 프로그램 폴더로 옮긴 뒤 다시 여세요")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text("지금 AfterTake가 디스크 이미지나 임시 위치에서 실행 중이에요. AfterTake를 응용 프로그램 폴더로 끌어다 놓고 그곳에서 다시 열면 AI 연결과 업데이트가 제대로 동작해요.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioWell(radius: 8)
    }
}

/// A project that sits outside the library's folder (`Paths.projectsRoot`, ~/AfterTake/Projects in the DMG app): it
/// keeps working where it is; nothing is moved. How to bring it into the list, if wanted.
struct ProjectPlaceNotice: View {
    let project: URL

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "folder")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(Theme.sub))
            VStack(alignment: .leading, spacing: 4) {
                Text("이 프로젝트는 기본 프로젝트 폴더 밖에 있어요")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text("지금 위치에서도 그대로 쓸 수 있고 앱이 옮기지 않아요. 곡 목록에 함께 보이게 하려면 Finder에서 폴더째 아래 기본 폴더로 옮기세요.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: Paths.projectsRoot.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color(Theme.sub))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    Button("Finder에서 이 프로젝트 보기") {
                        NSWorkspace.shared.activateFileViewerSelecting([project])
                    }
                    .buttonStyle(OutlineButtonStyle())
                    Button("기본 프로젝트 폴더 열기") {
                        try? FileManager.default.createDirectory(at: Paths.projectsRoot, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(Paths.projectsRoot)
                    }
                    .buttonStyle(OutlineButtonStyle())
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioWell(radius: 8)
    }
}
