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

    var isPoint: Bool { end - start < 0.0005 }
    var band: ClosedRange<Double>? {
        guard let a = fmin, let b = fmax, b > a else { return nil }
        return a...b
    }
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

    var strengthLevel: MarkAmount? { strength.flatMap(MarkAmount.init(rawValue:)) }
    /// Notes changed somewhere (false when kept or not checked).
    var melodyChanged: Bool { melody?.kept == false }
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
