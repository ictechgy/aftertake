import Foundation

// The file contract shared with the Python engine and the iOS companion app. See DESIGN.md.

public let schemaVersion = 1

public struct ProjectMeta: Codable, Equatable, Sendable {
    public struct Source: Codable, Equatable, Sendable {
        public var song_dir: String?
        public var beat: String?
        public var audio: String?
        public var imported_at: String?

        public init(song_dir: String? = nil, beat: String? = nil, audio: String? = nil, imported_at: String? = nil) {
            self.song_dir = song_dir
            self.beat = beat
            self.audio = audio
            self.imported_at = imported_at
        }
    }

    public var title: String
    public var slug: String
    public var audio: String
    public var sample_rate: Int
    public var channels: Int
    public var duration: Double
    public var audio_sha256: String? = nil
    public var kind: String? = nil
    public var linked_beat: String? = nil
    public var source: Source? = nil
    public var schema_version: Int? = nil

    public init(title: String, slug: String, audio: String, sample_rate: Int, channels: Int,
                duration: Double, audio_sha256: String? = nil, kind: String? = nil, linked_beat: String? = nil,
                schema_version: Int? = nil, source: Source? = nil) {
        self.title = title; self.slug = slug; self.audio = audio; self.sample_rate = sample_rate
        self.channels = channels; self.duration = duration; self.audio_sha256 = audio_sha256
        self.kind = kind; self.linked_beat = linked_beat
        self.schema_version = schema_version; self.source = source
    }
}

public struct Word: Codable, Equatable, Sendable {
    public var w: String
    public var s: Double
    public var e: Double
    public var est: Bool

    public init(w: String, s: Double, e: Double, est: Bool) {
        self.w = w; self.s = s; self.e = e; self.est = est
    }
}

public struct LyricLine: Codable, Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public var words: [Word]
    public var section: String?   // "1절", "후렴", … from the song's [Verse 1] / [Chorus] tags

    public init(text: String, start: Double, end: Double, words: [Word], section: String? = nil) {
        self.text = text; self.start = start; self.end = end; self.words = words; self.section = section
    }
}

public struct LyricsFile: Codable, Equatable, Sendable {
    public var source: String?
    public var lines: [LyricLine]

    public init(source: String? = nil, lines: [LyricLine]) {
        self.source = source; self.lines = lines
    }
}

public enum MarkKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case noise, beat, melody, ending, other
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .noise: return String(localized: "잡음")
        case .beat: return String(localized: "박자")
        case .melody: return String(localized: "멜로디")
        case .ending: return String(localized: "엔딩")
        case .other: return String(localized: "mark.kind.other", defaultValue: "그 외", comment: "A marker whose problem is none of the others (not the guitar)")
        }
    }
}

public enum MarkAmount: String, Codable, CaseIterable, Identifiable, Sendable {
    case soft, normal, hard
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .soft: return String(localized: "약하게")
        case .normal: return String(localized: "보통")
        case .hard: return String(localized: "세게")
        }
    }
}

public struct Anchor: Codable, Equatable, Sendable {
    public var line: Int        // 1-based
    public var word: Int        // 0-based within the line
    public var text: String
    public var word_start: Double
    public var offset: Double   // mark start - word start
    public var est: Bool

    public init(line: Int, word: Int, text: String, word_start: Double, offset: Double, est: Bool) {
        self.line = line; self.word = word; self.text = text
        self.word_start = word_start; self.offset = offset; self.est = est
    }
}

public struct Mark: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var start: Double
    public var end: Double
    public var kind: MarkKind
    public var note: String
    public var amount: MarkAmount
    public var keep: [String]
    public var anchor: Anchor?
    public var status: String          // "open" | "resolved"
    public var chosen_candidate_id: String?   // a candidate id, or "original" to keep the original
    public var created: String
    public var updated: String
    public var requested: String? = nil       // when the user pressed 고쳐 달라고 하기 (Claude reads these via get_requests)
    /// Optional frequency band (Hz) the problem lives in, drawn as a box on the frequency view.
    public var fmin: Double? = nil
    public var fmax: Double? = nil
    /// The user's processing cards for this spot (nil: not touched yet, the defaults apply).
    public var chain: [ChainCard]? = nil
    /// Fix only this instrument (a part in stems.json, e.g. "vocals"); nil fixes the whole song.
    public var stem: String? = nil
    /// Made by picking a note in the 음표 lane: that note (MIDI number) of that part (melody.json).
    public var pitch: Int? = nil
    public var pitch_part: String? = nil
    /// 배음 제한: "partials" keeps every effect on the note's partials, "gaps" between them; nil: no limit.
    /// A String, not an enum: one unknown value must not fail the whole file.
    public var harmonics: String? = nil
    /// Who made it: "ai" for a mark an AI added through add_marks (ai_marks.json), "ios" for mobile companion; nil for desktop user's own.
    /// A String for the same reason as `harmonics`.
    public var source: String? = nil

    public var isPoint: Bool { end - start < 0.0005 }
    public var band: ClosedRange<Double>? {
        guard let a = fmin, let b = fmax, b > a else { return nil }
        return a...b
    }

    public init(id: String, start: Double, end: Double, kind: MarkKind, note: String, amount: MarkAmount,
                keep: [String], anchor: Anchor? = nil, status: String, chosen_candidate_id: String? = nil,
                created: String, updated: String, requested: String? = nil, fmin: Double? = nil, fmax: Double? = nil,
                chain: [ChainCard]? = nil, stem: String? = nil, pitch: Int? = nil, pitch_part: String? = nil,
                harmonics: String? = nil, source: String? = nil) {
        self.id = id; self.start = start; self.end = end; self.kind = kind; self.note = note
        self.amount = amount; self.keep = keep; self.anchor = anchor; self.status = status
        self.chosen_candidate_id = chosen_candidate_id; self.created = created; self.updated = updated
        self.requested = requested; self.fmin = fmin; self.fmax = fmax; self.chain = chain; self.stem = stem
        self.pitch = pitch; self.pitch_part = pitch_part; self.harmonics = harmonics; self.source = source
    }
}

/// A note picked in the 음표 lane: a click selects its time, and a mark made from it remembers the note.
public struct PickedNote: Equatable, Sendable {
    public var part: String
    public var pitch: Int
    public var span: ClosedRange<Double>

    public init(part: String, pitch: Int, span: ClosedRange<Double>) {
        self.part = part; self.pitch = pitch; self.span = span
    }
}

public struct MarksFile: Codable, Sendable {
    public var schema_version: Int = schemaVersion
    public var marks: [Mark]
    /// The app's receipt for each AI mark it handled (ai id -> the mark it became, i.e. the same id; the mark it
    /// duplicates; or "" when it was not taken). Written with the marks in one file, so a mark and its receipt
    /// are never split; never removed, so a deleted AI mark does not come back from ai_marks.json.
    public var taken_ai_marks: [String: String]? = nil

    public init(schema_version: Int = schemaVersion, marks: [Mark], taken_ai_marks: [String: String]? = nil) {
        self.schema_version = schema_version; self.marks = marks; self.taken_ai_marks = taken_ai_marks
    }
}

/// ai_marks.json (engine-owned): marks an AI asked for with add_marks, until the app takes them.
public struct AIMarksFile: Decodable, Sendable {
    public var marks: [AIMark]

    private enum CodingKeys: String, CodingKey { case marks }

    public init(marks: [AIMark]) { self.marks = marks }

    /// Entry by entry: one broken entry is skipped and does not hide the others.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var list = try c.nestedUnkeyedContainer(forKey: .marks)
        var out: [AIMark] = []
        while !list.isAtEnd {
            if let m = try? list.decode(AIMark.self) { out.append(m); continue }
            let at = list.currentIndex
            _ = try? list.decode(Skip.self)
            if list.currentIndex == at { break }   // could not step over it: stop rather than loop
        }
        marks = out
    }

    /// Steps over an entry that does not decode (an unkeyed container only moves on after a decode succeeds).
    private struct Skip: Decodable { init(from decoder: Decoder) throws {} }
}

/// One AI mark as the engine wrote it. The app checks it again before it becomes a mark; `kind` stays a String
/// here so an unknown one is refused with a receipt instead of being skipped.
public struct AIMark: Decodable, Equatable, Sendable {
    public var id: String
    public var start: Double
    public var end: Double?
    public var kind: String?
    public var note: String?
    public var fmin: Double?
    public var fmax: Double?
    public var stem: String?
    public var pitch: Int?
    public var pitch_part: String?
    public var created: String?

    public init(id: String, start: Double, end: Double? = nil, kind: String? = nil, note: String? = nil,
                fmin: Double? = nil, fmax: Double? = nil, stem: String? = nil, pitch: Int? = nil,
                pitch_part: String? = nil, created: String? = nil) {
        self.id = id; self.start = start; self.end = end; self.kind = kind; self.note = note
        self.fmin = fmin; self.fmax = fmax; self.stem = stem; self.pitch = pitch
        self.pitch_part = pitch_part; self.created = created
    }
}

/// An Int read from a file that may hold anything there: another type (a "3", a 2.5) reads as nil instead of
/// failing the whole file.
@propertyWrapper
public struct LenientInt: Codable, Equatable, Sendable {
    public var wrappedValue: Int?
    public init(wrappedValue: Int?) { self.wrappedValue = wrappedValue }
    public init(from decoder: Decoder) throws { wrappedValue = try? decoder.singleValueContainer().decode(Int.self) }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}

public extension KeyedDecodingContainer {
    /// A missing key is nil too (the decoder the compiler writes asks for the wrapper itself).
    func decode(_ type: LenientInt.Type, forKey key: Key) throws -> LenientInt {
        try decodeIfPresent(type, forKey: key) ?? LenientInt(wrappedValue: nil)
    }
}

