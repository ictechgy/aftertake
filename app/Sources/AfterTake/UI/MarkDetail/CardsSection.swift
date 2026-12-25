import SwiftUI

/// 직접 고치기: the processing cards, in their fixed order. A switch or a released slider makes the
/// "이펙트 수정본" again (it replaces the previous one and keeps its number).
struct CardsSection: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var dragging: [String: Double] = [:]   // slider values while held
    @State private var confirmingPitchSplit = false
    @State private var showAdvanced = false

    var body: some View {
        let cards = model.cards(for: mark)
        let mainCards = cards.filter { $0.kind != CardKind.pitch.rawValue }
        let pitchCard = cards.first { $0.kind == CardKind.pitch.rawValue }
        let rendering = model.renderingMarkID == mark.id
        let needsInitialRender = model.cardCandidate(for: mark.id) == nil && cards.contains(where: \.isActive)
        let advancedActive = mark.harmonics != nil || (pitchCard?.on == true)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(needsInitialRender
                     ? String(localized: "켜진 이펙트로 수정본을 만들어 보세요.")
                     : String(localized: "켜면 바로 고쳐서 들려줘요."))
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                Spacer()
                if rendering {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("만드는 중…").font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub))
                    }
                } else {
                    // both can show: cards copied by 모두 마커 추가 (or opened from a draft) are not made yet
                    HStack(spacing: 10) {
                        if mark.chain != nil {
                            Button("기본값") { model.resetCards(mark.id) }
                                .buttonStyle(TextButtonStyle(size: 12.5))
                                .help("이 마커의 유형과 강도에 맞는 기본 이펙트로 되돌려요")
                        }
                        if model.cardCandidate(for: mark.id) == nil, cards.contains(where: \.isActive) {
                            Button("수정본 만들기") { model.scheduleRender(mark.id) }
                                .buttonStyle(OutlineButtonStyle())
                                .help("켜진 이펙트로 수정본을 만들어 비교 듣기에 넣어요")
                        }
                    }
                    .fixedSize()
                }
            }
            let parts = model.fixableStems
            if !parts.isEmpty {
                let target = Binding(get: { mark.stem ?? "" }, set: { model.setMarkStem(mark.id, $0.isEmpty ? nil : $0) })
                let items = [("", String(localized: "곡 전체"))] + parts.map { ($0.part, $0.shown) }
                // with many stems the switch would run past the panel: a menu then
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text("수정 대상").font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub))
                        Segmented(items: items, selection: target, compact: true).fixedSize()
                    }
                    HStack(spacing: 8) {
                        Text("수정 대상").font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub))
                        Picker("", selection: target) {
                            ForEach(items, id: \.0) { Text($0.1).tag($0.0) }
                        }
                        .labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
                    }
                }
                .help("스템을 고르면 그 스템에서만 수정해요. 예: 보컬의 ㅅ만 줄이고 하이햇은 그대로")
                if let fit = model.cardCandidate(for: mark.id)?.stem, fit.part == mark.stem, let why = fit.shownWhy {
                    Text(why).font(.system(size: 12.5)).foregroundStyle(Color(Theme.accentText))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if mark.kind != .noise && pitchBlocked(.pitch) != nil {
                Text("멜로디·박자·엔딩은 AI에게 요청하는 편이 좋아요.")
                    .font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(Array(mainCards.enumerated()), id: \.element.id) { i, c in
                    if i > 0 { RowDivider() }
                    if let kind = CardKind(rawValue: c.kind) { row(kind, c) }
                }
            }
            .studioCard(radius: Theme.Radius.tile, shadow: false)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous))

            EasyGroup {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { showAdvanced.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Text("음정 · 고급 설정")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(Color(Theme.ink))
                        Spacer(minLength: 6)
                        if advancedActive {
                            Text("켜짐")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color(Theme.sub))
                        }
                        Chevron()
                            .stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 6, height: 9)
                            .rotationEffect(.degrees(showAdvanced ? 90 : 0))
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showAdvanced ? String(localized: "펼쳐짐") : String(localized: "접힘"))

                if showAdvanced {
                    EasyRowLine()
                    if let pitchCard {
                        row(.pitch, pitchCard)
                        EasyRowLine()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        HarmonicsRow(model: model, mark: mark)
                        if mark.band == nil, mark.kind == .noise {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("특정 높이의 소리만 고치려면 스펙트로그램에 네모를 그리세요.")
                                    .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                                    .lineSpacing(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                if !model.spectrumShown {
                                    Button("스펙트로그램 켜기") { model.setSpectrumVisible(true) }
                                        .buttonStyle(TextButtonStyle(size: 12))
                                        .fixedSize()
                                        .help("주파수별로 소리를 보여 줘요. 그 위에서 네모를 드래그해 대역 마커를 만들어요 (⌘2)")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onAppear {
            if advancedActive {
                showAdvanced = true
            }
        }
        .onChange(of: advancedActive) { _, on in
            if on {
                withAnimation(.easeOut(duration: 0.15)) { showAdvanced = true }
            }
        }
        .preference(key: MarkDetailSectionsKey.self, value: [.cardsSection])
    }

    private func shortTag(for kind: CardKind) -> String {
        switch kind {
        case .declick: return String(localized: "클릭 · 팝")
        case .tonal: return String(localized: "계속 울리는 음")
        case .attenuate: return String(localized: "주변보다 튈 때")
        case .denoise: return String(localized: "쉬— 깔린 소리")
        case .deess: return String(localized: "ㅅ · ㅈ · ㅊ")
        case .deshimmer: return String(localized: "차가운 금속음")
        case .eq: return String(localized: "전체가 날카로울 때")
        case .dyneq: return String(localized: "세게 부를 때만")
        case .warmth: return String(localized: "목소리가 차가울 때")
        case .pitch: return String(localized: "한 음 보정")
        }
    }

    /// Why 음정/박자 cannot be used on this marker (nil: it can): it moves one note of a local stem, so it needs a
    /// 수정 대상 stem that adds up to the original, and it does not mix with 배음 제한. Other cards: nil.
    private func pitchBlocked(_ kind: CardKind) -> String? {
        guard kind == .pitch else { return nil }
        guard let s = mark.stem else { return String(localized: "로컬 스템에서만 사용") }
        guard model.stemPitchable(s) else { return String(localized: "로컬 스템 분리 후 사용") }
        if mark.harmonics != nil { return String(localized: "배음 제한과 함께 쓸 수 없음") }
        return nil
    }

    private func row(_ kind: CardKind, _ c: ChainCard) -> some View {
        let value = dragging[c.kind] ?? c.amount
        // on one instrument only some cards work; the others wait, untouched, for 곡 전체
        let wholeOnly = mark.stem != nil && !AppModel.stemCards.contains(kind)
        let blocked = pitchBlocked(kind)
        let off = wholeOnly || blocked != nil
        let expanded = c.on && !off
        return VStack(alignment: .leading, spacing: expanded ? 6 : 0) {
            if expanded {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Toggle("", isOn: Binding(get: { c.on }, set: { model.setCard(mark.id, kind, on: $0) }))
                        .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(kind.label).font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                        Text(kind.hint(band: mark.band != nil))
                            .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                            .lineSpacing(2)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                }
                HStack(spacing: 8) {
                    Text("강도").font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub))
                    Slider(value: Binding(get: { value }, set: { dragging[c.kind] = $0 }), in: 0...1) { editing in
                        if !editing, let v = dragging[c.kind] {
                            dragging[c.kind] = nil
                            model.setCard(mark.id, kind, amount: v)
                        }
                    }
                    .controlSize(.small)
                    .tint(Color(Theme.ink))
                    Text("\(Int((value * 100).rounded()))").font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Color(Theme.sub)).frame(width: 24, alignment: .trailing)
                }
                .padding(.leading, 40)
                if kind == .attenuate {
                    AttenuateReference(model: model, mark: mark, card: c).padding(.leading, 40)
                }
                if kind == .pitch { pitchMoves(c).padding(.leading, 40) }
                if kind == .tonal, mark.band == nil, let left = model.cardCandidate(for: mark.id)?.tones?.left.first {
                    let hz = String(Int(left.hz.rounded()))            // no digit grouping: "5215", not "5,215"
                    Text(left.why == "partial"
                         ? String(localized: "\(hz)Hz는 노래 배음일 수 있어 남겼어요. 그 높이에 네모를 그려 새 마커를 만들고 고정음 제거를 켜면 깎아요.")
                         : String(localized: "\(hz)Hz는 노래 배음인지 알 수 없어 남겼어요. 그 높이에 네모를 그려 새 마커를 만들고 고정음 제거를 켜면 깎아요."))
                        .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 40)
                }
            } else {
                let rightTag: String? = wholeOnly ? String(localized: "곡 전체 전용") : (blocked == nil ? shortTag(for: kind) : nil)
                let labelText = Text(kind.label)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color(Theme.ink))
                    .opacity(off ? 0.45 : 1)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(get: { c.on }, set: { model.setCard(mark.id, kind, on: $0) }))
                        .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                        .disabled(off)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            labelText.layoutPriority(1)
                            Spacer(minLength: 6)
                            if let rightTag {
                                Text(rightTag)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color(Theme.sub))
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        HStack(spacing: 0) {
                            labelText
                            Spacer(minLength: 0)
                        }
                    }
                }
                .frame(minHeight: 24)
                if kind == .pitch, let blocked {
                    Text(blocked)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 40)
                        .padding(.top, 2)
                    pitchRecoveryAction
                        .padding(.leading, 40)
                        .padding(.top, 8)
                        .padding(.bottom, 4)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, expanded ? 10 : 7)
        .frame(minHeight: expanded ? nil : 38)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(c.on ? String(localized: "\(kind.label), 켜짐") : String(localized: "\(kind.label), 꺼짐"))
    }

    @ViewBuilder private var pitchRecoveryAction: some View {
        Group {
            if mark.stem == nil {
                if let localStem = model.fixableStems.first(where: { model.stemPitchable($0.part) }) {
                    Button {
                        model.setMarkStem(mark.id, localStem.part)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color(Theme.waveNow))
                            Text("\(localStem.shown) 대상으로 바꾸기")
                        }
                    }
                    .buttonStyle(RecoveryButtonStyle())
                } else {
                    Button {
                        splitForPitch()
                    } label: {
                        HStack(spacing: 6) {
                            if model.splittingStems {
                                ProgressView().controlSize(.mini).scaleEffect(0.75).frame(width: 12, height: 12)
                                Text(model.localSplitMode == "vocals"
                                     ? String(localized: "보컬 나누는 중…")
                                     : String(localized: "로컬 스템 나누는 중…"))
                            } else {
                                Image(systemName: "square.stack.3d.up")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(Color(Theme.waveNow))
                                Text("보컬 분리하기")
                            }
                        }
                    }
                    .buttonStyle(RecoveryButtonStyle())
                    .disabled(model.splittingStems)
                    .help("이 Mac에서 보컬과 반주로 나눠요. Kim(MIT) 가중치는 학습에 MUSDB18·MoisesDB가 포함돼 먼저 안내를 확인해요")
                }
            } else if let s = mark.stem, !model.stemPitchable(s) {
                Button {
                    splitForPitch()
                } label: {
                    HStack(spacing: 6) {
                        if model.splittingStems {
                            ProgressView().controlSize(.mini).scaleEffect(0.75).frame(width: 12, height: 12)
                            Text(model.localSplitMode == "vocals"
                                 ? String(localized: "보컬 나누는 중…")
                                 : String(localized: "로컬 스템 나누는 중…"))
                        } else {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color(Theme.waveNow))
                            Text("로컬 보컬로 바꾸기")
                        }
                    }
                }
                .buttonStyle(RecoveryButtonStyle())
                .disabled(model.splittingStems)
                .help("이 Mac에서 보컬과 반주를 다시 나눠요. Kim MelBand RoFormer(MIT)는 학습에 MUSDB18·MoisesDB가 포함돼 먼저 안내를 확인해요")
            }
        }
        .confirmationDialog(
            model.localSplitReplacesKeptStems
                ? String(localized: "지금 스템을 로컬 보컬 분리로 바꿀까요?")
                : String(localized: "로컬 보컬 분리를 시작할까요?"),
            isPresented: $confirmingPitchSplit,
            titleVisibility: .visible
        ) {
            Button("안내 확인하고 분리") { model.separateLocalStems(mode: "vocals", acceptResearchWeights: true) }
            Button("이용 안내 · 모델 고지 보기…") { model.showNoticesSheet = true }
            Button("취소", role: .cancel) {}
        } message: {
            if model.localSplitReplacesKeptStems {
                Text("Kim MelBand RoFormer(2026-04-22 MIT 재라이선스)는 학습 데이터에 MUSDB18·MoisesDB(비상업·연구용)가 포함돼 발매 전 확인이 필요해요. 모델 가중치는 제3자 저장소(Hugging Face)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 지금 스템(\(stemsProvenance(model.stems?.source)) \(model.stems?.present.count ?? 0)개)은 보관해 두어 ‘이전 스템 되돌리기’로 되돌릴 수 있어요.")
            } else {
                Text("Kim MelBand RoFormer(2026-04-22 MIT 재라이선스)는 학습 데이터에 MUSDB18·MoisesDB(비상업·연구용)가 포함돼 상업 발매 전 확인이 필요해요. 모델 가중치는 제3자 저장소(Hugging Face)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 또는 DAW에서 뽑은 무손실 WAV 스템을 가져와 쓸 수도 있어요.")
            }
        }
    }

    /// The pitch card's own split: confirms dataset-notice consent (and notes backup when replacing kept stems).
    private func splitForPitch() {
        confirmingPitchSplit = true
    }

    /// 음정/박자's move: how far the note goes in pitch (cents, ±200) and in time (ms, ±120). A marker that keeps
    /// its timing leaves the time alone.
    @ViewBuilder private func pitchMoves(_ c: ChainCard) -> some View {
        let cents = dragging["pitch.cents"] ?? c.cents ?? 0
        let shift = dragging["pitch.shift"] ?? c.shift_ms ?? 0
        let keepsTiming = mark.keep.contains("timing")
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("음높이").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                Slider(value: Binding(get: { cents }, set: { dragging["pitch.cents"] = $0.rounded() }), in: -200...200) { editing in
                    if !editing, let v = dragging["pitch.cents"] {
                        dragging["pitch.cents"] = nil
                        model.setCard(mark.id, .pitch, cents: v)
                    }
                }
                .controlSize(.small)
                .tint(Color(Theme.ink))
                Text(ChainCard.centsText(cents)).font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Color(Theme.sub)).frame(width: 46, alignment: .trailing)
            }
            .help("반음 = 100센트. 음이 낮으면 +로, 높으면 −로 옮겨요")
            HStack(spacing: 8) {
                Text("박자").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                Slider(value: Binding(get: { shift }, set: { dragging["pitch.shift"] = $0.rounded() }), in: -120...120) { editing in
                    if !editing, let v = dragging["pitch.shift"] {
                        dragging["pitch.shift"] = nil
                        model.setCard(mark.id, .pitch, shiftMs: v)
                    }
                }
                .controlSize(.small)
                .tint(Color(Theme.ink))
                .disabled(keepsTiming)
                Text(ChainCard.shiftText(shift)).font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Color(Theme.sub)).frame(width: 46, alignment: .trailing)
            }
            .help(keepsTiming ? String(localized: "이 마커는 박자를 지켜요. 음높이만 옮겨요")
                              : String(localized: "음이 늦으면 −로 당기고, 이르면 +로 밀어요"))
            Toggle(String(localized: "목소리 톤 유지 (포먼트)"),
                   isOn: Binding(get: { c.formant ?? true }, set: { model.setCard(mark.id, .pitch, formant: $0) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 12))
                .foregroundStyle(Color(Theme.sub))
                .help("음높이를 바꿔도 원래 목소리의 음색과 성도 톤을 그대로 지켜요")
            if keepsTiming {
                Text("박자 유지 마커라 박자는 옮기지 않아요.")
                    .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            } else if abs(cents) < 1e-6 && abs(shift) < 1e-6 {
                Text("음높이나 박자를 옮기면 수정본을 만들어요.")
                    .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Tactile small recovery button shown under blocked cards (e.g. `보컬 분리하기`).
private struct RecoveryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyleBody(configuration: configuration)
    }

    private struct StyleBody: View {
        let configuration: Configuration
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
            let edge = hover && enabled ? Theme.ink.withAlphaComponent(0.28) : Theme.edge
            Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.7) {
                configuration.label
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(shape.fill(Color(Theme.lane)))
                    .overlay(shape.strokeBorder(Color(edge), lineWidth: 1))
                    .contentShape(shape)
            }
            .opacity(enabled ? 1 : 0.35)
            .onHover { hover = $0 }
        }
    }
}

