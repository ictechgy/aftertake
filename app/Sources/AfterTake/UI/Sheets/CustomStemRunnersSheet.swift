import AppKit
import AfterTakeCore
import SwiftUI

/// Install, manage, edit, and execute external stem separation CLI runners.
///
/// Managed runners install strictly outside `AfterTake.app` into `~/Library/Application Support/AfterTake/runners/`
/// after explicit consent to each tool's license terms. Registry lives in `Paths.stemRunnersURL` (`stem_runners.json`),
/// never inside a project directory and never exposed to MCP. Executables run without a shell via argv.
struct CustomStemRunnersSheet: View {
    enum Tab: String, CaseIterable {
        case easy
        case advanced
    }

    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var tab: String = Tab.easy.rawValue
    @State private var pendingInstall: ManagedStemRunnerStatus? = nil
    @State private var pendingUninstall: ManagedStemRunnerStatus? = nil

    @State private var selectedID: String = ""
    @State private var suppressSelectionChange = false
    @State private var name = ""
    @State private var executable = ""
    @State private var argsText = "--output_dir\n{output_dir}\n{input}"
    @State private var sampleLocked = "auto"
    @State private var termsURL = ""
    @State private var commercialCleared = false
    @State private var timeoutSeconds = CustomStemRunnerStore.defaultTimeoutSeconds
    @State private var errorMessage: String?
    @State private var savedNotice: String?

    private var busy: Bool {
        model.splittingStems || model.importingMIDI || model.isImportingOrCreating
    }

    static let deformerRepo = URL(string: "https://github.com/facebookresearch/DeFormer")!

    /// Initial tab when opening the sheet: easy install unless the user has manual runners and didn't ask for DeFormer.
    static func initialTab(deformerGuide: Bool, hasManagedCatalog: Bool = true, hasCustomRunners: Bool = false) -> Tab {
        if deformerGuide { return .easy }
        if !hasManagedCatalog && hasCustomRunners { return .advanced }
        return .easy
    }