public struct Candidate: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    /// The old project-wide key (1-9), written by engines before fix numbers per marker. Read only to number
    /// the fixes that have no `number` yet (see CandidatesFile.numbers).
    @LenientInt public var slot: Int? = nil
    public var label: String
    public var file: String
    public var mark_id: String?
    public var note: String?
    public var base: String?
    public var region: [Double]?
    public var changed: [[Double]]?
    public var duration: Double?
    public var created: String?
    /// One recipe made at three strengths shares a group; strength is "soft" | "normal" | "hard".
    public var group: String? = nil
    public var strength: String? = nil
    /// The engine's check that the notes stayed the same where the sound changed.
    public var melody: MelodyCheck? = nil
    /// Engine seam hints. An absent array predates this check, an empty one means no hints.
    public struct Seam: Codable, Equatable, Sendable {
        public var at: Double?
        public var kind: String?
        public var db: Double?
    }
    public var seams: [Seam]? = nil
    /// Set when only this frequency band (Hz) was changed (made with band_only).
    public var band: [Double]? = nil
    /// Made from processing cards: `cards` true for the user's own (one per mark, replaced on each change),
    /// false for an AI's draft that can be opened as cards.
    public var chain: [ChainCard]? = nil
    public var cards: Bool? = nil
    /// The user's own card fix: the mark it was made from (engine `chain.rendered_mark_of`). A mark moved or
    /// changed since makes the chosen fix stale (`RenderedMark.staleReasons`), also after reopening. Older
    /// fixes have none.
    public var rendered_mark: RenderedMark? = nil
    /// Made on one instrument's stem: which, how much of the song there it is, and a warning when too little.
    public var stem: StemFit? = nil
    /// Provenance snapshot captured when this candidate rendered or recorded from stems.
    public var stem_provenance: MasterFile.StemProvenance? = nil
    /// 기준만큼 줄이기 with 다른 반복: the repetition it was compared with (the engine's pick when the card had none).
    public var donor: DonorUse? = nil
    /// The mark's 배음 제한 the effects were made with.
    public var harmonics: String? = nil
    /// 고정음 제거: the tones it cut and the ones it left (it could not tell them from a sung partial).
    public var tones: ToneReport? = nil
    /// Notes this fix moved on purpose (the 음정/박자 card): the melody check measures them instead of calling
    /// them moved notes.
    public var intended: [IntendedPitch]? = nil
    /// Its fix number, counted from 1 within its marker (fixes without a marker count on their own); given by
    /// the engine, never changed or reused. Older files have none: AppModel.number(of:) works it out.
    @LenientInt public var number: Int? = nil   // a "3" or a 2.5 reads as none (the engine's `_whole`), not as a broken file
    /// The stored number when the engine counts it as one (a whole number from 1, its `_whole(v, 1)`): a 0 or a
    /// negative one is no number, and the fix is numbered as if it had none.
    public var storedNumber: Int? { number.flatMap { $0 >= 1 ? $0 : nil } }

    public init(id: String, slot: Int? = nil, label: String, file: String, mark_id: String? = nil,
                note: String? = nil, base: String? = nil, region: [Double]? = nil, changed: [[Double]]? = nil,
                duration: Double? = nil, created: String? = nil, group: String? = nil, strength: String? = nil,
                melody: MelodyCheck? = nil, band: [Double]? = nil, chain: [ChainCard]? = nil, cards: Bool? = nil,
                stem: StemFit? = nil, stem_provenance: MasterFile.StemProvenance? = nil, donor: DonorUse? = nil,
                harmonics: String? = nil, tones: ToneReport? = nil,
                intended: [IntendedPitch]? = nil, number: Int? = nil, rendered_mark: RenderedMark? = nil) {
        self.id = id; self.slot = slot; self.label = label; self.file = file; self.mark_id = mark_id
        self.note = note; self.base = base; self.region = region; self.changed = changed
        self.duration = duration; self.created = created; self.group = group; self.strength = strength
        self.melody = melody; self.band = band; self.chain = chain; self.cards = cards; self.stem = stem
        self.stem_provenance = stem_provenance
        self.donor = donor; self.harmonics = harmonics; self.tones = tones; self.intended = intended
        self.number = number; self.rendered_mark = rendered_mark
    }

    public var strengthLevel: MarkAmount? { strength.flatMap(MarkAmount.init(rawValue:)) }
    /// The label in the app's language: the engine's own defaults are known; an AI's label is as written.
    public var shownLabel: String {
        switch label {
        case "카드로 고친 소리", "이펙트 수정본": return String(localized: "이펙트 수정본")   // the engine's labels
        case "AI 초안", "AI 수정본": return String(localized: "AI 수정본")
        default: return label
        }
    }
    /// The note in the app's language: a card fix is described from its cards (the engine writes Korean).
    public var shownNote: String? {
        guard let chain else { return note }
        let on = chain.filter(\.on).compactMap { c in
            CardKind(rawValue: c.kind).map { k in
                if k == .pitch {
                    // "음정/박자 -38¢ +20ms 75": the move, then its strength
                    var move: [String] = []
                    if let cents = c.cents, abs(cents) > 1e-6 { move.append(ChainCard.centsText(cents)) }
                    if let ms = c.shift_ms, abs(ms) > 1e-6 { move.append(ChainCard.shiftText(ms)) }
                    let what = move.isEmpty ? "" : " " + move.joined(separator: " ")
                    return "\(k.label)\(what) \(Int((c.amount * 100).rounded()))"
                }
                let ref = k == .attenuate && c.ref == "repeat" ? String(localized: "(다른 반복)") : ""
                return "\(k.label)\(ref) \(Int((c.amount * 100).rounded()))"
            }
        }
        let cards = on.isEmpty ? String(localized: "모두 끔") : on.joined(separator: " · ")
        guard let stem else { return cards }
        return String(localized: "\(stem.shown)에만: \(cards)")
    }
    /// Notes changed somewhere (false when kept or not checked).
    public var melodyChanged: Bool { melody?.kept == false }
    /// Where a pitched sound was taken out without the notes moving (a stray note, an instrument coming in).
    public var soundRemoved: [[Double]] { (melody?.removed ?? []).filter { $0.count == 2 } }
}

/// One processing card: which fix, whether it is on, and its 세기 (0...1). 기준만큼 줄이기 also keeps its 기준
/// (`ref` "near" | "repeat") and, for 다른 반복, `offset`: seconds from the mark to the repetition it uses.
/// 음정/박자 (`pitch`) also keeps `cents` (how far the note moves, ±200) and `shift_ms` (how far it moves in time,
/// ±120); both are read leniently: an odd value there is dropped, not a broken marks.json or candidates.json.
/// The mark a card fix was made from (candidates.json `rendered_mark`). Read leniently: a field of the wrong type
/// reads as none, and a value that is not an object reads as no record (`isRecord` false), as the engine treats it.
public struct RenderedMark: Codable, Equatable, Sendable {
    public var start: Double?
    public var end: Double?
    public var fmin: Double?
    public var fmax: Double?
    public var stem: String?
    public var harmonics: String?
    public var chain: [ChainCard]?
    /// The record held a `chain` key (the engine compares the cards only then).
    public var hasChain: Bool
    /// The value was an object. Not encoded.
    public var isRecord: Bool

    /// A mark start or end moved more than this (seconds) is a new place (engine `master.SPAN_TOL`).
    public static let spanTolerance = 0.01
    /// The engine rounds a candidate region to 1 ms and its window reaches this far past it (`master.EDGE`).
    public static let regionEdge = 0.005

    public init(start: Double?, end: Double?, fmin: Double? = nil, fmax: Double? = nil, stem: String? = nil,
                harmonics: String? = nil, chain: [ChainCard]? = nil) {
        self.start = start; self.end = end; self.fmin = fmin; self.fmax = fmax; self.stem = stem
        self.harmonics = harmonics; self.chain = chain; self.hasChain = chain != nil; self.isRecord = true
    }

    private enum CodingKeys: String, CodingKey { case start, end, fmin, fmax, stem, harmonics, chain }