/// 배음 제한: keep every effect (but 클릭 제거 and 고정음 제거, which are held to their spot already) on the note's
/// partials or between them. 배음만 needs the pitch (a picked note or the vocal's measured pitch).
private struct HarmonicsRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark

    var body: some View {
        let partials = model.partialsAvailable(mark)
        var items = [("", String(localized: "없음"))]
        if partials || mark.harmonics == "partials" { items.append(("partials", String(localized: "배음만"))) }
        items.append(("gaps", String(localized: "배음 사이")))
        let mode = Binding(get: { mark.harmonics ?? "" }, set: { model.setHarmonics(mark.id, $0.isEmpty ? nil : $0) })
        return HStack(spacing: 8) {
            Text("배음 제한").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
            Segmented(items: items, selection: mode, compact: true).fixedSize()
        }
        .help(partials
              ? String(localized: "배음만: 그 음의 배음만 고쳐요. 배음 사이: 배음은 두고 그 사이의 숨·잡음만 고쳐요. 클릭·고정음 제거는 그대로예요")
              : String(localized: "배음 사이: 배음은 두고 그 사이의 숨·잡음만 고쳐요 (음표가 없으면 약한 바닥 소리만). 배음만은 음표에서 고른 음이나 보컬 음표가 있을 때 써요"))
    }
}

