import AppKit
import AfterTakeCore
import SwiftUI

/// Install, manage, edit, and execute external stem separation CLI runners.
///
/// Managed runners install strictly outside `AfterTake.app` into `~/Library/Application Support/AfterTake/runners/`
/// after explicit consent to each tool's license terms. Registry lives in `Paths.stemRunnersURL` (`stem_runners.json`),
/// never inside a project directory and never exposed to MCP. Executables run without a shell via argv.
/// Local uniform `30pt` button style for `CustomStemRunnersSheet` so destructive, secondary, and primary
/// actions share identical height, font, radius, and alignment without editing `Theme.swift`.
struct RunnerCardButtonStyle: ButtonStyle {
    enum Role { case primary, secondary, destructive }
    var role: Role = .secondary
    var minWidth: CGFloat = 64

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        let fg: NSColor = switch role {
        case .primary: Theme.primaryInk
        case .secondary: Theme.ink
        case .destructive: Theme.accentText
        }
        let bg: Color = switch role {
        case .primary: Color(Theme.ink)
        case .secondary: Color(Theme.lane)
        case .destructive: Color(Theme.accent).opacity(0.10)
        }
        let stroke: Color = switch role {
        case .primary: .clear
        case .secondary: Color(Theme.edge)
        case .destructive: Color(Theme.accentText).opacity(0.36)
        }
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.74) {
            configuration.label
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(fg))
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minWidth: minWidth)
                .frame(height: 30)
                .background(shape.fill(bg))
                .overlay(shape.strokeBorder(stroke, lineWidth: role == .primary ? 0 : 1))
                .contentShape(Rectangle())
        }
    }
}

