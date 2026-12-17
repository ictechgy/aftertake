import SwiftUI

private struct SendSongToBeatView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var original = false
    @State private var midi = false

    var body: some View {
        let count = model.stems?.present.count ?? 0
        VStack(alignment: .leading, spacing: 16) {
            Text("비트로 전부 보내기").font(.headline)
            Text("스템 \(count)개를 새 비트의 첫 마디에 맞춰요. 박자 분석이 있으면 그 빠르기를 써요.")
                .foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                Toggle(count == 0 ? String(localized: "원본 오디오") : String(localized: "원본 오디오도 넣기 (처음에는 음소거)"),
                       isOn: $original)
                Toggle("MIDI도 편집할 수 있게 넣기", isOn: $midi)
            }
            .toggleStyle(.checkbox)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).studioCard()
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.buttonStyle(TextButtonStyle())
                Button("비트로 보내기") {
                    model.sendSongToBeat(original: original, midi: midi)
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canImportMIDI || model.analyzingBeats || count == 0 && !original)
            }
        }
        .padding(22).frame(width: 420)
        .background(Color(Theme.canvas))
        .onAppear { original = count == 0 }
    }
}

/// Where the stems came from, as the stems section names them: a local split, verified external stems,
/// a song made from a beat, or Suno's.
func stemsProvenance(_ source: StemsFile.Source?) -> String {
    guard let source else { return String(localized: "Suno 스템") }
    let tier = source.licenseTier
    if source.provider == "aftertake-beat" {
        return tier.requiresReview ? String(localized: "비트에서 만든 스템 (연구용 가중치)") : String(localized: "비트에서 만든 스템")
    }
    if source.isExternalSplit && source.clip_id == nil {
        if source.sample_locked == true {
            if tier == .cleared {
                return source.tool ?? String(localized: "외부 스템 (확인됨)")
            }
            return String(localized: "외부 스템 (샘플 동기화)")
        }
        return source.tool ?? String(localized: "외부 스템")
    }
    guard source.isLocalSplit || source.sample_locked == true else { return String(localized: "Suno 스템") }
    switch tier {
    case .authorRestricted: return String(localized: "로컬 분리 (연구용 가중치)")
    case .datasetNotice: return String(localized: "로컬 분리 (데이터셋 안내 · MIT)")
    case .cleared: return String(localized: "로컬 분리 (MIT)")
    case .unverified: return String(localized: "로컬 분리")
    }
}

fileprivate func stemsProvenanceDetail(_ source: StemsFile.Source?) -> String {
    guard let source else { return "" }
    if source.isExternalSplit && source.clip_id == nil {
        var parts: [String] = []
        if let tool = source.tool, !tool.isEmpty {
            parts.append(String(localized: "도구: \(tool)"))
        }
        if let runnerID = source.runner_id, !runnerID.isEmpty {
            parts.append(String(localized: "커스텀 러너: \(runnerID)"))
        }
        parts.append(source.licenseTier == .cleared
                     ? String(localized: "상업 사용 확인됨")
                     : String(localized: "상업 사용 미확인"))
        if source.sample_locked == true {
            parts.append(String(localized: "무손실 샘플 동기화 검증됨"))
        }
        if let terms = source.terms_url, !terms.isEmpty {
            parts.append(terms)
        }
        return parts.joined(separator: " · ")
    }
    return source.weights_license.map { String(localized: "모델 가중치 라이선스: \($0)") } ?? ""
}

/// The kept set, for 이전 스템 되돌리기: where it came from and how many parts.
fileprivate func backupLabel(_ backup: StemsFile.Backup) -> String {
    let count = backup.part_count ?? 0
    switch backup.provider {
    case "local-mlx"?, "local-onnx"?:
        switch backup.licenseTier {
        case .authorRestricted: return String(localized: "로컬 분리 \(count)개 (연구용 가중치)")
        case .datasetNotice: return String(localized: "로컬 분리 \(count)개 (데이터셋 안내)")
        case .cleared, .unverified: return String(localized: "로컬 분리 \(count)개")
        }
    case "aftertake-beat"?:
        return String(localized: "비트에서 만든 스템 \(count)개")
    case "suno"?:
        return String(localized: "Suno 스템 \(count)개")
    default:
        return String(localized: "가져온 스템 \(count)개")
    }
}