    public init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
            start = nil; end = nil; fmin = nil; fmax = nil; stem = nil; harmonics = nil; chain = nil
            hasChain = false; isRecord = false
            return
        }
        start = (try? c.decodeIfPresent(Double.self, forKey: .start)) ?? nil
        end = (try? c.decodeIfPresent(Double.self, forKey: .end)) ?? nil
        fmin = (try? c.decodeIfPresent(Double.self, forKey: .fmin)) ?? nil
        fmax = (try? c.decodeIfPresent(Double.self, forKey: .fmax)) ?? nil
        stem = (try? c.decodeIfPresent(String.self, forKey: .stem)) ?? nil
        harmonics = (try? c.decodeIfPresent(String.self, forKey: .harmonics)) ?? nil
        chain = (try? c.decodeIfPresent([ChainCard].self, forKey: .chain)) ?? nil
        hasChain = c.contains(.chain)
        isRecord = true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(start, forKey: .start)
        try c.encodeIfPresent(end, forKey: .end)
        try c.encodeIfPresent(fmin, forKey: .fmin)
        try c.encodeIfPresent(fmax, forKey: .fmax)
        try c.encodeIfPresent(stem, forKey: .stem)
        try c.encodeIfPresent(harmonics, forKey: .harmonics)
        try c.encodeIfPresent(chain, forKey: .chain)
    }

    /// What a chain does (engine `master.chain_signature`): its active cards with the settings that change the
    /// sound. Off cards, a strength of 0 and missing cards do nothing, so chains that differ only there match.
    public struct CardSignature: Equatable, Sendable {
        public var kind: String
        public var amount: Double
        public var ref: String?
        public var offset: Double?
        public var cents: Double?
        public var shiftMs: Double?
        public var formant: Bool?
    }

    public static func chainSignature(_ chain: [ChainCard]?) -> [CardSignature] {
        func r(_ v: Double, _ places: Double) -> Double { (v * places).rounded() / places }
        return (chain ?? []).filter(\.isActive).map { c in
            var s = CardSignature(kind: c.kind, amount: r(c.amount, 1000))
            if c.kind == CardKind.attenuate.rawValue {
                let ref = c.ref ?? "near"
                s.ref = ref
                if ref == "repeat", let o = c.offset { s.offset = r(o, 1000) }
            }
            if c.kind == CardKind.pitch.rawValue {
                s.cents = r(c.cents ?? 0, 100)
                s.shiftMs = r(c.shift_ms ?? 0, 100)
                s.formant = c.formant ?? true
            }
            return s
        }.sorted { $0.kind < $1.kind }
    }

    private static func harmonicsMode(_ v: String?) -> String? { v == "partials" || v == "gaps" ? v : nil }

    private static func bandDiffers(_ a: Double?, _ b: Double?) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case let (x?, y?): return abs(x - y) > 0.5
        default: return true
        }
    }

    /// Why a card fix no longer matches its mark (engine `master.stale_reasons`): "span", "band", "stem",
    /// "harmonics", "chain" from a record; for an older fix without one, "outside" when the mark reaches past the
    /// stretch that was rendered (`region`, the mark plus the engine's padding). `currentChain` is the chain the
    /// mark renders with now (its own, or its defaults).
    public static func staleReasons(record: RenderedMark?, region: [Double]?, start: Double, end: Double,
                                    fmin: Double?, fmax: Double?, stem: String?, harmonics: String?,
                                    currentChain: [ChainCard]) -> [String] {
        var out: [String] = []
        if let rm = record, rm.isRecord {
            if let s = rm.start, let e = rm.end {
                if abs(s - start) > spanTolerance || abs(e - end) > spanTolerance { out.append("span") }
            } else {
                out.append("span")
            }
            if bandDiffers(rm.fmin, fmin) || bandDiffers(rm.fmax, fmax) { out.append("band") }
            let a = (rm.stem?.isEmpty == false) ? rm.stem : nil, b = (stem?.isEmpty == false) ? stem : nil
            if a != b { out.append("stem") }
            if harmonicsMode(rm.harmonics) != harmonicsMode(harmonics) { out.append("harmonics") }
            if rm.hasChain, chainSignature(rm.chain) != chainSignature(currentChain) { out.append("chain") }
            return out
        }
        if let r = region, r.count == 2 {
            let tol = spanTolerance + regionEdge
            if start < r[0] - tol || end > r[1] + tol { out.append("outside") }
        }
        return out
    }
}

public struct ChainCard: Codable, Equatable, Identifiable, Sendable {
    public var kind: String
    public var on: Bool
    public var amount: Double
    public var ref: String? = nil
    public var offset: Double? = nil
    public var cents: Double? = nil
    public var shift_ms: Double? = nil
    public var formant: Bool? = nil
    public var id: String { kind }

    public init(kind: String, on: Bool, amount: Double, ref: String? = nil, offset: Double? = nil,
                cents: Double? = nil, shift_ms: Double? = nil, formant: Bool? = nil) {
        self.kind = kind; self.on = on; self.amount = amount; self.ref = ref; self.offset = offset
        self.cents = cents; self.shift_ms = shift_ms; self.formant = formant
    }

    private enum CodingKeys: String, CodingKey { case kind, on, amount, ref, offset, cents, shift_ms, formant }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        on = try c.decode(Bool.self, forKey: .on)
        amount = try c.decode(Double.self, forKey: .amount)
        ref = try c.decodeIfPresent(String.self, forKey: .ref)
        offset = try c.decodeIfPresent(Double.self, forKey: .offset)
        cents = Self.finite((try? c.decodeIfPresent(Double.self, forKey: .cents)) ?? nil)
        shift_ms = Self.finite((try? c.decodeIfPresent(Double.self, forKey: .shift_ms)) ?? nil)
        formant = (try? c.decodeIfPresent(Bool.self, forKey: .formant)) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(on, forKey: .on)
        try c.encode(amount, forKey: .amount)
        try c.encodeIfPresent(ref, forKey: .ref)
        try c.encodeIfPresent(offset, forKey: .offset)
        try c.encodeIfPresent(Self.finite(cents), forKey: .cents)
        try c.encodeIfPresent(Self.finite(shift_ms), forKey: .shift_ms)
        try c.encodeIfPresent(formant, forKey: .formant)
    }

    private static func finite(_ v: Double?) -> Double? { v.flatMap { $0.isFinite ? $0 : nil } }

    /// Does something when rendered (the engine's `_active`): on with a strength above 0; 음정/박자 also needs a
    /// move (cents or shift_ms not 0, its `pitch_active`).
    public var isActive: Bool {
        guard on, amount > 0 else { return false }
        guard kind == CardKind.pitch.rawValue else { return true }
        return abs(cents ?? 0) > 1e-6 || abs(shift_ms ?? 0) > 1e-6
    }

    /// "-38¢", "+12¢"
    public static func centsText(_ cents: Double) -> String {
        let r = Int(cents.rounded())
        return r > 0 ? "+\(r)¢" : "\(r)¢"
    }

    /// "+20ms", "-8ms"
    public static func shiftText(_ ms: Double) -> String {
        let r = Int(ms.rounded())
        return r > 0 ? "+\(r)ms" : "\(r)ms"
    }
}

/// A note a fix moved on purpose (candidates.json `intended`): song seconds, and the move asked for.
public struct IntendedPitch: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var cents: Double?
    public var shift_ms: Double?

    public init(start: Double, end: Double, cents: Double? = nil, shift_ms: Double? = nil) {
        self.start = start; self.end = end; self.cents = cents; self.shift_ms = shift_ms
    }
}

/// What a 기준만큼 줄이기 (다른 반복) fix was compared with.
public struct DonorUse: Codable, Equatable, Sendable {
    public var offset: Double
    public var start: Double
    public var end: Double
    public var score: Double?
    /// true when the engine picked it (the card had no offset)
    public var auto: Bool?
    public var line: Int?
    public var section: String?
    public var flags: [String]?

    public init(offset: Double, start: Double, end: Double, score: Double? = nil, auto: Bool? = nil,
                line: Int? = nil, section: String? = nil, flags: [String]? = nil) {
        self.offset = offset; self.start = start; self.end = end; self.score = score
        self.auto = auto; self.line = line; self.section = section; self.flags = flags
    }
}

public struct ToneReport: Codable, Equatable, Sendable {
    public struct Left: Codable, Equatable, Sendable {
        public var hz: Double
        /// "partial": it may be a partial of the sung note; "unknown": no sung pitch to tell
        public var why: String

        public init(hz: Double, why: String) {
            self.hz = hz; self.why = why
        }
    }
    public var cut: [Double]
    public var left: [Left]

    public init(cut: [Double], left: [Left]) {
        self.cut = cut; self.left = left
    }
}

/// The cards, always in this order (the engine runs them so).
public enum CardKind: String, CaseIterable, Sendable {
    case declick, tonal, attenuate, denoise, deess, deshimmer, eq, dyneq, warmth, pitch
    public var label: String {
        switch self {
        case .declick: return String(localized: "톡 튀는 잡음 제거")
        case .tonal: return String(localized: "삐·윙 소리 제거")
        case .attenuate: return String(localized: "기준만큼 줄이기")
        case .denoise: return String(localized: "배경 잡음 제거")
        case .deess: return String(localized: "치찰음 다듬기")
        case .deshimmer: return String(localized: "쇳소리 제거")
        case .eq: return String(localized: "음색 밝기 조절 (EQ)")
        case .dyneq: return String(localized: "날카로운 고음 진정")
        case .warmth: return String(localized: "목소리 온기")
        case .pitch: return String(localized: "음정/박자")
        }
    }
    public func hint(band: Bool) -> String {
        switch self {
        case .declick: return String(localized: "툭 튀는 클릭·팝 소리")
        case .tonal: return String(localized: "높이가 일정한 삐·윙·휘파람 소리")
        case .attenuate: return String(localized: "주변이나 다른 소절보다 튀는 만큼만")
        case .denoise: return String(localized: "쉬— 하고 깔린 바람·배경 잡음")
        case .deess: return String(localized: "ㅅ·ㅈ·ㅊ 발음이 귀를 찌를 때 부드럽게")
        case .deshimmer: return band ? String(localized: "마커 대역의 날카로운 금속성 울림") : String(localized: "고음의 차가운 기계음·금속성 울림")
        case .eq: return band ? String(localized: "고른 주파수 높이의 소리를 낮춰요") : String(localized: "너무 날카로운 고음을 부드럽게 낮춰요")
        case .dyneq: return band ? String(localized: "마커 대역에서 세게 튀는 순간만 부드럽게") : String(localized: "세게 부를 때만 쏘는 소리·웅웅거림 진정")
        case .warmth: return String(localized: "차가운 AI 느낌을 덜고 따뜻한 숨결·입체감 더하기")
        case .pitch: return String(localized: "보컬의 한 음 높이와 타이밍 조정")
        }
    }
}

public struct MelodyCheck: Codable, Equatable, Sendable {
    public var kept: Bool?
    public var similarity: Double?
    /// Where notes moved or a sound was added.
    public var differs: [[Double]]?
    /// Where a pitched sound was taken out and nothing new came in; does not make `kept` false.
    public var removed: [[Double]]? = nil
    /// 음정/박자: how the intended move came out (one note), or each note's (several).
    public var pitch_fix: PitchFix? = nil
    public var pitch_fixes: [PitchFix]? = nil

    public init(kept: Bool? = nil, similarity: Double? = nil, differs: [[Double]]? = nil,
                removed: [[Double]]? = nil, pitch_fix: PitchFix? = nil, pitch_fixes: [PitchFix]? = nil) {
        self.kept = kept; self.similarity = similarity; self.differs = differs
        self.removed = removed; self.pitch_fix = pitch_fix; self.pitch_fixes = pitch_fixes
    }
}

