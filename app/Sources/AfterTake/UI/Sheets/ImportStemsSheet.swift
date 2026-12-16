import SwiftUI

struct ImportStemsSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var selectedURLs: [URL] = []
    @State private var sampleLocked = false
    @State private var tool = ""
    @State private var termsURL = ""
    @State private var commercialCleared = false

    private let quickTools = ["Logic Pro", "Moises", "LALAL.AI"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("외부 스템 가져오기")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }

            Text("DAW나 상용 스템 분리 도구에서 내보낸 스템 파일·폴더 또는 Suno ZIP을 지금 곡에 가져와요. 함께 있는 MIDI 파일(.mid)도 자동으로 가져와요.")
                .font(.system(size: 12))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(selectedURLs.isEmpty
                                 ? String(localized: "선택한 파일·폴더가 없어요")
                                 : String(localized: "선택한 항목 \(selectedURLs.count)개"))
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color(Theme.ink))
                            if !selectedURLs.isEmpty {
                                Text(verbatim: selectedURLs.prefix(4).map(\.lastPathComponent).joined(separator: ", ")
                                     + (selectedURLs.count > 4 ? " …" : ""))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(Theme.sub))
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("파일·폴더 고르기…") {
                            if let urls = Panels.pickStemsURLs() { selectedURLs = urls }
                        }
                        .buttonStyle(OutlineButtonStyle())
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("무손실 샘플 동기화 WAV로 검증", isOn: $sampleLocked)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12.5, weight: .medium))
                    Text("무손실 WAV 스템이 원곡과 샘플 단위로 합산되면 로컬 ML 가중치 없이도 음정/박자 수정과 직접 다시 부르기를 바로 쓸 수 있어요.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)

                    RowDivider()

                    VStack(alignment: .leading, spacing: 4) {
                        Text("분리 도구 / DAW (선택)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                        TextField("예: Logic Pro, Moises, LALAL.AI", text: $tool)
                            .textFieldStyle(.roundedBorder)
                        HStack(spacing: 6) {
                            ForEach(quickTools, id: \.self) { name in
                                Button(name) { tool = name }
                                    .buttonStyle(OutlineButtonStyle())
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("이용 약관 URL (선택)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                        TextField("https://...", text: $termsURL)
                            .textFieldStyle(.roundedBorder)
                    }

                    Toggle("상업 사용 조건이 확인된 외부 스템으로 표시", isOn: $commercialCleared)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                    Text("상업 발매 시 권리 확인 기록을 stems.json과 발매 전 점검표에 함께 남깁니다.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button("취소") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                Button("가져오기") {
                    model.importSong(
                        selectedURLs,
                        mode: .stems,
                        stemOptions: AppModel.StemImportOptions(
                            sampleLocked: sampleLocked,
                            tool: tool,
                            termsURL: termsURL,
                            commercialCleared: commercialCleared
                        )
                    )
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(selectedURLs.isEmpty || !model.canImportMIDI)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(Color(Theme.bg))
        .onAppear { sampleLocked = model.importStemsPresetSampleLocked }
    }
}
