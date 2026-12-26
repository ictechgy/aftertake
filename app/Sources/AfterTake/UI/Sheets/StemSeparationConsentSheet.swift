import SwiftUI

struct StemConsentLink: Equatable, Identifiable {
    let id: String
    let title: String
    let url: URL
}

struct StemConsentSpec: Equatable {
    let symbol: String
    let title: String
    let licenseBadge: String
    let isResearchOnly: Bool
    let partsLine: String
    let modelName: String
    let sizeLabel: String
    let datasetSummary: String
    let commercialSummary: String
    let detailNoticeText: String
    let links: [StemConsentLink]
    let confirmButtonTitle: String
    let engineMode: String

    private static let kimCardLink = StemConsentLink(
        id: "kim-card",
        title: String(localized: "Kim 모델 카드"),
        url: URL(string: "https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx")!
    )
    private static let kimIssueLink = StemConsentLink(
        id: "kim-issue",
        title: String(localized: "Kim #3 공지"),
        url: URL(string: "https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3")!
    )
    private static let subRoformerCardLink = StemConsentLink(
        id: "subroformer-card",
        title: String(localized: "SubRoformer 카드"),
        url: URL(string: "https://huggingface.co/archimickey/SubRoformer")!
    )
    private static let subRoformerLicenseLink = StemConsentLink(
        id: "subroformer-license",
        title: String(localized: "SubRoformer 라이선스 고지"),
        url: URL(string: "https://github.com/ArchiMickey/SubRoformer/blob/main/docs/checkpoints.md")!
    )
    private static let scnetCardLink = StemConsentLink(
        id: "scnet-card",
        title: String(localized: "SCNet Base 카드"),
        url: URL(string: "https://huggingface.co/audiojs/scnet")!
    )
    private static let scnetIssueLink = StemConsentLink(
        id: "scnet-issue",
        title: String(localized: "SCNet #35"),
        url: URL(string: "https://github.com/starrytong/SCNet/issues/35")!
    )
    private static let demucsIssueLink = StemConsentLink(
        id: "demucs-issue",
        title: String(localized: "Demucs #327"),
        url: URL(string: "https://github.com/facebookresearch/demucs/issues/327")!
    )

    static var vocalsDetailNotice: String {
        String(localized: "Kim MelBand RoFormer 가중치는 MIT지만 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔어요. 모델 가중치는 제3자 저장소(Hugging Face)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 기존 스템은 보관해 두며, 상업 발매용으로는 DAW 등 무손실 외부 WAV 스템 가져오기도 쓸 수 있어요.")
    }

    static func fourStemDetailNotice(for fourStemModel: String) -> String {
        switch fourStemModel {
        case "subroformer":
            return String(localized: "SubRoformer(arXiv:2611.08130 · 48 kHz 네이티브)는 MIT 가중치이지만, MUSDB18-HQ 100곡과 내부 500곡이 학습 데이터에 포함되어 있어요. 제3자 저장소(Hugging Face, 약 207 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.")
        case "scnet":
            return String(localized: "SCNet Base ONNX는 MIT 가중치(starrytong/SCNet#35)이지만 MUSDB18-HQ(교육·비상업 데이터셋)로만 학습되었어요. 제3자 저장소(Hugging Face, 약 13 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.")
        case "hybrid":
            return String(localized: "Kim + SCNet-large 하이브리드는 MIT 가중치이지만 학습 데이터에 연구용·비상업용 음원(MUSDB18·MoisesDB·MUSDB18-HQ)이 포함되어 있어요. 제3자 저장소(Hugging Face, 약 480 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.")
        default:
            return String(localized: "HTDemucs(보컬·드럼·베이스·그 밖)는 코드만 MIT이고 가중치는 연구·과학 목적 전용(#327, MUSDB18)이에요. 제3자 저장소(Hugging Face, 약 160 MB)에서 사용자 선택으로 내려받으며, 상업 음원 발매용으로는 권장하지 않습니다.")
        }
    }

    static var sixStemDetailNotice: String {
        String(localized: "보컬·드럼·베이스·기타·건반·그 밖, 6개로 나눠요. HTDemucs-6s 가중치는 연구·과학 목적 전용(facebookresearch/demucs#327)이고, 기타·건반은 Meta 내부 CC-BY-NC(비상업) 데이터로도 학습됐어요. 연구·시험용으로만 쓰고, 상업 발매곡에는 DAW나 상용 도구에서 만든 외부 무손실 WAV 스템을 가져와 쓰세요. Apple Silicon Mac(MLX)에서만 돌아가며, 처음에 제3자 저장소(Hugging Face, 약 105 MB)에서 내려받아요.")
    }

