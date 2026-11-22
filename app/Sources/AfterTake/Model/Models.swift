import Foundation

// The file contract shared with the Python engine. See DESIGN.md.

let schemaVersion = 1

struct ProjectMeta: Codable, Equatable {
    var title: String
    var slug: String
    var audio: String
    var sample_rate: Int
    var channels: Int
    var duration: Double
}

struct Word: Codable, Equatable {
    var w: String
    var s: Double
    var e: Double
    var est: Bool
}

struct LyricLine: Codable, Equatable {
    var text: String
    var start: Double
    var end: Double
    var words: [Word]
    var section: String?   // "1절", "후렴", … from the song's [Verse 1] / [Chorus] tags
}

struct LyricsFile: Codable, Equatable {
    var source: String?
    var lines: [LyricLine]
}

enum MarkKind: String, Codable, CaseIterable, Identifiable {
    case noise, beat, melody, ending, other
    var id: String { rawValue }
    var label: String {
        switch self {
        case .noise: return String(localized: "잡음")
        case .beat: return String(localized: "박자")
        case .melody: return String(localized: "멜로디")
        case .ending: return String(localized: "엔딩")
        case .other: return String(localized: "mark.kind.other", defaultValue: "그 외", comment: "A marker whose problem is none of the others (not the guitar)")
        }
    }
}

enum MarkAmount: String, Codable, CaseIterable, Identifiable {
    case soft, normal, hard
    var id: String { rawValue }
    var label: String {
        switch self {
        case .soft: return String(localized: "약하게")
        case .normal: return String(localized: "보통")
        case .hard: return String(localized: "세게")
        }
    }
}

struct Anchor: Codable, Equatable {
    var line: Int        // 1-based
    var word: Int        // 0-based within the line
    var text: String
    var word_start: Double
    var offset: Double   // mark start - word start
    var est: Bool
}

struct Mark: Codable, Equatable, Identifiable {
    var id: String
    var start: Double
    var end: Double
    var kind: MarkKind
    var note: String
    var amount: MarkAmount
    var keep: [String]
    var anchor: Anchor?
    var status: String          // "open" | "resolved"
    var chosen_candidate_id: String?   // a candidate id, or "original" to keep the original
    var created: String
    var updated: String
    var requested: String? = nil       // when the user pressed 고쳐 달라고 하기 (Claude reads these via get_requests)
    /// Optional frequency band (Hz) the problem lives in, drawn as a box on the frequency view.
    var fmin: Double? = nil
    var fmax: Double? = nil
    /// The user's processing cards for this spot (nil: not touched yet, the defaults apply).
    var chain: [ChainCard]? = nil
    /// Fix only this instrument (a part in stems.json, e.g. "vocals"); nil fixes the whole song.
    var stem: String? = nil
    /// Made by picking a note in the 음표 lane: that note (MIDI number) of that part (melody.json).
    var pitch: Int? = nil
    var pitch_part: String? = nil
    /// 배음 제한: "partials" keeps every effect on the note's partials, "gaps" between them; nil: no limit.
    /// A String, not an enum: one unknown value must not fail the whole file.
    var harmonics: String? = nil

    var isPoint: Bool { end - start < 0.0005 }
    var band: ClosedRange<Double>? {
        guard let a = fmin, let b = fmax, b > a else { return nil }
        return a...b
    }
}

/// A note picked in the 음표 lane: a click selects its time, and a mark made from it remembers the note.
struct PickedNote: Equatable {
    var part: String
    var pitch: Int
    var span: ClosedRange<Double>
}

struct MarksFile: Codable {
    var schema_version: Int = schemaVersion
    var marks: [Mark]
}

