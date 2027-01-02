import SwiftUI

struct TermsAndNoticesSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    enum Tab: Hashable { case terms, notices, python, license }
    @State private var tab: Tab = .terms

    /// The bundled engine's package list (made by scripts/bundle-mac-engine.py), in the DMG's app only.
    static let pythonNoticesFile = "engine/THIRD_PARTY_PYTHON.md"

    /// "v0.1.0 (build 2)" from the app's Info.plist; a `swift run` binary has none.
    static func versionLine(_ info: [String: Any]?) -> String {
        guard let version = info?["CFBundleShortVersionString"] as? String, !version.isEmpty else {
            return String(localized: "개발 빌드")
        }
        let build = (info?["CFBundleVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return build.map { "v\(version) (build \($0))" } ?? "v\(version)"
    }

    private var pythonNoticesText: String? { Paths.loadNoticeText(Self.pythonNoticesFile) }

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
                Text(verbatim: "AfterTake \(Self.versionLine(Bundle.main.infoDictionary))")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color(Theme.sub))
                    .textSelection(.enabled)
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(OutlineButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }

            Segmented(
                items: [
                    (Tab.terms, String(localized: "이용 안내 · 면책")),
                    (Tab.notices, String(localized: "오픈소스 · 서드파티 고지")),
                ] + (pythonNoticesText == nil ? [] : [(Tab.python, String(localized: "내장 엔진 패키지 목록"))]) + [
                    (Tab.license, String(localized: "AfterTake 라이선스")),
                ],
                selection: $tab,
                compact: true
            )

            Group {
                switch tab {
                case .terms: termsView
                case .notices: rawTextView(noticesText, fileName: "THIRD_PARTY_NOTICES.md")
                case .python:
                    rawTextView(pythonNoticesText ?? String(localized: "이 앱에는 내장 엔진이 없어요 (개발 빌드)."),
                                fileName: Self.pythonNoticesFile)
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
                        Text("AfterTake 자체(앱과 오디오 엔진의 코드)는 MIT 라이선스 오픈소스입니다. 다만 DMG로 받은 앱에는 실행에 필요한 오픈소스 런타임(Python 3.12, Python 패키지, LGPL FFmpeg, 업데이트 확인용 Sparkle 2 등)이 각자의 라이선스로 함께 들어 있습니다. 목록과 라이선스 원문은 ‘오픈소스 · 서드파티 고지’와 ‘내장 엔진 패키지 목록’ 탭에 있습니다. 법령이 허용하는 범위 내에서 어떠한 명시적·묵시적 보증 없이 현 상태 그대로(AS IS) 제공됩니다.")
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
                        Text("AfterTake 설치 파일에 기본으로 들어 있는 AI 모델은 swift-f0 음높이 모델(약 135 KB, MIT) 하나뿐입니다. 그보다 큰 모델은 로컬 AI 기능을 처음 실행할 때 제3자 저장소(Hugging Face 등)에서 SHA-256 검증을 거쳐 사용자 캐시 폴더(~/Library/Caches/AfterTake/models/)로 직접 내려받습니다.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)

                        RowDivider()

                        VStack(alignment: .leading, spacing: 4) {
                            Text("• Kim MelBand RoFormer (보컬 분리 · 약 435 MB MLX / 464 MB ONNX): 가중치는 2026-04-22 MIT 재라이선스(#18)이나, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔습니다(#3). 최초 실행 전 동의가 필요합니다.")
                            Text("• SubRoformer 48k (4스템 고품질 · 약 207 MB MLX / ONNX): 코드·가중치 MIT(arXiv:2611.08130)이나 MUSDB18-HQ 100곡과 내부 500곡 학습 데이터 조건 안내 동의가 필요합니다.")
                            Text("• SCNet Base / SCNet-large (4스템 · 약 13 MB / 45 MB): 가중치는 MIT(#35)이나 MUSDB18-HQ(교육·비상업 데이터셋)로 학습되었습니다.")
                            Text("• HTDemucs / HTDemucs-6s (macOS 4·6스템 · 약 160 MB / 105 MB): 코드는 MIT이나 가중치는 연구·과학 목적 전용(#327, sigsep#87)이고, 6스템 모델은 Meta 내부 CC-BY-NC 데이터로도 학습됐습니다. 연구·시험용으로만 쓰고, 상업 음원에는 외부 무손실 WAV 스템을 쓰세요.")
                            Text("• DeFormer (12스템, 외부 러너): 코드·가중치가 CC-BY-NC-4.0(비상업·연구용)이라 설치 파일에 포함되지 않습니다. 무료 오픈소스 버전에서 비상업 조건에 직접 동의한 경우에만 공식 출처에서 사용자 격리 폴더(~/Library/Application Support/AfterTake/runners/)로 설치할 수 있으며, 결과 스템은 항상 비상업 조건으로 표시됩니다. 12개 소리는 최대 10개 레인으로 들어오고 원곡과 샘플 단위로 합이 맞지 않아 리테이크·음정 수정에는 쓸 수 없으며, Apple Silicon에서는 MPS GPU 가속으로 실행되지만 12트랙 고연산 모델이라 시간이 걸립니다.")
                            Text("• 선택형 외부 러너 (audio-separator MIT · Demucs CLI 코드 MIT, htdemucs 가중치 연구·비상업 전용): 설치 파일에 포함되지 않으며, 동의 시 고정된 버전으로 격리 폴더에 별도 설치됩니다. Demucs CLI로 만든 스템은 항상 비상업·연구용으로 표시되고, audio-separator가 받는 개별 체크포인트 라이선스는 모델별로 직접 확인해야 합니다.")
                            Text("• Meta Stem Fission v1-Small · v1-Large (4스템 · 보컬 2스템, 외부 러너): 코드·가중치는 MIT이고 함께 쓰인 PupuM2D도 MIT입니다. 설치 파일에는 포함되지 않으며, 동의 시 공식 출처에서 고정된 버전을 SHA-256으로 확인해 두 라이선스 고지와 함께 격리 폴더에 설치합니다. 학습에 쓴 음원은 공개되지 않아 결과 스템은 ‘상업 사용 미확인’으로 표시됩니다. Meta의 공식 제품이 아니며 Meta가 제휴·보증하지 않습니다.")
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
                            Link("DeFormer", destination: URL(string: "https://github.com/facebookresearch/DeFormer")!)
                        }
                        .font(.system(size: 11.5))
                        HStack(spacing: 12) {
                            Link("Stem Fission 카드", destination: URL(string: "https://huggingface.co/facebook/stem-fission")!)
                            Link("Stem Fission GitHub", destination: URL(string: "https://github.com/facebookresearch/stem-fission")!)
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
                        Text("원곡·스템·가사·MIDI의 저작권, 외부 AI 서비스 약관, 다운로드한 모델 가중치의 이용 조건 준수 및 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 음원 발매용으로는 DAW나 상용 스템 도구에서 만든 무손실 WAV 스템(‘스템 가져오기…’) 사용을 권장합니다.")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("5. 업데이트 확인 (Sparkle 2)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("DMG로 받은 정식 앱은 Sparkle 2(MIT)로 하루에 한 번 GitHub 릴리스의 업데이트 목록(appcast)을 확인합니다. 이때 기기 정보(시스템 프로필)는 보내지 않으며, 설정 → 업데이트에서 자동 확인을 끌 수 있습니다. 새 버전은 설치 전에 먼저 묻고, EdDSA 서명과 같은 개발자의 코드 서명이 맞을 때만 설치됩니다. 소스에서 빌드한 앱은 업데이트를 확인하지 않고 릴리스 페이지만 엽니다.")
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