struct RunnerCardButtonFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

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
    /// A research-only runner found on this Mac (the Demucs CLI): registered only after its own consent dialog.
    @State private var pendingSystemRegister: ManagedStemRunnerStatus? = nil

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
                        .font(.system(size: 16.5, weight: .bold))
                        .foregroundStyle(Color(Theme.ink))
                    Text("추가 분리 도구를 격리 폴더에 간편 설치하거나 직접 등록해 실행해요.")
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
                    .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                    .disabled(model.loadingManagedRunners || model.installingRunnerID != nil)
                    Spacer()
                    Button("닫기") { dismiss() }
                        .buttonStyle(RunnerCardButtonStyle(role: .secondary))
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
                HStack(spacing: 8) {
                    Spacer()
                    Button("닫기") { dismiss() }
                        .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                        .keyboardShortcut(.cancelAction)
                    Button("저장") {
                        _ = saveDraft(showNotice: true)
                    }
                    .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                    .disabled(model.customStemRunnersError != nil || placeholderIssue != nil)
                    Button("저장 후 실행") {
                        guard let saved = saveDraft(showNotice: false) else { return }
                        dismiss()
                        model.runCustomStemRunner(saved)
                    }
                    .buttonStyle(RunnerCardButtonStyle(role: .primary))
                    .disabled(model.meta == nil || busy || model.customStemRunnersError != nil || placeholderIssue != nil)
                }
            }
        }
        .padding(20)
        .frame(width: 600)
        .background(Color(Theme.canvas))
        .onAppear {
            // the one place the sheet reads the registry and asks the engine for the catalog
            model.reloadCustomStemRunners()
            model.refreshManagedStemRunners()
            tab = Self.initialTab(
                deformerGuide: model.customStemRunnersDeFormerGuide,
                hasManagedCatalog: !model.managedStemRunners.isEmpty || model.loadingManagedRunners,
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
        .sheet(item: $pendingInstall) { runner in
            ManagedRunnerInstallConsentSheet(
                runner: runner,
                confirmTitle: installButtonTitle(runner),
                onConfirm: {
                    pendingInstall = nil
                    model.installManagedStemRunner(runner, acceptNonCommercial: runner.non_commercial_only)
                },
                onOpenTerms: {
                    if let url = URL(string: runner.terms_url) {
                        NSWorkspace.shared.open(url)
                    }
                },
                onCancel: { pendingInstall = nil }
            )
        }
        .alert(
            pendingUninstall.map { $0.installed ? String(localized: "외부 러너 제거") : String(localized: "남은 설치 파일 정리") } ?? "",
            isPresented: Binding(get: { pendingUninstall != nil }, set: { if !$0 { pendingUninstall = nil } }),
            presenting: pendingUninstall
        ) { runner in
            Button(runner.installed ? String(localized: "제거") : String(localized: "정리"), role: .destructive) {
                pendingUninstall = nil
                model.uninstallManagedStemRunner(runner)
            }
            Button("취소", role: .cancel) { pendingUninstall = nil }
        } message: { runner in
            Text(runner.installed
                 ? String(localized: "‘\(runner.name)’의 격리 환경·체크포인트와 AfterTake가 만든 등록 정보를 지울까요? 직접 등록하거나 고친 러너 설정과 이미 가져온 곡 스템은 그대로 남아요.")
                 : String(localized: "‘\(runner.name)’ 설치가 끝나지 않아 남은 파일(격리 환경·체크포인트·임시 파일)을 지울까요? 직접 등록한 러너 설정은 그대로 남아요."))
        }
        .alert(
            pendingSystemRegister.map { String(localized: "연구·비상업 전용 러너 등록: \($0.name)") } ?? "",
            isPresented: Binding(get: { pendingSystemRegister != nil }, set: { if !$0 { pendingSystemRegister = nil } }),
            presenting: pendingSystemRegister
        ) { runner in
            Button("동의하고 등록") {
                pendingSystemRegister = nil
                model.registerDetectedSystemRunner(runner, consented: true)
            }
            Button("고급 설정에서 열기") {
                pendingSystemRegister = nil
                openDetectedInAdvanced(runner)
            }
            Button("취소", role: .cancel) { pendingSystemRegister = nil }
        } message: { runner in
            Text(String(localized: "이 Mac에서 찾은 \(runner.system_executable ?? runner.entrypoint)를 등록해요. 코드 라이선스는 \(runner.code_license)이지만 모델 가중치(\(runner.weights_license))는 연구·비상업 목적 전용이라 상업 발매곡에 쓸 수 없고, 결과 스템은 항상 연구용 스템으로 표시돼요."))
        }
    }

    private func installButtonTitle(_ runner: ManagedStemRunnerStatus) -> String {
        if runner.partial && !runner.installed {
            return runner.non_commercial_only ? String(localized: "비상업 조건 동의하고 다시 설치") : String(localized: "동의하고 다시 설치")
        }
        return runner.non_commercial_only ? String(localized: "비상업 조건 동의하고 설치") : String(localized: "동의하고 설치")
    }

    /// A runner found on this Mac, filled into the advanced editor (DeFormer still needs its checkpoint path there).
    private func openDetectedInAdvanced(_ runner: ManagedStemRunnerStatus) {
        if runner.kindIsDeFormer {
            applyPreset(.deformerPreset)
        } else {
            applyPreset(CustomStemRunner(
                name: runner.name, executable: runner.entrypoint, args: runner.default_args,
                sample_locked: runner.sample_locked, terms_url: runner.terms_url
            ))
        }
        if let sysExe = runner.system_executable, !sysExe.isEmpty { executable = sysExe }
        tab = Tab.advanced.rawValue
    }

    private var easyInstallView: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "folder.badge.gearshape")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                        .padding(.top, 1)
                    Text("공식 출처에서 격리 폴더(Application Support/AfterTake/runners)에 설치되며 언제든 제거할 수 있어요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !AppModel.allowNonCommercialRunnerInstall {
                    Text("이 빌드에서는 비상업·연구 전용 외부 러너(DeFormer, Demucs CLI) 설치가 비활성화되어 있어요.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.well)))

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

    struct RunnerCardPresentation: Equatable {
        let title: String
        let variantTag: String?
        let capabilityBadge: String
        let licenseBadge: String
        let isRestricted: Bool
        let headline: String
        let footnote: String?
    }

    static func presentation(for runner: ManagedStemRunnerStatus) -> RunnerCardPresentation {
        switch runner.id {
        case "deformer-m":
            return RunnerCardPresentation(
                title: "DeFormer-M",
                variantTag: String(localized: "12스템 · 고품질"),
                capabilityBadge: String(localized: "최대 10레인"),
                licenseBadge: String(localized: "비상업 CC-BY-NC-4.0"),
                isRestricted: true,
                headline: String(localized: "드럼·베이스·보컬·기타·건반·관악·현악 등 12개 악기로 세밀하게 분리해요."),
                footnote: String(localized: "Apple Silicon GPU(MPS) 가속 · 고연산 모델 · 리테이크·음정 편집 미지원 · 상업 발매 불가")
            )
        case "deformer-s":
            return RunnerCardPresentation(
                title: "DeFormer-S",
                variantTag: String(localized: "12스템 · 경량"),
                capabilityBadge: String(localized: "최대 10레인"),
                licenseBadge: String(localized: "비상업 CC-BY-NC-4.0"),
                isRestricted: true,
                headline: String(localized: "DeFormer의 빠른 경량 모델(46M)이에요. DeFormer-M과 가상환경을 함께 써요."),
                footnote: String(localized: "Apple Silicon GPU(MPS) 가속 · 빠른 경량 모델 · 리테이크·음정 편집 미지원 · 상업 발매 불가")
            )
        case "audio-separator":
            return RunnerCardPresentation(
                title: "audio-separator",
                variantTag: String(localized: "다중 모델 CLI"),
                capabilityBadge: "RoFormer · MDX",
                licenseBadge: String(localized: "코드 MIT"),
                isRestricted: false,
                headline: String(localized: "RoFormer·MDX 등 다양한 분리 체크포인트를 골라 실행하는 오픈소스 CLI예요."),
                footnote: String(localized: "모델별 가중치 라이선스 개별 확인 · 첫 설치 시 Xcode Command Line Tools 필요")
            )
        case "demucs-cli":
            return RunnerCardPresentation(
                title: "Demucs CLI",
                variantTag: String(localized: "4·6스템 (htdemucs)"),
                capabilityBadge: String(localized: "4 · 6스템"),
                licenseBadge: String(localized: "연구 전용 #327"),
                isRestricted: true,
                headline: String(localized: "PyTorch 기반 공식 Demucs CLI로 4스템·6스템 분리를 실행해요."),
                footnote: String(localized: "코드는 MIT이나 기본 가중치(#327, MUSDB18)는 연구·비상업 전용 · 상업 발매 불가")
            )
        case "stem-fission-small":
            return RunnerCardPresentation(
                title: "Stem Fission v1-Small",
                variantTag: String(localized: "4스템"),
                capabilityBadge: String(localized: "샘플 일치 필수"),
                licenseBadge: "MIT",
                isRestricted: false,
                headline: String(localized: "보컬·드럼·베이스·그 밖 4개로 나눠요. 합이 원곡과 샘플 단위로 맞을 때만 가져와요."),
                footnote: String(localized: "코드·가중치 MIT(Meta, PupuM2D 고지 포함) · 학습 음원 미확인 · Meta 공식 제품 아님")
            )
        case "stem-fission-large-vocals":
            return RunnerCardPresentation(
                title: "Stem Fission v1-Large",
                variantTag: String(localized: "2스템 · 보컬 전용"),
                capabilityBadge: String(localized: "샘플 일치 필수"),
                licenseBadge: "MIT",
                isRestricted: false,
                headline: String(localized: "큰 모델로 보컬만 뽑고, 원곡에서 보컬을 뺀 나머지를 반주로 만들어요. CPU에서는 오래 걸려요."),
                footnote: String(localized: "코드·가중치 MIT(Meta, PupuM2D 고지 포함) · 학습 음원 미확인 · Meta 공식 제품 아님")
            )
        default:
            let license: String = {
                if runner.code_license.uppercased().contains("NC") {
                    return String(localized: "비상업 \(runner.code_license)")
                } else if runner.isRestricted {
                    return String(localized: "연구 전용")
                }
                return runner.code_license
            }()
            return RunnerCardPresentation(
                title: runner.name,
                variantTag: nil,
                capabilityBadge: runner.stems_label,
                licenseBadge: license,
                isRestricted: runner.isRestricted,
                headline: runner.summary,
                footnote: nil
            )
        }
    }

    private func managedRunnerCard(_ runner: ManagedStemRunnerStatus) -> some View {
        let isInstalling = model.installingRunnerID == runner.id
        let otherInstalling = model.installingRunnerID != nil && !isInstalling
        let registered = Self.managedRegistration(runner, in: model.customStemRunners)
        let sizeGB = String(format: "%.1f GB", Double(runner.approx_size_mb) / 1000.0)
        let p = Self.presentation(for: runner)
        let estimate = model.stemTimeEstimate(
            for: .fromManagedRunner(id: runner.id),
            runnerArgs: registered?.args ?? runner.default_args,
            isManagedRunner: registered.map { StemTimeEstimator.isManagedRunnerExecutable($0.executable) } ?? true
        )
        return EasyGroup {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 6) {
                    Text(verbatim: p.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    if let tag = p.variantTag {
                        Text(verbatim: tag)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if !p.capabilityBadge.isEmpty {
                        ToolBadge(text: p.capabilityBadge)
                    }
                    ToolBadge(text: p.licenseBadge, tint: p.isRestricted ? Theme.caution : nil)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: p.headline)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.ink))
                        .fixedSize(horizontal: false, vertical: true)
                    if let footnote = p.footnote {
                        Text(verbatim: footnote)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 5) {
                        Image(systemName: "clock")
                            .font(.system(size: 11, weight: .medium))
                        Text(verbatim: estimate.runnerCardText)
                            .font(Theme.digits(11.5, weight: .medium))
                    }
                    .foregroundStyle(Color(Theme.sub))
                    .padding(.top, 2)
                    if let reg = registered, let warn = estimate.exceedsTimeoutWarning(timeoutSeconds: reg.timeout_seconds) {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10.5, weight: .medium))
                            Text(verbatim: warn)
                                .font(.system(size: 11.5))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(Color(Theme.caution))
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)

            EasyRowLine()

            Group {
                if isInstalling {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: model.runnerInstallDetail.isEmpty ? String(localized: "설치 중…") : model.runnerInstallDetail)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 6)
                        Button("취소") {
                            model.cancelManagedRunnerInstall()
                        }
                        .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                        .background(runnerButtonFrame("\(runner.id).cancelInstall"))
                    }
                } else if runner.partial && !runner.installed {
                    HStack(spacing: 8) {
                        Label("설치가 끝나지 않았거나 일부 파일이 손상됐어요.", systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.accentText))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("잔여 파일 정리…", role: .destructive) {
                            pendingUninstall = runner
                        }
                        .buttonStyle(RunnerCardButtonStyle(role: .destructive))
                        .disabled(otherInstalling)
                        .background(runnerButtonFrame("\(runner.id).cleanPartial"))
                        Button("복구·재설치…") {
                            pendingInstall = runner
                        }
                        .buttonStyle(RunnerCardButtonStyle(role: .primary))
                        .disabled(otherInstalling)
                        .background(runnerButtonFrame("\(runner.id).reinstall"))
                    }
                } else {
                    HStack(alignment: .center, spacing: 10) {
                        HStack(spacing: 6) {
                            statusPill(runner, installedSizeMB: runner.installed_bytes / (1024 * 1024))
                            if !runner.installed {
                                Text(verbatim: "· " + String(localized: "약 \(sizeGB)"))
                                    .font(Theme.digits(11.5))
                                    .foregroundStyle(Color(Theme.sub))
                                    .lineLimit(1)
                            }
                            if let url = URL(string: runner.source_url) {
                                Text(verbatim: "·")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Color(Theme.sub))
                                Link("공식 저장소 ↗", destination: url)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color(Theme.sub))
                                    .lineLimit(1)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 8)
                        HStack(spacing: 8) {
                            if runner.installed, let reg = registered {
                                Button("제거…", role: .destructive) {
                                    pendingUninstall = runner
                                }
                                .buttonStyle(RunnerCardButtonStyle(role: .destructive))
                                .disabled(otherInstalling)
                                .background(runnerButtonFrame("\(runner.id).remove"))
                                Button("설정 편집") {
                                    selectedID = reg.id
                                    loadRunner(reg)
                                    tab = Tab.advanced.rawValue
                                }
                                .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                                .background(runnerButtonFrame("\(runner.id).edit"))
                                Button("바로 실행") {
                                    dismiss()
                                    model.runCustomStemRunner(reg)
                                }
                                .buttonStyle(RunnerCardButtonStyle(role: .primary))
                                .disabled(model.meta == nil || busy || otherInstalling)
                                .background(runnerButtonFrame("\(runner.id).run"))
                            } else {
                                if let sysExe = runner.system_executable, !sysExe.isEmpty {
                                    Button(Self.systemRunnerButtonTitle(runner)) {
                                        switch Self.systemRunnerRoute(runner) {
                                        case .advanced: openDetectedInAdvanced(runner)
                                        case .consent: pendingSystemRegister = runner
                                        case .register: model.registerDetectedSystemRunner(runner)
                                        }
                                    }
                                    .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                                    .disabled(otherInstalling)
                                    .help(sysExe)
                                    .background(runnerButtonFrame("\(runner.id).system"))
                                }
                                if runner.installed {
                                    Button("제거…", role: .destructive) {
                                        pendingUninstall = runner
                                    }
                                    .buttonStyle(RunnerCardButtonStyle(role: .destructive))
                                    .disabled(otherInstalling)
                                    .background(runnerButtonFrame("\(runner.id).remove"))
                                }
                                Button("설치…") {
                                    pendingInstall = runner
                                }
                                .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                                .disabled(otherInstalling)
                                .background(runnerButtonFrame("\(runner.id).install"))
                            }
                        }
                    }
                }
            }
            .coordinateSpace(name: "runnerFooter.\(runner.id)")
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(Theme.well).opacity(0.45))
        }
    }

    private func runnerButtonFrame(_ key: String) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: RunnerCardButtonFramesKey.self,
                value: [key: proxy.frame(in: .named("runnerFooter.\(key.split(separator: ".").first.map(String.init) ?? "")"))]
            )
        }
    }

    /// What 이미 설치된 경로… does with a runner found on this Mac: DeFormer needs its checkpoint path (the advanced
    /// editor); a research-only one (the Demucs CLI) asks for consent first; the rest register in one click.
    enum SystemRunnerRoute: Equatable { case advanced, consent, register }

    static func systemRunnerRoute(_ runner: ManagedStemRunnerStatus) -> SystemRunnerRoute {
        if runner.kindIsDeFormer { return .advanced }
        return runner.isRestricted ? .consent : .register
    }

    static func systemRunnerButtonTitle(_ runner: ManagedStemRunnerStatus) -> String {
        switch systemRunnerRoute(runner) {
        case .advanced: return String(localized: "시스템 경로로 직접 설정…")
        case .consent: return String(localized: "이미 설치된 경로로 등록…")
        case .register: return String(localized: "이미 설치된 경로로 바로 등록")
        }
    }

    /// The registry entry a managed install owns: the engine's `registered_id`, and only while that entry still runs
    /// the managed executable.
    static func managedRegistration(_ runner: ManagedStemRunnerStatus, in runners: [CustomStemRunner]) -> CustomStemRunner? {
        guard runner.installed, let id = runner.registered_id,
              let entry = runners.first(where: { $0.id == id }) else { return nil }
        if let exe = runner.executable, !exe.isEmpty, entry.executable != exe { return nil }
        return entry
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
                            .buttonStyle(RunnerCardButtonStyle(role: .destructive))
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
                                    .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                                Button("Demucs CLI") { applyPreset(.demucsPreset) }
                                    .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                                Button("Python 스크립트") { applyPreset(.pythonScriptPreset) }
                                    .buttonStyle(RunnerCardButtonStyle(role: .secondary))
                            }
                            HStack(spacing: 6) {
                                Button("DeFormer CLI (비상업)") { applyPreset(.deformerPreset) }
                                    .buttonStyle(RunnerCardButtonStyle(role: .secondary))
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
                                .buttonStyle(RunnerCardButtonStyle(role: .secondary))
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

                    let draftArgs = Self.parsedArgs(argsText)
                    let draftRunner = CustomStemRunner(
                        id: selectedID,
                        name: name.isEmpty ? "runner" : name,
                        executable: executable.isEmpty ? "tool" : executable,
                        args: draftArgs
                    )
                    let draftEst = model.stemTimeEstimate(
                        for: .fromCustomRunner(draftRunner),
                        runnerArgs: draftArgs,
                        isManagedRunner: StemTimeEstimator.isManagedRunnerExecutable(executable)
                    )
                    fieldBlock("실행 제한 시간") {
                        Picker("", selection: $timeoutSeconds) {
                            Text("30분 (기본)").tag(1800)
                            Text("60분").tag(3600)
                            Text("120분 (최대 · 12스템 권장)").tag(7200)
                            if ![1800, 3600, 7200].contains(timeoutSeconds) {
                                Text(String(localized: "\(timeoutSeconds)초 (사용자 지정)")).tag(timeoutSeconds)
                            }
                        }
                        .labelsHidden()
                        if !executable.isEmpty, let warn = draftEst.exceedsTimeoutWarning(timeoutSeconds: timeoutSeconds) {
                            Label(warn, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(Theme.caution))
                                .fixedSize(horizontal: false, vertical: true)
                        }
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
                    Text("4. 12개 소리는 최대 10개 레인으로 들어오고(기타·건반 세부 파트는 한 레인), 샘플 동기화가 안 되어 리테이크·음정 수정에는 쓸 수 없어요. 간편 설치 러너는 Apple Silicon GPU(MPS) 가속을 자동으로 켜요.")
                }
                .font(.system(size: 12))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("DeFormer 프리셋 채우기") { applyPreset(.deformerPreset) }
                        .buttonStyle(RunnerCardButtonStyle(role: .primary))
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

struct ManagedRunnerInstallConsentSheet: View {
    let runner: ManagedStemRunnerStatus
    let confirmTitle: String
    let onConfirm: () -> Void
    let onOpenTerms: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let sizeGB = String(format: "%.1f GB", Double(runner.approx_size_mb) / 1000.0)
        let presentation = CustomStemRunnersSheet.presentation(for: runner)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: runner.isRestricted ? "exclamationmark.shield" : "arrow.down.circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(runner.isRestricted ? Theme.caution : Theme.ink))
                    .frame(width: 36, height: 36)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(runner.isRestricted ? Theme.caution.withAlphaComponent(0.12) : Theme.lane)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(runner.isRestricted ? Theme.caution.withAlphaComponent(0.3) : Theme.hairline), lineWidth: 1))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(runner.non_commercial_only ? String(localized: "비상업·연구 전용 외부 러너 설치") : String(localized: "외부 러너 설치"))
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                        ToolBadge(text: presentation.licenseBadge, tint: runner.isRestricted ? Theme.caution : nil)
                    }
                    Text(verbatim: runner.name)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            EasyGroup {
                row(symbol: "shippingbox", label: "설치 대상") {
                    HStack(spacing: 6) {
                        Text(verbatim: presentation.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        ToolBadge(text: String(localized: "약 \(sizeGB)"), monospaced: true)
                    }
                    Text("공식 출처에서 격리 환경과 모델 파일을 내려받아요.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                EasyRowLine()
                row(symbol: "folder", label: "설치 경로") {
                    Text(verbatim: "~/Library/Application Support/AfterTake/runners/")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                EasyRowLine()
                row(
                    symbol: runner.non_commercial_only ? "exclamationmark.triangle" : "checkmark.shield",
                    label: "라이선스 조건",
                    tint: runner.non_commercial_only ? Theme.caution : Theme.sub
                ) {
                    Text(String(localized: "코드: \(runner.code_license) · 가중치: \(runner.weights_license)"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color(Theme.ink))
                        .fixedSize(horizontal: false, vertical: true)
                    if runner.non_commercial_only {
                        Text("비상업·연구 전용 조건이라 상업 발매곡에는 쓸 수 없으며, 결과 스템은 항상 연구용으로 표시돼요.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.accentText))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("결과물의 이용 조건 확인 책임은 사용자에게 있습니다.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            HStack(spacing: 10) {
                if URL(string: runner.terms_url) != nil {
                    Button("약관·출처 열기") { onOpenTerms() }
                        .buttonStyle(OutlineButtonStyle(tall: true))
                }
                Spacer(minLength: 8)
                Button("취소") { onCancel() }
                    .buttonStyle(OutlineButtonStyle(tall: true))
                    .keyboardShortcut(.cancelAction)
                Button(confirmTitle) { onConfirm() }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 468)
        .background(Color(Theme.canvas))
    }

    private func row<Content: View>(
        symbol: String,
        label: LocalizedStringKey,
        tint: NSColor = Theme.sub,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(tint))
                .frame(width: 18)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.sub))
                content()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
