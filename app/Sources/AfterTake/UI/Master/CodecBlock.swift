import SwiftUI

extension CodecFile {
    /// The left-out versions, by why: no encoder on this Mac, a decode that came back short, or a failure.
    var skippedLines: [String] {
        let skipped = self.skipped ?? []
        func names(_ match: (String) -> Bool) -> String {
            skipped.filter { match($0.why) }.map { Self.service($0.preset) }.joined(separator: ", ")
        }
        var out: [String] = []
        let none = names { $0 == "encoder" }, short = names { $0 == "short" }, off = names { $0 == "misaligned" }
        let failed = names { !["encoder", "short", "misaligned"].contains($0) }
        if !none.isEmpty { out.append(String(format: String(localized: "이 Mac에서 만들 수 없는 것: %@"), none)) }
        if !short.isEmpty { out.append(String(format: String(localized: "소리가 짧게 돌아와 뺀 것: %@"), short)) }
        if !off.isEmpty { out.append(String(format: String(localized: "시간을 맞출 수 없어 뺀 것: %@"), off)) }
        if !failed.isEmpty { out.append(String(format: String(localized: "압축하다 실패한 것: %@"), failed)) }
        return out
    }

    static func service(_ preset: String) -> String {
        switch preset {
        case "apple": return "Apple Music"
        case "youtube": return "YouTube"
        case "spotify": return "Spotify"
        default: return preset
        }
    }
}