/// 기준만큼 줄이기의 기준: 앞뒤 (needs a band) or 다른 반복, with the repetitions to listen to and pick.
private struct AttenuateReference: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let card: ChainCard

    var body: some View {
        let ref = card.ref ?? "near"
        VStack(alignment: .leading, spacing: 5) {
            let picker = Segmented(items: [("near", String(localized: "앞뒤")), ("repeat", String(localized: "다른 반복"))],
                                   selection: Binding(get: { ref }, set: { model.setCardReference(mark.id, $0) }), compact: true)
            // a long label (English) goes above the switch instead of being squeezed beside it
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("기준").font(.system(size: 12)).foregroundStyle(Color(Theme.sub)).fixedSize()
                    picker.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("기준").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    picker.fixedSize()
                }
            }
            .help("앞뒤: 마커 바로 앞뒤의 소리와 견줘요 (대역이 있어야 해요). 다른 반복: 같은 가사를 다시 부르는 곳과 견줘요")
            if ref == "near" {
                if mark.band == nil {
                    Text("앞뒤 기준은 대역이 있어야 해요. 스펙트로그램에 네모를 그려 대역 마커를 새로 만들거나 다른 반복을 기준으로 삼아요.")
                        .font(.system(size: 12)).foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if model.searchingDonorsMarkID == mark.id {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("다른 반복 찾는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    if let job = model.activeJobs.first(where: { $0.kind == .donors }), job.cancellable {
                        Button("취소") { model.cancelJob(job.id) }
                            .buttonStyle(TextButtonStyle(size: 12))
                    }
                }
            } else if let search = model.donorSearch(for: mark) {
                if search.donors.isEmpty {
                    Text("같은 가사를 다시 부르는 곳이 없어요. 앞뒤 기준을 써 주세요.")
                        .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    let current = model.donorOffset(for: mark)
                    VStack(spacing: 0) {
                        ForEach(Array(search.donors.enumerated()), id: \.element.id) { i, d in
                            if i > 0 { RowDivider() }
                            DonorRow(model: model, mark: mark, d: d,
                                     current: current.map { abs($0 - d.offset) < 0.06 } ?? false)
                        }
                    }
                    .studioCard(radius: 8, fill: Theme.elevated, shadow: false)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    if card.offset == nil {
                        // the engine picks only an unflagged repetition that lines up well (donors.pick); the list
                        // is sorted that way, so it holds the pick if there is one (an older candidate's auto pick may
                        // be from before the mark moved, Codex)
                        let auto = search.donors.contains { !$0.isFlagged && ($0.score ?? 0) >= Donor.minAutoScore }
                        Text(auto ? String(localized: "처음엔 가장 잘 맞는 곳을 저절로 써요. 들어 보고 바꿀 수 있어요.")
                                  : String(localized: "저절로 쓸 만한 곳이 없어요. 들어 보고 하나를 골라 주세요."))
                            .font(.system(size: 12)).foregroundStyle(Color(auto ? Theme.sub : Theme.accentText))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Button("다른 반복 찾기") { model.findDonors(mark.id) }
                    .buttonStyle(TextButtonStyle(size: 12))
                    .disabled(model.searchingDonorsMarkID != nil)
                    .help("마커를 옮겼거나 대역을 바꿨으면 다시 찾아요")
            }
        }
    }
}