struct Candidate: Codable, Equatable, Identifiable {
    var id: String
    var slot: Int?
    var label: String
    var file: String
    var mark_id: String?
    var note: String?
    var base: String?
    var region: [Double]?
    var changed: [[Double]]?
    var duration: Double?
    var created: String?
    /// One recipe made at three strengths shares a group; strength is "soft" | "normal" | "hard".
    var group: String? = nil
    var strength: String? = nil
    /// The engine's check that the notes stayed the same where the sound changed.
    var melody: MelodyCheck? = nil
    /// Set when only this frequency band (Hz) was changed (made with band_only).
    var band: [Double]? = nil
    /// Made from processing cards: `cards` true for the user's own (one per mark, replaced on each change),
    /// false for an AI's draft that can be opened as cards.
    var chain: [ChainCard]? = nil
    var cards: Bool? = nil
    /// Made on one instrument's stem: which, how much of the song there it is, and a warning when too little.
    var stem: StemFit? = nil
    /// 기준만큼 줄이기 with 다른 반복: the repetition it was compared with (the engine's pick when the card had none).
    var donor: DonorUse? = nil
    /// The mark's 배음 제한 the effects were made with.
    var harmonics: String? = nil
    /// 고정음 제거: the tones it cut and the ones it left (it could not tell them from a sung partial).
    var tones: ToneReport? = nil

    var strengthLevel: MarkAmount? { strength.flatMap(MarkAmount.init(rawValue:)) }
    /// The label in the app's language: the engine's own defaults are known; an AI's label is as written.
    var shownLabel: String {
        switch label {
        case "카드로 고친 소리", "이펙트 수정본": return String(localized: "이펙트 수정본")   // the engine's labels
        case "AI 초안", "AI 수정본": return String(localized: "AI 수정본")
        default: return label
        }
    }
    /// The note in the app's language: a card fix is described from its cards (the engine writes Korean).
    var shownNote: String? {
        guard let chain else { return note }
        let on = chain.filter(\.on).compactMap { c in
            CardKind(rawValue: c.kind).map { k in
                let ref = k == .attenuate && c.ref == "repeat" ? String(localized: "(다른 반복)") : ""
                return "\(k.label)\(ref) \(Int((c.amount * 100).rounded()))"
            }
        }
        let cards = on.isEmpty ? String(localized: "모두 끔") : on.joined(separator: " · ")
        guard let stem else { return cards }
        return String(localized: "\(stem.shown)에만: \(cards)")
    }
    /// Notes changed somewhere (false when kept or not checked).
    var melodyChanged: Bool { melody?.kept == false }
    /// Where a pitched sound was taken out without the notes moving (a stray note, an instrument coming in).
    var soundRemoved: [[Double]] { (melody?.removed ?? []).filter { $0.count == 2 } }
}

/// One processing card: which fix, whether it is on, and its 세기 (0...1). 기준만큼 줄이기 also keeps its 기준
/// (`ref` "near" | "repeat") and, for 다른 반복, `offset`: seconds from the mark to the repetition it uses.
struct ChainCard: Codable, Equatable, Identifiable {
    var kind: String
    var on: Bool
    var amount: Double
    var ref: String? = nil
    var offset: Double? = nil
    var id: String { kind }
}

/// What a 기준만큼 줄이기 (다른 반복) fix was compared with.
struct DonorUse: Codable, Equatable {
    var offset: Double
    var start: Double
    var end: Double
    var score: Double?
    /// true when the engine picked it (the card had no offset)
    var auto: Bool?
    var line: Int?
    var section: String?
    var flags: [String]?
}

struct ToneReport: Codable, Equatable {
    struct Left: Codable, Equatable {
        var hz: Double
        /// "partial": it may be a partial of the sung note; "unknown": no sung pitch to tell
        var why: String
    }
    var cut: [Double]
    var left: [Left]
}