/// 코덱 미리듣기, in the 완성본 panel: the 완성본 through the codecs streaming services use (made by the engine),
/// a row each to hear against the 완성본 at the same spot, with how high each decode's peaks go.
struct CodecBlock: View {
    @ObservedObject var model: AppModel
    let stale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ToolSectionLabel("코덱 미리듣기")
            EasyGroup {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Apple Music · YouTube · Spotify")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                        if model.codec == nil {
                            Text("음원 사이트 압축 후 찢어지지 않는지 들어 봐요")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 6)
                    if model.masterWork == .codec {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.mini)
                            if let job = model.activeJobs.first(where: { $0.kind == .codec }), job.cancellable {
                                Button("취소") { model.cancelJob(job.id) }
                                    .buttonStyle(TextButtonStyle(size: 12))
                            }
                        }
                    } else {
                        let make = Button(model.codec == nil ? String(localized: "만들기") : String(localized: "다시 만들기")) {
                            model.buildCodec()
                        }
                        Group {
                            if model.codec == nil && !stale { make.buttonStyle(PrimaryButtonStyle()) } else { make.buttonStyle(OutlineButtonStyle()) }
                        }
                        .disabled(model.masterWork != nil || stale)
                        .help(stale
                              ? String(localized: "완성본을 먼저 다시 만든 뒤 비교할 수 있어요")
                              : String(localized: "완성본을 AAC, Opus, Vorbis로 압축했다 풀어요. 몇 초 걸리고, 완성본은 그대로예요"))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                if stale {
                    EasyRowLine()
                    Text("완성본을 먼저 다시 만든 뒤 비교할 수 있어요")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(Theme.accentText))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let c = model.codec {
                    ForEach(c.versions, id: \.id) { v in
                        EasyRowLine()
                        row(v, masterTP: c.master_tp)
                    }

                    let hasCeiling = c.suggested_ceiling.map { $0.isFinite && $0 < model.masterSettings.ceiling - 0.05 } ?? false
                    let showHint = model.codecPair.map { model.activeSlot == $0 || model.activeSlot == Player.masterSlot } ?? false
                    let skipped = c.skippedLines
                    let prevLine = Self.previousSummaryLine(c, currentCeiling: model.master?.loudness.ceiling ?? model.masterSettings.ceiling)
                    if hasCeiling || showHint || !skipped.isEmpty || prevLine != nil {
                        EasyRowLine()
                        VStack(alignment: .leading, spacing: 8) {
                            if let prevLine {
                                Text(prevLine)
                                    .font(.system(size: 12).monospacedDigit())
                                    .foregroundStyle(Color(Theme.sub))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .smokeHook("Codec.PreviousSummary", text: prevLine)
                            }
                            if let s = c.suggested_ceiling, s.isFinite, s < model.masterSettings.ceiling - 0.05 {
                                let lowerTitle = String(format: String(localized: "목표 최대치 %@로 낮추기"), MasterSection.tp(s))
                                VStack(alignment: .leading, spacing: 4) {
                                    Button(lowerTitle) {
                                        model.setMaster { $0.ceiling = s }
                                    }
                                    .buttonStyle(OutlineButtonStyle())
                                    .smokeHook("Codec.LowerCeiling", text: lowerTitle)
                                    .disabled(model.masterWork != nil)
                                    .help("완성본 음량의 최대치를 낮춰 압축본에서 0 dBFS를 넘지 않게 해요. 바꾼 뒤 완성본을 다시 만들어요")
                                    Text("압축본의 피크가 목표 최대치를 넘어요.")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Color(Theme.sub))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            if showHint {
                                Text("` 키로 완성본과 바꿔 들어요. R 키는 둘의 차이예요.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color(Theme.sub))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            ForEach(skipped, id: \.self) { line in
                                Text(line)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color(Theme.sub))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func row(_ v: CodecFile.Version, masterTP: Double?) -> some View {
        let slot = model.codecSlot(of: v)
        let heard = slot != nil && model.activeSlot == slot
        let removed = heard && model.hearingRemoved
        let name = AppModel.codecName(v)
        let peakHot = v.overs.count > 0 || (v.tp.map { $0 >= 0 } ?? false)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                PlayGlyph(playing: heard && model.isPlaying)
                    .fill(Color(heard ? Theme.waveNow : Theme.sub))
                    .frame(width: 9, height: 9)
                    .frame(width: 14, height: 14)
                Text(name)
                    .font(.system(size: 13.5, weight: heard ? .semibold : .medium))
                    .foregroundStyle(Color(Theme.ink))
                if heard && model.isPlaying {
                    Text(removed ? String(localized: "차이 듣는 중") : String(localized: "재생 중"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(Theme.waveNow))
                }
                Spacer(minLength: 6)
                ToolBadge(text: MasterSection.tp(v.tp), monospaced: true, tint: peakHot ? Theme.accentText : nil)
            }
            detail(v, masterTP: masterTP)
                .padding(.leading, 22)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { heard && !removed ? model.togglePlay() : model.listenCodec(v) }
        .help(help(v))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(heard ? (removed ? String(localized: "\(name), 차이 듣는 중") : String(localized: "\(name), 재생 중")) : name)
    }

    @ViewBuilder private func detail(_ v: CodecFile.Version, masterTP: Double?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let t = v.tp, let m = masterTP {
                let delta = String(format: "%+.1f dB", t - m)
                if let pm = v.peak_margin, pm.isFinite {
                    Text(verbatim: "\(delta) · \(String(format: String(localized: "목표 최대치까지 여유 %@"), String(format: "%+.1f dB", pm)))")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Color(pm < 0 ? Theme.accentText : Theme.sub))
                } else {
                    Text(String(format: String(localized: "완성본보다 %@"), delta))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Color(Theme.sub))
                }
            } else if let pm = v.peak_margin, pm.isFinite {
                Text(String(format: String(localized: "목표 최대치까지 여유 %@"), String(format: "%+.1f dB", pm)))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Color(pm < 0 ? Theme.accentText : Theme.sub))
            }
            let maxDur = (model.master?.duration).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? model.duration
            let safeTime: (Double) -> Bool = { $0.isFinite && $0 >= 0 && (maxDur <= 0 || $0 <= maxDur + 1.0) }
            if v.overs.count > 0 {
                let validPlaces = Array(v.overs.places.filter { $0.first.map(safeTime) ?? false }.prefix(3))
                HStack(spacing: 8) {
                    Text(String(format: String(localized: "0 dBFS를 넘는 곳 %d곳"), v.overs.count))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Color(Theme.accentText))
                    ForEach(Array(validPlaces.enumerated()), id: \.offset) { idx, p in
                        let label = Fmt.time(p.first ?? 0)
                        Button(label) { model.listenCodec(v, around: p) }
                            .buttonStyle(TextButtonStyle(size: 12, accent: true))
                            .smokeHook("Codec.Peak.\(v.preset)_\(idx)", text: label)
                            .help("이곳을 이 압축본으로 반복해 들어요")
                    }
                }
            } else if let tps = v.tp_peaks, !tps.isEmpty {
                let validPeaks = Array(tps.filter { safeTime($0.at) }.prefix(3))
                if !validPeaks.isEmpty {
                    HStack(spacing: 8) {
                        Text(String(format: String(localized: "목표 최대치를 넘는 곳 %d곳"), tps.count))
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(Color(Theme.accentText))
                        ForEach(Array(validPeaks.enumerated()), id: \.offset) { idx, p in
                            let label = Fmt.time(p.at)
                            Button(label) { model.listenCodec(v, around: [p.at, p.at]) }
                                .buttonStyle(TextButtonStyle(size: 12, accent: true))
                                .smokeHook("Codec.Peak.\(v.preset)_\(idx)", text: label)
                                .help("이곳을 이 압축본으로 반복해 들어요")
                        }
                    }
                }
            } else if let t = v.tp, t >= 0 {
                Text("재생 환경에 따라 소리가 잘릴 수 있어요")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.accentText))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func previousSummaryLine(_ codec: CodecFile, currentCeiling: Double) -> String? {
        guard let prev = codec.previous_summary else { return nil }
        let nowWorst = codec.versions.compactMap(\.tp).filter(\.isFinite).max()
        var parts: [String] = []
        if let oldCeil = prev.ceiling, oldCeil.isFinite, abs(oldCeil - currentCeiling) > 0.05 {
            parts.append(String(format: String(localized: "최대치 %@ → %@"), MasterSection.tp(oldCeil), MasterSection.tp(currentCeiling)))
        }
        if let oldWorst = prev.worst_tp, oldWorst.isFinite, let nowWorst {
            parts.append(String(format: String(localized: "코덱 최고 %@ → %@"), MasterSection.tp(oldWorst), MasterSection.tp(nowWorst)))
        }
        guard !parts.isEmpty else { return nil }
        return String(format: String(localized: "이전 비교: %@"), parts.joined(separator: " · "))
    }

    private func help(_ v: CodecFile.Version) -> String {
        switch v.preset {
        case "apple":
            guard v.encoder == "aac" else { return String(localized: "Apple Music처럼 Apple의 AAC 인코더로 256kbps 압축했어요") }
            let tried = v.tried ?? []
            if tried.isEmpty {
                return String(localized: "Apple Music처럼 AAC 256kbps로 압축했어요. 이 Mac에 Apple 인코더가 없어 FFmpeg 인코더를 썼어요")
            }
            return tried.contains { $0.why == "failed" }
                ? String(localized: "Apple Music처럼 AAC 256kbps로 압축했어요. Apple 인코더가 이 곡을 압축하지 못해 FFmpeg 인코더를 썼어요")
                : String(localized: "Apple Music처럼 AAC 256kbps로 압축했어요. Apple 인코더로 만든 소리를 쓸 수 없어 FFmpeg 인코더를 썼어요")
        case "youtube": return String(localized: "YouTube·YouTube Music의 보통 음질과 비슷해요(Opus 128kbps)")
        case "spotify": return String(localized: "Spotify 앱의 보통 음질과 비슷해요(Vorbis 96kbps). 높음이나 무손실은 이보다 깨끗해요")
        default: return ""
        }
    }
}
