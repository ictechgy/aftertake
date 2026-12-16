import SwiftUI

struct SaveSongSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showChecklist = false
    @State private var saveFolder: URL = Panels.defaultExportParent()
    @State private var exportFormat: String? = nil
    @State private var includeReaper = false

    private enum LoudnessChoice: Hashable { case streaming, louder, original }

    private var loudnessChoice: LoudnessChoice {
        if !model.masterSettings.loudness { return .original }
        return model.masterSettings.target > -12.5 ? .louder : .streaming
    }

    var body: some View {
        let chosen = model.chosenFixes
        let staleNums = model.staleChosenMarkNumbers
        let unchosen = model.unchosenMarks
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("고친 곡 저장하기")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("발매 전 점검표…") { showChecklist = true }
                    .buttonStyle(TextButtonStyle())
                    .sheet(isPresented: $showChecklist) { ReleaseChecklistSheet(model: model) }
                Button("닫기") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }

            Text(chosen.isEmpty
                 ? String(localized: "원곡에 아래 전체 다듬기와 음량을 적용해 새 파일로 저장해요. 원본 프로젝트는 바뀌지 않아요.")
                 : String(localized: "마커에서 고른 수정 \(chosen.count)곳을 원곡과 자연스럽게 합친 뒤 새 파일로 저장해요. 원본 프로젝트는 바뀌지 않아요."))
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)

            if !staleNums.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.accentText))
                    Text("마커 \(MasterSection.list(staleNums))의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 해당 마커에서 ‘다시 만들기’를 누른 뒤 저장하는 것을 권장해요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.ink))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.accent).opacity(0.09)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.3), lineWidth: 1))
            }

            if !unchosen.isEmpty {
                // left out of the file: in the colour of 고를 것, not of a footnote
                Text("수정본을 아직 고르지 않은 마커(\(MasterSection.list(unchosen)))는 원본 그대로 저장돼요.")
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
                        Segmented(
                            items: [
                                (LoudnessChoice.streaming, String(localized: "음원 사이트 표준")),
                                (LoudnessChoice.louder, String(localized: "조금 크게")),
                                (LoudnessChoice.original, String(localized: "원곡 크기 유지")),
                            ],
                            selection: Binding(
                                get: { loudnessChoice },
                                set: { v in
                                    model.setMaster {
                                        switch v {
                                        case .streaming: $0.loudness = true; $0.target = -14.0
                                        case .louder: $0.loudness = true; $0.target = -11.0
                                        case .original: $0.loudness = false
                                        }
                                    }
                                }
                            ),
                            compact: true
                        )
                        Text(loudnessHint)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(Theme.sub))
                    }

                    RowDivider()

                    HStack(spacing: 16) {
                        Toggle("전체 배경 잡음 줄이기", isOn: Binding(get: { model.masterSettings.denoise }, set: { v in model.setMaster { $0.denoise = v } }))
                        Toggle("날 선 고음·기계음 다듬기", isOn: Binding(get: { model.masterSettings.polish }, set: { v in model.setMaster { $0.polish = v } }))
                    }
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text("파일 형식")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                    Segmented(
                        items: [
                            ("", String(localized: "고음질 WAV (24비트)")),
                            ("alac", String(localized: "Apple 무손실 (ALAC)")),
                            ("aac", String(localized: "공유용 (AAC-256)")),
                        ],
                        selection: Binding(
                            get: { exportFormat ?? "" },
                            set: { exportFormat = $0.isEmpty ? nil : $0 }
                        ),
                        compact: true
                    )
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
                                .font(.system(size: 10.5))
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
                        .font(.system(size: 11))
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
                        .buttonStyle(TextButtonStyle(size: 11.5))
                }
            }

            HStack {
                Button("앱 안에서 먼저 들어보기") {
                    model.buildMaster()
                    dismiss()
                }
                .buttonStyle(OutlineButtonStyle())
                .disabled(model.masterWork != nil)
                Spacer()
                Button("취소") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                Button("이 폴더에 저장") {
                    model.exportMaster(to: saveFolder, exportDAW: includeReaper ? "reaper" : nil, exportFormat: exportFormat)
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(model.masterWork != nil)
            }
        }
        .padding(20)
        .frame(width: 500)
        .background(Color(Theme.bg))
    }

    private var loudnessHint: String {
        switch loudnessChoice {
        case .streaming: return String(localized: "YouTube·Spotify·Apple Music에 알맞은 크기(-14 LUFS)로 맞춰요")
        case .louder: return String(localized: "소리를 조금 더 또렷하고 크게(-11 LUFS) 키워요")
        case .original: return String(localized: "음량 크기는 건드리지 않고 원래 볼륨 그대로 저장해요")
        }
    }
}