/// The cards, always in this order (the engine runs them so).
enum CardKind: String, CaseIterable {
    case declick, tonal, attenuate, denoise, deess, deshimmer, eq
    var label: String {
        switch self {
        case .declick: return String(localized: "클릭 제거")
        case .tonal: return String(localized: "고정음 제거")
        case .attenuate: return String(localized: "기준만큼 줄이기")
        case .denoise: return String(localized: "노이즈 제거")
        case .deess: return String(localized: "디에서")
        case .deshimmer: return String(localized: "쇳소리 제거")
        case .eq: return "EQ"
        }
    }
    func hint(band: Bool) -> String {
        switch self {
        case .declick: return String(localized: "툭 튀는 클릭·팝")
        case .tonal: return String(localized: "높이가 그대로인 삐·윙·휘파람 소리")
        case .attenuate: return String(localized: "기준보다 튀는 만큼만")
        case .denoise: return String(localized: "쉬- 하고 깔린 잡음")
        case .deess: return String(localized: "ㅅ·ㅈ·ㅊ이 따갑게 튀는 소리")
        case .deshimmer: return band ? String(localized: "마커 대역의 날카로운 울림") : String(localized: "4kHz 이상의 날카로운 울림")
        case .eq: return band ? String(localized: "마커 대역을 낮춤") : String(localized: "6kHz 이상을 낮춤")
        }
    }
}

struct MelodyCheck: Codable, Equatable {
    var kept: Bool?
    var similarity: Double?
    /// Where notes moved or a sound was added.
    var differs: [[Double]]?
    /// Where a pitched sound was taken out and nothing new came in; does not make `kept` false.
    var removed: [[Double]]? = nil
}

struct CandidatesFile: Codable {
    var candidates: [Candidate]
}

struct AppSettingsFile: Codable {
    var schema_version: Int = schemaVersion
    var lyrics_offset: Double = 0
    /// Suggestions (비슷한 곳) the user said are not the same sound.
    var dismissed_suggestions: [String]? = nil
    /// 곡 점검 findings the user said are not a problem.
    var dismissed_findings: [String]? = nil
    /// Fixed versions the user put away (보관): folded under the list, and the engine may give their keys to
    /// new ones.
    var archived_candidates: [String]? = nil
    /// 완성본 settings: the song pass and loudness the engine uses when it puts the chosen fixes together.
    var master: MasterSettings? = nil
}

/// How the 완성본 is made after the chosen fixes are in (app.json `master`; the engine fills the same defaults).
struct MasterSettings: Codable, Equatable {
    /// afftdn nr=18 nf=-40 on the whole song
    var denoise = false
    /// a high shelf, 7.5 kHz -4.5 dB
    var soften = false
    /// plain gain to `target` LUFS, stopped by `ceiling` dBTP (no limiter)
    var loudness = true
    var target = -14.0
    var ceiling = -1.0

    init() {}

    /// Missing keys keep their defaults, as in the engine.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        denoise = try c.decodeIfPresent(Bool.self, forKey: .denoise) ?? false
        soften = try c.decodeIfPresent(Bool.self, forKey: .soften) ?? false
        loudness = try c.decodeIfPresent(Bool.self, forKey: .loudness) ?? true
        target = try c.decodeIfPresent(Double.self, forKey: .target) ?? -14
        ceiling = try c.decodeIfPresent(Double.self, forKey: .ceiling) ?? -1
    }
}

/// master.json, written by the engine: the 완성본 and what went into it.
struct MasterFile: Codable, Equatable {
    struct Inputs: Codable, Equatable {
        var fixes: [Fix]
        /// every candidate the chosen ones were built on (their audio is what each change is measured from)
        var bases: [Base]?
        var settings: MasterSettings
    }
    struct Base: Codable, Equatable {
        var id: String
        var file: String?
    }
    struct Fix: Codable, Equatable {
        var mark_id: String
        var candidate_id: String
        var file: String?
    }
    struct Level: Codable, Equatable {
        var i: Double?
        var tp: Double?
    }
    struct Loudness: Codable, Equatable {
        var on: Bool
        var target: Double
        var ceiling: Double
        var before: Level
        var gain_db: Double
        var after: Level
        var stopped_by_peak: Bool
    }
    struct Warning: Codable, Equatable, Hashable {
        var key: String
        var marks: [Int]
        var at: [Double]?
    }
    var file: String
    var created: String
    var duration: Double
    var inputs: Inputs
    var changed: [[Double]]
    var loudness: Loudness
    var warnings: [Warning]
}

