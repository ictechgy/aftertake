import AfterTakeCore
import Foundation

/// What a marked place sounds like, in the words of someone who hears it (쉽게 다듬기, 2026-12-13). Each one that the
/// app can treat is one effect card. 가사·발음 and 멜로디 offer a vocal retake or a Suno memo
/// so nobody runs a noise filter over a line they wanted sung differently.
enum EasySound: String, CaseIterable, Identifiable {
    case hiss, click, tone, sibilant, metallic, lyrics, melody, unsure
    var id: String { rawValue }

    var label: String {
        switch self {
        case .hiss: return String(localized: "쉬— 하는 잡음")
        case .click: return String(localized: "톡, 틱 튀는 소리")
        case .tone: return String(localized: "삐— 하고 울리는 소리")
        case .sibilant: return String(localized: "ㅅ 소리가 따가워요")
        case .metallic: return String(localized: "차갑고 쇳소리 같아요")
        case .lyrics: return String(localized: "가사나 발음이 이상해요")
        case .melody: return String(localized: "멜로디가 마음에 안 들어요")
        case .unsure: return String(localized: "잘 모르겠어요")
        }
    }

    /// The sound in two or three words, for the label over its place on the waveform.
    var short: String? {
        switch self {
        case .hiss: return String(localized: "쉬— 잡음")
        case .click: return String(localized: "튀는 소리")
        case .tone: return String(localized: "울리는 소리")
        case .sibilant: return String(localized: "ㅅ 소리")
        case .metallic: return String(localized: "쇳소리")
        case .lyrics: return String(localized: "가사")
        case .melody: return String(localized: "멜로디")
        case .unsure: return nil
        }
    }

    /// The card that treats it; nil for what is not treated here and for 잘 모르겠어요 (the marker's usual cards).
    var card: CardKind? {
        switch self {
        case .hiss: return .denoise
        case .click: return .declick
        case .tone: return .tonal
        case .sibilant: return .deess
        case .metallic: return .deshimmer
        case .lyrics, .melody, .unsure: return nil
        }
    }

    /// Not a sound to turn down: the line has to be sung again, which only Suno can do.
    var outside: Bool { self == .lyrics || self == .melody }

    /// What a fixed version made with this card did, said the way it is heard.
    static func made(_ k: CardKind) -> String {
        switch k {
        case .denoise: return String(localized: "쉬— 하는 잡음을 줄여 봤어요")
        case .declick: return String(localized: "톡 튀는 소리를 줄여 봤어요")
        case .tonal: return String(localized: "삐— 하는 소리를 줄여 봤어요")
        case .deess: return String(localized: "따가운 ㅅ 소리를 줄여 봤어요")
        case .deshimmer, .dyneq, .eq: return String(localized: "날카로운 소리를 줄여 봤어요")
        case .attenuate: return String(localized: "튀는 소리를 줄여 봤어요")
        case .warmth: return String(localized: "차가운 소리를 덜어 봤어요")
        case .pitch: return String(localized: "음 높이를 맞춰 봤어요")
        }
    }
}

extension AppModel {
    /// The least the easy side repeats at a marker (seconds): shorter places are heard with what is around them.
    static let easyLoop = 3.0
    /// 약하게 / 알맞게 / 세게 as the cards' amount (defaultChain's numbers).
    static func easyFactor(_ a: MarkAmount) -> Double { a == .soft ? 0.3 : a == .hard ? 0.8 : 0.5 }

    /// A stretch dragged over the easy side's waveform: the marker over it, opened and repeated on the original,
    /// with the question of what the sound is. The only way to mark a place there since 2026-12-13: first it was a
    /// 여기가 거슬려요 button marking the last 5 s heard; the owner asked for dragging ("간단한 버전에서도 드래그
    /// 형태였음 좋겠어") and then to drop the button ("여기가 거슬려요 버튼은 없애도 되지 않아?").
    func markRange(_ r: ClosedRange<Double>) {
        guard files != nil, duration > 0 else { return }
        let start = max(0, r.lowerBound), end = min(duration, r.upperBound)
        guard end - start > 0.05 else {
            if end - start > 0.005 {
                selection = start...end
                selectionBand = nil
                seek(start)
                selectionChanged()
                status = String(localized: "50ms 이하 구간은 선택만 했어요. 마커로 만들려면 M을 누르세요")
            }
            return
        }
        selection = start...end
        selectionBand = nil
        let before = Set(marks.map(\.id))
        addMark()
        guard let m = selectedMark else { return }
        // which kind it is comes from the sound picked next; until then it is a noise marker like any other
        if !before.contains(m.id), m.kind != .noise { updateMark(m.id) { $0.kind = .noise } }
        listen(to: nil, at: m.id)
    }