/// What the melody check measured for a note moved on purpose (the 음정/박자 card).
public struct PitchFix: Codable, Equatable, Sendable {
    public var start: Double? = nil
    public var end: Double? = nil
    public var asked_cents: Double? = nil
    public var measured_cents: Double? = nil
    public var shift_ms: Double? = nil
    public var measured_shift_ms: Double? = nil
    public var orig_left_db: Double? = nil
    public var kept: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case start, end, asked_cents, expected_cents, measured_cents
        case shift_ms, expected_shift_ms, measured_shift_ms, orig_left_db, kept, within_tol
    }

    public init(start: Double? = nil, end: Double? = nil, asked_cents: Double? = nil, measured_cents: Double? = nil,
                shift_ms: Double? = nil, measured_shift_ms: Double? = nil, orig_left_db: Double? = nil, kept: Bool? = nil) {
        self.start = start
        self.end = end
        self.asked_cents = asked_cents
        self.measured_cents = measured_cents
        self.shift_ms = shift_ms
        self.measured_shift_ms = measured_shift_ms
        self.orig_left_db = orig_left_db
        self.kept = kept
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try? c.decodeIfPresent(Double.self, forKey: .start)
        end = try? c.decodeIfPresent(Double.self, forKey: .end)
        asked_cents = (try? c.decodeIfPresent(Double.self, forKey: .expected_cents))
            ?? (try? c.decodeIfPresent(Double.self, forKey: .asked_cents))
        measured_cents = try? c.decodeIfPresent(Double.self, forKey: .measured_cents)
        shift_ms = (try? c.decodeIfPresent(Double.self, forKey: .expected_shift_ms))
            ?? (try? c.decodeIfPresent(Double.self, forKey: .shift_ms))
        measured_shift_ms = try? c.decodeIfPresent(Double.self, forKey: .measured_shift_ms)
        orig_left_db = try? c.decodeIfPresent(Double.self, forKey: .orig_left_db)
        kept = (try? c.decodeIfPresent(Bool.self, forKey: .within_tol))
            ?? (try? c.decodeIfPresent(Bool.self, forKey: .kept))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(start, forKey: .start)
        try c.encodeIfPresent(end, forKey: .end)
        try c.encodeIfPresent(asked_cents, forKey: .expected_cents)
        try c.encodeIfPresent(measured_cents, forKey: .measured_cents)
        try c.encodeIfPresent(shift_ms, forKey: .expected_shift_ms)
        try c.encodeIfPresent(measured_shift_ms, forKey: .measured_shift_ms)
        try c.encodeIfPresent(orig_left_db, forKey: .orig_left_db)
        try c.encodeIfPresent(kept, forKey: .within_tol)
    }
}

public struct CandidatesFile: Codable, Sendable {
    public var candidates: [Candidate]
    /// The highest fix number ever given per marker ("" for fixes without one), engine-owned. An older engine
    /// may drop it; then the group's highest stored number stands in.
    public var numbering: [String: LenientInt]? = nil   // one odd value reads as none instead of failing the file

    public init(candidates: [Candidate], numbering: [String: LenientInt]? = nil) {
        self.candidates = candidates; self.numbering = numbering
    }

    /// Every candidate's fix number, by id: its stored `number`, else the engine's backfill rule (the shared
    /// cases are engine/tests/fixtures/numbering_cases.json). Per marker (`mark_id`; none is the group ""),
    /// the fixes without a number, in order of their old `slot` (1-9; anything else goes last) and then their
    /// place in the list, continue after the group's highest stored number or its `numbering`, whichever is
    /// larger. Only numbers from 1 count, stored or high-water, as the engine reads them (`_whole`,
    /// `clean_numbering`). A JSON 3.0 (a slot, a number, a high-water mark) reads as 3 here: JSONDecoder cannot
    /// tell the two apart, so for both sides to agree the engine has to read a whole-valued float as that int.
    public var numbers: [String: Int] {
        var top = (numbering ?? [:]).compactMapValues(\.wrappedValue).filter { $0.value >= 1 }
        var out: [String: Int] = [:]
        var waiting: [String: [(order: Int, index: Int, id: String)]] = [:]
        for (i, c) in candidates.enumerated() {
            let group = c.mark_id ?? ""
            if let n = c.storedNumber {
                out[c.id] = n
                top[group] = max(top[group] ?? 0, n)
            } else {
                let order = c.slot.flatMap { (1...9).contains($0) ? $0 : nil } ?? .max
                waiting[group, default: []].append((order, i, c.id))
            }
        }
        for (group, list) in waiting {
            var n = top[group] ?? 0
            for w in list.sorted(by: { ($0.order, $0.index) < ($1.order, $1.index) }) {
                guard n < .max else { break }   // past Int.max no number is left: none, as the engine gives none (no trap)
                n += 1
                out[w.id] = n
            }
        }
        return out
    }
}

public struct AppSettingsFile: Codable, Sendable {
    public var schema_version: Int = schemaVersion
    /// Return link for a Beat created from this Song. The engine owns the original project metadata.
    public var linked_beat: String? = nil
    public var lyrics_offset: Double = 0
    /// Suggestions (비슷한 곳) the user said are not the same sound.
    public var dismissed_suggestions: [String]? = nil
    /// 곡 점검 findings the user said are not a problem.
    public var dismissed_findings: [String]? = nil
    /// Fixed versions the user put away (보관): folded under the list; they keep their numbers and still play.
    public var archived_candidates: [String]? = nil
    /// 완성본 settings: the song pass and loudness the engine uses when it puts the chosen fixes together.
    public var master: MasterSettings? = nil

    public init(schema_version: Int = schemaVersion, lyrics_offset: Double = 0,
                dismissed_suggestions: [String]? = nil, dismissed_findings: [String]? = nil,
                archived_candidates: [String]? = nil, master: MasterSettings? = nil) {
        self.schema_version = schema_version; self.lyrics_offset = lyrics_offset
        self.dismissed_suggestions = dismissed_suggestions; self.dismissed_findings = dismissed_findings
        self.archived_candidates = archived_candidates; self.master = master
    }
}

/// How the 완성본 is made after the chosen fixes are in (app.json `master`; the engine fills the same defaults).
public struct MasterSettings: Codable, Equatable, Sendable {
    /// afftdn nr=18 nf=-40 on the whole song
    public var denoise = false
    /// a high shelf, 7.5 kHz -4.5 dB
    public var soften = false
    /// zero-FFmpeg dynamic vocal glare, HF Side fizz, and slew polish
    public var polish = false
    /// plain gain to `target` LUFS, stopped by `ceiling` dBTP (no limiter)
    public var loudness = true
    public var target = -14.0
    public var ceiling = -1.0
    /// "gain" (plain gain, no limiter) or "loudnorm_dynamic" (2-pass EBU R128). A String, not an enum: one value
    /// this build does not know must not fail app.json (which would wipe its other settings on the next save).
    public var loudness_mode = "gain"
    /// loudnorm_dynamic's loudness range target, LU (1...20)
    public var lra = 11.0

    public static let loudnessModes = ["gain", "true_peak_limit", "loudnorm_dynamic"]

    public init() {}

    /// Missing keys keep their defaults, as in the engine; `loudness_mode` and `lra` are read leniently.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        denoise = try c.decodeIfPresent(Bool.self, forKey: .denoise) ?? false
        soften = try c.decodeIfPresent(Bool.self, forKey: .soften) ?? false
        polish = try c.decodeIfPresent(Bool.self, forKey: .polish) ?? false
        loudness = try c.decodeIfPresent(Bool.self, forKey: .loudness) ?? true
        target = try c.decodeIfPresent(Double.self, forKey: .target) ?? -14
        ceiling = try c.decodeIfPresent(Double.self, forKey: .ceiling) ?? -1
        loudness_mode = ((try? c.decodeIfPresent(String.self, forKey: .loudness_mode)) ?? nil) ?? "gain"
        if let v = (try? c.decodeIfPresent(Double.self, forKey: .lra)) ?? nil, v.isFinite {
            lra = min(20, max(1, v))
        } else if let str = (try? c.decodeIfPresent(String.self, forKey: .lra)) ?? nil,
                  let v = Double(str.trimmingCharacters(in: .whitespacesAndNewlines)), v.isFinite {
            lra = min(20, max(1, v))
        }
    }

    /// The settings as the engine uses them (master.py `_settings`): an unknown mode is "gain"; target, ceiling and
    /// LRA kept in range (LRA to 0.1 LU). Two settings that make the same 완성본 compare equal this way.
    public func normalized() -> MasterSettings {
        var s = self
        if !Self.loudnessModes.contains(s.loudness_mode) { s.loudness_mode = "gain" }
        s.target = s.target.isFinite ? min(-6, max(-30, s.target)) : -14
        s.ceiling = s.ceiling.isFinite ? min(0, max(-6, s.ceiling)) : -1
        s.lra = s.lra.isFinite ? (min(20, max(1, s.lra)) * 10).rounded(.toNearestOrAwayFromZero) / 10 : 11
        return s
    }
}

/// master.json, written by the engine: the 완성본 and what went into it.
public struct MasterFile: Codable, Equatable, Sendable {
    public struct Inputs: Codable, Equatable, Sendable {
        public var fixes: [Fix]
        /// every candidate the chosen ones were built on (their audio is what each change is measured from)
        public var bases: [Base]?
        public var settings: MasterSettings
        public var audio_sha256: String? = nil

        public init(fixes: [Fix], bases: [Base]? = nil, settings: MasterSettings, audio_sha256: String? = nil) {
            self.fixes = fixes; self.bases = bases; self.settings = settings; self.audio_sha256 = audio_sha256
        }
    }
    public struct Base: Codable, Equatable, Sendable {
        public var id: String
        public var file: String?

        public init(id: String, file: String? = nil) { self.id = id; self.file = file }
    }
    public struct Fix: Codable, Equatable, Sendable {
        public var mark_id: String
        public var candidate_id: String
        public var file: String?

        public init(mark_id: String, candidate_id: String, file: String? = nil) {
            self.mark_id = mark_id; self.candidate_id = candidate_id; self.file = file
        }
    }
    public struct Level: Codable, Equatable, Sendable {
        public var i: Double?
        public var tp: Double?

