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

/// The licence tier of external stems in words, the same four the release checklist tells apart. The tier is the
/// one the engine recorded (a managed DeFormer / Demucs CLI install stays author_restricted whatever it is named).
func externalStemsTierLabel(_ tier: StemsFile.LicenseTier) -> String {
    switch tier {
    case .authorRestricted: return String(localized: "비상업·연구용")
    case .datasetNotice: return String(localized: "데이터셋 안내")
    case .cleared: return String(localized: "상업 사용 확인됨")
    case .unverified: return String(localized: "상업 사용 미확인")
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
        let tool = source.tool.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let base = tool ?? (source.sample_locked == true
                            ? String(localized: "외부 스템 (샘플 동기화)")
                            : String(localized: "외부 스템"))
        return base + " · " + externalStemsTierLabel(tier)
    }
    guard source.isLocalSplit || source.sample_locked == true else { return String(localized: "Suno 스템") }
    switch tier {
    case .authorRestricted: return String(localized: "로컬 분리 (연구용 가중치)")
    case .datasetNotice: return String(localized: "로컬 분리 (데이터셋 안내 · MIT)")
    case .cleared: return String(localized: "로컬 분리 (MIT)")
    case .unverified: return String(localized: "로컬 분리")
    }
}

func stemsProvenanceDetail(_ source: StemsFile.Source?) -> String {
    guard let source else { return "" }
    if source.isExternalSplit && source.clip_id == nil {
        var parts: [String] = []
        if let tool = source.tool, !tool.isEmpty {
            parts.append(String(localized: "도구: \(tool)"))
        }
        if let runnerID = source.runner_id, !runnerID.isEmpty {
            parts.append(String(localized: "커스텀 러너: \(runnerID)"))
        }
        parts.append(externalStemsTierLabel(source.licenseTier))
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
func backupLabel(_ backup: StemsFile.Backup) -> String {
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
/// mute / notes live in the timeline's gutter (notes / solo / mute icons); this section organizes local splits,
/// external imports, and beat export into calm cards.
struct StemsSection: View {
    @ObservedObject var model: AppModel
    @State private var sending = false
    @State private var helpShown = false
    @State private var showSplitOptions = false
    @State private var showMoreSources = false
    @State private var showReSplit = false

    var body: some View {
        let parts = model.stems?.present ?? []
        let qualityName = model.stemQuality == "precise" ? String(localized: "정밀하게") : String(localized: "빠르게")
        VStack(alignment: .leading, spacing: 14) {
            if model.splittingStems {
                EasyGroup {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("로컬에서 스템 나누는 중…")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Color(Theme.ink))
                            Text("끝나면 타임라인 왼쪽에 악기 줄이 생겨요")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if parts.isEmpty {
                localSplitHero
                ToolDisclosure(title: "분리 옵션", summary: qualityName, isOpen: $showSplitOptions) {
                    VStack(alignment: .leading, spacing: 10) {
                        qualityPicker
                        fourStemModelPicker
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                ToolDisclosure(title: "다른 방법으로 가져오기", isOpen: $showMoreSources) {
                    VStack(alignment: .leading, spacing: 0) {
                        ToolActionRow(symbol: "folder", title: "스템 가져오기…") {
                            Panels.importStems(model)
                        }
                        .disabled(!model.canImportMIDI)
                        EasyRowLine()
                        ToolActionRow(
                            symbol: "waveform.path.badge.plus",
                            title: "외부 무손실 WAV 가져오기…",
                            subtitle: "합산·지연 검증 후 음정·박자 편집 지원"
                        ) {
                            Panels.importStems(model, sampleLocked: true)
                        }
                        .disabled(!model.canImportMIDI)
                        .help("Logic Pro·Moises·LALAL.AI 등에서 만든 무손실 WAV 스템을 합산·지연 검증해 가져와요")
                        EasyRowLine()
                        sunoRequestButtons
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        EasyRowLine()
                        ToolActionRow(symbol: "terminal", title: "커스텀 스템 러너…") {
                            model.presentCustomStemRunners()
                        }
                        .help("audio-separator·Demucs·사용자 Python 스크립트 같은 로컬 스템 분리 CLI를 등록하고 실행해요")
                        EasyRowLine()
                        ToolActionRow(symbol: "square.grid.3x3", title: "외부 러너 설치 · 실행 (12스템 DeFormer 등)…",
                                      subtitle: "동의 후 격리 폴더에 설치 · 기본 미포함") {
                            model.presentCustomStemRunners(deformerGuide: true)
                        }
                        .help("DeFormer(12스템, CC-BY-NC-4.0 비상업)·audio-separator(MIT)·Demucs CLI를 동의 후 격리 폴더에 설치해 실행해요. DMG에는 포함되지 않아요")
                        registeredRunnerQuickButtons
                        EasyRowLine()
                        ToolActionRow(symbol: "pianokeys", title: "MIDI 가져오기…") {
                            Panels.importMIDI(model)
                        }
                        .disabled(!model.canImportMIDI)
                        .help("악기별 .mid 폴더(Suno MIDI)나 다트랙 .mid로 음표를 만들어요. NeuralNote v2는 가중치가 CC-BY-NC-4.0(비상업용)이라 앱 밖에서 만든 MIDI를 가져와요")
                    }
                }
            } else {
                presentStemsCard(parts)
                EasyGroup {
                    ToolActionRow(symbol: "square.grid.2x2", title: "비트로 전부 보내기…") {
                        sending = true
                    }
                    .disabled(!model.canImportMIDI || model.analyzingBeats)
                    EasyRowLine()
                    ToolActionRow(symbol: "pianokeys", title: "MIDI 가져오기…") {
                        Panels.importMIDI(model)
                    }
                    .disabled(!model.canImportMIDI)
                    .help("악기별 .mid 폴더(Suno MIDI)나 다트랙 .mid로 음표를 만들어요. NeuralNote v2는 가중치가 CC-BY-NC-4.0(비상업용)이라 앱 밖에서 만든 MIDI를 가져와요")
                    EasyRowLine()
                    ToolActionRow(symbol: "folder", title: "스템 가져오기…") {
                        Panels.importStems(model)
                    }
                    .disabled(!model.canImportMIDI)
                }
                ToolDisclosure(title: "다시 분리 · 고급 설정", isOpen: $showReSplit) {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(spacing: 8) {
                            Button("보컬 · 반주 분리") { model.pendingStemAction = .localVocals }
                                .buttonStyle(EasyButtonStyle(kind: .plain, wide: true))
                                .disabled(model.splittingStems)
                                .help("이 Mac에서 보컬과 반주를 다시 나눠요. Kim MelBand RoFormer(MIT)는 학습에 MUSDB18·MoisesDB가 포함돼 먼저 안내를 확인해요")
                            Button("4스템 분리") { model.pendingStemAction = .localFourStems }
                                .buttonStyle(EasyButtonStyle(kind: .plain, wide: true))
                                .disabled(model.splittingStems)
                                .help("보컬·드럼·베이스·그 밖 4개 스템으로 다시 나눠요. 연구용·비상업 학습 데이터 조건이 있어 먼저 안내를 확인해요")
                            sixStemButton
                        }
                        qualityPicker
                        fourStemModelPicker
                        EasyRowLine()
                        sunoRequestButtons
                        EasyRowLine()
                        Button("외부 무손실 WAV 가져오기…") { Panels.importStems(model, sampleLocked: true) }
                            .buttonStyle(OutlineButtonStyle())
                            .disabled(!model.canImportMIDI)
                            .help("Logic Pro·Moises·LALAL.AI 등에서 만든 무손실 WAV 스템을 합산·지연 검증해 가져와요")
                        Button("커스텀 스템 러너…") { model.presentCustomStemRunners() }
                            .buttonStyle(OutlineButtonStyle())
                        twelveStemRunnerButton
                        registeredRunnerQuickButtons
                        if let backup = model.stems?.backup {
                            EasyRowLine()
                            Button("이전 스템 되돌리기 (\(backupLabel(backup)))") { model.pendingStemAction = .restoreBackup }
                                .buttonStyle(TextButtonStyle(size: 12.5))
                                .disabled(model.splittingStems)
                                .help("로컬 분리 전에 보관해 둔 스템으로 되돌려요")
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .sheet(isPresented: $sending) { SendSongToBeatView(model: model) }
    }

    /// 6스템 분리 (연구용): HTDemucs-6s on MLX, after its own notice (ContentView's `.localSixStems` dialog).
    private var sixStemButton: some View {
        Button("6스템 분리 (연구용)") { model.pendingStemAction = .localSixStems }
            .buttonStyle(EasyButtonStyle(kind: .plain, wide: true))
            .disabled(model.splittingStems || !SetupGuideSheet.isAppleSilicon)
            .help(SetupGuideSheet.isAppleSilicon
                  ? String(localized: "보컬·드럼·베이스·기타·건반·그 밖으로 나눠요. 가중치가 연구·과학 목적 전용(#327)이라 먼저 안내를 확인해요")
                  : String(localized: "6스템은 Apple Silicon Mac(MLX)에서만 나눌 수 있어요"))
    }

    /// Suno's 2- or 12-track split, as a request to copy for the user's AI: the app never spends credits; the AI
    /// confirms the song and the cost before it does. Shown whether or not the song has stems already.
    private var sunoRequestButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Suno 크레딧 요청 복사")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color(Theme.ink))
                Text("AI 요청문 복사 · 실제 크레딧 비용은 AI나 Suno에서 확인한 뒤 진행해요")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                // no price on the buttons: Suno sets the credit cost and can change it
                Button("보컬·반주 요청") { model.copyStemsRequest(mode: "two") }
                    .buttonStyle(OutlineButtonStyle())
                    .help("AI에 보낼 요청문을 복사해요. AI가 Suno에서 비용을 확인해 알려 주고, 크레딧을 쓰기 전에 다시 물어요")
                Button("12트랙 요청") { model.copyStemsRequest(mode: "twelve") }
                    .buttonStyle(OutlineButtonStyle())
                    .help("보컬, 코러스, 드럼, 베이스, 기타, 건반 등 12트랙으로 나누는 요청문을 복사해요")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var twelveStemRunnerButton: some View {
        Button("외부 러너 설치 · 실행 (12스템 DeFormer 등)…") { model.presentCustomStemRunners(deformerGuide: true) }
            .buttonStyle(OutlineButtonStyle())
            .help("DeFormer(12스템, CC-BY-NC-4.0 비상업)·audio-separator(MIT)·Demucs CLI를 동의 후 격리 폴더에 설치해 실행해요. DMG에는 포함되지 않아요")
    }

    @ViewBuilder
    private var registeredRunnerQuickButtons: some View {
        if !model.customStemRunners.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.customStemRunners) { runner in
                    Button(String(localized: "\(runner.name) 실행")) {
                        model.runCustomStemRunner(runner)
                    }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(model.splittingStems || !model.canImportMIDI)
                }
            }
            .padding(.top, 2)
        }
    }

    private var localSplitHero: some View {
        EasyGroup {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    ToolIconBadge(symbol: "square.stack.3d.up")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("악기별로 나누기")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("보컬·반주를 따로 듣고 한 악기만 다듬어요")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                VStack(spacing: 8) {
                    Button("보컬 · 반주 분리") { model.pendingStemAction = .localVocals }
                        .buttonStyle(EasyButtonStyle(kind: .primary, wide: true))
                        .disabled(model.splittingStems)
                        .help("이 Mac에서 보컬과 반주로 나눠요. Kim(MIT) 가중치는 학습에 MUSDB18·MoisesDB가 포함돼 먼저 안내를 확인해요")
                    Button("4스템 분리") { model.pendingStemAction = .localFourStems }
                        .buttonStyle(EasyButtonStyle(kind: .plain, wide: true))
                        .disabled(model.splittingStems)
                        .help("보컬·드럼·베이스·그 밖으로 나눠요. 연구용·비상업 데이터셋 조건이 있어 먼저 안내를 확인해요")
                    sixStemButton
                }
                Text("이 Mac에서 무료 · 실행 전 데이터셋 안내를 확인해요")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func presentStemsCard(_ parts: [StemPart]) -> some View {
        EasyGroup {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ToolBadge(text: provenance)
                        .help(stemsProvenanceDetail(model.stems?.source))
                    Text("\(parts.count)개")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.sub))
                    Spacer(minLength: 4)
                    IconButton(symbol: helpShown ? "questionmark.circle.fill" : "questionmark.circle",
                               help: String(localized: "스템 버튼 설명")) {
                        withAnimation(.easeOut(duration: 0.15)) { helpShown.toggle() }
                    }
                }
                if let modelName = model.stems?.source?.model, !modelName.isEmpty {
                    Text(verbatim: modelName)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(parts, id: \.part) { part in
                        let soloed = model.soloStems.contains(part.part)
                        Button { model.toggleSoloAndFocusStem(part.part) } label: {
                            HStack(spacing: 4) {
                                if soloed {
                                    Image(systemName: "headphones")
                                        .font(.system(size: 10.5, weight: .semibold))
                                }
                                Text(verbatim: part.shown)
                                    .font(.system(size: 12, weight: soloed ? .semibold : .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(Color(soloed ? Theme.accentText : part.fix == true ? Theme.ink : Theme.sub))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(soloed ? Color(Theme.accent).opacity(0.12) : Color(Theme.lane)))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(soloed ? Color(Theme.accent) : Color(Theme.hairline), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(soloed ? .isSelected : [])
                        .help(soloed ? String(localized: "솔로 끄기 (타임라인의 스템 줄도 보여 줘요)")
                                     : String(localized: "이 스템만 듣기(솔로)와 타임라인의 스템 줄로 이동"))
                    }
                }
                Text("이름을 누르면 그 스템만 들어요(솔로, 다시 누르면 꺼짐). 타임라인 왼쪽에서 솔로·뮤트·음표를 다뤄요.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            if helpShown {
                EasyRowLine()
                VStack(alignment: .leading, spacing: 8) {
                    Legend(symbol: "headphones", text: String(localized: "솔로: 이 스템만 듣기 (여러 개 켜면 켠 것끼리)"))
                    Legend(symbol: "speaker.slash.fill", text: String(localized: "뮤트: 이 스템 소리 끄기"))
                    Legend(symbol: "music.note", text: String(localized: "음표: 이 스템의 음을 피아노 롤로 보기"))
                    Text(model.stems?.source?.provider == "aftertake-beat"
                         ? String(localized: "비트의 트랙을 그대로 내보낸 스템이라 합치면 원곡과 같아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들고, 음정/박자 카드로 한 음을 옮길 수 있어요. 흐린 이름은 듣기 전용이에요.")
                         : isLocal
                         ? String(localized: "원곡과 샘플 단위로 일치하는 스템이라 합치면 원곡과 같아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들고, 음정/박자 카드로 한 음을 옮길 수 있어요. 흐린 이름은 듣기 전용이에요.")
                         : String(localized: "외부에서 새로 만든 스템이라 원곡과 똑같지는 않아요. 한 스템에서 수정해도 수정본은 원곡 위에 만들어요. 흐린 이름은 듣기 전용이에요."))
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let t = model.noteTrack {
                        Text(t.source == "suno"
                             ? String(localized: "\(t.shown) 음표: Suno가 MIDI로 옮긴 것이라 실제 소리보다 조금 이르거나 늦을 수 있어요. 클릭하면 선택, 더블클릭하면 마커 추가.")
                             : String(localized: "\(t.shown) 음표: 소리에서 잰 음높이예요. 가는 선은 실제로 부른 음높이. 클릭하면 선택, 더블클릭하면 마커 추가."))
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var isLocal: Bool { model.stems?.source?.isLocalSplit == true || model.stems?.source?.sample_locked == true }

    private var provenance: String { stemsProvenance(model.stems?.source) }

    /// 4스템 모델 선택 (SubRoformer 48k / SCNet Base / Hybrid / HTDemucs).
    /// The label sits on its own line above the menu: in the 344 pt side panel a label beside a fixed-size menu
    /// broke one letter per line (4/스/템/모/델).
    private var fourStemModelPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("4스템 모델").font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
                .lineLimit(1)
            Picker("4스템 모델", selection: $model.stemFourModel) {
                Text("SubRoformer 48k (고품질 · 207 MB)").tag("subroformer")
                Text("SCNet Base (빠름 · 13 MB)").tag("scnet")
                Text("Kim + SCNet-large (하이브리드)").tag("hybrid")
                Text("HTDemucs (연구 전용)").tag("htdemucs")
            }
            .pickerStyle(.menu).labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.splittingStems)
            .help("SubRoformer는 48 kHz 네이티브 최고 품질(207 MB), SCNet Base는 초경량 빠른 4스템(13 MB), HTDemucs는 연구·과학 목적 전용 모델이에요")
        }
    }

    /// 품질: 빠르게 or 정밀하게, for every local split from here (AppModel.stemQuality).
    private var qualityPicker: some View {
        HStack(spacing: 8) {
            Text("품질").font(.system(size: 13)).foregroundStyle(Color(Theme.sub))
            Spacer(minLength: 6)
            Segmented(
                items: [
                    ("fast", String(localized: "빠르게")),
                    ("precise", String(localized: "정밀하게")),
                ],
                selection: $model.stemQuality,
                compact: true
            )
            .fixedSize()
            .disabled(model.splittingStems)
            .help("정밀하게는 곡을 더 촘촘히 겹쳐 나눠 경계가 매끄럽지만, 시간이 두 배쯤 걸려요")
        }
    }
}

/// One gutter button explained: its icon in a key-like box, as drawn on the timeline, and what it does.
private struct Legend: View {
    let symbol: String
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                .frame(width: 22, height: 16)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(Theme.lane)))
                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
            Text(text).font(.system(size: 12.5)).foregroundStyle(Color(Theme.ink))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