    static func spec(for action: AppModel.PendingStemAction, fourStemModel: String) -> StemConsentSpec? {
        switch action {
        case .restoreBackup:
            return nil
        case .localVocals:
            return StemConsentSpec(
                symbol: "mic",
                title: String(localized: "로컬 보컬 분리"),
                licenseBadge: String(localized: "MIT · 데이터셋 안내"),
                isResearchOnly: false,
                partsLine: String(localized: "목소리와 반주 2개로 빠르게 나눠요"),
                modelName: "Kim MelBand RoFormer",
                sizeLabel: "~435 MB",
                datasetSummary: String(localized: "MUSDB18·MoisesDB(비상업·연구용) 포함 약 1,400곡 학습"),
                commercialSummary: String(localized: "결과물 이용 조건은 직접 확인해야 해요. 필요 시 외부 무손실 WAV를 가져오세요."),
                detailNoticeText: vocalsDetailNotice,
                links: [kimCardLink, kimIssueLink],
                confirmButtonTitle: String(localized: "동의하고 나누기"),
                engineMode: "vocals"
            )
        case .localFourStems:
            let detail = fourStemDetailNotice(for: fourStemModel)
            switch fourStemModel {
            case "subroformer":
                return StemConsentSpec(
                    symbol: "square.stack.3d.up",
                    title: String(localized: "로컬 4스템 분리"),
                    licenseBadge: String(localized: "MIT · 데이터셋 안내"),
                    isResearchOnly: false,
                    partsLine: String(localized: "보컬 · 드럼 · 베이스 · 그 밖"),
                    modelName: "SubRoformer 48k",
                    sizeLabel: "~207 MB",
                    datasetSummary: String(localized: "MUSDB18-HQ 100곡과 내부 500곡 포함 학습"),
                    commercialSummary: String(localized: "결과물 이용 조건은 직접 확인해야 해요. 필요 시 외부 무손실 WAV를 가져오세요."),
                    detailNoticeText: detail,
                    links: [subRoformerCardLink, subRoformerLicenseLink],
                    confirmButtonTitle: String(localized: "동의하고 나누기"),
                    engineMode: "4stems"
                )
            case "scnet":
                return StemConsentSpec(
                    symbol: "square.stack.3d.up",
                    title: String(localized: "로컬 4스템 분리"),
                    licenseBadge: String(localized: "MIT · 데이터셋 안내"),
                    isResearchOnly: false,
                    partsLine: String(localized: "보컬 · 드럼 · 베이스 · 그 밖"),
                    modelName: "SCNet Base",
                    sizeLabel: "~13 MB",
                    datasetSummary: String(localized: "MUSDB18-HQ(교육·비상업 데이터셋)로만 학습"),
                    commercialSummary: String(localized: "결과물 이용 조건은 직접 확인해야 해요. 필요 시 외부 무손실 WAV를 가져오세요."),
                    detailNoticeText: detail,
                    links: [scnetCardLink, scnetIssueLink],
                    confirmButtonTitle: String(localized: "동의하고 나누기"),
                    engineMode: "4stems"
                )
            case "hybrid":
                return StemConsentSpec(
                    symbol: "square.stack.3d.up",
                    title: String(localized: "로컬 4스템 분리"),
                    licenseBadge: String(localized: "MIT · 데이터셋 안내"),
                    isResearchOnly: false,
                    partsLine: String(localized: "보컬 · 드럼 · 베이스 · 그 밖"),
                    modelName: "Kim + SCNet-large",
                    sizeLabel: "~480 MB",
                    datasetSummary: String(localized: "MUSDB18·MoisesDB·MUSDB18-HQ(연구·비상업) 포함 학습"),
                    commercialSummary: String(localized: "결과물 이용 조건은 직접 확인해야 해요. 필요 시 외부 무손실 WAV를 가져오세요."),
                    detailNoticeText: detail,
                    links: [kimCardLink, kimIssueLink, scnetIssueLink],
                    confirmButtonTitle: String(localized: "동의하고 나누기"),
                    engineMode: "4stems"
                )
            default:
                return StemConsentSpec(
                    symbol: "square.stack.3d.up",
                    title: String(localized: "로컬 4스템 분리"),
                    licenseBadge: String(localized: "연구·시험용"),
                    isResearchOnly: true,
                    partsLine: String(localized: "보컬 · 드럼 · 베이스 · 그 밖"),
                    modelName: "HTDemucs",
                    sizeLabel: "~160 MB",
                    datasetSummary: String(localized: "가중치는 연구·과학 목적 전용(#327, MUSDB18)"),
                    commercialSummary: String(localized: "상업 발매곡에는 권장하지 않아요. 외부 무손실 WAV 스템을 권장해요."),
                    detailNoticeText: detail,
                    links: [demucsIssueLink],
                    confirmButtonTitle: String(localized: "연구용으로 동의하고 나누기"),
                    engineMode: "4stems"
                )
            }
        case .localSixStems:
            return StemConsentSpec(
                symbol: "square.stack.3d.up.fill",
                title: String(localized: "로컬 6스템 분리"),
                licenseBadge: String(localized: "연구·시험용"),
                isResearchOnly: true,
                partsLine: String(localized: "보컬 · 드럼 · 베이스 · 기타 · 건반 · 그 밖"),
                modelName: "HTDemucs-6s (MLX)",
                sizeLabel: "~105 MB",
                datasetSummary: String(localized: "연구·과학 목적 전용(#327), 기타·건반은 Meta CC-BY-NC 포함"),
                commercialSummary: String(localized: "상업 발매곡에는 권장하지 않아요. 외부 무손실 WAV 스템을 권장해요."),
                detailNoticeText: sixStemDetailNotice,
                links: [demucsIssueLink],
                confirmButtonTitle: String(localized: "연구용으로 동의하고 나누기"),
                engineMode: "6stems"
            )
        }
    }
}