/// 스템: the song split into instruments (a free local split here, or Suno's stems brought in by an AI). Solo /
/// mute / notes live in the timeline's gutter (notes / solo / mute icons); this section explains them, or offers
/// the split when there are none.
struct StemsSection: View {
    @ObservedObject var model: AppModel
    @State private var sending = false
    @State private var helpShown = false
    @State private var askingResearch = false
    @State private var confirmingLocalVocals = false
    @State private var confirmingRestore = false

    var body: some View {
        let parts = model.stems?.present ?? []
        let open = true   // a page of the right panel (2026-12-13): nothing to fold
        VStack(alignment: .leading, spacing: 8) {
            DisclosureHeader(title: String(localized: "스템"), open: open, folds: false) {} summary: {
                Text(parts.isEmpty ? String(localized: "없음") : String(localized: "\(parts.count)개"))
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                Spacer()
                Button("스템 가져오기…") { Panels.importStems(model) }
                    .buttonStyle(TextButtonStyle(size: 11.5))
                    .disabled(!model.canImportMIDI)
            }
            if open {
                Button("비트로 전부 보내기…") { sending = true }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(!model.canImportMIDI || model.analyzingBeats)
                    .sheet(isPresented: $sending) { SendSongToBeatView(model: model) }
                if model.splittingStems {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("로컬에서 스템 나누는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                }
                if parts.isEmpty {
                    Text("곡을 보컬·반주나 악기별로 나눠 따로 듣고, 한 악기에서만 수정할 수 있어요. 이 Mac에서 무료로 나누거나, Suno에 AI로 요청해 나눌 수 있어요(크레딧이 들어요).")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { localButtons }
                        VStack(alignment: .leading, spacing: 6) { localButtons }
                    }
                    qualityPicker
                    fourStemModelPicker
                    Button("외부 무손실 WAV 가져오기…") { Panels.importStems(model, sampleLocked: true) }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(!model.canImportMIDI)
                        .help("Logic Pro·Moises·LALAL.AI 등에서 만든 무손실 WAV 스템을 합산·지연 검증해 가져와요")
                    Button("커스텀 스템 러너…") { model.presentCustomStemRunners() }
                        .buttonStyle(OutlineButtonStyle())
                        .help("audio-separator·Demucs·사용자 Python 스크립트 같은 로컬 스템 분리 CLI를 등록하고 실행해요")
                    Text("로컬로 나눈 스템(데이터셋 안내 확인 필요)이나 검증된 외부 무손실 WAV는 합치면 원곡과 같아서, 음정/박자 카드로 한 음을 옮길 수 있어요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("보컬·반주 (10크레딧)") { model.copyStemsRequest(mode: "two") }
                            .buttonStyle(OutlineButtonStyle())
                            .help("AI에 보낼 요청문을 복사해요. AI가 크레딧을 쓰기 전에 다시 확인해요")
                        Button("12트랙 (50크레딧)") { model.copyStemsRequest(mode: "twelve") }
                            .buttonStyle(OutlineButtonStyle())
                            .help("보컬, 코러스, 드럼, 베이스, 기타, 건반 등 12트랙으로 나누는 요청문을 복사해요")
                    }
                    Text("Suno 버튼을 누르면 AI에 보낼 요청문이 복사돼요. 크레딧은 AI가 다시 물어본 뒤에 써요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    midiButton
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(provenance).font(.system(size: 11, weight: .medium)).foregroundStyle(Color(Theme.ink))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .studioWell(radius: 5)
                                .help(stemsProvenanceDetail(model.stems?.source))
                            Spacer(minLength: 4)
                            midiButton
                            // what the stem buttons do and what these stems are good for: read once, so behind ?
                            IconButton(symbol: helpShown ? "questionmark.circle.fill" : "questionmark.circle",
                                       help: String(localized: "스템 버튼 설명")) {
                                withAnimation(.easeOut(duration: 0.15)) { helpShown.toggle() }
                            }
                        }
                        Text("타임라인 왼쪽의 스템 줄에서 솔로, 뮤트, 음표 버튼으로 다뤄요.")
                            .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        if helpShown {
                        Legend(symbol: "headphones", text: String(localized: "솔로: 이 스템만 듣기 (여러 개 켜면 켠 것끼리)"))
                        Legend(symbol: "speaker.slash.fill", text: String(localized: "뮤트: 이 스템 소리 끄기"))
                        Legend(symbol: "music.note", text: String(localized: "음표: 이 스템의 음을 피아노 롤로 보기"))
                        Text(model.stems?.source?.provider == "aftertake-beat"
                             ? String(localized: "비트의 트랙을 그대로 내보낸 스템이라 합치면 원곡과 같아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들고, 음정/박자 카드로 한 음을 옮길 수 있어요. 흐린 이름은 듣기 전용이에요.")
                             : isLocal
                             ? String(localized: "원곡과 샘플 단위로 일치하는 스템이라 합치면 원곡과 같아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들고, 음정/박자 카드로 한 음을 옮길 수 있어요. 흐린 이름은 듣기 전용이에요.")
                             : String(localized: "외부에서 새로 만든 스템이라 원곡과 똑같지는 않아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들어요. 흐린 이름은 듣기 전용이에요."))
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        if let t = model.noteTrack {
                            Text(t.source == "suno"
                                 ? String(localized: "\(t.shown) 음표: Suno가 MIDI로 옮긴 것이라 실제 소리보다 조금 이르거나 늦을 수 있어요. 클릭하면 선택, 더블클릭하면 마커 추가.")
                                 : String(localized: "\(t.shown) 음표: 소리에서 잰 음높이예요. 가는 선은 실제로 부른 음높이. 클릭하면 선택, 더블클릭하면 마커 추가."))
                                .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        }
                        if !isLocal || isResearch {
                            VStack(alignment: .leading, spacing: 4) {
                                Button("로컬 보컬 분리로 바꾸기 (데이터셋 안내)") { confirmingLocalVocals = true }
                                    .buttonStyle(OutlineButtonStyle())
                                    .disabled(model.splittingStems)
                                    .help("이 Mac에서 보컬과 반주를 다시 나눠요. Kim MelBand RoFormer(MIT)는 학습에 MUSDB18·MoisesDB가 포함돼 먼저 안내를 확인해요")
                                Text("음정/박자 편집이나 직접 다시 부르기가 필요하면 이 Mac에서 다시 나누거나 무손실 외부 WAV를 가져와 쓸 수 있어요. 지금 스템은 보관해 두어 되돌릴 수 있어요.")
                                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                                    .fixedSize(horizontal: false, vertical: true)
                                qualityPicker
                            }
                            .padding(.top, 4)
                        } else {
                            Button("로컬 4스템으로 바꾸기 (데이터셋·연구용 안내)") { askingResearch = true }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                                .disabled(model.splittingStems)
                                .help("보컬·드럼·베이스·그 밖 4개 스템으로 다시 나눠요. 연구용·비상업 학습 데이터 조건이 있어 먼저 안내를 확인해요")
                                .padding(.top, 4)
                            qualityPicker
                            fourStemModelPicker
                            Button("커스텀 스템 러너…") { model.presentCustomStemRunners() }
                                .buttonStyle(OutlineButtonStyle())
                        }
                        if let backup = model.stems?.backup {
                            Button("이전 스템 되돌리기 (\(backupLabel(backup)))") { confirmingRestore = true }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                                .disabled(model.splittingStems)
                                .help("로컬 분리 전에 보관해 둔 스템으로 되돌려요")
                                .padding(.top, 2)
                        }
                    }
                }
            }
        }
        .confirmationDialog(String(localized: "로컬 보컬 분리 (Kim · 데이터셋 안내)"), isPresented: $confirmingLocalVocals, titleVisibility: .visible) {
            Button("안내 확인하고 분리") { model.separateLocalStems(mode: "vocals", acceptResearchWeights: true) }
            Button("이용 안내 · 모델 고지 보기…") { model.showNoticesSheet = true }
            Button("취소", role: .cancel) {}
        } message: {
            if parts.isEmpty {
                Text("Kim MelBand RoFormer 가중치는 2026-04-22에 MIT로 재라이선스되었으나, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 약 1,400곡 학습을 밝혔어요. 모델 가중치는 제3자 저장소(Hugging Face, 약 435 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 발매곡은 필요 시 DAW/상용 도구의 무손실 WAV 스템 가져오기를 사용하세요.")
            } else {
                Text("지금 쓰던 스템(\(provenance))을 이 Mac에서 나눈 보컬·반주로 바꿔요. Kim MelBand RoFormer(MIT)는 학습에 MUSDB18·MoisesDB가 포함돼 발매 전 확인이 필요해요. 모델 가중치는 제3자 저장소(Hugging Face)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 지금 스템은 보관해 두어 ‘이전 스템 되돌리기’로 되돌릴 수 있어요.")
            }
        }
        .confirmationDialog(String(localized: "이전 스템으로 되돌리기"), isPresented: $confirmingRestore, titleVisibility: .visible) {
            Button("이전 스템으로 되돌리기") { model.restorePreviousStems() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("지금 스템(\(provenance))을 지우고 보관해 둔 \(model.stems?.backup.map(backupLabel) ?? "")으로 되돌려요. 원곡, 마커, 이미 만든 수정본은 그대로 남아요.")
        }
        .confirmationDialog(String(localized: "연구용·데이터셋 안내 확인 후 4스템 나누기"), isPresented: $askingResearch, titleVisibility: .visible) {
            Button("동의하고 나누기") { model.separateLocalStems(mode: "4stems", acceptResearchWeights: true) }
            Button("이용 안내 · 모델 고지 보기…") { model.showNoticesSheet = true }
            Button("취소", role: .cancel) {}
        } message: {
            Text(fourStemNoticeText)
        }
    }

    private var fourStemNoticeText: String {
        switch model.stemFourModel {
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

    private var isLocal: Bool { model.stems?.source?.isLocalSplit == true || model.stems?.source?.sample_locked == true }

    private var isResearch: Bool { isLocal && model.stems?.source?.isResearchWeights == true }

    private var provenance: String { stemsProvenance(model.stems?.source) }

    /// 4스템 모델 선택 (SubRoformer 48k / SCNet Base / Hybrid / HTDemucs).
    private var fourStemModelPicker: some View {
        HStack(spacing: 8) {
            Text("4스템 모델").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            Picker("4스템 모델", selection: $model.stemFourModel) {
                Text("SubRoformer 48k (고품질 · 207 MB)").tag("subroformer")
                Text("SCNet Base (빠름 · 13 MB)").tag("scnet")
                Text("Kim + SCNet-large (하이브리드)").tag("hybrid")
                Text("HTDemucs (연구 전용)").tag("htdemucs")
            }
            .pickerStyle(.menu).labelsHidden().fixedSize()
            .disabled(model.splittingStems)
            .help("SubRoformer는 48 kHz 네이티브 최고 품질(207 MB), SCNet Base는 초경량 빠른 4스템(13 MB), HTDemucs는 연구·과학 목적 전용 모델이에요")
        }
    }

    /// 품질: 빠르게 or 정밀하게, for every local split from here (AppModel.stemQuality).
    private var qualityPicker: some View {
        HStack(spacing: 8) {
            Text("품질").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            Picker("품질", selection: $model.stemQuality) {
                Text("빠르게").tag("fast")
                Text("정밀하게").tag("precise")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .disabled(model.splittingStems)
            .help("정밀하게는 곡을 더 촘촘히 겹쳐 나눠 경계가 매끄럽지만, 시간이 두 배쯤 걸려요")
        }
    }

    @ViewBuilder private var localButtons: some View {
        Button("로컬 보컬 분리 (데이터셋 안내)") { confirmingLocalVocals = true }
            .buttonStyle(OutlineButtonStyle())
            .disabled(model.splittingStems)
            .help("이 Mac에서 보컬과 반주로 나눠요. Kim(MIT) 가중치는 학습에 MUSDB18·MoisesDB가 포함돼 먼저 안내를 확인해요")
        Button("로컬 4스템 (데이터셋·연구용 안내)") { askingResearch = true }
            .buttonStyle(OutlineButtonStyle())
            .disabled(model.splittingStems)
            .help("보컬·드럼·베이스·그 밖으로 나눠요. 연구용·비상업 데이터셋 조건이 있어 먼저 안내를 확인해요")
    }

    private var midiButton: some View {
        Button("MIDI 가져오기…") { Panels.importMIDI(model) }
            .buttonStyle(TextButtonStyle(size: 11.5))
            .disabled(!model.canImportMIDI)
            .help("악기별 .mid 폴더(Suno MIDI)나 다트랙 .mid로 음표를 만들어요. NeuralNote v2는 가중치가 CC-BY-NC-4.0(비상업용)이라 앱 밖에서 만든 MIDI를 가져와요")
    }
}

/// One gutter button explained: its icon in a key-like box, as drawn on the timeline, and what it does.
private struct Legend: View {
    let symbol: String
    let text: String
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                .frame(width: 22, height: 16)
                .studioWell(radius: 4)
            Text(text).font(.system(size: 11.5)).foregroundStyle(Color(Theme.ink))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