        public init(i: Double? = nil, tp: Double? = nil) { self.i = i; self.tp = tp }
    }
    public struct PeakMoment: Codable, Equatable, Hashable, Sendable {
        public var at: Double
        public var db: Double? = nil
        public var tp: Double? = nil

        public init(at: Double, db: Double? = nil, tp: Double? = nil) {
            self.at = at; self.db = db; self.tp = tp
        }
    }
    public struct Loudness: Codable, Equatable, Sendable {
        public var on: Bool
        public var target: Double
        public var ceiling: Double
        public var before: Level
        public var gain_db: Double
        public var after: Level
        public var stopped_by_peak: Bool
        /// the mode asked for, the one used (a dynamic pass that could not run falls back), and whether the
        /// target was reached; loudness range before and after, LU
        public var mode: String? = nil
        public var effective_mode: String? = nil
        public var target_met: Bool? = nil
        public var lra_before: Double? = nil
        public var lra_after: Double? = nil
        public var max_gr_db: Double? = nil
        public var max_gr_time_s: Double? = nil
        public var gr_peaks: [PeakMoment]? = nil

        public init(on: Bool, target: Double, ceiling: Double, before: Level, gain_db: Double, after: Level,
                    stopped_by_peak: Bool, mode: String? = nil, effective_mode: String? = nil, target_met: Bool? = nil,
                    lra_before: Double? = nil, lra_after: Double? = nil, max_gr_db: Double? = nil,
                    max_gr_time_s: Double? = nil, gr_peaks: [PeakMoment]? = nil) {
            self.on = on; self.target = target; self.ceiling = ceiling; self.before = before
            self.gain_db = gain_db; self.after = after; self.stopped_by_peak = stopped_by_peak
            self.mode = mode; self.effective_mode = effective_mode; self.target_met = target_met
            self.lra_before = lra_before; self.lra_after = lra_after; self.max_gr_db = max_gr_db
            self.max_gr_time_s = max_gr_time_s; self.gr_peaks = gr_peaks
        }
    }
    public struct MasterDiagnostics: Codable, Equatable, Sendable {
        public var true_peak_4x_db: Double? = nil
        public var peak_time_s: Double? = nil
        public var crest_db: Double? = nil
        public var plr_db: Double? = nil
        public var low_corr: Double? = nil
        public var clip_runs: Int? = nil
        public var dc_offset_db: Double? = nil

        public init(true_peak_4x_db: Double? = nil, peak_time_s: Double? = nil, crest_db: Double? = nil, plr_db: Double? = nil,
                    low_corr: Double? = nil, clip_runs: Int? = nil, dc_offset_db: Double? = nil) {
            self.true_peak_4x_db = true_peak_4x_db; self.peak_time_s = peak_time_s; self.crest_db = crest_db; self.plr_db = plr_db
            self.low_corr = low_corr; self.clip_runs = clip_runs; self.dc_offset_db = dc_offset_db
        }
    }
    public struct Warning: Codable, Equatable, Hashable, Sendable {
        public var key: String
        public var marks: [Int]
        public var at: [Double]?

        public init(key: String, marks: [Int], at: [Double]? = nil) {
            self.key = key; self.marks = marks; self.at = at
        }
    }
    public var file: String
    public var created: String
    public var duration: Double
    public var inputs: Inputs
    public var changed: [[Double]]
    public var loudness: Loudness
    public struct StemProvenance: Codable, Equatable, Sendable {
        public var provider: String?
        public var model: String?
        public var weights_license: String?
        public var license_tier: String?
        public var commercial_safe: Bool?
        public var used_stems: [String]?
        public var used_in_master: Bool?

        public init(provider: String? = nil, model: String? = nil, weights_license: String? = nil,
                    license_tier: String? = nil, commercial_safe: Bool? = nil,
                    used_stems: [String]? = nil, used_in_master: Bool? = nil) {
            self.provider = provider; self.model = model; self.weights_license = weights_license
            self.license_tier = license_tier; self.commercial_safe = commercial_safe
            self.used_stems = used_stems; self.used_in_master = used_in_master
        }

        public var licenseTier: StemsFile.LicenseTier {
            StemsFile.classifyLicense(
                licenseTier: license_tier,
                weightsLicense: weights_license,
                model: model,
                provider: provider,
                commercialSafe: commercial_safe
            )
        }
    }
    public var stem_provenance: StemProvenance? = nil
    public var diagnostics: MasterDiagnostics? = nil
    public var warnings: [Warning]

    public init(file: String, created: String, duration: Double, inputs: Inputs, changed: [[Double]],
                loudness: Loudness, diagnostics: MasterDiagnostics? = nil, warnings: [Warning]) {
        self.file = file; self.created = created; self.duration = duration; self.inputs = inputs
        self.changed = changed; self.loudness = loudness; self.diagnostics = diagnostics; self.warnings = warnings
    }
}

/// 코덱 미리듣기 (codec.json, written by the engine): the 완성본 through the codecs streaming services use,
/// decoded back on the song's clock (`codec-<preset>-<id>.f32`, headerless interleaved float, mapped as it is),
/// with the peaks each decode reaches.
public struct CodecFile: Codable, Equatable, Sendable {
    public struct Overs: Codable, Equatable, Sendable {
        /// samples past full scale (a 16-bit decode clips them), the places they make, and the first 20 of
        /// those, [start, end) seconds
        public var samples: Int
        public var count: Int
        public var places: [[Double]]

        public init(samples: Int, count: Int, places: [[Double]]) {
            self.samples = samples; self.count = count; self.places = places
        }
    }
    public struct Version: Codable, Equatable, Identifiable, Sendable {
        public var preset: String
        public var service: String
        public var codec: String
        public var kbps: Int
        public var encoder: String?
        public var file: String
        public var peak_db: Double?
        public var tp: Double?
        public var i: Double?
        public var overs: Overs
        /// encoders that failed before the one that made it
        public var tried: [Tried]?
        /// dB between the 완성본's ceiling and this decode's true peak (negative: the decode goes past it)
        public var peak_margin: Double? = nil
        public var peak_time_s: Double? = nil
        public var tp_peaks: [MasterFile.PeakMoment]? = nil
        public var id: String { preset }

        public init(preset: String, service: String, codec: String, kbps: Int, encoder: String? = nil,
                    file: String, peak_db: Double? = nil, tp: Double? = nil, i: Double? = nil,
                    overs: Overs, tried: [Tried]? = nil, peak_margin: Double? = nil,
                    peak_time_s: Double? = nil, tp_peaks: [MasterFile.PeakMoment]? = nil) {
            self.preset = preset; self.service = service; self.codec = codec; self.kbps = kbps
            self.encoder = encoder; self.file = file; self.peak_db = peak_db; self.tp = tp; self.i = i
            self.overs = overs; self.tried = tried; self.peak_margin = peak_margin
            self.peak_time_s = peak_time_s; self.tp_peaks = tp_peaks
        }
    }
    public struct PreviousSummary: Codable, Equatable, Sendable {
        public var master_file: String? = nil
        public var ceiling: Double? = nil
        public var master_i: Double? = nil
        public var master_tp: Double? = nil
        public var worst_tp: Double? = nil
        public var over_ceiling_count: Int? = nil
        public var overs_samples: Int? = nil

        public init(master_file: String? = nil, ceiling: Double? = nil, master_i: Double? = nil,
                    master_tp: Double? = nil, worst_tp: Double? = nil,
                    over_ceiling_count: Int? = nil, overs_samples: Int? = nil) {
            self.master_file = master_file; self.ceiling = ceiling; self.master_i = master_i
            self.master_tp = master_tp; self.worst_tp = worst_tp
            self.over_ceiling_count = over_ceiling_count; self.overs_samples = overs_samples
        }
    }
    public struct Tried: Codable, Equatable, Sendable {
        public var encoder: String
        public var why: String

        public init(encoder: String, why: String) { self.encoder = encoder; self.why = why }
    }
    public struct Skipped: Codable, Equatable, Sendable {
        public var preset: String
        public var why: String

        public init(preset: String, why: String) { self.preset = preset; self.why = why }
    }
    /// the engine's recipe (codec.py RECIPE, kept in step here): another one is an older way of making it
    public static let currentRecipe = 3
    public var recipe: Int?
    public var created: String
    /// the 완성본 file it was made from: another one there now means it is out of date
    public var master_file: String
    public var master_tp: Double?
    /// each version's file: raw interleaved float32 at this rate and channel count
    public var sample_rate: Double
    public var channels: Int
    public var versions: [Version]
    public var skipped: [Skipped]?
    /// a lower ceiling that keeps every decode under full scale (nil: the ceiling there is fine)
    public var suggested_ceiling: Double? = nil
    public var previous_summary: PreviousSummary? = nil

    public init(recipe: Int? = nil, created: String, master_file: String, master_tp: Double? = nil,
                sample_rate: Double, channels: Int, versions: [Version], skipped: [Skipped]? = nil,
                suggested_ceiling: Double? = nil, previous_summary: PreviousSummary? = nil) {
        self.recipe = recipe; self.created = created; self.master_file = master_file
        self.master_tp = master_tp; self.sample_rate = sample_rate; self.channels = channels
        self.versions = versions; self.skipped = skipped; self.suggested_ceiling = suggested_ceiling
        self.previous_summary = previous_summary
    }
}