/// Structured consent sheet replacing narrow centered alert walls of text before downloading/running local stem models.
struct StemSeparationConsentSheet: View {
    @ObservedObject var model: AppModel
    let action: AppModel.PendingStemAction
    let onConfirm: () -> Void
    let onOpenNotices: () -> Void
    let onCancel: () -> Void
    @State private var showDetail = false

    var body: some View {
        if let spec = StemConsentSpec.spec(for: action, fourStemModel: model.stemFourModel) {
            let estimate = StemEstimateTarget.fromPendingAction(action, fourStemModel: model.stemFourModel)
                .map { model.stemTimeEstimate(for: $0) }
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: spec.symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(spec.isResearchOnly ? Theme.caution : Theme.ink))
                        .frame(width: 36, height: 36)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(spec.isResearchOnly ? Theme.caution.withAlphaComponent(0.12) : Theme.lane)))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color(spec.isResearchOnly ? Theme.caution.withAlphaComponent(0.3) : Theme.hairline), lineWidth: 1))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(verbatim: spec.title)
                                .font(.system(size: 16.5, weight: .bold))
                                .foregroundStyle(Color(Theme.ink))
                                .lineLimit(1)
                            ToolBadge(text: spec.licenseBadge, tint: spec.isResearchOnly ? Theme.caution : nil)
                        }
                        Text(verbatim: spec.partsLine)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }

                EasyGroup {
                    summaryRow(symbol: "cpu", label: "사용 모델") {
                        HStack(spacing: 6) {
                            Text(verbatim: spec.modelName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color(Theme.ink))
                            ToolBadge(text: spec.sizeLabel, monospaced: true)
                        }
                        if estimate?.weightsCached == true {
                            Text("이 Mac 캐시 폴더에 이미 준비되어 있어요")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("최초 1회 Hugging Face에서 캐시 폴더로 내려받아요")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let estimate {
                        EasyRowLine()
                        summaryRow(symbol: "clock", label: "예상 시간") {
                            HStack(spacing: 6) {
                                Text(verbatim: estimate.consentPrimaryText)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Color(Theme.ink))
                                ToolBadge(text: model.stemQuality == "precise" ? String(localized: "정밀하게") : String(localized: "빠르게"))
                            }
                            Text(estimate.weightsCached
                                 ? String(localized: "모델이 이미 이 Mac에 캐시되어 바로 시작해요")
                                 : String(localized: "최초 1회 모델 다운로드(\(spec.sizeLabel)) 시간은 네트워크에 따라 추가돼요"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    EasyRowLine()
                    summaryRow(
                        symbol: spec.isResearchOnly ? "exclamationmark.triangle" : "checkmark.shield",
                        label: "학습 데이터",
                        symbolTint: spec.isResearchOnly ? Theme.caution : Theme.sub
                    ) {
                        Text(verbatim: spec.datasetSummary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(Theme.ink))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    EasyRowLine()
                    summaryRow(symbol: "music.quarternote.3", label: "상업 발매") {
                        Text(verbatim: spec.commercialSummary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(Theme.ink))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !(model.stems?.present.isEmpty ?? true) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "arrow.uturn.backward.circle")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color(Theme.sub))
                            .padding(.top, 1)
                        Text(String(localized: "현재 스템(\(stemsProvenance(model.stems?.source)))은 자동 보관되며 ‘이전 스템 되돌리기’로 복구할 수 있어요."))
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.well)))
                }

                ToolDisclosure(title: "모델 출처 · 데이터셋 상세 고지", isOpen: $showDetail) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: spec.detailNoticeText)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                        if !spec.links.isEmpty {
                            HStack(spacing: 12) {
                                ForEach(spec.links) { link in
                                    Link(link.title, destination: link.url)
                                        .font(.system(size: 11.5, weight: .medium))
                                }
                            }
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 10) {
                    Button("이용 안내 · 모델 고지 보기…") { onOpenNotices() }
                        .buttonStyle(TextButtonStyle(size: 12.5))
                        .lineLimit(1)
                        .fixedSize()
                    Spacer(minLength: 8)
                    Button("취소") { onCancel() }
                        .buttonStyle(OutlineButtonStyle(tall: true))
                        .keyboardShortcut(.cancelAction)
                    Button(spec.confirmButtonTitle) { onConfirm() }
                        .buttonStyle(PrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(22)
            .frame(width: 472)
            .background(Color(Theme.canvas))
        }
    }

    private func summaryRow<Content: View>(
        symbol: String,
        label: LocalizedStringKey,
        symbolTint: NSColor = Theme.sub,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(symbolTint))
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
