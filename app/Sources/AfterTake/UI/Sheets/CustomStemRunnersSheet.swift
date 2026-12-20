import AppKit
import AfterTakeCore
import SwiftUI

/// Register, edit, delete, and execute user-configured external stem separation CLI runners.
///
/// Configured globally in `Paths.stemRunnersURL` (`stem_runners.json`), never inside a project
/// directory and never exposed to MCP. Executables run without a shell via argv.
struct CustomStemRunnersSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("커스텀 스템 러너")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                Text("사용자가 직접 설치한 로컬 스템 분리 CLI·스크립트를 실행해 스템을 가져와요. 셸 없이 인자 배열(argv)로 실행되며, 외부 도구·모델 라이선스 확인 책임은 사용자에게 있어요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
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
                                            .help("facebookresearch/DeFormer 12스템 외부 CLI (CC BY-NC 4.0 비상업·연구용). DeFormer 저장소 경로와 체크포인트 경로를 본인 환경에 맞게 바꿔 쓰세요")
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
                                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(Theme.line), lineWidth: 1))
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
            }
            .frame(maxHeight: 430)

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
                .disabled(model.customStemRunnersError != nil)
                Button("저장 후 실행") {
                    guard let saved = saveDraft(showNotice: false) else { return }
                    dismiss()
                    model.runCustomStemRunner(saved)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(model.meta == nil || busy || model.customStemRunnersError != nil)
            }
        }
        .padding(20)
        .frame(width: 560)
        .background(Color(Theme.canvas))
        .onAppear {
            model.reloadCustomStemRunners()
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
        let args = argsText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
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