/// 곡 전체 점검 (checkup.json, written by the engine). A finding is a suggestion: accepting it makes a mark.
public struct Finding: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var check: String
    public var scope: String            // "place" (has start/end) or "song" (a note about the whole song)
    public var start: Double?
    public var end: Double?
    public var fmin: Double?
    public var fmax: Double?
    public var score: Double?
    public var kind: MarkKind
    public var title: String
    public var detail: String
    public var chain: [ChainCard]?
    /// The title and detail as a key and arguments, so the app can say them in its language.
    public var msg: FindingMsg? = nil
    /// 음정: the note sung off its pitch (MIDI number) and its part.
    public var pitch: Int? = nil
    public var pitch_part: String? = nil
    /// What an accepted mark keeps (a pitch finding on a local stem keeps only ["timing"]: its note may move).
    public var keep: [String]? = nil
    /// 음정 measured from the mix (no vocal stem to measure): a guess, with no card to fix it.
    public var from_mix: Bool? = nil

    public init(id: String, check: String, scope: String, start: Double? = nil, end: Double? = nil,
                fmin: Double? = nil, fmax: Double? = nil, score: Double? = nil, kind: MarkKind,
                title: String, detail: String, chain: [ChainCard]? = nil, msg: FindingMsg? = nil,
                pitch: Int? = nil, pitch_part: String? = nil, keep: [String]? = nil, from_mix: Bool? = nil) {
        self.id = id; self.check = check; self.scope = scope; self.start = start; self.end = end
        self.fmin = fmin; self.fmax = fmax; self.score = score; self.kind = kind
        self.title = title; self.detail = detail; self.chain = chain; self.msg = msg
        self.pitch = pitch; self.pitch_part = pitch_part; self.keep = keep; self.from_mix = from_mix
    }

    public var isPlace: Bool { scope != "song" && start != nil && end != nil }
    public var shownTitle: String { msg.flatMap { FindingText.text($0)?.title } ?? title }
    public var shownDetail: String {
        guard let text = msg.flatMap({ FindingText.text($0)?.detail }) else { return detail }
        // the engine's own detail already says it; the app's words need the note
        return from_mix == true ? text + String(localized: " (믹스에서 추정 — 스템을 나누면 더 정확해요)") : text
    }
}

public struct FindingMsg: Codable, Equatable, Sendable {
    public var key: String
    public var args: [String: Arg] = [:]

    public init(key: String, args: [String: Arg] = [:]) {
        self.key = key; self.args = args
    }

    public enum Arg: Codable, Equatable, Sendable {
        case text(String), number(Double), none
        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .none }
            else if let d = try? c.decode(Double.self) { self = .number(d) }
            else { self = .text(try c.decode(String.self)) }
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .text(let s): try c.encode(s)
            case .number(let d): try c.encode(d)
            case .none: try c.encodeNil()
            }
        }
    }

    public func text(_ k: String) -> String? { if case .text(let s)? = args[k] { return s }; return nil }
    public func number(_ k: String) -> Double { if case .number(let d)? = args[k] { return d }; return 0 }
    public func int(_ k: String) -> Int { Int(number(k).rounded()) }
    /// A number with `digits` decimals, as text (so every language shows it the same way).
    public func fixed(_ k: String, _ digits: Int) -> String { String(format: "%.\(digits)f", number(k)) }
}

/// 곡 점검 findings in the app's language, from the engine's key and arguments (checkup.py). Lyrics and the
/// song's own section names are passed through; section names the importer made are translated.
public enum FindingText {
    public static func text(_ m: FindingMsg) -> (title: String, detail: String)? {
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

public struct CheckupFile: Codable, Equatable, Sendable {
    public struct Check: Codable, Equatable, Sendable {
        public var check: String
        public var name: String
        public var found: Int
        public var ran: Bool
        public init(check: String, name: String, found: Int, ran: Bool) {
            self.check = check; self.name = name; self.found = found; self.ran = ran
        }
    }
    public var algorithm: String?
    public var at: String?
    public var checks: [Check]
    public var findings: [Finding]

    public init(algorithm: String? = nil, at: String? = nil, checks: [Check], findings: [Finding]) {
        self.algorithm = algorithm; self.at = at; self.checks = checks; self.findings = findings
    }
}

/// A place the engine found that sounds like a mark (비슷한 곳 찾기). Not a mark until the user accepts it.
public struct Suggestion: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var start: Double
    public var end: Double
    public var score: Double

    public init(id: String, start: Double, end: Double, score: Double) {
        self.id = id; self.start = start; self.end = end; self.score = score
    }
}

/// One search, from one mark. `template` is the stretch of sound the engine actually used. A tone search
/// ("tone-v1", from a marker whose 고정음 제거 is on) found where the same `tone_hz` stands out.
public struct SimilarSearch: Codable, Equatable, Sendable {
    public var mark_id: String
    public var mark: [Double]?
    public var algorithm: String?
    public var at: String?
    public var template: [Double]?
    public var suggestions: [Suggestion]
    public var tone_hz: Double? = nil
    public var band: [Double]? = nil
    /// A CLAP semantic search's text (what was described), as the engine normalized it.
    public var query: String? = nil
    public var isTone: Bool { algorithm == "tone-v1" && tone_hz != nil }

    public init(mark_id: String, mark: [Double]? = nil, algorithm: String? = nil, at: String? = nil,
                template: [Double]? = nil, suggestions: [Suggestion], tone_hz: Double? = nil,
                band: [Double]? = nil, query: String? = nil) {
        self.mark_id = mark_id; self.mark = mark; self.algorithm = algorithm; self.at = at
        self.template = template; self.suggestions = suggestions; self.tone_hz = tone_hz
        self.band = band; self.query = query
    }
}

/// 다른 반복 (donors.json, engine-owned): where the marked lyric line is sung again, lined up with the mark.
public struct Donor: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var line: Int?
    public var section: String?
    public var text: String?
    public var start: Double
    public var end: Double
    /// seconds from the mark to this repetition (what 기준으로 writes into the card)
    public var offset: Double
    public var score: Double?
    public var clean_db: Double?
    public var context_db: Double?
    /// "key" another key, "level" another arrangement, "timing" timed differently, "same" may hold the same sound
    public var flags: [String]?
    public var isFlagged: Bool { !(flags ?? []).isEmpty }
    /// the engine picks a repetition by itself only unflagged and at least this well lined up (donors.MIN_SCORE)
    public static let minAutoScore = 0.5

    public init(id: String, line: Int? = nil, section: String? = nil, text: String? = nil, start: Double, end: Double,
                offset: Double, score: Double? = nil, clean_db: Double? = nil, context_db: Double? = nil, flags: [String]? = nil) {
        self.id = id; self.line = line; self.section = section; self.text = text; self.start = start
        self.end = end; self.offset = offset; self.score = score; self.clean_db = clean_db
        self.context_db = context_db; self.flags = flags
    }
}

public struct DonorSearch: Codable, Equatable, Sendable {
    public var mark_id: String
    public var mark: [Double]?
    public var band: [Double]?
    public var lyrics_offset: Double?
    public var at: String?
    public var algorithm: String?
    public var donors: [Donor]

    public init(mark_id: String, mark: [Double]? = nil, band: [Double]? = nil, lyrics_offset: Double? = nil,
                at: String? = nil, algorithm: String? = nil, donors: [Donor]) {
        self.mark_id = mark_id; self.mark = mark; self.band = band; self.lyrics_offset = lyrics_offset
        self.at = at; self.algorithm = algorithm; self.donors = donors
    }
}

public struct DonorsFile: Codable, Sendable {
    public var searches: [DonorSearch]
    public init(searches: [DonorSearch]) { self.searches = searches }
}

public struct SuggestionsFile: Codable, Sendable {
    public var searches: [SimilarSearch]
    public init(searches: [SimilarSearch]) { self.searches = searches }
}

/// 박자·마디 (tempo.json, engine `beats`): beats, downbeats, bars and key on the original song's clock. View only.
public struct TempoFile: Codable, Equatable, Sendable {
    public struct KeyInfo: Codable, Equatable, Sendable {
        /// pitch class, 0 = C
        public var root: Int
        /// "major" | "minor"
        public var mode: String
        public var name: String?
        public var confidence: Double?

        public init(root: Int, mode: String, name: String? = nil, confidence: Double? = nil) {
            self.root = root; self.mode = mode; self.name = name; self.confidence = confidence
        }
    }
    public struct Bar: Codable, Equatable, Sendable {
        /// 1-based
        public var bar: Int
        public var start: Double
        public var end: Double
        public var bpm: Double?

        public init(bar: Int, start: Double, end: Double, bpm: Double? = nil) {
            self.bar = bar; self.start = start; self.end = end; self.bpm = bpm
        }
    }
    public var schema_version: Int? = nil
    public var at: String? = nil
    public var audio_sha256: String? = nil
    public var algorithm: String? = nil
    public var bpm: Double? = nil
    public var time_signature: String? = nil
    public var key: KeyInfo? = nil
    public var beats: [Double]? = nil
    public var downbeats: [Double]? = nil
    public var bars: [Bar]? = nil

    public init(schema_version: Int? = nil, at: String? = nil, audio_sha256: String? = nil,
                algorithm: String? = nil, bpm: Double? = nil, time_signature: String? = nil,
                key: KeyInfo? = nil, beats: [Double]? = nil, downbeats: [Double]? = nil, bars: [Bar]? = nil) {
        self.schema_version = schema_version; self.at = at; self.audio_sha256 = audio_sha256
        self.algorithm = algorithm; self.bpm = bpm; self.time_signature = time_signature
        self.key = key; self.beats = beats; self.downbeats = downbeats; self.bars = bars
    }
}

public struct SessionFile: Codable, Sendable {
    public struct Range: Codable, Sendable {
        public var start: Double
        public var end: Double
        public var fmin: Double? = nil
        public var fmax: Double? = nil