    /// The marker's range a step earlier, or reaching further back (when the press came late).
    func easyNudge(_ markID: String, earlier: Bool) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        if earlier {
            let d = min(2, m.start)
            guard d > 0.01 else { return }
            updateMark(markID) { $0.start -= d; $0.end -= d }
        } else {
            let d = min(3, m.start)
            guard d > 0.01 else { return }
            updateMark(markID) { $0.start -= d }
        }
        listen(to: nil, at: markID)
    }

    /// A marker said to be something this app does not change (the line sung again): which one.
    func easyOutside(_ m: Mark) -> EasySound? {
        if m.kind == .melody || m.kind == .beat { return .melody }
        if m.kind == .other, m.note == EasySound.lyrics.label { return .lyrics }
        return nil
    }

    /// Return from 가사/멜로디 to sound picking as a single ⌘Z undo step. Only the app's own sound label
    /// (an `EasySound` label in the current language) is taken off the memo: words the user wrote stay.
    func clearEasyOutside(_ markID: String) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        let trimmed = m.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let autoLabel = trimmed.isEmpty || EasySound.allCases.map(\.label).contains(trimmed)
        let next = EasyMarkSnapshot(kind: .noise, amount: m.amount, chain: nil, note: autoLabel ? "" : m.note, baseline: nil)
        applyEasySnapshot(markID, to: next, render: false, actionName: String(localized: "소리 바꾸기"))
    }

    enum VocalRetakeReadiness: Equatable {
        case ready, needsRange, splitting, needsSplit
    }

    func vocalRetakeReadiness(for mark: Mark) -> VocalRetakeReadiness {
        if mark.isPoint { return .needsRange }
        if splittingStems { return .splitting }
        if SongVocalRetake.Split(stems, audioHash: meta?.audio_sha256) == nil { return .needsSplit }
        return .ready
    }

    func sunoMemo(for mark: Mark, sound: EasySound? = nil) -> String {
        let detail = sound?.label ?? Self.memoTitle(mark) ?? mark.kind.label
        return mark.anchor == nil
            ? String(localized: "\(Fmt.clock(mark.start))쯤: \(detail)")
            : String(localized: "\(Fmt.clock(mark.start))쯤, \(describe(mark)): \(detail)")
    }

    enum EasyStrengthState: Equatable {
        case none
        case outside(EasySound)
        case preset(MarkAmount)
        case custom
    }

    static func scaledChain(_ base: [ChainCard], from baseAmount: MarkAmount, to level: MarkAmount) -> [ChainCard] {
        guard level != baseAmount else { return base }
        let ratio = easyFactor(level) / easyFactor(baseAmount)
        return base.map { c in
            guard c.on, c.kind != CardKind.pitch.rawValue else { return c }
            var c = c
            c.amount = (min(1, max(0.05, c.amount * ratio)) * 100).rounded() / 100
            return c
        }
    }

    static func easyPresetBaseline(for m: Mark, sound: EasySound) -> [ChainCard] {
        var probe = m
        probe.kind = .noise
        probe.chain = nil
        probe.amount = .normal
        var chain = defaultChain(for: probe)
        if let k = sound.card {
            chain = chain.map { var c = $0; c.on = c.kind == k.rawValue; return c }
        }
        return chain
    }

    static func isSingleNonPitchChain(_ chain: [ChainCard]) -> Bool {
        let active = chain.filter(\.isActive)
        return active.count == 1
            && active[0].kind != CardKind.pitch.rawValue
            && active[0].ref == nil
            && active[0].offset == nil
    }

    func resolvedStrengthBaseline(for m: Mark) -> StrengthBaseline? {
        guard let chain = m.chain else { return nil }
        if let b = strengthBaselines[m.id],
           b.harmonics == m.harmonics, b.stem == m.stem,
           Self.scaledChain(b.chain, from: b.baseAmount, to: m.amount) == chain {
            return b
        }
        if m.harmonics == nil, m.stem == nil, m.kind == .noise {
            for s in [EasySound.hiss, .click, .tone, .sibilant, .metallic, .unsure] {
                let base = Self.easyPresetBaseline(for: m, sound: s)
                if Self.isSingleNonPitchChain(base),
                   Self.scaledChain(base, from: .normal, to: m.amount) == chain {
                    return StrengthBaseline(baseAmount: .normal, chain: base, harmonics: nil, stem: nil)
                }
            }
        }
        if m.harmonics == nil, let findings = checkup?.findings {
            for f in findings where f.isPlace {
                guard let fs = f.start, let fe = f.end,
                      abs(fs - m.start) < 0.01, abs(fe - m.end) < 0.01 else { continue }
                let expectedStem: String? = (f.from_mix != true && f.pitch != nil)
                    ? f.pitch_part.flatMap { part in fixableStems.contains(where: { $0.part == part }) ? part : nil }
                    : nil
                guard m.stem == expectedStem else { continue }
                let proposed = f.chain ?? []
                let fChain = CardKind.allCases.map { k in proposed.first { $0.kind == k.rawValue } ?? Self.missingCard(k) }
                if Self.isSingleNonPitchChain(fChain),
                   Self.scaledChain(fChain, from: .normal, to: m.amount) == chain {
                    return StrengthBaseline(baseAmount: .normal, chain: fChain, harmonics: m.harmonics, stem: m.stem)
                }
            }
        }
        return nil
    }

    func strengthState(for m: Mark) -> EasyStrengthState {
        if let out = easyOutside(m) { return .outside(out) }
        if m.chain == nil { return .none }
        if resolvedStrengthBaseline(for: m) != nil { return .preset(m.amount) }
        return .custom
    }

    /// The sound was named: turn on its card at the marker's strength and make the fixed version; or, for what is
    /// Suno's to redo, only say so on the marker. Recorded as one ⌘Z undo step.
    func easyFix(_ markID: String, _ sound: EasySound) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        let named = EasySound.allCases.map(\.label)
        let rename = m.note.isEmpty || named.contains(m.note)
        let nextNote = rename ? (sound == .unsure ? "" : sound.label) : m.note
        if sound.outside {
            let next = EasyMarkSnapshot(
                kind: sound == .melody ? .melody : .other,
                amount: m.amount,
                chain: nil,
                note: nextNote,
                baseline: nil
            )
            applyEasySnapshot(markID, to: next, render: false, actionName: String(localized: "소리 바꾸기"))
            return
        }
        let base = Self.easyPresetBaseline(for: m, sound: sound)
        let baseline = StrengthBaseline(baseAmount: .normal, chain: base, harmonics: m.harmonics, stem: m.stem)
        let next = EasyMarkSnapshot(kind: .noise, amount: .normal, chain: base, note: nextNote, baseline: baseline)
        applyEasySnapshot(markID, to: next, render: true, actionName: String(localized: "소리 바꾸기"))
    }

    /// 약하게 / 알맞게 / 세게: recomputed directly from the marker's baseline chain (no chained ratio drift),
    /// recorded as one ⌘Z undo step.
    func setEasyLevel(_ markID: String, _ level: MarkAmount) {
        guard let m = marks.first(where: { $0.id == markID }), m.amount != level else { return }
        let baseline: StrengthBaseline
        if let resolved = resolvedStrengthBaseline(for: m) {
            baseline = resolved
        } else if m.chain == nil, m.kind == .noise, easyOutside(m) == nil {
            // Backward-compatible direct strength call before EasyFix sets a card chain.
            baseline = StrengthBaseline(baseAmount: .normal, chain: Self.easyPresetBaseline(for: m, sound: .unsure), harmonics: m.harmonics, stem: m.stem)
        } else {
            return
        }
        let chain = Self.scaledChain(baseline.chain, from: baseline.baseAmount, to: level)
        let next = EasyMarkSnapshot(kind: m.kind, amount: level, chain: chain, note: m.note, baseline: baseline)
        applyEasySnapshot(markID, to: next, render: true, actionName: String(localized: "강도 바꾸기"))
    }

    /// The card a marker's own fixed version was made with (the first one on), for saying what it did.
    func easyCard(of m: Mark) -> CardKind? {
        cards(for: m).first(where: \.isActive).flatMap { CardKind(rawValue: $0.kind) }
    }

    /// A finding in the words of someone who hears it: no dB, kHz or 치찰음. nil: nothing plainer to say than the
    /// finding's own text.
    static func easyText(_ f: Finding) -> (title: String, detail: String)? {
        switch f.check {
        case "sibilance":
            return (String(localized: "ㅅ 소리가 따가워요"), String(localized: "\"스\", \"시\" 같은 발음이 귀를 찌르는 편이에요."))
        case "resonance":
            return (String(localized: "삐— 하고 울리는 소리"), String(localized: "같은 높이의 소리가 계속 울려요."))
        case "clipping":
            return f.isPlace ? (String(localized: "소리가 찌그러져요"), String(localized: "너무 크게 녹음돼 깨진 곳이에요."))
                             : (String(localized: "곡 전체가 많이 눌려 있어요"), String(localized: "여기서 되살리기는 어려워요."))
        case "level":
            return (String(localized: "이 부분만 크기가 달라요"), String(localized: "비슷한 다른 부분보다 크거나 작게 들려요."))
        case "stereo":
            return (String(localized: "낮은 소리가 얇게 들려요"), String(localized: "휴대폰 스피커로 들으면 베이스가 약해질 수 있어요."))
        case "top":
            return (String(localized: "높은 소리가 막혀 있어요"), String(localized: "파일 자체가 그렇게 저장돼 여기서 되살리기는 어려워요."))
        case "ending":
            return (String(localized: "끝이 뚝 끊겨요"), String(localized: "의도한 끝이면 그대로 두세요."))
        case "pitch":
            return (String(localized: "음이 조금 어긋나요"), String(localized: "한 음이 살짝 높거나 낮게 불렸어요."))
        default:
            return nil
        }
    }

    /// Findings the easy side offers 고쳐 보기 on: a place the engine proposed cards for. The rest are told, not fixed.
    static func easyFixable(_ f: Finding) -> Bool {
        f.isPlace && (f.chain?.contains(where: \.isActive) ?? false)
    }

    /// 고쳐 보기 on a found place: the marker with the fix the engine proposed, named in the easy side's words
    /// (the finding's own title speaks of 치찰음 and kHz), repeating so it can be heard against the original.
    func easyAccept(_ f: Finding) {
        guard let id = acceptFinding(f, note: Self.easyText(f)?.title) else { return }
        easyOpen(id)
    }

    /// A place drawn over the easy side's waveform: a marker, or a place the app found that is not a marker yet.
    struct EasyPlace: Identifiable {
        let id: String
        var markID: String?
        var finding: Finding?
        let start: Double
        let end: Double
        /// The time and two or three words ("0:40 ㅅ 소리"); a marker's own memo is used whole.
        let label: String
        /// What it is, whole (the tooltip, VoiceOver).
        let title: String
        /// Finished (chosen, kept as it is, or Suno's to redo): grey.
        let done: Bool
    }

    /// A finding's sound in two or three words; nil when there is nothing shorter than its title.
    static func easyShort(_ f: Finding) -> String? {
        switch f.check {
        case "sibilance": return String(localized: "ㅅ 소리")
        case "resonance": return String(localized: "울리는 소리")
        case "clipping": return String(localized: "찌그러진 소리")
        case "level": return String(localized: "크기가 다른 곳")
        case "pitch": return String(localized: "어긋난 음")
        case "ending": return String(localized: "끊기는 끝")
        default: return nil
        }
    }

    /// The places over the easy side's waveform, in song order: every marker, and each found place still listed.
    var easyPlaces: [EasyPlace] {
        var out: [EasyPlace] = []
        let found = (checkup?.findings ?? []).filter(\.isPlace)
        for m in marks {
            let at = Fmt.clock(m.start)
            let name = markName(m)
            let word: String?
            let done: Bool
            switch state(of: m) {
            case .chosen: word = String(localized: "고친 곳"); done = true
            case .keptOriginal: word = String(localized: "원본 유지"); done = true
            default:
                done = easyOutside(m) != nil
                if let sound = EasySound.allCases.first(where: { $0.label == m.note }) {
                    word = sound.short
                } else if let f = found.first(where: { Self.easyText($0)?.title == m.note }) {
                    word = Self.easyShort(f)
                } else {
                    word = Self.memoTitle(m)
                }
            }
            out.append(EasyPlace(id: "m-" + m.id, markID: m.id, finding: nil, start: m.start, end: max(m.end, m.start),
                                 label: word.map { "\(at) \($0)" } ?? at, title: String(localized: "\(at)쯤 \(name)"), done: done))
        }
        for f in shownFindings where f.isPlace {
            guard let s = f.start, let e = f.end else { continue }
            let at = Fmt.clock(s)
            let title = Self.easyText(f)?.title ?? f.shownTitle
            out.append(EasyPlace(id: "f-" + f.id, markID: nil, finding: f, start: s, end: max(e, s),
                                 label: Self.easyShort(f).map { "\(at) \($0)" } ?? at, title: String(localized: "\(at)쯤 \(title)"), done: false))
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Eligible to auto-run the initial song checkup once per project load, regardless of UI mode.
    var shouldAutoRunCheckup: Bool {
        beat == nil && files != nil && root != nil && checkup == nil && !checkingUp && autoCheckupTriedRoot != root && !Self.debugRun
    }

    func autoCheckupIfNeeded(allowInTests: Bool = false) {
        guard shouldAutoRunCheckup, allowInTests || !Self.underTest, let root else { return }
        refreshEnvironmentStatus(force: false)
        guard engineReady else { return }
        autoCheckupTriedRoot = root
        runCheckup()
    }

    /// Compatibility entry point: now delegates to the mode-independent project-load checkup.
    func easyOpened() {
        autoCheckupTriedRoot = root
        runCheckup(userStarted: false)
    }
}