/// 코덱 미리듣기 (codec.json, written by the engine): the 완성본 through the codecs streaming services use,
/// decoded back on the song's clock (`codec-<preset>-<id>.f32`, headerless interleaved float, mapped as it is),
/// with the peaks each decode reaches.
struct CodecFile: Codable, Equatable {
    struct Overs: Codable, Equatable {
        /// samples past full scale (a 16-bit decode clips them), the places they make, and the first 20 of
        /// those, [start, end) seconds
        var samples: Int
        var count: Int
        var places: [[Double]]
    }
    struct Version: Codable, Equatable, Identifiable {
        var preset: String
        var service: String
        var codec: String
        var kbps: Int
        var encoder: String?
        var file: String
        var peak_db: Double?
        var tp: Double?
        var i: Double?
        var overs: Overs
        /// encoders that failed before the one that made it
        var tried: [Tried]?
        var id: String { preset }
    }
    struct Tried: Codable, Equatable {
        var encoder: String
        var why: String
    }
    struct Skipped: Codable, Equatable {
        var preset: String
        var why: String
    }
    /// the engine's recipe (codec.py RECIPE, kept in step here): another one is an older way of making it
    static let currentRecipe = 2
    var recipe: Int?
    var created: String
    /// the 완성본 file it was made from: another one there now means it is out of date
    var master_file: String
    var master_tp: Double?
    /// each version's file: raw interleaved float32 at this rate and channel count
    var sample_rate: Double
    var channels: Int
    var versions: [Version]
    var skipped: [Skipped]?
}

/// 곡 전체 점검 (checkup.json, written by the engine). A finding is a suggestion: accepting it makes a mark.
struct Finding: Codable, Equatable, Identifiable {
    var id: String
    var check: String
    var scope: String            // "place" (has start/end) or "song" (a note about the whole song)
    var start: Double?
    var end: Double?
    var fmin: Double?
    var fmax: Double?
    var score: Double?
    var kind: MarkKind
    var title: String
    var detail: String
    var chain: [ChainCard]?
    /// The title and detail as a key and arguments, so the app can say them in its language.
    var msg: FindingMsg? = nil
    /// 음정: the note sung off its pitch (MIDI number) and its part.
    var pitch: Int? = nil
    var pitch_part: String? = nil
    var isPlace: Bool { scope != "song" && start != nil && end != nil }
    var shownTitle: String { msg.flatMap { FindingText.text($0)?.title } ?? title }
    var shownDetail: String { msg.flatMap { FindingText.text($0)?.detail } ?? detail }
}

struct FindingMsg: Codable, Equatable {
    var key: String
    var args: [String: Arg] = [:]

    enum Arg: Codable, Equatable {
        case text(String), number(Double), none
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .none }
            else if let d = try? c.decode(Double.self) { self = .number(d) }
            else { self = .text(try c.decode(String.self)) }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .text(let s): try c.encode(s)
            case .number(let d): try c.encode(d)
            case .none: try c.encodeNil()
            }
        }
    }

    func text(_ k: String) -> String? { if case .text(let s)? = args[k] { return s }; return nil }
    func number(_ k: String) -> Double { if case .number(let d)? = args[k] { return d }; return 0 }
    func int(_ k: String) -> Int { Int(number(k).rounded()) }
    /// A number with `digits` decimals, as text (so every language shows it the same way).
    func fixed(_ k: String, _ digits: Int) -> String { String(format: "%.\(digits)f", number(k)) }
}