        public init(start: Double, end: Double, fmin: Double? = nil, fmax: Double? = nil) {
            self.start = start; self.end = end; self.fmin = fmin; self.fmax = fmax
        }
    }
    public var schema_version: Int = schemaVersion
    public var pid: Int32
    public var playhead: Double
    public var selection: Range?
    public var active_source: String   // "original", a candidate id, "master", or "codec:<preset>"
    public var active_label: String    // the fix's name (no number: fix numbers count per marker), 원본, 완성본, …
    public var residual: Bool? = nil   // true: hearing a difference (original − candidate, or 완성본 − codec version)
    public var loop: Bool
    /// The marker open in the app (nil: none); a bare "3번 수정본" means its fix 3.
    public var open_mark: String? = nil
    /// True while this project is open in this app; false once the app switched to another or quit.
    public var open: Bool? = nil
    /// What this app build takes from the engine: "ai_marks" (ai_marks.json), "numbers" (fix numbers per marker).
    public var caps: [String]? = nil
    /// The stems heard alone (솔로) and left out (뮤트) now, sorted; nil when none.
    public var solo_stems: [String]? = nil
    public var muted_stems: [String]? = nil
    /// The open marker's cards as they stand (its defaults when untouched); nil with no marker open.
    public var open_mark_chain: [ChainCard]? = nil
    public var updated: String

    public init(schema_version: Int = schemaVersion, pid: Int32, playhead: Double, selection: Range? = nil,
                active_source: String, active_label: String, residual: Bool? = nil, loop: Bool,
                open_mark: String? = nil, open: Bool? = nil, caps: [String]? = nil,
                solo_stems: [String]? = nil, muted_stems: [String]? = nil,
                open_mark_chain: [ChainCard]? = nil, updated: String) {
        self.schema_version = schema_version; self.pid = pid; self.playhead = playhead
        self.selection = selection; self.active_source = active_source; self.active_label = active_label
        self.residual = residual; self.loop = loop; self.open_mark = open_mark; self.open = open
        self.caps = caps; self.solo_stems = solo_stems; self.muted_stems = muted_stems
        self.open_mark_chain = open_mark_chain; self.updated = updated
    }
}