    /// The arguments as they will be saved: one per line, trimmed, blank lines dropped.
    static func parsedArgs(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// A preset's `/path/to/...` still in the fields: shown under them, and 저장 / 저장 후 실행 stay off.
    private var placeholderIssue: String? {
        CustomStemRunnerStore.placeholderPaths(executable: executable, args: Self.parsedArgs(argsText)).first
            .map { CustomStemRunnerError.placeholderPath($0).localizedDescription }
    }

    private var activeTab: Tab { Tab(rawValue: tab) ?? .easy }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("외부 스템 러너")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Color(Theme.ink))
                    Text("앱 번들을 바꾸지 않고 격리 폴더(Application Support/AfterTake/runners/)에 외부 분리기를 설치하거나 직접 등록해 실행해요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Segmented(
                    items: [
                        (Tab.easy.rawValue, String(localized: "간편 설치")),
                        (Tab.advanced.rawValue, String(localized: "고급 · 직접 설정")),
                    ],
                    selection: $tab,
                    compact: true
                )
                .fixedSize()
            }

            ScrollView {
                if activeTab == .easy {
                    easyInstallView
                } else {
                    advancedEditorView
                }
            }
            .frame(maxHeight: 450)

            if activeTab == .easy {
                if let err = model.runnerInstallError {
                    Text(verbatim: err)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("새로고침") {
                        model.refreshManagedStemRunners()
                    }
                    .buttonStyle(OutlineButtonStyle(tall: true))
                    .disabled(model.loadingManagedRunners || model.installingRunnerID != nil)
                    Spacer()
                    Button("닫기") { dismiss() }
                        .buttonStyle(OutlineButtonStyle(tall: true))
                        .keyboardShortcut(.cancelAction)
                }
            } else {
                if let loadError = model.customStemRunnersError ?? errorMessage {
                    Text(verbatim: loadError)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                } else if let savedNotice {
                    Text(verbatim: savedNotice)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.heardText))
                }
                HStack {
                    Spacer()
                    Button("닫기") { dismiss() }
                        .buttonStyle(OutlineButtonStyle(tall: true))
                        .keyboardShortcut(.cancelAction)
                    Button("저장") {
                        _ = saveDraft(showNotice: true)
                    }
                    .buttonStyle(OutlineButtonStyle(tall: true))
                    .disabled(model.customStemRunnersError != nil || placeholderIssue != nil)
                    Button("저장 후 실행") {
                        guard let saved = saveDraft(showNotice: false) else { return }
                        dismiss()
                        model.runCustomStemRunner(saved)
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(model.meta == nil || busy || model.customStemRunnersError != nil || placeholderIssue != nil)
                }
            }
        }
        .padding(20)
        .frame(width: 600)
        .background(Color(Theme.canvas))
        .onAppear {
            model.reloadCustomStemRunners()
            model.refreshManagedStemRunners()
            tab = Self.initialTab(
                deformerGuide: model.customStemRunnersDeFormerGuide,
                hasManagedCatalog: !model.managedStemRunners.isEmpty || true,
                hasCustomRunners: !model.customStemRunners.isEmpty
            ).rawValue
            if let first = model.customStemRunners.first {
                selectedID = first.id
                loadRunner(first)
            } else {
                clearFields()
            }
        }
        .onChange(of: selectedID) { _, newID in
            if suppressSelectionChange {
                suppressSelectionChange = false
                return
            }
            errorMessage = nil
            savedNotice = nil
            if let match = model.customStemRunners.first(where: { $0.id == newID }) {
                loadRunner(match)
            } else if newID.isEmpty {
                clearFields()
            }
        }
        .alert(
            pendingInstall.map { installDialogTitle($0) } ?? "",
            isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } }),
            presenting: pendingInstall
        ) { runner in
            Button(runner.non_commercial_only ? String(localized: "비상업 조건 동의하고 설치") : String(localized: "동의하고 설치")) {
                pendingInstall = nil
                model.installManagedStemRunner(runner, acceptNonCommercial: runner.non_commercial_only)
            }
            if let url = URL(string: runner.terms_url) {
                Button("약관·출처 열기") {
                    NSWorkspace.shared.open(url)
                }
            }
            Button("취소", role: .cancel) { pendingInstall = nil }
        } message: { runner in
            Text(installDialogMessage(runner))
        }
        .alert(
            String(localized: "외부 러너 제거"),
            isPresented: Binding(get: { pendingUninstall != nil }, set: { if !$0 { pendingUninstall = nil } }),
            presenting: pendingUninstall
        ) { runner in
            Button("제거", role: .destructive) {
                pendingUninstall = nil
                model.uninstallManagedStemRunner(runner)
            }
            Button("취소", role: .cancel) { pendingUninstall = nil }
        } message: { runner in
            Text(String(localized: "‘\(runner.name)’의 격리 환경·체크포인트와 등록 정보를 지울까요? 이미 가져온 곡 스템은 그대로 남아요."))
        }
    }

    private var easyInstallView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Card {
                VStack(alignment: .leading, spacing: 5) {
                    Text("격리 설치 · 라이선스 안내")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Text("선택한 러너는 공식 출처에서 ~/Library/Application Support/AfterTake/runners/ 로 내려받아 설치돼요. 첫 설치 시 PyTorch 등 의존성 때문에 수 분이 걸릴 수 있으며, 언제든 제거할 수 있어요.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    if !AppModel.allowNonCommercialRunnerInstall {
                        Text("이 빌드에서는 비상업 전용 외부 러너(DeFormer) 설치가 비활성화되어 있어요.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.accentText))
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if model.loadingManagedRunners && model.managedStemRunners.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("설치 가능한 외부 러너 목록을 불러오는 중…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                }
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            } else if model.managedStemRunners.isEmpty {
                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("러너 목록을 불러오지 못했어요.")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                        Text("엔진 상태를 확인한 뒤 ‘새로고침’을 누르거나, ‘고급 · 직접 설정’ 탭에서 수동으로 등록해 주세요.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ForEach(model.managedStemRunners) { runner in
                    managedRunnerCard(runner)
                }
            }
        }
        .padding(.bottom, 2)
    }

    private func managedRunnerCard(_ runner: ManagedStemRunnerStatus) -> some View {
        let isInstalling = model.installingRunnerID == runner.id
        let otherInstalling = model.installingRunnerID != nil && !isInstalling
        let registered = model.customStemRunners.first(where: { $0.id == runner.id })
        let sizeGB = String(format: "%.1f GB", Double(runner.approx_size_mb) / 1000.0)
        return Card {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .center, spacing: 8) {
                    Text(verbatim: runner.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Spacer(minLength: 4)
                    ToolBadge(text: runner.stems_label)
                    licenseBadge(runner)
                }

                Text(verbatim: runner.summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    statusPill(runner, installedSizeMB: runner.installed_bytes / (1024 * 1024))
                    if !runner.installed {
                        Text(String(localized: "예상 용량 약 \(sizeGB)"))
                            .font(.system(size: 11))
                            .foregroundStyle(Color(Theme.sub))
                    }
                    Spacer(minLength: 4)
                    if let url = URL(string: runner.source_url) {
                        Link("공식 저장소", destination: url)
                            .font(.system(size: 11.5))
                    }
                }

                if isInstalling {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: model.runnerInstallDetail.isEmpty ? String(localized: "설치 중…") : model.runnerInstallDetail)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button("취소") {
                            model.cancelManagedRunnerInstall()
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                } else {
                    HStack(spacing: 8) {
                        if runner.installed, let reg = registered {
                            Button("바로 실행") {
                                dismiss()
                                model.runCustomStemRunner(reg)
                            }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(model.meta == nil || busy || otherInstalling)
                            Button("설정 편집") {
                                selectedID = reg.id
                                loadRunner(reg)
                                tab = Tab.advanced.rawValue
                            }
                            .buttonStyle(OutlineButtonStyle())
                            Spacer()
                            Button("제거…", role: .destructive) {
                                pendingUninstall = runner
                            }
                            .buttonStyle(TextButtonStyle())
                            .disabled(otherInstalling)
                        } else {
                            Button("설치…") {
                                pendingInstall = runner
                            }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(otherInstalling)
                            if let sysExe = runner.system_executable, !sysExe.isEmpty {
                                Button(runner.non_commercial_only
                                       ? String(localized: "시스템 경로로 직접 설정…")
                                       : String(localized: "이미 설치된 경로로 바로 등록")) {
                                    if runner.non_commercial_only {
                                        applyPreset(.deformerPreset)
                                        executable = sysExe
                                        tab = Tab.advanced.rawValue
                                    } else {
                                        model.registerDetectedSystemRunner(runner)
                                    }
                                }
                                .buttonStyle(OutlineButtonStyle())
                                .disabled(otherInstalling)
                            }
                            Spacer()
                            if runner.installed {
                                Button("제거…", role: .destructive) {
                                    pendingUninstall = runner
                                }
                                .buttonStyle(TextButtonStyle())
                                .disabled(otherInstalling)
                            }
                        }
                    }
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func licenseBadge(_ runner: ManagedStemRunnerStatus) -> some View {
        if runner.non_commercial_only {
            ToolBadge(text: String(localized: "비상업 \(runner.code_license)"))
        } else if runner.license_tier == "author_restricted" {
            ToolBadge(text: String(localized: "연구 전용"))
        } else {
            ToolBadge(text: runner.code_license)
        }
    }

    @ViewBuilder
    private func statusPill(_ runner: ManagedStemRunnerStatus, installedSizeMB: Int) -> some View {
        if runner.installed {
            Label(
                installedSizeMB > 0
                    ? String(localized: "설치됨 · \(installedSizeMB) MB")
                    : String(localized: "설치됨"),
                systemImage: "checkmark.circle.fill"
            )
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color(Theme.heardText))
        } else if runner.system_executable != nil {
            Label("시스템에 있음", systemImage: "shippingbox")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color(Theme.ink))
        } else {
            Text("미설치")
                .font(.system(size: 11.5))
                .foregroundStyle(Color(Theme.sub))
        }
    }

    private func installDialogTitle(_ runner: ManagedStemRunnerStatus) -> String {
        runner.non_commercial_only
            ? String(localized: "비상업·연구 전용 외부 러너 설치: \(runner.name)")
            : String(localized: "외부 러너 설치: \(runner.name)")
    }

    private func installDialogMessage(_ runner: ManagedStemRunnerStatus) -> String {
        let sizeGB = String(format: "%.1f GB", Double(runner.approx_size_mb) / 1000.0)
        if runner.non_commercial_only {
            return String(localized: "이 러너의 코드와 모델 가중치는 \(runner.code_license)(비상업·연구 전용)이므로 상업 발매곡에 사용할 수 없어요. 무료 오픈소스 버전에서 사용자 선택으로 공식 출처(\(runner.source_url), Hugging Face)에서 ~/Library/Application Support/AfterTake/runners/ 로 직접 내려받습니다(예상 용량 약 \(sizeGB)). 결과 스템은 항상 비상업 조건이 붙은 스템으로 표시됩니다.")
        }
        return String(localized: "공식 출처(\(runner.source_url))에서 격리 폴더(~/Library/Application Support/AfterTake/runners/)로 내려받아 설치합니다(예상 용량 약 \(sizeGB)). 코드 라이선스: \(runner.code_license) / 모델 가중치: \(runner.weights_license). 결과물의 이용 조건 확인 책임은 사용자에게 있습니다.")
    }

    private var advancedEditorView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.customStemRunnersDeFormerGuide {
                deformerGuide
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Picker("등록된 러너", selection: $selectedID) {
                            Text("새 러너…").tag("")
                            ForEach(model.customStemRunners) { runner in
                                Text(verbatim: "\(runner.name) (\(runner.id))").tag(runner.id)
                            }
                        }
                        .labelsHidden()
                        Spacer()
                        if !selectedID.isEmpty {
                            Button("삭제", role: .destructive) {
                                deleteSelected()
                            }
                            .buttonStyle(TextButtonStyle())
                        }
                    }
                    .padding(.horizontal, 14).padding(.top, 12)

                    RowDivider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("템플릿 채우기")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(Theme.sub))
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Button("audio-separator") { applyPreset(.audioSeparatorPreset) }
                                    .buttonStyle(OutlineButtonStyle())
                                Button("Demucs CLI") { applyPreset(.demucsPreset) }
                                    .buttonStyle(OutlineButtonStyle())
                                Button("Python 스크립트") { applyPreset(.pythonScriptPreset) }
                                    .buttonStyle(OutlineButtonStyle())
                            }
                            HStack(spacing: 6) {
                                Button("DeFormer CLI (비상업)") { applyPreset(.deformerPreset) }
                                    .buttonStyle(OutlineButtonStyle())
                                    .help("facebookresearch/DeFormer 12스템 외부 CLI (CC BY-NC 4.0 비상업·연구용). 체크포인트(.pt) 경로를 본인 환경에 맞게 바꿔 쓰세요")
                                Link("DeFormer 저장소", destination: Self.deformerRepo)
                                    .font(.system(size: 12))
                            }
                        }
                    }
                    .padding(.horizontal, 14).padding(.bottom, 12)
                }
            }

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    fieldBlock("이름") {
                        TextField("예: audio-separator RoFormer", text: $name)
                            .textFieldStyle(.roundedBorder)
                    }

                    RowDivider()

                    fieldBlock("실행 파일 / 명령") {
                        HStack(spacing: 8) {
                            TextField("예: audio-separator, demucs, python3", text: $executable)
                                .textFieldStyle(.roundedBorder)
                            Button("찾아보기…") { browseExecutable() }
                                .buttonStyle(OutlineButtonStyle())
                        }
                    }

                    RowDivider()

                    fieldBlock("인자 목록 (한 줄에 하나 · {input}, {output_dir} 필수 · {sample_rate}, {channels} 선택)") {
                        TextEditor(text: $argsText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(height: 84)
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.well)))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color(placeholderIssue == nil ? Theme.line : Theme.accent), lineWidth: 1))
                        if let placeholderIssue {
                            Label(placeholderIssue, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(Theme.accentText))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    RowDivider()

                    fieldBlock("무손실 샘플 동기화 검증") {
                        Picker("", selection: $sampleLocked) {
                            Text("자동 감지 (auto: 무손실 합산 일치 시 검증)").tag("auto")
                            Text("무손실 샘플 일치 필수 (require)").tag("require")
                            Text("검증 끄기 (off: 정렬만 확인)").tag("off")
                        }
                        .labelsHidden()
                    }

                    RowDivider()

                    fieldBlock("이용 약관 URL (선택)") {
                        TextField("https://...", text: $termsURL)
                            .textFieldStyle(.roundedBorder)
                    }

                    Toggle("상업 사용 조건이 직접 확인된 러너로 표시", isOn: $commercialCleared)
                        .font(.system(size: 12.5))
                        .padding(.horizontal, 14).padding(.bottom, 12)
                }
            }
        }
        .padding(.bottom, 2)
    }

    /// 12스템 외부 러너 수동 안내: what to install yourself, then the preset in one click.
    private var deformerGuide: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Text("12스템 외부 러너: DeFormer (수동 설정)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                VStack(alignment: .leading, spacing: 4) {
                    Text("1. 간편 설치를 원하면 위 ‘간편 설치’ 탭에서 동의 후 설치할 수 있어요. 직접 설치한 환경이 있다면 아래 프리셋을 쓰세요.")
                    Text("2. ‘DeFormer 프리셋 채우기’를 누르고, 인자 목록의 /path/to/deformer_m.pt 를 본인 체크포인트 경로로 바꿔요.")
                    Text("3. 나온 스템은 항상 CC-BY-NC-4.0 비상업 조건이 붙은 스템으로 표시돼요. 상업 발매곡에는 쓰지 마세요.")
                }
                .font(.system(size: 12))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("DeFormer 프리셋 채우기") { applyPreset(.deformerPreset) }
                        .buttonStyle(PrimaryButtonStyle())
                    Link("DeFormer 저장소 열기", destination: Self.deformerRepo)
                        .font(.system(size: 12.5))
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func fieldBlock<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color(Theme.sub))
            content()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    private func clearFields() {
        name = ""
        executable = ""
        argsText = "--output_dir\n{output_dir}\n{input}"
        sampleLocked = "auto"
        termsURL = ""
        commercialCleared = false
        timeoutSeconds = CustomStemRunnerStore.defaultTimeoutSeconds
    }

    private func loadRunner(_ r: CustomStemRunner) {
        name = r.name
        executable = r.executable
        argsText = r.args.joined(separator: "\n")
        sampleLocked = CustomStemRunnerStore.sampleLockedModes.contains(r.sample_locked) ? r.sample_locked : "auto"
        termsURL = r.terms_url
        commercialCleared = r.commercial_cleared
        timeoutSeconds = r.timeout_seconds
    }

    private func applyPreset(_ preset: CustomStemRunner) {
        if !selectedID.isEmpty {
            suppressSelectionChange = true
            selectedID = ""
        }
        name = preset.name
        executable = preset.executable
        argsText = preset.args.joined(separator: "\n")
        sampleLocked = preset.sample_locked
        termsURL = preset.terms_url
        commercialCleared = preset.commercial_cleared
        timeoutSeconds = preset.timeout_seconds
        errorMessage = nil
        savedNotice = nil
    }

    private func browseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        executable = picked.path
    }

    private func saveDraft(showNotice: Bool) -> CustomStemRunner? {
        let args = Self.parsedArgs(argsText)
        let draft = CustomStemRunner(
            id: selectedID,
            name: name,
            executable: executable,
            args: args,
            sample_locked: sampleLocked,
            terms_url: termsURL,
            commercial_cleared: commercialCleared,
            timeout_seconds: timeoutSeconds
        )
        do {
            let saved = try model.saveCustomStemRunner(draft)
            selectedID = saved.id
            errorMessage = nil
            savedNotice = showNotice ? String(localized: "저장했어요: \(saved.id)") : nil
            return saved
        } catch {
            savedNotice = nil
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private func deleteSelected() {
        let target = selectedID
        guard !target.isEmpty else { return }
        do {
            _ = try model.deleteCustomStemRunner(id: target)
            selectedID = ""
            clearFields()
            errorMessage = nil
            savedNotice = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