/// 곡 점검 findings in the app's language, from the engine's key and arguments (checkup.py). Lyrics and the
/// song's own section names are passed through; section names the importer made are translated.
enum FindingText {
    static func text(_ m: FindingMsg) -> (title: String, detail: String)? {
        switch m.key {
        case "sibilance":
            let word = m.text("word") ?? "", syl = m.text("syllable") ?? ""
            return (String(localized: "「\(word)」의 '\(syl)' 치찰음이 강함"),
                    String(localized: "이 곡의 다른 ㅅ·ㅈ·ㅊ보다 \(m.int("db"))dB 큼"))
        case "level.louder", "level.quieter":
            let sec = Names.section(m.text("section") ?? ""), kind = Names.section(m.text("kind") ?? "")
            let db = m.fixed("db", 1)
            return m.key == "level.louder"
                ? (String(localized: "\(sec) 구간이 다른 \(kind)보다 큼"), String(localized: "같은 \(kind)끼리 비교하면 \(db)dB 큼"))
                : (String(localized: "\(sec) 구간이 다른 \(kind)보다 작음"), String(localized: "같은 \(kind)끼리 비교하면 \(db)dB 작음"))
        case "stereo":
            return (String(localized: "저음이 좌우에서 상쇄되는 것 같음"),
                    String(localized: "\(m.fixed("seconds", 1))초 동안 베이스가 얇게 들릴 수 있어요 (모노로 들으면 더 심함)"))
        case "clipping.song":
            return (String(localized: "클리핑 \(m.int("count"))군데"),
                    String(localized: "곡 전체가 강하게 압축돼 있어 처리로 복구하기 어려워요"))
        case "clipping":
            return (String(localized: "클리핑 의심"), String(localized: "찌그러진 곳 \(m.int("count"))군데"))
        case "resonance":
            return (String(localized: "\(m.fixed("khz", 1))kHz 공진음 의심"),
                    String(localized: "10초 구간 \(m.int("blocks"))곳에서 같은 주파수로 울려요"))
        case "top":
            return (String(localized: "\(m.int("khz"))kHz 이상 고음이 거의 없음"),
                    String(localized: "잘라낸 듯 막혀 있어 처리로 복구하기 어려워요. 다른 테이크나 원본 파일을 확인해 보세요"))
        case "ending.word":
            return (String(localized: "마지막 가사가 중간에 끊긴 것 같음"),
                    String(localized: "「\(m.text("word") ?? "")」 부분이 곡 끝까지 이어져요"))
        case "ending.abrupt":
            return (String(localized: "소리가 남은 채 갑자기 끝나는 것 같음"), String(localized: "의도한 엔딩이면 그대로 두세요"))
        case "pitch.low", "pitch.high":
            let low = m.key == "pitch.low", note = m.text("note") ?? "", cents = m.int("cents")
            let title: String
            if let word = m.text("word") {
                title = low ? String(localized: "「\(word)」 음정이 조금 낮음") : String(localized: "「\(word)」 음정이 조금 높음")
            } else {
                title = low ? String(localized: "음정이 조금 낮음") : String(localized: "음정이 조금 높음")
            }
            var detail = low ? String(localized: "\(note)보다 \(cents)센트 낮음 (반음 = 100센트)")
                             : String(localized: "\(note)보다 \(cents)센트 높음 (반음 = 100센트)")
            let tuning = m.int("tuning")
            if tuning > 0 { detail += String(localized: ". 곡 전체가 \(tuning)센트 높게 불려 그만큼 보정해서 쟀어요") }
            if tuning < 0 { detail += String(localized: ". 곡 전체가 \(-tuning)센트 낮게 불려 그만큼 보정해서 쟀어요") }
            return (title, detail)
        default:
            return nil
        }
    }
}

struct CheckupFile: Codable, Equatable {
    struct Check: Codable, Equatable { var check: String; var name: String; var found: Int; var ran: Bool }
    var algorithm: String?
    var at: String?
    var checks: [Check]
    var findings: [Finding]
}

/// A place the engine found that sounds like a mark (비슷한 곳 찾기). Not a mark until the user accepts it.
struct Suggestion: Codable, Equatable, Identifiable {
    var id: String
    var start: Double
    var end: Double
    var score: Double
}

