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
    var chosen_candidate_id: String?
    var created: String
    var updated: String

    var isPoint: Bool { end - start < 0.0005 }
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
}

struct CandidatesFile: Codable {
    var candidates: [Candidate]
}

struct AppSettingsFile: Codable {
    var schema_version: Int = schemaVersion
    var lyrics_offset: Double = 0
}

struct SessionFile: Codable {
    struct Range: Codable { var start: Double; var end: Double }
    var schema_version: Int = schemaVersion
    var pid: Int32
    var playhead: Double
    var selection: Range?
    var active_source: String   // "original" or a candidate id
    var active_label: String
    var loop: Bool
    var updated: String
}

enum ISO {
    static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f
    }()
    static func now() -> String { formatter.string(from: Date()) }
}
