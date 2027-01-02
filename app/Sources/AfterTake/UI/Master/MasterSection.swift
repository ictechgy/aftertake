import SwiftUI

/// 완성본: the fixed versions chosen on the markers put together into one song (by the engine), then the
/// song-wide pass and loudness. Listen to it like a fixed version, then export a folder for release.
struct MasterSection: View {
    @ObservedObject var model: AppModel
    @State private var showAllChosen = false

    var body: some View {
        let chosen = model.chosenFixes
        let stale = model.masterOutOfDate
        let notes = notes(stale)
        VStack(alignment: .leading, spacing: 14) {
            heroCard(chosen: chosen, stale: stale)
                .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.masterHero: $0] }

            if !notes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(notes, id: \.self) { t in
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(Theme.accentText))
                                .padding(.top, 2)
                            Text(t)
                                .font(.system(size: 12))
                                .foregroundStyle(Color(Theme.ink))
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(Theme.accent).opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(Theme.accent).opacity(0.25), lineWidth: 1))
            }

            if !chosen.isEmpty {
                let visibleChosen = (showAllChosen || chosen.count <= 3) ? chosen : Array(chosen.prefix(2))
                VStack(alignment: .leading, spacing: 6) {
                    ToolSectionLabel("반영된 수정본 \(chosen.count)개")
                    EasyGroup {
                        ForEach(Array(visibleChosen.enumerated()), id: \.element.mark.id) { i, f in
                            if i > 0 { EasyRowLine() }
                            Button { model.selectMark(f.mark.id) } label: {
                                HStack(alignment: .center, spacing: 10) {
                                    NumberPin(number: f.number, done: false, color: Theme.kind(f.mark.kind))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(model.describe(f.mark))
                                            .font(.system(size: 13.5, weight: .medium))
                                            .foregroundStyle(Color(Theme.ink))
                                            .lineLimit(1)
                                        Text(f.candidate.map { model.title(of: $0) } ?? String(localized: "삭제된 수정본"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(Color(f.candidate == nil ? Theme.accentText : Theme.sub))
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    Chevron()
                                        .stroke(Color(Theme.sub).opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                                        .frame(width: 6, height: 9)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("클릭하면 이 마커를 열어요")
                        }
                        if chosen.count > 3 {
                            EasyRowLine()
                            Button {
                                withAnimation(.easeOut(duration: 0.16)) { showAllChosen.toggle() }
                            } label: {
                                Text(showAllChosen ? String(localized: "접기") : String(localized: "전체 \(chosen.count)개 보기"))
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(Color(Theme.textButton))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    ToolSectionLabel("곡 전체 다듬기")
                    EasyGroup {
                        switchRow(String(localized: "전체 배경 잡음 정리"), String(localized: "미세한 배경 잡음을 줄여요"),
                                  on: model.masterSettings.denoise) { v in model.setMaster { $0.denoise = v } }
                        EasyRowLine()
                        switchRow(String(localized: "날카로운 고음 부드럽게"), String(localized: "자극적인 고음을 부드럽게 낮춰요"),
                                  on: model.masterSettings.soften) { v in model.setMaster { $0.soften = v } }
                        EasyRowLine()
                        switchRow(String(localized: "차가운 쇠맛·기계음 다듬기"), String(localized: "거친 고역과 스테레오 지글거림을 정돈해요"),
                                  on: model.masterSettings.polish) { v in model.setMaster { $0.polish = v } }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    ToolSectionLabel("전체 음량 맞추기")
                    let lm = model.masterSettings.normalized().loudness_mode
                    let modeSubtitle: String = switch lm {
                    case "loudnorm_dynamic":
                        String(format: String(localized: "음원·방송 표준 방식 · 최고 %@를 넘지 않게 맞춰요"), Self.tp(model.masterSettings.ceiling))
                    case "true_peak_limit":
                        String(format: String(localized: "자연스럽게 크기 키움 · 최고 %@에서 찢어지지 않게 막아줘요"), Self.tp(model.masterSettings.ceiling))
                    default:
                        String(format: String(localized: "원곡 느낌 그대로 크기만 맞춤 · 최고 %@"), Self.tp(model.masterSettings.ceiling))
                    }
                    EasyGroup {
                        switchRow(String(format: String(localized: "목표 음량 %@로 맞추기"), Self.lufs(model.masterSettings.target)),
                                  modeSubtitle,
                                  on: model.masterSettings.loudness) { v in model.setMaster { $0.loudness = v } }
                        if model.masterSettings.loudness {
                            EasyRowLine()
                            loudnessMode(lm)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                        }
                    }
                }
            }
            .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.masterPolish: $0] }

            if model.master != nil {
                CodecBlock(model: model, stale: stale)
            }

            EasyGroup {
                ToolActionRow(
                    symbol: "checklist",
                    title: "발매 전 점검표…",
                    subtitle: "음량·라이선스·클리핑 최종 확인"
                ) {
                    model.showReleaseChecklist = true
                }
            }
        }
    }

    @ViewBuilder
    private func heroCard(chosen: [(number: Int, mark: Mark, candidate: Candidate?)], stale: Bool) -> some View {
        EasyGroup {
            VStack(alignment: .leading, spacing: 12) {
                if let m = model.master {
                    let heard = model.activeSlot == Player.masterSlot
                    Button { model.masterRowTapped() } label: {
                        HStack(spacing: 10) {
                            ZStack {
                                Circle()
                                    .fill(Color(heard ? Theme.waveNow : Theme.lane))
                                    .frame(width: 32, height: 32)
                                if !heard {
                                    Circle().strokeBorder(Color(Theme.hairline), lineWidth: 1).frame(width: 32, height: 32)
                                }
                                PlayGlyph(playing: heard && model.isPlaying)
                                    .fill(Color(heard ? Theme.primaryInk : Theme.ink))
                                    .frame(width: 10, height: 10)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("완성본")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(Color(Theme.ink))
                                Text(heard && model.isPlaying
                                     ? String(localized: "재생 중 · ` 키로 원본과 비교")
                                     : String(localized: "눌러서 들어 보기 · ` 키로 비교"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color(Theme.sub))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            ToolBadge(
                                text: stale ? String(localized: "다시 만들기 필요") : String(localized: "최신"),
                                tint: stale ? Theme.accentText : Theme.waveNow
                            )
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("클릭하면 완성본을 들어요. ` 키로 원본과 바꿔 들어요")

                    HStack(spacing: 6) {
                        ToolBadge(text: Fmt.clock(m.duration), monospaced: true)
                        ToolBadge(text: Self.lufs(m.loudness.after.i), monospaced: true)
                        ToolBadge(text: Self.tp(m.loudness.after.tp), monospaced: true)
                    }

                    if heard {
                        HStack(spacing: 8) {
                            Text(model.loudnessMatch ? String(localized: "원본 크기 맞춤") : String(localized: "실제 크기"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color(Theme.sub))
                            Spacer(minLength: 6)
                            Button(model.loudnessMatch ? String(localized: "실제 크기로") : String(localized: "원본 크기에 맞추기")) {
                                model.loudnessMatch.toggle()
                            }
                            .buttonStyle(TextButtonStyle(size: 12))
                            .help("음량 맞춰 비교하기(보기 메뉴)를 켜고 꺼요. 켜면 크기 차이 없이 소리만 비교해요")
                        }
                    }

                    masterDiagnostics(m)
                } else {
                    HStack(alignment: .top, spacing: 10) {
                        ToolIconBadge(symbol: "sparkles")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("완성본 만들기")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(Color(Theme.ink))
                            Text(chosen.isEmpty
                                 ? String(localized: "원본에 전체 다듬기와 음량을 적용해요")
                                 : String(localized: "선택한 수정본 \(chosen.count)개를 한 곡으로 합쳐요"))
                                .font(.system(size: 12.5))
                                .foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                VStack(spacing: 8) {
                    if model.masterWork != nil {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(model.masterWork == .exporting ? "내보내는 중…" : model.masterWork == .codec ? "코덱 미리듣기 만드는 중…" : "만드는 중…")
                                .font(.system(size: 13))
                                .foregroundStyle(Color(Theme.sub))
                            if let job = model.activeJobs.first(where: { [.master, .export, .codec].contains($0.kind) }), job.cancellable {
                                Button("취소") { model.cancelJob(job.id) }
                                    .buttonStyle(TextButtonStyle(size: 12.5))
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: Easy.button)
                    } else {
                        Button(model.master == nil ? String(localized: "미리듣기 만들기") : String(localized: "다시 만들기")) {
                            model.buildMaster()
                        }
                        .buttonStyle(EasyButtonStyle(kind: (model.master == nil || stale) ? .primary : .plain, wide: true))
                        .help("선택한 수정본을 합치고 곡 전체 다듬기와 음량을 적용해 여기서 먼저 들어 봐요. 원본은 그대로예요")
                    }

                    Button("고친 곡 저장…") { model.showSaveSheet = true }
                        .buttonStyle(EasyButtonStyle(kind: (model.master != nil && !stale) ? .primary : .plain, wide: true))
                        .disabled(model.masterWork != nil)
                        .help("원하는 형식과 폴더를 골라 완성한 곡을 파일로 저장해요 (⌘S)")
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)

            if let e = model.lastExport {
                EasyRowLine()
                HStack(spacing: 8) {
                    Text("내보낸 곳: \(e.lastPathComponent)")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([e]) }
                        .buttonStyle(TextButtonStyle(size: 12))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    @ViewBuilder
    private func masterDiagnostics(_ m: MasterFile) -> some View {
        let usedDynamic = m.loudness.effective_mode == "loudnorm_dynamic"
        let usedLimited = m.loudness.effective_mode == "true_peak_limit"
        let hasLine = m.loudness.on && Self.loudnessLine(m.loudness) != nil
        let dynFallback = m.loudness.on && m.loudness.mode == "loudnorm_dynamic" && m.loudness.effective_mode == "gain"
        let missedTarget = m.loudness.on && (usedDynamic || usedLimited) && m.loudness.target_met == false
        let peakStopped = m.loudness.on && !usedDynamic && !usedLimited && m.loudness.stopped_by_peak
        let lowBad = (m.diagnostics?.low_corr).map { $0 < 0 } ?? false
        let clips = m.diagnostics?.clip_runs ?? 0
        if hasLine || dynFallback || missedTarget || peakStopped || lowBad || clips > 0 {
            VStack(alignment: .leading, spacing: 4) {
                if m.loudness.on, let line = Self.loudnessLine(m.loudness) {
                    Text(line)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if dynFallback {
                    Text("다이내믹으로 맞추지 못해 음량 맞춤(리미터 없음)으로 만들었어요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if missedTarget {
                    Text(String(format: String(localized: "목표 음량에 닿지 못하고 %@로 만들었어요."), Self.lufs(m.loudness.after.i)))
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                } else if peakStopped {
                    let maxDur = (m.duration.isFinite && m.duration > 0) ? m.duration : model.duration
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(format: String(localized: "피크가 %@에 닿아 %@에서 멈췄어요. 리미터는 쓰지 않아요."),
                                    Self.tp(m.loudness.ceiling), Self.lufs(m.loudness.after.i)))
                            .font(.system(size: 12))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        if let pt = m.diagnostics?.peak_time_s, pt.isFinite, pt >= 0, (maxDur <= 0 || pt <= maxDur + 1.0) {
                            HStack(spacing: 6) {
                                Text("가장 높은 곳")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Color(Theme.sub))
                                Button(Fmt.time(pt)) { model.listenMaster(around: pt) }
                                    .buttonStyle(TextButtonStyle(size: 12, accent: true))
                                    .smokeHook("Master.PlainPeak", text: Fmt.time(pt))
                                    .help("이곳을 완성본으로 반복해 들어요")
                            }
                        }
                    }
                }
                if usedLimited {
                    let maxDur = (m.duration.isFinite && m.duration > 0) ? m.duration : model.duration
                    let safeTime: (Double) -> Bool = { $0.isFinite && $0 >= 0 && (maxDur <= 0 || $0 <= maxDur + 1.0) }
                    let peaks: [MasterFile.PeakMoment] = {
                        if let gp = m.loudness.gr_peaks {
                            let filtered = Array(gp.filter { safeTime($0.at) }.prefix(3))
                            if !filtered.isEmpty { return filtered }
                        }
                        if let t = m.loudness.max_gr_time_s, safeTime(t) {
                            return [MasterFile.PeakMoment(at: t, db: m.loudness.max_gr_db)]
                        }
                        return []
                    }()
                    if !peaks.isEmpty {
                        HStack(spacing: 8) {
                            Text("가장 많이 눌린 곳")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(Theme.sub))
                            ForEach(Array(peaks.enumerated()), id: \.offset) { idx, p in
                                Button(Fmt.time(p.at)) { model.listenMaster(around: p.at) }
                                    .buttonStyle(TextButtonStyle(size: 12, accent: true))
                                    .smokeHook("Master.GrPeak.\(idx)", text: Fmt.time(p.at))
                                    .help("이곳을 완성본으로 반복해 들어요")
                            }
                        }
                    }
                }
                if let low = m.diagnostics?.low_corr, low < 0 {
                    Text(String(format: String(localized: "저역(120Hz↓) 스테레오 위상이 반대(상관계수 %.2f)예요 — 모노 기기에서 힘이 빠질 수 있어요."), low))
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if clips > 0 {
                    Text(String(format: String(localized: "파형이 연속으로 깎인 클리핑 구간이 %lld곳 있어요."), clips))
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    static let debugOpen = AppModel.debugRun && ProcessInfo.processInfo.environment["AFTERTAKE_MASTER"] == "1"

    static func lufs(_ v: Double?) -> String { v.map { String(format: "%.1f LUFS", $0) } ?? "– LUFS" }
    static func tp(_ v: Double?) -> String { v.map { String(format: "%.1f dBTP", $0) } ?? "– dBTP" }

    /// The engine's notes about this 완성본, in words (unchosen markers are counted from what is open now).
    private func notes(_ stale: Bool) -> [String] {
        var out: [String] = []
        let unchosen = model.unchosenMarks
        if !unchosen.isEmpty {
            out.append(String(localized: "수정본이 있지만 선택하지 않은 마커 \(Self.list(unchosen)): 원본 그대로 들어가요"))
        }
        if !model.staleChosenMarkNumbers.isEmpty {
            out.append(String(localized: "마커 \(Self.list(model.staleChosenMarkNumbers))의 위치나 설정이 바뀌어 고른 이펙트 수정본을 다시 만들어야 해요"))
        }
        guard let m = model.master, !stale else { return out }
        for w in m.warnings {
            let ms = Self.list(w.marks)
            switch w.key {
            case "missing": out.append(String(localized: "마커 \(ms)에서 선택한 수정본이 지워져서 빠졌어요"))
            case "melody": out.append(String(localized: "마커 \(ms)의 수정본은 멜로디가 바뀌었을 수 있어요"))
            case "base" where w.marks.count == 2:
                out.append(String(localized: "마커 \(String(w.marks[0]))의 수정본은 마커 \(String(w.marks[1]))에서 고르지 않은 수정본 위에 만들어졌어요. 그 수정본은 들어가지 않아요"))
            case "loose": out.append(String(localized: "마커 \(ms)의 수정본은 마커 없는 수정본 위에 만들어졌어요. 그 곡 전체 처리는 들어가지 않아요"))
            case "remade": out.append(String(localized: "마커 \(ms)의 수정본이 바탕으로 쓴 수정본이 지워졌거나 다시 만들어졌어요. 다시 만들어 주세요"))
            case "overlap":
                out.append(String(localized: "마커 \(ms)의 수정이 같은 곳(\(Fmt.time(w.at?.first ?? 0)))을 바꿔요. 둘 다 들어가요"))
            case "combined":
                out.append(String(localized: "수정본을 합친 곳(\(Fmt.time(w.at?.first ?? 0)))에서 멜로디가 바뀌었을 수 있어요"))
            default: break
            }
        }
        return out
    }

    static func list(_ ns: [Int]) -> String { ns.map(String.init).joined(separator: ", ") }

    static func lu(_ v: Double?) -> String { v.map { String(format: "%.1f LU", $0) } ?? "– LU" }

    /// How a built 완성본's loudness was made, when the engine says: "다이내믹 (2-pass EBU R128) · LRA 9.1 → 7.0 LU".
    static func loudnessLine(_ l: MasterFile.Loudness) -> String? {
        guard let mode = l.effective_mode else { return nil }
        let name: String = switch mode {
        case "loudnorm_dynamic": String(localized: "다이내믹 (2-pass EBU R128)")
        case "true_peak_limit": String(localized: "투명 리미터 (트루피크)")
        default: String(localized: "음량 맞춤 (리미터 없음)")
        }
        var parts = [name]
        if mode == "true_peak_limit", let gr = l.max_gr_db {
            parts.append(String(format: String(localized: "최대 감쇠 −%.1f dB"), gr))
        }
        if l.lra_before != nil || l.lra_after != nil {
            parts.append("LRA \(lu(l.lra_before)) → \(lu(l.lra_after))")
        }
        return parts.joined(separator: " · ")
    }

    /// 음량 방식: plain gain (no limiter), 4x lookahead true-peak limiter, or EBU R128 loudnorm dynamic 2-pass.
    @ViewBuilder private func loudnessMode(_ lm: String) -> some View {
        let items = [("gain", String(localized: "크기만 조절")),
                     ("true_peak_limit", String(localized: "피크 넘침 방지")),
                     ("loudnorm_dynamic", String(localized: "스트리밍 표준"))]
        let dynamic = lm == "loudnorm_dynamic"
        let mode = Binding(get: { lm },
                           set: { v in model.setMaster { $0.loudness_mode = v } })
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                Segmented(items: items, selection: mode, compact: true).fixedSize()
                Picker("", selection: mode) {
                    ForEach(items, id: \.0) { Text($0.1).tag($0.0) }
                }
                .labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
            }
            .disabled(model.masterWork != nil)
            .help("음량 맞춤: 크기만 바꿔요(리미터 없음). 투명 리미터: 4배 트루피크 룩어헤드로 구간 펌핑 없이 목표 음량을 맞춰요. 다이내믹: FFmpeg loudnorm을 두 번 돌려 LRA까지 맞춰요")
            if dynamic {
                let lra = model.masterSettings.normalized().lra
                Stepper(value: Binding(get: { lra }, set: { v in model.setMaster { $0.lra = (min(20, max(1, v)) * 10).rounded() / 10 } }),
                        in: 1...20, step: 1) {
                    Text(String(format: String(localized: "음량 범위(LRA) %@"), Self.lu(lra)))
                        .font(.system(size: 12).monospacedDigit()).foregroundStyle(Color(Theme.sub))
                }
                .controlSize(.small)
                .disabled(model.masterWork != nil)
                .help("작을수록 조용한 곳과 큰 곳의 차이를 줄여요. 기본 11 LU")
            }
        }
    }

    private func switchRow(_ name: String, _ hint: String, on: Bool, set: @escaping (Bool) -> Void) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 13.5, weight: on ? .semibold : .medium))
                    .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
                Text(hint)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(get: { on }, set: set))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .disabled(model.masterWork != nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(on ? String(localized: "\(name), 켜짐") : String(localized: "\(name), 꺼짐"))
    }
}
