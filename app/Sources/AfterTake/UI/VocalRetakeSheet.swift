import SwiftUI

struct VocalRetakeButton: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    var prominent = false

    var body: some View {
        let readiness = model.vocalRetakeReadiness(for: mark)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                model.stop()
                model.vocalRetakeMark = mark
            } label: {
                Label("직접 다시 부르기…", systemImage: "mic")
                    .lineLimit(1)
                    .frame(maxWidth: prominent ? .infinity : nil)
            }
            .buttonStyle(EasyButtonStyle(kind: prominent ? .primary : .plain, wide: prominent))
            if let reason = Self.reasonText(readiness) {
                Text(reason)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func reasonText(_ readiness: AppModel.VocalRetakeReadiness) -> String? {
        switch readiness {
        case .ready:
            return nil
        case .needsRange:
            return String(localized: "구간으로 표시한 마커에서 녹음할 수 있어요. 눌러서 안내를 볼 수 있어요.")
        case .splitting:
            return String(localized: "목소리와 반주를 나누고 있어요…")
        case .needsSplit:
            return String(localized: "녹음 전에 로컬 보컬 분리나 무손실 스템 준비가 필요해요.")
        }
    }
}

struct VocalRetakeSheet: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    @State private var deck: VocalRetakeDeck?
    @State private var failed = false
    @State private var attemptedSplit = false
    @State private var confirmingVocalSplit = false
    @State private var showNotices = false

    private var split: SongVocalRetake.Split? {
        SongVocalRetake.Split(model.stems, audioHash: model.meta?.audio_sha256)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text("직접 다시 부르기").font(.title2.weight(.semibold))
                Text(model.markName(mark)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                Spacer()
                Text(verbatim: Fmt.time(mark.start, ms: true) + " – " + Fmt.time(mark.end, ms: true))
                    .monospacedDigit().foregroundStyle(Color(Theme.markTone))
            }
            Rectangle().fill(Color(Theme.hairline)).frame(height: 1)
            let lines = model.lineSpans.filter { $0.s < mark.end && $0.e > mark.start }
            if let deck {
                if split?.licenseTier == .datasetNotice {
                    Text("Kim MelBand RoFormer(MIT)는 학습에 MUSDB18·MoisesDB가 포함돼 발매 전 확인이 필요해요.")
                        .font(.caption).foregroundStyle(Color(Theme.sub))
                }
                VocalRetakeControls(model: model, deck: deck, lines: lines)
            } else {
                if let first = lines.first { Text(first.text).font(.title3).lineLimit(2) }
                preparation
            }
        }
        .padding(22)
        .frame(width: 700)
        .background(Color(Theme.canvas))
        .foregroundStyle(Color(Theme.ink))
        .interactiveDismissDisabled(deck != nil)
        .task(id: model.stems) {
            guard deck == nil, let split, let project = model.root, let meta = model.meta, !mark.isPoint else { return }
            failed = false
            do {
                let session = try await Task.detached(priority: .userInitiated) { [mark] in
                    try SongVocalRetake(project: project, meta: meta, mark: mark, split: split)
                }.value
                guard !Task.isCancelled else { return }
                deck = VocalRetakeDeck(session, bpm: model.tempo?.bpm)
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onDisappear { deck?.close(); deck = nil }
        .sheet(isPresented: $showNotices) { TermsAndNoticesSheet(model: model) }
        .sheet(isPresented: $confirmingVocalSplit) {
            StemSeparationConsentSheet(
                model: model,
                action: .localVocals,
                onConfirm: {
                    attemptedSplit = true
                    confirmingVocalSplit = false
                    model.separateLocalStems(mode: "vocals", acceptResearchWeights: true)
                },
                onOpenNotices: {
                    confirmingVocalSplit = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        showNotices = true
                    }
                },
                onCancel: { confirmingVocalSplit = false }
            )
        }
    }

    private var preparation: some View {
        VStack(alignment: .leading, spacing: 12) {
            if mark.isPoint {
                Text("파형에서 다시 부를 부분을 끌어 구간으로 표시해 주세요.")
            } else if model.splittingStems {
                ProgressView("목소리와 반주 나누는 중…").controlSize(.small)
            } else if split == nil || failed {
                Text(SongVocalRetake.splitHint).font(.body)
                Text("로컬 보컬 분리(Kim MelBand RoFormer · MIT, 학습 데이터에 MUSDB18·MoisesDB 포함)로 나누거나, 외부 DAW 무손실 WAV 스템을 가져와 쓸 수 있어요. 기존 스템은 보관해 두어 되돌릴 수 있어요.")
                    .foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
                if attemptedSplit {
                    Text(model.activeError?.summary ?? model.status).foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ProgressView("오디오 읽는 중…").controlSize(.small)
            }
            HStack {
                Button("닫기") { model.vocalRetakeMark = nil }
                    .buttonStyle(OutlineButtonStyle(tall: true)).keyboardShortcut(.cancelAction)
                Spacer()
                if !mark.isPoint, !model.splittingStems, split == nil || failed {
                    Button("로컬 보컬 분리 시작…") {
                        confirmingVocalSplit = true
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(model.importingMIDI || model.isImportingOrCreating)
                }
            }
        }
    }
}

private struct VocalRetakeControls: View {
    let model: AppModel
    @ObservedObject var deck: VocalRetakeDeck
    let lines: [LineSpan]
    @State private var confirmDiscard = false
    @State private var pendingDeleteTake: (number: Int, take: AudioTake)? = nil
    private var window: SongVocalRetake.Window { deck.session.window }
    private var target: Range<Double> {
        (Double(window.target.lowerBound) / BeatMixer.sampleRate)..<(Double(window.target.upperBound) / BeatMixer.sampleRate)
    }
    private var busy: Bool { deck.state != .idle }
    private var recording: Bool { deck.state == .recording }
    private var playing: Bool { deck.state == .playing }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            prompt
            transport
            if !deck.takes.isEmpty {
                takes.disabled(busy)
                adjustments.disabled(busy)
            }
            if let message = deck.message {
                Text(message).foregroundStyle(Color(Theme.accentText)).lineLimit(3).textSelection(.enabled)
            }
            Rectangle().fill(Color(Theme.hairline)).frame(height: 1)
            footer
        }
        .task(id: deck.state) {
            while !Task.isCancelled, recording || playing {
                deck.tick()
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
        .confirmationDialog("녹음한 테이크를 지우고 닫을까요?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("지우고 닫기", role: .destructive) { model.vocalRetakeMark = nil }
            Button("취소", role: .cancel) {}
        }
        .confirmationDialog(
            pendingDeleteTake.map { String(localized: "테이크 \($0.number)을(를) 지울까요?") } ?? String(localized: "테이크를 지울까요?"),
            isPresented: Binding(
                get: { pendingDeleteTake != nil },
                set: { if !$0 { pendingDeleteTake = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("삭제", role: .destructive) {
                if let target = pendingDeleteTake {
                    deck.delete(target.take)
                    pendingDeleteTake = nil
                }
            }
            Button("취소", role: .cancel) { pendingDeleteTake = nil }
        } message: {
            let usedInComp = pendingDeleteTake.map { t in
                deck.clip.comp?.contains(where: { $0.take_id == t.take.id }) == true
            } ?? false
            if usedInComp {
                Text("이 테이크는 컴프에 쓰이고 있어요. 지우면 컴프에서 해당 구간이 빠지고 되돌릴 수 없어요.")
            } else {
                Text("지운 테이크는 되돌릴 수 없어요.")
            }
        }
    }

    private var prompt: some View {
        let time = window.offset + deck.reading.seconds
        let current = lines.last(where: { $0.s <= time }) ?? lines.first
        return VStack(alignment: .leading, spacing: 10) {
            Text(current?.text ?? String(localized: "빨간 구간에 맞춰 불러 보세요."))
                .font(.system(size: 21, weight: .medium)).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            GeometryReader { g in
                let scale = g.size.width / window.duration
                Rectangle().fill(Color(Theme.well))
                Rectangle().fill(Color(Theme.markTone).opacity(0.38))
                    .frame(width: scale * (target.upperBound - target.lowerBound)).offset(x: scale * target.lowerBound)
                if playing || recording {
                    Rectangle().fill(Color(Theme.waveNow)).frame(width: 2).offset(x: scale * deck.reading.seconds)
                }
            }.frame(height: 7)
        }
    }

    private var transport: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("카운트인")
                Segmented(items: [(0, String(localized: "꺼짐")), (1, String(localized: "1마디")),
                                  (2, String(localized: "2마디"))], selection: $deck.countIn)
                Spacer()
                Toggle("구간 반복", isOn: $deck.looping)
                Toggle("입력 모니터", isOn: $deck.monitor)
            }
            .toggleStyle(.checkbox).disabled(busy)
            HStack(spacing: 12) {
                Button {
                    if recording { deck.stop() } else { Task { await deck.start() } }
                } label: {
                    Label(recording ? String(localized: "녹음 정지") : String(localized: "녹음"),
                          systemImage: recording ? "stop.fill" : "record.circle")
                        .foregroundStyle(Color(recording ? Theme.accentText : Theme.ink))
                }
                .buttonStyle(OutlineButtonStyle(on: recording, tall: true))
                .disabled(busy && !recording)
                if deck.reading.countingIn { Text("카운트인") }
                else if recording { Text("테이크 \(deck.reading.pass)") }
                else if deck.state == .preparing { Text("녹음 준비 중…") }
                else if deck.state == .saving { Text("녹음 저장 중…") }
                else { Text("헤드폰을 끼고 녹음하세요.").foregroundStyle(Color(Theme.sub)) }
                Spacer()
                Text("입력 레벨").foregroundStyle(Color(Theme.sub))
                GeometryReader { g in
                    Rectangle().fill(Color(Theme.edge))
                    Rectangle().fill(Color(deck.peak >= 0.98 ? Theme.markTone : Theme.waveNow))
                        .frame(width: g.size.width * min(1, CGFloat(deck.peak).squareRoot()))
                }.frame(width: 116, height: 7)
            }
        }
        .padding(14).studioCard()
    }

    private var takes: some View {
        VStack(spacing: 9) {
            HStack {
                Text("테이크 파형을 쓸어 컴프에 넣어요").foregroundStyle(Color(Theme.sub))
                Spacer()
                if deck.clip.comp?.isEmpty == false {
                    Button("컴프 지우기") { deck.clip.comp = nil }.buttonStyle(TextButtonStyle())
                }
            }
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(Array(deck.takes.enumerated()), id: \.element.id) { index, take in
                        takeRow(index + 1, take)
                    }
                }
            }
            .frame(height: min(142, CGFloat(deck.takes.count) * 49))
        }
    }

    private func takeRow(_ number: Int, _ take: AudioTake) -> some View {
        func select() { Task { await deck.preview(take) } }
        return HStack(spacing: 12) {
            Button(action: select) {
                Label(String(localized: "테이크 \(number)"), systemImage: "play.fill").lineLimit(1)
            }
            .buttonStyle(OutlineButtonStyle(on: deck.clip.activeTake?.id == take.id))
            .frame(width: 120, alignment: .leading).help("테이크 듣기 및 선택")
            CompTakeWave(clip: deck.clip, take: take, peaks: deck.peaks[take.id], duration: window.duration,
                         target: target, select: select) { a, b in
                if let next = deck.clip.swiping(take, fileStart: a, fileEnd: b) { deck.clip.comp = next }
            }
            Button { pendingDeleteTake = (number, take) } label: { Image(systemName: "trash") }
                .buttonStyle(TextButtonStyle()).help("테이크 삭제").accessibilityLabel("테이크 삭제")
        }.padding(.horizontal, 3)
    }

    private var adjustments: some View {
        let gain = Binding(get: { deck.clip.gain_db ?? 0 }, set: { deck.clip.gain_db = $0 })
        let latency = Binding(get: { deck.clip.activeTake?.latency_comp_ms ?? 0 }, set: { value in
            if let i = deck.takes.firstIndex(where: { $0.id == deck.clip.active_take_id }) {
                deck.clip.takes?[i].latency_comp_ms = value
            }
        })
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("목소리 크기")
                Slider(value: gain, in: -12...12, step: 0.5)
                Text(verbatim: String(format: "%+.1f dB", gain.wrappedValue)).monospacedDigit().frame(width: 66)
                Spacer(minLength: 20)
                Text("선택한 테이크 지연 보정")
                Stepper(value: latency, in: -500...500, step: 1) {
                    Text(verbatim: String(format: "%+.1f ms", latency.wrappedValue)).monospacedDigit()
                }.fixedSize()
            }
            HStack(spacing: 10) {
                Text("경계 페이드")
                Picker("경계 페이드", selection: $deck.splice.tailFadeMS) {
                    ForEach(SongVocalRetake.Splice.tailFadeChoices, id: \.self) { ms in
                        Text(verbatim: "\(Int(ms)) ms").tag(ms)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("마커가 시작할 때 원래 목소리의 끝 울림을 얼마나 천천히 줄일지예요. 앞 소절 끝이 뚝 끊기면 길게 해 보세요")
                Spacer(minLength: 20)
                Text("공간감 맞추기")
                Slider(value: $deck.splice.roomBlend, in: SongVocalRetake.Splice.roomBlendRange)
                    .frame(maxWidth: 180)
                    .help("집에서 녹음한 마른 목소리에 짧은 울림을 조금 더해 곡의 공간에 가깝게 해요. 0이면 녹음 그대로예요")
                Text(verbatim: "\(Int((deck.splice.roomBlend * 100).rounded()))%").monospacedDigit().frame(width: 44)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("닫기") {
                if deck.takes.isEmpty { model.vocalRetakeMark = nil } else { confirmDiscard = true }
            }
            .buttonStyle(TextButtonStyle(size: 13)).keyboardShortcut(.cancelAction)
            .disabled(busy && !playing)
            Spacer()
            if deck.state == .registering || deck.state == .rendering { ProgressView().controlSize(.small) }
            Button(playing ? String(localized: "재생 멈추기") : String(localized: "반주 + 내 목소리 미리듣기")) {
                if playing { deck.stop() } else { Task { await deck.preview() } }
            }
            .buttonStyle(OutlineButtonStyle(tall: true))
            .disabled(deck.takes.isEmpty || (busy && !playing))
            Button("수정본으로 넣기") { Task { await deck.register(in: model) } }
                .buttonStyle(PrimaryButtonStyle()).disabled(deck.takes.isEmpty || busy)
        }
    }
}
