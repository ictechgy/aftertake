import SwiftUI

struct SaveSongSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showChecklist = false
    @State private var saveFolder: URL = Panels.defaultExportParent()
    @State private var exportFormat: String? = nil
    @State private var includeReaper = false
    @State private var draft = MasterSettings()
    @State private var allowMissingAsOriginal = false
    /// Keep card fixes made before their marker moved or changed as they are (engine `--allow-stale`).
    @State private var allowStaleAsOldSpan = false
    @State private var inlineError: String? = nil

    private enum LoudnessChoice: Hashable { case streaming, louder, original, custom }

    private var loudnessChoice: LoudnessChoice {
        if !draft.loudness { return .original }
        let n = draft.normalized()
        if abs(n.target - (-14.0)) < 0.05 && n.loudness_mode == MasterSettings().loudness_mode && abs(n.ceiling - (-1.0)) < 0.05 {
            return .streaming
        }
        if abs(n.target - (-11.0)) < 0.05 && n.loudness_mode == MasterSettings().loudness_mode && abs(n.ceiling - (-1.0)) < 0.05 {
            return .louder
        }
        return .custom
    }

    private var renderBusy: Bool {
        model.renderingMarkID != nil || !model.renderAgain.isEmpty || !model.renderWork.isEmpty
    }

    var body: some View {
        let validFixes = model.validChosenFixes
        let missingNums = model.missingChosenMarks
        let staleNums = model.staleChosenMarkNumbers
        let unchosen = model.unchosenMarks
        let missingBlocked = !missingNums.isEmpty && !allowMissingAsOriginal
        let staleBlocked = !staleNums.isEmpty && !allowStaleAsOldSpan
        let allowStale = !staleNums.isEmpty && allowStaleAsOldSpan

        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 8) {
                Text("고친 곡 저장하기")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button { showChecklist = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checklist")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("발매 전 점검표…")
                    }
                }
                .buttonStyle(OutlineButtonStyle())
                .sheet(isPresented: $showChecklist) { ReleaseChecklistSheet(model: model) }
                Button("닫기") { dismiss() }
                    .buttonStyle(OutlineButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }

            Text(validFixes.isEmpty
                 ? String(localized: "원곡에 아래 전체 다듬기와 음량을 적용해 새 파일로 저장해요. 원본 프로젝트는 바뀌지 않아요.")
                 : String(localized: "마커에서 고른 수정 \(validFixes.count)곳을 원곡과 자연스럽게 합친 뒤 새 파일로 저장해요. 원본 프로젝트는 바뀌지 않아요."))
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)

            if !missingNums.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(Theme.accentText))
                        Text("마커 \(MasterSection.list(missingNums))의 수정본 파일이 없어요. 다시 만들거나 원본으로 대체해야 저장할 수 있어요.")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Toggle("파일이 없는 곳은 원본 그대로 저장", isOn: $allowMissingAsOriginal)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.accent).opacity(0.09)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.35), lineWidth: 1))
            }

            if !staleNums.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(Theme.accentText))
                        Text("마커 \(MasterSection.list(staleNums))의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 지금 저장하면 예전 위치·설정의 소리가 들어가요. 다시 만들거나, 예전 수정본 그대로 저장한다고 골라야 저장할 수 있어요.")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 10) {
                        Button("변경된 마커 다시 만들기") {
                            inlineError = nil
                            allowStaleAsOldSpan = false
                            if model.remakeStaleChosenFixes() == 0 {
                                inlineError = String(localized: "다시 만들 마커가 없어요")
                            }
                        }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(model.masterWork != nil || renderBusy)
                        Toggle("예전 위치/설정으로 만든 수정본 그대로 저장", isOn: $allowStaleAsOldSpan)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12))
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.accent).opacity(0.09)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.35), lineWidth: 1))
            }

            if !unchosen.isEmpty {
                Text("수정본을 아직 고르지 않은 마커(\(MasterSection.list(unchosen)))는 원본 그대로 저장돼요.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(Theme.accentText))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let inlineError {
                Text(inlineError)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(Theme.accentText))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Card {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("음량 크기")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        let items: [(LoudnessChoice, String)] = {
                            var list: [(LoudnessChoice, String)] = [
                                (.streaming, String(localized: "음원 사이트 표준")),
                                (.louder, String(localized: "조금 크게")),
                                (.original, String(localized: "원곡 크기 유지")),
                            ]
                            if loudnessChoice == .custom {
                                list.append((.custom, String(localized: "직접 설정")))
                            }
                            return list
                        }()
                        Segmented(
                            items: items,
                            selection: Binding(
                                get: { loudnessChoice },
                                set: { v in
                                    switch v {
                                    case .streaming:
                                        draft.loudness = true
                                        draft.target = -14.0
                                        draft.ceiling = -1.0
                                        draft.loudness_mode = MasterSettings().loudness_mode
                                    case .louder:
                                        draft.loudness = true
                                        draft.target = -11.0
                                        draft.ceiling = -1.0
                                        draft.loudness_mode = MasterSettings().loudness_mode
                                    case .original:
                                        draft.loudness = false
                                    case .custom:
                                        break
                                    }
                                }
                            ),
                            compact: true
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                .strokeBorder(Color(Theme.edge), lineWidth: 1)
                        )
                        Text(loudnessHint)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.sub))
                    }

                    RowDivider()

                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("전체 배경 잡음 정리", isOn: $draft.denoise)
                        Toggle("날카로운 고음 부드럽게", isOn: $draft.soften)
                        Toggle("차가운 쇠맛·기계음 다듬기", isOn: $draft.polish)
                    }
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("기본 파일: 고음질 WAV (24비트)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Spacer(minLength: 6)
                        ToolBadge(text: String(localized: "항상 저장"))
                    }
                    RowDivider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text("추가 사본")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Segmented(
                            items: [
                                ("", String(localized: "없음")),
                                ("alac", String(localized: "Apple 무손실 (ALAC)")),
                                ("aac", String(localized: "공유용 (AAC-256)")),
                            ],
                            selection: Binding(
                                get: { exportFormat ?? "" },
                                set: { exportFormat = $0.isEmpty ? nil : $0 }
                            ),
                            compact: true
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                .strokeBorder(Color(Theme.edge), lineWidth: 1)
                        )
                        Text(exportFormatHint)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.sub))
                    }
                    Toggle("REAPER 프로젝트 파일(.rpp)도 함께 저장", isOn: $includeReaper)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))

                    RowDivider()

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("저장 위치: \(saveFolder.lastPathComponent)")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color(Theme.ink))
                            Text(verbatim: saveFolder.path)
                                .font(.system(size: 11))
                                .foregroundStyle(Color(Theme.sub))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        Button("폴더 바꾸기…") {
                            if let url = Panels.pickExportParent(initial: saveFolder) { saveFolder = url }
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                    Text("고른 폴더 안에 새 폴더(\(model.title)-날짜)를 만들어 오디오, 가사, 작업 기록을 함께 저장해요.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let e = model.lastExport {
                HStack(spacing: 8) {
                    Text("최근 저장된 폴더: \(e.lastPathComponent)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                    Button("Finder에서 열기") { NSWorkspace.shared.activateFileViewerSelecting([e]) }
                        .buttonStyle(OutlineButtonStyle())
                }
            }

            if renderBusy {
                Text("이펙트 수정본을 만드는 중이에요. 끝나면 저장할 수 있어요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.accentText))
            }

            HStack(spacing: 10) {
                Button("앱 안에서 먼저 들어보기") {
                    commitDraftAndRun {
                        if model.buildMaster(allowStale: allowStale) {
                            model.showTool(.master)
                            dismiss()
                        } else {
                            inlineError = model.status.isEmpty ? String(localized: "미리듣기를 시작하지 못했어요") : model.status
                        }
                    }
                }
                .buttonStyle(OutlineButtonStyle(tall: true))
                .disabled(model.masterWork != nil || renderBusy || missingBlocked || staleBlocked)
                Spacer(minLength: 8)
                Button("취소") { dismiss() }
                    .buttonStyle(OutlineButtonStyle(tall: true))
                Button("이 폴더에 저장") {
                    commitDraftAndRun {
                        if model.exportMaster(to: saveFolder, exportDAW: includeReaper ? "reaper" : nil, exportFormat: exportFormat,
                                              allowStale: allowStale) {
                            model.showTool(.master)
                            dismiss()
                        } else {
                            inlineError = model.status.isEmpty ? String(localized: "저장을 시작하지 못했어요") : model.status
                        }
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(model.masterWork != nil || renderBusy || missingBlocked || staleBlocked)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(Color(Theme.bg))
        .onAppear {
            draft = model.masterSettings
        }
    }

    private var exportFormatHint: String {
        switch exportFormat {
        case "alac": return String(localized: "WAV와 함께 Apple 무손실(.m4a) 사본을 추가로 만들어요.")
        case "aac": return String(localized: "WAV와 함께 가볍게 공유할 수 있는 AAC-256(.m4a) 사본을 추가로 만들어요.")
        default: return String(localized: "추가 사본 없이 기본 WAV(24비트)만 저장해요.")
        }
    }

    private func commitDraftAndRun(_ action: () -> Void) {
        inlineError = nil
        let previous = model.masterSettings
        if draft != previous {
            model.masterSettings = draft
            guard model.writeSettings() else {
                model.masterSettings = previous
                inlineError = String(localized: "설정을 저장하지 못했어요. 폴더 권한을 확인해 주세요.")
                return
            }
        }
        action()
    }

    private var loudnessHint: String {
        switch loudnessChoice {
        case .streaming: return String(localized: "YouTube·Spotify·Apple Music에 알맞은 크기(-14 LUFS)로 맞춰요")
        case .louder: return String(localized: "소리를 조금 더 또렷하고 크게(-11 LUFS) 키워요")
        case .original: return String(localized: "음량 크기는 건드리지 않고 원래 볼륨 그대로 저장해요")
        case .custom:
            return String(localized: "직접 설정됨: \(MasterSection.lufs(draft.target)) · 최고 \(MasterSection.tp(draft.ceiling))")
        }
    }
}