private struct DonorRow: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let d: Donor
    let current: Bool

    var body: some View {
        let heard = model.isHearing(d.start, d.end)
        HStack(spacing: 8) {
            PlayGlyph(playing: false)
                .fill(Color(heard ? Theme.ink : Theme.sub))
                .frame(width: 8, height: 8)
                .frame(width: 10, height: 15)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.donorLabel(d)).font(.system(size: 12, weight: heard || current ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).lineLimit(1)
                if let note = note {
                    Text(note).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if current {
                Text("지금 기준").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(Theme.ink))
            } else {
                Button("기준으로") { model.useDonor(mark.id, d) }
                    .buttonStyle(TextButtonStyle(size: 12))
                    .help("이 반복과 견줘서 튀는 만큼만 줄여요")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { model.listenAt(d.start, d.end) }
        .help("클릭하면 이 반복을 원본에서 반복 재생")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.donorLabel(d))
    }

    private var note: String? {
        let flags = d.flags ?? []
        if flags.contains("key") { return String(localized: "조가 다를 수 있어요") }
        if flags.contains("level") { return String(localized: "편곡이 달라 보여요") }
        if flags.contains("timing") { return String(localized: "박자가 조금 어긋나요") }
        if flags.contains("same") { return String(localized: "같은 소리가 있을 수 있어요") }
        return nil
    }
}
