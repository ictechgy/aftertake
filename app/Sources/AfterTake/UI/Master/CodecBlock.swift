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
            HStack(alignment: .firstTextBaseline) {
                Text("코덱 미리듣기").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                Spacer()
                if model.masterWork == .codec {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("만드는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                } else {
                    let make = Button(model.codec == nil ? String(localized: "만들기") : String(localized: "다시 만들기")) {
                        model.buildCodec()
                    }
                    Group {
                        if model.codec == nil && !stale { make.buttonStyle(PrimaryButtonStyle()) } else { make.buttonStyle(OutlineButtonStyle()) }
                    }
                    .disabled(model.masterWork != nil)
                    .help("완성본을 AAC, Opus, Vorbis로 압축했다 풀어요. 몇 초 걸리고, 완성본은 그대로예요")
                }
            }
            Text("Apple Music, YouTube, Spotify처럼 음원 사이트에서 압축해 재생해도 소리가 찢어지지 않는지 미리 들어 봐요.")
                .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
            if let c = model.codec {
                Card {
                    ForEach(Array(c.versions.enumerated()), id: \.element.id) { i, v in
                        if i > 0 { RowDivider() }
                        row(v, masterTP: c.master_tp)
                    }
                }
                // a ceiling that keeps every decode under full scale: one click, then the 완성본 is made again
                if let s = c.suggested_ceiling, s.isFinite, s < model.masterSettings.ceiling - 0.05 {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Button(String(format: String(localized: "목표 최대치 %@로 낮추기"), MasterSection.tp(s))) {
                            model.setMaster { $0.ceiling = s }
                        }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(model.masterWork != nil)
                        .help("완성본 음량의 최대치를 낮춰 압축본에서 0 dBFS를 넘지 않게 해요. 바꾼 뒤 완성본을 다시 만들어요")
                        Text("압축본의 피크가 목표 최대치를 넘어요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let slot = model.codecPair, model.activeSlot == slot || model.activeSlot == Player.masterSlot {
                    Text("` 키로 완성본과 바꿔 들어요. R 키는 둘의 차이예요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                // why each left-out one is missing: no encoder here, a decode that came back short, or a failure
                ForEach(c.skippedLines, id: \.self) { line in
                    Text(line).font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }


    private func row(_ v: CodecFile.Version, masterTP: Double?) -> some View {
        let slot = model.codecSlot(of: v)
        let heard = slot != nil && model.activeSlot == slot
        let removed = heard && model.hearingRemoved
        let name = AppModel.codecName(v)
        return HStack(alignment: .top, spacing: 10) {
            PlayGlyph(playing: heard && model.isPlaying)
                .fill(Color(heard ? Theme.ink : Theme.sub))
                .frame(width: 9, height: 9)
                .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(AppModel.codecName(v)).font(.system(size: 12.5, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink))
                detail(v, masterTP: masterTP)
            }
            Spacer(minLength: 6)
            if heard && model.isPlaying {
                Text(removed ? String(localized: "차이 듣는 중") : String(localized: "재생 중"))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { heard && !removed ? model.togglePlay() : model.listenCodec(v) }
        .help(help(v))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(heard ? (removed ? String(localized: "\(name), 차이 듣는 중") : String(localized: "\(name), 재생 중")) : name)
    }

    @ViewBuilder private func detail(_ v: CodecFile.Version, masterTP: Double?) -> some View {
        let tp = MasterSection.tp(v.tp)
        VStack(alignment: .leading, spacing: 2) {
            if let t = v.tp, let m = masterTP {
                Text(String(format: String(localized: "최대 %@ · 완성본보다 %@"), tp, String(format: "%+.1f dB", t - m)))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.sub))
            } else {
                Text(verbatim: "\(String(localized: "최대")) \(tp)")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.sub))
            }
            if let pm = v.peak_margin, pm.isFinite {
                // how far this decode's true peak stays under the 완성본's ceiling (negative: past it)
                Text(String(format: String(localized: "목표 최대치까지 여유 %@"), String(format: "%+.1f dB", pm)))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(pm < 0 ? Theme.accentText : Theme.sub))
            }
            if v.overs.count > 0 {
                // samples past full scale: a 16-bit decode clips them there
                HStack(spacing: 8) {
                    Text(String(format: String(localized: "0 dBFS를 넘는 곳 %d곳"), v.overs.count))
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.accentText))
                    ForEach(Array(v.overs.places.prefix(3).enumerated()), id: \.offset) { _, p in
                        Button(Fmt.time(p.first ?? 0)) { model.listenCodec(v, around: p) }
                            .buttonStyle(TextButtonStyle(size: 11, accent: true))
                            .help("이곳을 이 압축본으로 반복해 들어요")
                    }
                }
            } else if let t = v.tp, t >= 0 {
                // under full scale in every sample, but between them it can still clip on playback
                Text("재생 환경에 따라 소리가 잘릴 수 있어요")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.accentText))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func help(_ v: CodecFile.Version) -> String {
        switch v.preset {
        case "apple":
            guard v.encoder == "aac" else { return String(localized: "Apple Music처럼 Apple의 AAC 인코더로 256kbps 압축했어요") }
            let tried = v.tried ?? []
            if tried.isEmpty {
                return String(localized: "Apple Music처럼 AAC 256kbps로 압축했어요. 이 Mac에 Apple 인코더가 없어 FFmpeg 인코더를 썼어요")
            }
            // only a run that failed is "could not compress"; one that came back short or off the clock is not
            return tried.contains { $0.why == "failed" }
                ? String(localized: "Apple Music처럼 AAC 256kbps로 압축했어요. Apple 인코더가 이 곡을 압축하지 못해 FFmpeg 인코더를 썼어요")
                : String(localized: "Apple Music처럼 AAC 256kbps로 압축했어요. Apple 인코더로 만든 소리를 쓸 수 없어 FFmpeg 인코더를 썼어요")
        case "youtube": return String(localized: "YouTube·YouTube Music의 보통 음질과 비슷해요(Opus 128kbps)")
        case "spotify": return String(localized: "Spotify 앱의 보통 음질과 비슷해요(Vorbis 96kbps). 높음이나 무손실은 이보다 깨끗해요")
        default: return ""
        }
    }
}
