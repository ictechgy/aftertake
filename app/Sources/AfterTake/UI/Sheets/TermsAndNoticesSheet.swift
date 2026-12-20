import SwiftUI

struct TermsAndNoticesSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    enum Tab: Hashable { case terms, notices, license }
    @State private var tab: Tab = .terms

    private var noticesText: String {
        Paths.loadNoticeText("THIRD_PARTY_NOTICES.md")
            ?? String(localized: "THIRD_PARTY_NOTICES.md 파일을 찾지 못했어요. 배포 패키지의 안내 문서를 확인해 주세요.")
    }

    private var licenseText: String {
        Paths.loadNoticeText("LICENSE")
            ?? String(localized: "LICENSE 파일을 찾지 못했어요. AfterTake는 MIT 라이선스로 배포됩니다.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("이용 안내 · 라이선스 및 모델 고지")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(TextButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }

            Segmented(
                items: [
                    (Tab.terms, String(localized: "이용 안내 · 면책")),
                    (Tab.notices, String(localized: "오픈소스 · 서드파티 고지")),
                    (Tab.license, String(localized: "AfterTake 라이선스")),
                ],
                selection: $tab,
                compact: true
            )

            Group {
                switch tab {
                case .terms: termsView
                case .notices: rawTextView(noticesText, fileName: "THIRD_PARTY_NOTICES.md")
                case .license: rawTextView(licenseText, fileName: "LICENSE")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(20)
        .frame(width: 680, height: 560)
        .background(Color(Theme.bg))
    }

    private var termsView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. 소프트웨어 라이선스 및 무보증(AS IS)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("AfterTake 앱과 오디오 엔진은 MIT 라이선스 오픈소스로 제공되며, 법령이 허용하는 범위 내에서 어떠한 명시적·묵시적 보증 없이 현 상태 그대로(AS IS) 제공됩니다.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("2. AI 모델 온디맨드 다운로드 고지")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("AfterTake 설치 파일 안에는 AI 모델 가중치가 들어 있지 않습니다. 로컬 AI 기능을 처음 실행할 때 제3자 저장소(Hugging Face 등)에서 SHA-256 검증을 거쳐 사용자 캐시 폴더(~/Library/Caches/AfterTake/models/)로 직접 내려받습니다.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)

                        RowDivider()

                        VStack(alignment: .leading, spacing: 4) {
                            Text("• Kim MelBand RoFormer (보컬 분리 · 약 435 MB MLX / 464 MB ONNX): 가중치는 2026-04-22 MIT 재라이선스(#18)이나, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔습니다(#3). 최초 실행 전 동의가 필요합니다.")
                            Text("• SubRoformer 48k (4스템 고품질 · 약 207 MB MLX / ONNX): 코드·가중치 MIT(arXiv:2611.08130)이나 MUSDB18-HQ 100곡과 내부 500곡 학습 데이터 조건 안내 동의가 필요합니다.")
                            Text("• SCNet Base / SCNet-large (4스템 · 약 13 MB / 45 MB): 가중치는 MIT(#35)이나 MUSDB18-HQ(교육·비상업 데이터셋)로 학습되었습니다.")
                            Text("• HTDemucs / HTDemucs-6s (macOS 4·6스템 · 약 160 MB / 105 MB): 코드는 MIT이나 가중치는 연구·과학 목적 전용(#327, sigsep#87)입니다. 상업 음원 제작에는 권장하지 않습니다.")
                            Text("• DeFormer (12스템): 가중치가 CC-BY-NC-4.0(비상업)이라 AfterTake는 내려받거나 번들하지 않습니다. 사용자가 직접 설치한 외부 러너(사용자 지정 러너 프리셋)로만 실행되며, 그 결과는 비상업 조건이 붙은 스템으로 표시됩니다.")
                            Text("• 기타 온디맨드 모델: RMVPE(MIT · 약 177 MB), Basic Pitch(Apache-2.0 · 약 0.23 MB), Beat This!(MIT · 약 182 MB), LAION CLAP(Apache-2.0 · 약 590 MB) — 해당 분석/검색 기능 실행 시 자동 다운로드됩니다.")
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 12) {
                            Link("Kim 모델 카드", destination: URL(string: "https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx")!)
                            Link("Kim #3 공지", destination: URL(string: "https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3")!)
                            Link("SubRoformer 카드", destination: URL(string: "https://huggingface.co/archimickey/SubRoformer")!)
                            Link("SCNet Base 카드", destination: URL(string: "https://huggingface.co/audiojs/scnet")!)
                            Link("SCNet #35", destination: URL(string: "https://github.com/starrytong/SCNet/issues/35")!)
                            Link("Demucs #327", destination: URL(string: "https://github.com/facebookresearch/demucs/issues/327")!)
                        }
                        .font(.system(size: 11.5))
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("3. Suno와의 관계 및 상표")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("AfterTake는 독립 프로젝트로, Suno가 만들거나 제휴·보증한 제품이 아닙니다. Suno는 해당 권리자의 상표이며, 이름은 호환 대상을 설명하기 위해서만 씁니다. AfterTake는 사용자의 AI 도구와 사용자 본인의 Suno 계정으로 공식 Suno MCP/API만 사용하고, Suno 요청에 드는 크레딧과 이용 조건은 Suno가 정합니다.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("4. 사용자 책임 및 상업 발매 안내")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("원곡·스템·가사·MIDI의 저작권, 외부 AI 서비스 약관, 다운로드한 모델 가중치의 이용 조건 준수 및 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 음원 발매용으로는 DAW나 상용 스템 도구에서 만든 무손실 WAV 스템(‘외부 무손실 WAV 가져오기…’) 사용을 권장합니다.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.bottom, 4)
        }
    }

    private func rawTextView(_ bodyText: String, fileName: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let url = Paths.noticeFileURL(fileName) {
                HStack {
                    Text(verbatim: url.lastPathComponent)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                    Spacer()
                    Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(OutlineButtonStyle())
                }
            }
            Card {
                ScrollView {
                    Text(verbatim: bodyText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color(Theme.ink))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
        }
    }
}
