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
        case .noise: return "잡음"
        case .beat: return "박자"
        case .melody: return "멜로디"
        case .ending: return "끝"
        case .other: return "기타"
        }
    }
}

enum MarkAmount: String, Codable, CaseIterable, Identifiable {
    case soft, normal, hard
    var id: String { rawValue }
    var label: String {
        switch self {
        case .soft: return "약하게"
        case .normal: return "보통"
        case .hard: return "세게"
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

    var strengthLevel: MarkAmount? { strength.flatMap(MarkAmount.init(rawValue:)) }
    /// Notes changed somewhere (false when kept or not checked).
    var melodyChanged: Bool { melody?.kept == false }
}

/// One processing card: which fix, whether it is on, and its 세기 (0...1).
struct ChainCard: Codable, Equatable, Identifiable {
    var kind: String
    var on: Bool
    var amount: Double
    var id: String { kind }
}

/// The cards, always in this order (the engine runs them so).
enum CardKind: String, CaseIterable {
    case declick, tonal, denoise, deess, deshimmer, eq
    var label: String {
        switch self {
        case .declick: return "클릭·칙"
        case .tonal: return "고정음"
        case .denoise: return "바탕 잡음"
        case .deess: return "치찰음"
        case .deshimmer: return "쇳소리"
        case .eq: return "EQ"
        }
    }
    func hint(band: Bool) -> String {
        switch self {
        case .declick: return "짚은 자리에서 툭 튀는 소리"
        case .tonal: return "계속 울리는 삐, 웅 소리"
        case .denoise: return "쉬 하고 깔린 잡음"
        case .deess: return "ㅅ·ㅈ·ㅊ이 따갑게 튀는 소리"
        case .deshimmer: return band ? "짚은 대역에서 날카롭게 울리는 소리" : "4kHz 위에서 날카롭게 울리는 소리"
        case .eq: return band ? "짚은 대역을 낮춤" : "6kHz 위를 낮춤"
        }
    }
}

struct MelodyCheck: Codable, Equatable {
    var kept: Bool?
    var similarity: Double?
    var differs: [[Double]]?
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
    /// 음정: the note sung off its pitch (MIDI number) and its part.
    var pitch: Int? = nil
    var pitch_part: String? = nil
    var isPlace: Bool { scope != "song" && start != nil && end != nil }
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

/// One search, from one mark. `template` is the stretch of sound the engine actually used.
struct SimilarSearch: Codable, Equatable {
    var mark_id: String
    var mark: [Double]?
    var algorithm: String?
    var at: String?
    var template: [Double]?
    var suggestions: [Suggestion]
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
    var active_source: String   // "original" or a candidate id
    var active_label: String
    var residual: Bool? = nil   // true: hearing what the active candidate removed (original minus candidate)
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
}