public enum ISO {
    /// Milliseconds, so a request and a candidate made in the same second still order correctly.
    public static let formatter: ISO8601DateFormatter = {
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
    public static func now() -> String { formatter.string(from: Date()) }
    /// Parses with or without milliseconds, and the older engine's "+0900" offsets.
    public static func parse(_ s: String) -> Date? {
        if let d = formatter.date(from: s) ?? plain.date(from: s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return f.date(from: s)
    }
}

/// stems.json (engine): per-instrument copies of the song, lined up and level-matched with the original.
public struct StemsFile: Codable, Equatable, Sendable {
    public enum LicenseTier: String, Codable, Sendable, CaseIterable {
        case cleared
        case unverified
        case datasetNotice = "dataset_notice"
        case authorRestricted = "author_restricted"

        public var requiresReview: Bool { self == .datasetNotice || self == .authorRestricted }
    }

    /// Canonical markers aligned with Python `models.py` and Rust `stems.rs`.
    public static let restrictedMarkers = ["#327", "research", "non-commercial", "noncommercial",
                                           "non commercial", "cc-by-nc", "cc by-nc", "연구용", "비상업"]
    public static let datasetNoticeMarkers = ["musdb18", "moisesdb", "dataset_notice"]
    public static let restrictedModelIds: Set<String> = [
        "htdemucs", "htdemucs_6s",
        "deformer", "deformer_s", "deformer_m", "deformer_paper", "deformer_paper_adv",
        "deformer-s", "deformer-m", "deformer-paper", "deformer-paper-adv",
        "demucs-cli", "managed-demucs-cli", "managed-deformer-m", "managed-deformer-s",
    ]
    /// Registry IDs of managed or system DeFormer / Demucs CLI installs (`managed-deformer-m-2`, `system-demucs-cli` …):
    /// author_restricted whatever the runner is named or marked (the engine's `_RESTRICTED_RUNNER_PREFIXES`).
    public static let restrictedRunnerPrefixes = [
        "managed-deformer", "managed-demucs", "system-deformer", "system-demucs", "deformer-", "demucs-cli",
    ]

    public static func isRestrictedRunnerID(_ runnerID: String?) -> Bool {
        let rid = (runnerID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !rid.isEmpty else { return false }
        return restrictedModelIds.contains(rid) || restrictedRunnerPrefixes.contains { rid.hasPrefix($0) }
    }
    public static let datasetNoticeModelIds: Set<String> = [
        "kim-melband-roformer", "kim-melband-roformer-onnx", "mel-roformer-kim-vocal-2",
        "scnet", "scnet-onnx", "scnet-large", "scnet-large-onnx",
        "kim-melband-roformer+scnet-large", "subroformer",
    ]

    private static func mentionsDeFormer(_ lower: String) -> Bool {
        if lower.contains("facebook/deformer") || lower.contains("facebookresearch/deformer") {
            return true
        }
        return lower.range(
            of: "(?<![a-z0-9])deformer(?:[_-](?:s|m|paper(?:[_-]adv)?))?(?![a-z0-9])",
            options: .regularExpression
        ) != nil
    }

    public static func classifyLicense(
        licenseTier: String? = nil,
        weightsLicense: String? = nil,
        model: String? = nil,
        provider: String? = nil,
        commercialSafe: Bool? = nil,
        tool: String? = nil,
        runnerID: String? = nil,
        termsURL: String? = nil
    ) -> LicenseTier {
        if let raw = licenseTier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let parsed = LicenseTier(rawValue: raw) {
            return parsed
        }
        let text = [weightsLicense, tool, runnerID, termsURL]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        let modelName = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tokens = Set(modelName.split(whereSeparator: { $0 == "+" || $0 == "," }).map { $0.trimmingCharacters(in: .whitespaces) })
        if restrictedMarkers.contains(where: text.contains)
            || !tokens.isDisjoint(with: restrictedModelIds)
            || modelName.contains("htdemucs")
            || mentionsDeFormer(modelName)
            || mentionsDeFormer(text)
            || isRestrictedRunnerID(runnerID) {
            return .authorRestricted
        }
        if datasetNoticeMarkers.contains(where: text.contains)
            || !tokens.isDisjoint(with: datasetNoticeModelIds) {
            return .datasetNotice
        }
        if provider?.lowercased() == "aftertake-beat" || commercialSafe == true {
            return .cleared
        }
        return .unverified
    }

    /// Where the stems came from. Every field is optional: older files write `"source": {}`, Suno imports
    /// `clip_id` and `mode`, a local split `provider: "local-mlx"` or `"local-onnx"` with its model, weights
    /// licence and how it ran (`quality`, `num_overlap` for RoFormer or `shifts` for Demucs, `resampler`, and on
    /// ONNX Runtime what it really ran on: `execution_provider`, `cpu_fallback`),
    /// external lossless DAW/tool WAVs `provider: "external"` or `"import"`, a song made from a beat `"aftertake-beat"`.
    public struct Source: Codable, Equatable, Sendable {
        public var provider: String? = nil
        /// the ONNX Runtime provider that ran the split: "DmlExecutionProvider", "CoreMLExecutionProvider", or
        /// "CPUExecutionProvider" as soon as one of its graphs ended there; null when no ONNX graph ran (MLX)
        public var execution_provider: String? = nil
        /// the CPU did work an accelerator was asked for
        public var cpu_fallback: Bool? = nil
        public var mode: String? = nil
        public var model: String? = nil
        public var model_sha: String? = nil
        public var weights_license: String? = nil
        public var license_tier: String? = nil
        public var commercial_safe: Bool? = nil
        public var tool: String? = nil
        public var runner_id: String? = nil
        public var terms_url: String? = nil
        public var confirmed_at: String? = nil
        /// the stems add up to the original sample for sample (a local split or verified lossless external WAVs)
        public var sample_locked: Bool? = nil
        public var remainder_folded: Bool? = nil
        public var raw_residual_rms_db: Double? = nil
        public var residual_rms_db: Double? = nil
        public var clip_id: String? = nil
        /// a local split's 빠르게 ("fast") or 정밀하게 ("precise")
        public var quality: String? = nil
        public var num_overlap: Int? = nil
        public var shifts: Int? = nil
        public var resampler: String? = nil

        public init(provider: String? = nil, mode: String? = nil, model: String? = nil, model_sha: String? = nil,
                    weights_license: String? = nil, license_tier: String? = nil, commercial_safe: Bool? = nil,
                    tool: String? = nil, runner_id: String? = nil, terms_url: String? = nil, confirmed_at: String? = nil,
                    sample_locked: Bool? = nil, remainder_folded: Bool? = nil,
                    raw_residual_rms_db: Double? = nil,
                    residual_rms_db: Double? = nil, clip_id: String? = nil, quality: String? = nil,
                    num_overlap: Int? = nil, shifts: Int? = nil, resampler: String? = nil,
                    execution_provider: String? = nil, cpu_fallback: Bool? = nil) {
            self.execution_provider = execution_provider; self.cpu_fallback = cpu_fallback
            self.provider = provider; self.mode = mode; self.model = model; self.model_sha = model_sha
            self.weights_license = weights_license; self.license_tier = license_tier
            self.commercial_safe = commercial_safe; self.tool = tool; self.runner_id = runner_id; self.terms_url = terms_url
            self.confirmed_at = confirmed_at
            self.sample_locked = sample_locked; self.remainder_folded = remainder_folded
            self.raw_residual_rms_db = raw_residual_rms_db; self.residual_rms_db = residual_rms_db; self.clip_id = clip_id
            self.quality = quality; self.num_overlap = num_overlap; self.shifts = shifts; self.resampler = resampler
        }

        /// The engine's `LOCAL_PROVIDERS`: a split made on this computer, whichever runtime ran it.
        public static let localProviders: Set<String> = ["local-mlx", "local-onnx"]
        public var isLocalSplit: Bool { provider.map(Self.localProviders.contains) ?? false }
        public var isExternalSplit: Bool { provider == "external" || provider == "import" }
        public var licenseTier: StemsFile.LicenseTier {
            StemsFile.classifyLicense(
                licenseTier: license_tier,
                weightsLicense: weights_license,
                model: model,
                provider: provider,
                commercialSafe: commercial_safe,
                tool: tool,
                runnerID: runner_id,
                termsURL: terms_url
            )
        }
        /// Weights requiring license/dataset review before commercial release (`dataset_notice` or `author_restricted`).
        public var isResearchWeights: Bool { licenseTier.requiresReview }

        /// Markers covering both restricted and non-commercial training-dataset weights.
        public static let researchMarkers = StemsFile.restrictedMarkers + StemsFile.datasetNoticeMarkers
        public static func isResearchWeights(_ license: String?) -> Bool {
            guard let license = license?.lowercased(), !license.isEmpty else { return false }
            return researchMarkers.contains { license.contains($0) }
        }
    }

    /// The stems a local split replaced, kept in stems/.backup (the engine's `stems-restore` puts them back).
    public struct Backup: Codable, Equatable, Sendable {
        public var provider: String? = nil
        public var mode: String? = nil
        public var part_count: Int? = nil
        public var at: String? = nil
        public var weights_license: String? = nil
        public var license_tier: String? = nil

        public var licenseTier: StemsFile.LicenseTier {
            StemsFile.classifyLicense(
                licenseTier: license_tier,
                weightsLicense: weights_license,
                provider: provider
            )
        }

        public init(provider: String? = nil, mode: String? = nil, part_count: Int? = nil, at: String? = nil,
                    weights_license: String? = nil, license_tier: String? = nil) {
            self.provider = provider; self.mode = mode; self.part_count = part_count; self.at = at
            self.weights_license = weights_license; self.license_tier = license_tier
        }
    }
    /// When the engine wrote it: a new import may reuse the same file names with new sound.
    public var at: String? = nil
    public var generation: String? = nil
    public var audio_sha256: String? = nil
    public var parts: [StemPart]
    public var leftover_db: Double? = nil
    public var source: Source? = nil
    public var schema_version: Int? = nil
    /// The set kept in stems/.backup when a local split replaced Suno stems or a larger split.
    public var backup: Backup? = nil
    /// The parts that have audio, in the engine's order.
    public var present: [StemPart] { parts.filter { $0.file != nil && $0.stale != true && $0.present != false } }

    public init(at: String? = nil, generation: String? = nil, parts: [StemPart], leftover_db: Double? = nil,
                source: Source? = nil, schema_version: Int? = nil, backup: Backup? = nil) {
        self.at = at; self.generation = generation; self.parts = parts; self.leftover_db = leftover_db
        self.source = source; self.schema_version = schema_version; self.backup = backup
    }
}

public struct StemPart: Codable, Equatable, Identifiable, Sendable {
    public struct Piece: Codable, Equatable, Sendable {
        public var start: Double
        public var end: Double
        public var lag: Int

        public init(start: Double, end: Double, lag: Int) {
            self.start = start; self.end = end; self.lag = lag
        }
    }
    public var part: String
    public var name: String
    /// The part's name in the app's language (the engine writes Korean).
    public var shown: String { Names.part(part, fallback: name) }
    public var file: String? = nil
    public var stale: Bool? = nil
    public var present: Bool? = nil
    public var silent: Bool? = nil
    /// Its loudness follows the song well enough to fix on (song-wide `mag_r`); else listen only.
    public var fix: Bool? = nil
    public var mag_r: Double? = nil
    public var gain: Double? = nil
    public var lag: Int? = nil
    public var pieces: [Piece]? = nil
    public var take: Int? = nil
    /// A note on it can be moved (음정/박자): a local stem that adds up to the original.
    public var pitch_ok: Bool? = nil
    public var id: String { part }

    public init(part: String, name: String, file: String? = nil, silent: Bool? = nil, fix: Bool? = nil,
                mag_r: Double? = nil, gain: Double? = nil, lag: Int? = nil, pieces: [Piece]? = nil,
                take: Int? = nil, pitch_ok: Bool? = nil) {
        self.part = part; self.name = name; self.file = file; self.silent = silent; self.fix = fix
        self.mag_r = mag_r; self.gain = gain; self.lag = lag; self.pieces = pieces; self.take = take; self.pitch_ok = pitch_ok
    }
}

/// 음표 (melody.json, engine-owned): per stem part, its notes in song time, for the piano roll. View only.
public struct MelodyFile: Codable, Equatable, Sendable {
    public var hop: Double = 0.01
    public var tracks: [MelodyTrack]
    public func track(_ part: String) -> MelodyTrack? { tracks.first { $0.part == part } }

    public init(hop: Double = 0.01, tracks: [MelodyTrack]) {
        self.hop = hop; self.tracks = tracks
    }
}

public struct MelodyTrack: Codable, Equatable, Identifiable, Sendable {
    public var part: String
    public var name: String
    public var shown: String { Names.part(part, fallback: name) }
    /// "suno": Suno's MIDI transcription of the stem; "pitch": measured from the stem's sound
    public var source: String
    /// How the notes were found: "yin", "swift-f0", "basic-pitch", … (nil in older files)
    public var algorithm: String? = nil
    public var notes: [Note]
    /// The sung pitch every `hop` seconds (MIDI, fractional), nil where there is no clear pitch. Vocals only.
    public var contour: [Double?]? = nil
    public var id: String { part }

    public struct Note: Codable, Equatable, Sendable {
        public var s: Double
        public var e: Double
        public var pitch: Int
        public var vel: Int? = nil
        public var cents: Int? = nil

        public init(s: Double, e: Double, pitch: Int, vel: Int? = nil, cents: Int? = nil) {
            self.s = s; self.e = e; self.pitch = pitch; self.vel = vel; self.cents = cents
        }
    }

    public init(part: String, name: String, source: String, algorithm: String? = nil,
                notes: [Note], contour: [Double?]? = nil) {
        self.part = part; self.name = name; self.source = source
        self.algorithm = algorithm; self.notes = notes; self.contour = contour
    }

    /// The pitch range worth showing: almost every note, plus a little room.
    public var range: ClosedRange<Int> {
        let ps = notes.map(\.pitch).sorted()
        guard !ps.isEmpty else { return 57...72 }
        let lo = ps[Int(Double(ps.count - 1) * 0.02)], hi = ps[Int(Double(ps.count - 1) * 0.98)]
        return (lo - 1)...max(lo + 12, hi + 1)
    }

    public static let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    public static func name(_ pitch: Int) -> String { "\(names[((pitch % 12) + 12) % 12])\(pitch / 12 - 1)" }
}

public struct StemFit: Codable, Equatable, Sendable {
    public var part: String
    public var name: String
    public var generation: String? = nil
    public var mag_r: Double? = nil
    public var ok: Bool? = nil
    public var warn: Bool? = nil
    public var why: String? = nil
    /// The stem a note was moved on could take the move (음정/박자).
    public var pitch_ok: Bool? = nil
    /// silent | differs | close: `why` in the app's language.
    public var why_key: String? = nil
    public var shown: String { Names.part(part, fallback: name) }
    public var shownWhy: String? {
        switch why_key {
        case "silent": return String(localized: "이 구간에는 이 스템 소리가 거의 없어 여기서 수정할 수 없어요")
        case "differs": return String(localized: "이 구간에서는 이 스템이 원곡과 달라 스템에서만 수정하면 어긋나요. 곡 전체에서 수정해 주세요")
        case "close": return String(localized: "이 구간에서는 이 스템이 원곡과 조금 달라요. 차이 듣기로 모음이 남는지 확인해 보세요")
        default: return why
        }
    }

    public init(part: String, name: String, generation: String? = nil, mag_r: Double? = nil, ok: Bool? = nil,
                warn: Bool? = nil, why: String? = nil, pitch_ok: Bool? = nil, why_key: String? = nil) {
        self.part = part; self.name = name; self.generation = generation; self.mag_r = mag_r; self.ok = ok
        self.warn = warn; self.why = why; self.pitch_ok = pitch_ok; self.why_key = why_key
    }
}

/// Names the engine writes in Korean, shown in the app's language: instrument parts, song sections, checks.
public enum Names {
    public static func part(_ id: String, fallback: String) -> String {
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
        case "other": return String(localized: "기타 음원")
        default: return fallback
        }
    }

    /// The importer's section names ("1절", "후렴", …) from the song's [Verse 1] / [Chorus] tags.
    public static func section(_ s: String) -> String {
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
    public static func check(_ id: String, fallback: String) -> String {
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

public extension Double {
    func rounded(toPlaces p: Int) -> Double {
        let k = pow(10, Double(p))
        return (self * k).rounded() / k
    }
}

public enum Fmt {
    private static func safeSeconds(_ t: Double) -> Double {
        t.isFinite ? min(max(0, t), 3_600_000) : 0
    }

    public static func time(_ t: Double, ms: Bool = false) -> String {
        let t = safeSeconds(t)
        let m = Int(t / 60), s = t - Double(m * 60)
        return ms ? String(format: "%d:%06.3f", m, s) : String(format: "%d:%04.1f", m, s)
    }

    /// "2.1–6.0kHz", "300Hz–1.2kHz".
    public static func band(_ b: ClosedRange<Double>) -> String {
        func f(_ hz: Double, unit: Bool) -> String {
            hz >= 1000 ? String(format: "%.1f", hz / 1000) + (unit ? "kHz" : "") : "\(Int(hz.rounded()))Hz"
        }
        let bothK = b.lowerBound >= 1000
        return "\(f(b.lowerBound, unit: !bothK))–\(f(b.upperBound, unit: true))"
    }

    /// "0:30.25": hundredths, for range edges.
    public static func cs(_ t: Double) -> String {
        let t = safeSeconds(t)
        let m = Int(t / 60), s = t - Double(m * 60)
        return String(format: "%d:%05.2f", m, s)
    }

    /// "0.5×".
    public static func speed(_ r: Float) -> String { r == 1 ? "1×" : String(format: "%g×", r) }

    /// "2.00초" (a length in seconds).
    public static func seconds(_ d: Double) -> String { String(format: String(localized: "%.2f초"), d) }

    /// m:ss, for the ruler and anything shown to a person at song scale.
    public static func clock(_ t: Double) -> String {
        let t = safeSeconds(t)
        return String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }
}