/// One search, from one mark. `template` is the stretch of sound the engine actually used. A tone search
/// ("tone-v1", from a marker whose 고정음 제거 is on) found where the same `tone_hz` stands out.
struct SimilarSearch: Codable, Equatable {
    var mark_id: String
    var mark: [Double]?
    var algorithm: String?
    var at: String?
    var template: [Double]?
    var suggestions: [Suggestion]
    var tone_hz: Double? = nil
    var band: [Double]? = nil
    var isTone: Bool { algorithm == "tone-v1" && tone_hz != nil }
}

/// 다른 반복 (donors.json, engine-owned): where the marked lyric line is sung again, lined up with the mark.
struct Donor: Codable, Equatable, Identifiable {
    var id: String
    var line: Int?
    var section: String?
    var text: String?
    var start: Double
    var end: Double
    /// seconds from the mark to this repetition (what 기준으로 writes into the card)
    var offset: Double
    var score: Double?
    var clean_db: Double?
    var context_db: Double?
    /// "key" another key, "level" another arrangement, "timing" timed differently, "same" may hold the same sound
    var flags: [String]?
    var isFlagged: Bool { !(flags ?? []).isEmpty }
    /// the engine picks a repetition by itself only unflagged and at least this well lined up (donors.MIN_SCORE)
    static let minAutoScore = 0.5
}

struct DonorSearch: Codable, Equatable {
    var mark_id: String
    var mark: [Double]?
    var band: [Double]?
    var lyrics_offset: Double?
    var at: String?
    var algorithm: String?
    var donors: [Donor]
}

struct DonorsFile: Codable {
    var searches: [DonorSearch]
}

struct SuggestionsFile: Codable {
    var searches: [SimilarSearch]
}

struct SessionFile: Codable {
    struct Range: Codable { var start: Double; var end: Double; var fmin: Double? = nil; var fmax: Double? = nil }
    var schema_version: Int = schemaVersion
    var pid: Int32
    var playhead: Double
    var selection: Range?
    var active_source: String   // "original", a candidate id, "master", or "codec:<preset>"
    var active_label: String
    var residual: Bool? = nil   // true: hearing a difference (original − candidate, or 완성본 − codec version)
    var loop: Bool
    var updated: String
}

enum ISO {
    /// Milliseconds, so a request and a candidate made in the same second still order correctly.
    static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    static func now() -> String { formatter.string(from: Date()) }
    /// Parses with or without milliseconds, and the older engine's "+0900" offsets.
    static func parse(_ s: String) -> Date? {
        if let d = formatter.date(from: s) ?? plain.date(from: s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return f.date(from: s)
    }
}

/// stems.json (engine): per-instrument copies of the song, lined up and level-matched with the original.
struct StemsFile: Codable, Equatable {
    /// When the engine wrote it: a new import may reuse the same file names with new sound.
    var at: String? = nil
    var parts: [StemPart]
    var leftover_db: Double? = nil
    /// The parts that have audio, in the engine's order.
    var present: [StemPart] { parts.filter { $0.file != nil } }
}

struct StemPart: Codable, Equatable, Identifiable {
    var part: String
    var name: String
    /// The part's name in the app's language (the engine writes Korean).
    var shown: String { Names.part(part, fallback: name) }
    var file: String? = nil
    var silent: Bool? = nil
    /// Its loudness follows the song well enough to fix on (song-wide `mag_r`); else listen only.
    var fix: Bool? = nil
    var mag_r: Double? = nil
    var gain: Double? = nil
    var take: Int? = nil
    var id: String { part }
}

/// 음표 (melody.json, engine-owned): per stem part, its notes in song time, for the piano roll. View only.
struct MelodyFile: Codable, Equatable {
    var hop: Double = 0.01
    var tracks: [MelodyTrack]
    func track(_ part: String) -> MelodyTrack? { tracks.first { $0.part == part } }
}

struct MelodyTrack: Codable, Equatable, Identifiable {
    var part: String
    var name: String
    var shown: String { Names.part(part, fallback: name) }
    /// "suno": Suno's MIDI transcription of the stem; "pitch": measured from the stem's sound
    var source: String
    var notes: [Note]
    /// The sung pitch every `hop` seconds (MIDI, fractional), nil where there is no clear pitch. Vocals only.
    var contour: [Double?]? = nil
    var id: String { part }

    struct Note: Codable, Equatable {
        var s: Double
        var e: Double
        var pitch: Int
        var vel: Int? = nil
        var cents: Int? = nil
    }

    /// The pitch range worth showing: almost every note, plus a little room.
    var range: ClosedRange<Int> {
        let ps = notes.map(\.pitch).sorted()
        guard !ps.isEmpty else { return 57...72 }
        let lo = ps[Int(Double(ps.count - 1) * 0.02)], hi = ps[Int(Double(ps.count - 1) * 0.98)]
        return (lo - 1)...max(lo + 12, hi + 1)
    }

    static let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    static func name(_ pitch: Int) -> String { "\(names[((pitch % 12) + 12) % 12])\(pitch / 12 - 1)" }
}

struct StemFit: Codable, Equatable {
    var part: String
    var name: String
    var mag_r: Double? = nil
    var ok: Bool? = nil
    var warn: Bool? = nil
    var why: String? = nil
    /// silent | differs | close: `why` in the app's language.
    var why_key: String? = nil
    var shown: String { Names.part(part, fallback: name) }
    var shownWhy: String? {
        switch why_key {
        case "silent": return String(localized: "이 구간에는 이 스템 소리가 거의 없어 여기서 수정할 수 없어요")
        case "differs": return String(localized: "이 구간에서는 이 스템이 원곡과 달라 스템에서만 수정하면 어긋나요. 곡 전체에서 수정해 주세요")
        case "close": return String(localized: "이 구간에서는 이 스템이 원곡과 조금 달라요. 차이 듣기로 모음이 남는지 확인해 보세요")
        default: return why
        }
    }
}

/// Names the engine writes in Korean, shown in the app's language: instrument parts, song sections, checks.
enum Names {
    static func part(_ id: String, fallback: String) -> String {
        switch id {
        case "vocals": return String(localized: "보컬")
        case "backing_vocals": return String(localized: "코러스")
        case "instrumental": return String(localized: "반주")
        case "drums": return String(localized: "드럼")
        case "bass": return String(localized: "베이스")
        case "guitar": return String(localized: "part.guitar", defaultValue: "기타", comment: "The guitar part (not 'other')")
        case "keyboard": return String(localized: "건반")
        case "percussion": return String(localized: "타악기")
        case "strings": return String(localized: "현악")
        case "synth": return String(localized: "신스")
        case "fx": return String(localized: "효과음")
        case "brass": return String(localized: "금관")
        case "woodwinds": return String(localized: "목관")
        default: return fallback
        }
    }

    /// The importer's section names ("1절", "후렴", …) from the song's [Verse 1] / [Chorus] tags.
    static func section(_ s: String) -> String {
        if s.hasSuffix("절"), let n = Int(s.dropLast()) { return String(localized: "\(n)절") }
        switch s {
        case "절": return String(localized: "절")
        case "후렴": return String(localized: "후렴")
        case "마지막 후렴": return String(localized: "마지막 후렴")
        case "프리코러스": return String(localized: "프리코러스")
        case "후렴 뒤": return String(localized: "후렴 뒤")
        case "브릿지": return String(localized: "브릿지")
        case "전주": return String(localized: "전주")
        case "후주": return String(localized: "후주")
        case "간주": return String(localized: "간주")
        default: return s
        }
    }

    /// 곡 점검's checks (checkup.json `checks[].check`).
    static func check(_ id: String, fallback: String) -> String {
        switch id {
        case "sibilance": return String(localized: "치찰음")
        case "resonance": return String(localized: "공진음")
        case "level": return String(localized: "구간 음량")
        case "stereo": return String(localized: "저음 위상")
        case "clipping": return String(localized: "클리핑")
        case "top": return String(localized: "고음역")
        case "ending": return String(localized: "엔딩")
        case "pitch": return String(localized: "음정")
        default: return fallback
        }
    }
}
