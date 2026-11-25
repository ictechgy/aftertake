import Foundation

/// 비트 (beat.json, written by the app only): a beat laid down first, to make songs from (2026-11-25).
/// Sections play in order; each owns its drum pattern (a 1-, 2- or 4-bar grid that tiles across the section) and
/// a chord cycle (1-8 bars, repeated). Everything that sounds is on the grid or in the chord cycle: no hidden fills.
struct BeatDocument: Codable, Equatable {
    var schema_version = 1
    /// BPM.
    var tempo: Double
    /// Where the second 16th of each 8th falls: 0.5 is straight (곧게), 0.57 약간, 0.64 많이.
    var swing: Double
    var key: BeatKey
    /// The drum rows, top to bottom.
    var tracks: [BeatTrack]
    var sections: [BeatSection]
    var keys: KeysPart
    var bass: BassPart
    /// A few ms of timing and a little velocity, the same on every render (seeded per hit by `seed`).
    var humanize: Bool
    var seed: Int
    var updated: String

    static let tempoRange: ClosedRange<Double> = 50...200
    static let swingRange: ClosedRange<Double> = 0.5...0.75
    static let maxSectionBars = 64

    var totalBars: Int { sections.reduce(0) { $0 + $1.bars } }

    /// The first bar of each section (index into `sections`).
    func startBar(of index: Int) -> Int { sections.prefix(index).reduce(0) { $0 + $1.bars } }

    func sectionIndex(_ id: String) -> Int? { sections.firstIndex { $0.id == id } }

    /// The section and the bar within it for a bar of the whole beat.
    func locate(bar: Int) -> (section: Int, bar: Int)? {
        var b = bar
        for (i, s) in sections.enumerated() {
            if b < s.bars { return (i, b) }
            b -= s.bars
        }
        return nil
    }

    func track(_ id: String) -> BeatTrack? { tracks.first { $0.id == id } }

    /// The same beat with every value in range, as the editor makes them: a file from elsewhere (or a hand edit)
    /// with tempo 0 trapped the frame math, and a 0-bar section made an empty loop that never advanced.
    func sanitized() -> BeatDocument {
        var d = self
        d.tempo = tempo.isFinite ? min(Self.tempoRange.upperBound, max(Self.tempoRange.lowerBound, tempo)) : 90
        d.swing = swing.isFinite ? min(Self.swingRange.upperBound, max(Self.swingRange.lowerBound, swing)) : 0.5
        d.key.root = ((key.root % 12) + 12) % 12
        if d.key.mode != "minor" { d.key.mode = "major" }
        var seen = Set<String>()
        d.tracks = tracks.filter { seen.insert($0.id).inserted }
        for i in d.tracks.indices {
            d.tracks[i].gain_db = d.tracks[i].gain_db.isFinite ? min(12, max(-24, d.tracks[i].gain_db)) : 0
            d.tracks[i].pan = d.tracks[i].pan.isFinite ? min(1, max(-1, d.tracks[i].pan)) : 0
        }
        if d.sections.isEmpty {
            d.sections = [BeatSection(id: Self.newID(), name: String(localized: "1절"), bars: 8,
                                      pattern: DrumPattern(bars: 1, hits: [:]), chords: [nil])]
        }
        for i in d.sections.indices {
            var s = d.sections[i]
            s.bars = min(Self.maxSectionBars, max(1, s.bars))
            s.pattern.bars = [1, 2, 4].min { abs($0 - s.pattern.bars) < abs($1 - s.pattern.bars) }!
            var hits: [String: [StepHit]] = [:]
            for (t, row) in s.pattern.hits {
                var steps = Set<Int>()
                let kept = row.filter { $0.step >= 0 && $0.step < s.pattern.bars * 16 && $0.vel.isFinite && steps.insert($0.step).inserted }
                    .map { StepHit(step: $0.step, vel: min(1, max(0.05, $0.vel))) }
                    .sorted { $0.step < $1.step }
                if !kept.isEmpty { hits[t] = kept }
            }
            s.pattern.hits = hits
            if s.chords.isEmpty { s.chords = [nil] }
            if s.chords.count > 8 { s.chords = Array(s.chords.prefix(8)) }
            d.sections[i] = s
        }
        d.keys.gain_db = keys.gain_db.isFinite ? min(12, max(-24, keys.gain_db)) : 0
        d.bass.gain_db = bass.gain_db.isFinite ? min(12, max(-24, bass.gain_db)) : 0
        return d
    }
}

struct BeatKey: Codable, Equatable {
    /// Pitch class, C = 0.
    var root: Int
    /// "major" or "minor".
    var mode: String

    var isMinor: Bool { mode == "minor" }
    /// Spell with flats (F, B♭, E♭ … majors and their relative minors) or sharps.
    var prefersFlats: Bool {
        let major = isMinor ? (root + 3) % 12 : root
        return [5, 10, 3, 8, 1, 6].contains(major)
    }
    var name: String { Chord.noteName(root, flats: prefersFlats) + (isMinor ? "m" : "") }
}

/// A drum row. `sound` names a built-in voice (BeatVoices.drumSounds).
struct BeatTrack: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var sound: String
    var gain_db: Double = 0
    /// -1 (left) ... 1 (right).
    var pan: Double = 0
}

struct BeatSection: Codable, Equatable, Identifiable {
    var id: String
    /// The song screen's words (lyrics.json's sections): 전주, 1절, 후렴, 브릿지, 후주 …
    var name: String
    var bars: Int
    var pattern: DrumPattern
    /// The chord cycle, one entry per bar, repeated across the section. nil holds the chord before; "N.C." is
    /// no chord (the keys and the bass rest).
    var chords: [String?]
    /// Rows that don't play in this section: drum track ids, "keys", "bass".
    var mute: [String] = []

    /// The chord cycle entry for a bar of this section.
    func chordSlot(_ bar: Int) -> Int { chords.isEmpty ? 0 : bar % chords.count }
}

struct DrumPattern: Codable, Equatable {
    /// 1, 2 or 4: the grid has 16 steps per bar and tiles across the section (cut at the section's end).
    var bars: Int
    /// Track id -> hits, sorted by step (0 ..< 16 * bars).
    var hits: [String: [StepHit]]

    func hit(_ track: String, _ step: Int) -> StepHit? { hits[track]?.first { $0.step == step } }

    mutating func set(_ track: String, _ step: Int, _ vel: Double?) {
        var row = hits[track] ?? []
        row.removeAll { $0.step == step }
        if let vel { row.append(StepHit(step: step, vel: min(1, max(0.05, vel)))) }
        row.sort { $0.step < $1.step }
        hits[track] = row.isEmpty ? nil : row
    }

    /// Longer: the bars there are repeat; shorter: the steps past the end go.
    mutating func resize(_ newBars: Int) {
        let n = max(1, newBars)
        let old = bars * 16
        var out: [String: [StepHit]] = [:]
        for (t, row) in hits {
            var r: [StepHit] = []
            for rep in 0..<max(1, (n * 16 + old - 1) / old) {
                for h in row where h.step + rep * old < n * 16 { r.append(StepHit(step: h.step + rep * old, vel: h.vel)) }
            }
            if !r.isEmpty { out[t] = r.sorted { $0.step < $1.step } }
        }
        bars = n
        hits = out
    }
}

struct StepHit: Codable, Equatable {
    var step: Int
    /// 0.05 ... 1.
    var vel: Double
}

struct KeysPart: Codable, Equatable {
    /// Built-in: "ep" (electric piano).
    var sound = "ep"
    /// "hold" 길게, "comp" 리듬 (1 and the & of 3), "stabs" 짧게, "half" 반 마디씩.
    var rhythm = "comp"
    var gain_db: Double = 0
}

struct BassPart: Codable, Equatable {
    /// Built-in: "808".
    var sound = "808"
    /// "kick" 킥 따라 (on the kick's steps, held until the next one), "root" 마디마다, "half" 반 마디씩, "eighth" 8분.
    var rhythm = "kick"
    var gain_db: Double = 0
}

// MARK: chords

/// A chord symbol ("Dm9", "B♭maj7", "N.C."): its root, quality and the notes the keys and the bass play.
struct Chord: Equatable {
    var root: Int
    var quality: String

    static let noChord = "N.C."

    /// Semitones above the root, by quality (the suffix after the root).
    static let qualities: [(String, [Int])] = [
        ("", [0, 4, 7]), ("m", [0, 3, 7]), ("7", [0, 4, 7, 10]), ("maj7", [0, 4, 7, 11]), ("m7", [0, 3, 7, 10]),
        ("m7b5", [0, 3, 6, 10]), ("dim", [0, 3, 6]), ("sus4", [0, 5, 7]), ("sus2", [0, 2, 7]),
        ("6", [0, 4, 7, 9]), ("m6", [0, 3, 7, 9]), ("add9", [0, 4, 7, 14]),
        ("9", [0, 4, 7, 10, 14]), ("maj9", [0, 4, 7, 11, 14]), ("m9", [0, 3, 7, 10, 14]),
        ("13", [0, 4, 10, 14, 21]),
    ]
    static func intervals(_ quality: String) -> [Int]? { qualities.first { $0.0 == quality }?.1 }

    static let sharpNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    static let flatNames = ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"]
    static func noteName(_ pc: Int, flats: Bool) -> String { (flats ? flatNames : sharpNames)[((pc % 12) + 12) % 12] }

    /// "Dm9" -> D, m9. Accepts # / b / ♯ / ♭. nil for anything else (and for N.C.).
    init?(_ symbol: String) {
        let s = Array(symbol.trimmingCharacters(in: .whitespaces))
        guard let first = s.first, let letter = "C D EF G A B".firstIndex(of: first).map({
            "C D EF G A B".distance(from: "C D EF G A B".startIndex, to: $0)
        }) else { return nil }
        var pc = letter
        var i = 1
        if i < s.count, "#♯".contains(s[i]) { pc += 1; i += 1 } else if i < s.count, "b♭".contains(s[i]) { pc -= 1; i += 1 }
        let q = String(s[i...])
        guard Self.intervals(q) != nil else { return nil }
        root = ((pc % 12) + 12) % 12
        quality = q
    }

    init(root: Int, quality: String) { self.root = ((root % 12) + 12) % 12; self.quality = quality }

    func symbol(flats: Bool) -> String { Self.noteName(root, flats: flats) + quality }

    /// The keys' notes (MIDI): chords of five tones or more leave out the root (the bass plays it), and the 13th
    /// chord leaves out its fifth too. Of the orders of those tones, the one with no two notes a half step apart
    /// and its middle nearest B3 (59): Dm9 F3 A3 C4 E4, G13 F3 A3 B3 E4, Cmaj9 E3 G3 B3 D4, Am9 G3 B3 C4 E4.
    var voicing: [Int] {
        guard let iv = Self.intervals(quality) else { return [] }
        var tones = iv.map { (root + $0) % 12 }
        if iv.count >= 5 { tones.removeFirst() }
        var pcs: [Int] = []
        for t in tones where !pcs.contains(t) { pcs.append(t) }
        let sorted = pcs.sorted()
        var best: (score: Double, notes: [Int]) = (.infinity, [])
        for start in 0..<sorted.count {
            let order = Array(sorted[start...] + sorted[..<start])
            for base in 48...60 where base % 12 == order[0] {
                var notes = [base]
                for pc in order.dropFirst() {
                    var n = notes.last! + 1
                    while n % 12 != pc { n += 1 }
                    notes.append(n)
                }
                let mid = Double(notes.first! + notes.last!) / 2
                let halfSteps = zip(notes, notes.dropFirst()).filter { $1 - $0 == 1 }.count
                let score = abs(mid - 59) + 3 * Double(halfSteps) + (notes.last! - notes.first! > 14 ? 4 : 0)
                if score < best.score { best = (score, notes) }
            }
        }
        return best.notes
    }

    /// The bass note (MIDI): the root between E1 (28) and D#2 (39).
    var bassNote: Int {
        var n = 28
        while n % 12 != root { n += 1 }
        return n
    }

    /// The chords of a key that a songwriter reaches for first: the seven of the scale, as 7th chords (and the
    /// 9ths of the ii, IV/iv and vi/i, the colour of the test beat).
    static func diatonic(_ key: BeatKey) -> [[Chord]] {
        let major = [(0, ["maj7", "maj9", ""]), (2, ["m7", "m9", "m"]), (4, ["m7", "m"]), (5, ["maj7", "maj9", ""]),
                     (7, ["7", "13", ""]), (9, ["m7", "m9", "m"]), (11, ["m7b5", "dim"])]
        let minor = [(0, ["m7", "m9", "m"]), (2, ["m7b5", "dim"]), (3, ["maj7", "maj9", ""]), (5, ["m7", "m9", "m"]),
                     (7, ["7", "m7", "m"]), (8, ["maj7", "maj9", ""]), (10, ["7", "13", ""])]
        return (key.isMinor ? minor : major).map { step, qs in qs.map { Chord(root: key.root + step, quality: $0) } }
    }
}

// MARK: templates

extension BeatDocument {
    static func newID() -> String { String(UUID().uuidString.prefix(8)).lowercased() }

    static let defaultTracks: [BeatTrack] = [
        BeatTrack(id: "kick", name: "킥", sound: "kick"),
        BeatTrack(id: "snare", name: "스네어", sound: "snare"),
        BeatTrack(id: "hat", name: "하이햇", sound: "hat", pan: 0.25),
        BeatTrack(id: "openhat", name: "오픈 햇", sound: "openhat", pan: 0.25),
        BeatTrack(id: "shaker", name: "셰이커", sound: "shaker", pan: -0.4),
        BeatTrack(id: "clap", name: "클랩", sound: "clap"),
        BeatTrack(id: "rim", name: "림", sound: "rim", pan: -0.15),
    ]

    enum Template: String, CaseIterable, Identifiable {
        case boomBap, lofi, empty
        var id: String { rawValue }
        var title: String {
            switch self {
            case .boomBap: String(localized: "붐뱁 90")
            case .lofi: String(localized: "로파이 80")
            case .empty: String(localized: "빈 비트")
            }
        }
    }

    /// A beat that plays at once: 붐뱁 90 is the 2026-11-25 test beat the user liked (v2), every hit on the grid.
    static func template(_ t: Template, seed: Int = Int.random(in: 1...999_999)) -> BeatDocument {
        func hits(_ steps: [Int: Double]) -> [StepHit] { steps.keys.sorted().map { StepHit(step: $0, vel: steps[$0]!) } }
        func twoBars(_ bar: [Int: Double], extra: [Int: Double] = [:]) -> [StepHit] {
            var m: [Int: Double] = [:]
            for (s, v) in bar { m[s] = v; m[s + 16] = v }
            for (s, v) in extra { m[s] = v }
            return hits(m)
        }
        let hatsVel = Dictionary(uniqueKeysWithValues: stride(from: 0, to: 16, by: 2).map { ($0, $0 % 4 == 0 ? 0.7 : 0.45) })
        var hats = hatsVel; hats[13] = 0.3
        switch t {
        case .boomBap, .empty:
            let chords: [String?] = t == .empty ? ["C", "Am", "F", "G"] : ["Dm9", "G13", "Cmaj9", "Am9"]
            let kick: [Int: Double] = [0: 1.0, 7: 0.72, 10: 0.9]
            let groove = DrumPattern(bars: 2, hits: [
                "kick": twoBars(kick), "snare": twoBars([4: 1, 12: 1], extra: [31: 0.23]), "hat": twoBars(hats),
            ])
            var hookHats = hats; hookHats[6] = nil; hookHats[14] = nil
            let shaker = Dictionary(uniqueKeysWithValues: (0..<16).map { ($0, $0 % 2 == 0 ? 1.0 : 0.6) })
            let hook = DrumPattern(bars: 2, hits: [
                "kick": twoBars(kick), "snare": twoBars([4: 1, 12: 1], extra: [31: 0.23]), "hat": twoBars(hookHats),
                "openhat": twoBars([6: 0.75, 14: 0.75]), "shaker": twoBars(shaker),
            ])
            let quiet = DrumPattern(bars: 1, hits: ["hat": hits(hats)])
            if t == .empty {
                return BeatDocument(tempo: 90, swing: 0.5, key: BeatKey(root: 0, mode: "major"), tracks: defaultTracks,
                                    sections: [BeatSection(id: newID(), name: String(localized: "1절"), bars: 8,
                                                           pattern: DrumPattern(bars: 1, hits: [:]), chords: chords)],
                                    keys: KeysPart(), bass: BassPart(), humanize: true, seed: seed, updated: ISO.now())
            }
            return BeatDocument(
                tempo: 90, swing: 0.57, key: BeatKey(root: 0, mode: "major"), tracks: defaultTracks,
                sections: [
                    BeatSection(id: newID(), name: String(localized: "전주"), bars: 4, pattern: quiet, chords: chords,
                                mute: ["bass"]),
                    BeatSection(id: newID(), name: String(localized: "1절"), bars: 16, pattern: groove, chords: chords),
                    BeatSection(id: newID(), name: String(localized: "후렴"), bars: 8, pattern: hook, chords: chords),
                    BeatSection(id: newID(), name: String(localized: "후주"), bars: 4, pattern: quiet, chords: chords,
                                mute: ["bass"]),
                ],
                keys: KeysPart(), bass: BassPart(), humanize: true, seed: seed, updated: ISO.now())
        case .lofi:
            let chords: [String?] = ["Fmaj9", "Em7", "Dm9", "Cmaj9"]
            let kick: [Int: Double] = [0: 1.0, 9: 0.8]
            var lofiHats = hatsVel; lofiHats[15] = 0.25
            let groove = DrumPattern(bars: 1, hits: [
                "kick": hits(kick), "snare": hits([4: 0.9, 12: 0.9]), "hat": hits(lofiHats), "rim": hits([14: 0.35]),
            ])
            return BeatDocument(
                tempo: 80, swing: 0.62, key: BeatKey(root: 0, mode: "major"), tracks: defaultTracks,
                sections: [
                    BeatSection(id: newID(), name: String(localized: "전주"), bars: 4,
                                pattern: DrumPattern(bars: 1, hits: ["hat": hits(lofiHats)]), chords: chords, mute: ["bass"]),
                    BeatSection(id: newID(), name: String(localized: "1절"), bars: 16, pattern: groove, chords: chords),
                    BeatSection(id: newID(), name: String(localized: "후렴"), bars: 8, pattern: groove, chords: chords),
                ],
                keys: KeysPart(sound: "ep", rhythm: "hold", gain_db: 0), bass: BassPart(sound: "808", rhythm: "root", gain_db: -2),
                humanize: true, seed: seed, updated: ISO.now())
        }
    }

    /// Section names offered when adding one (the song's words, as lyrics.json and the take projects use them).
    static var sectionNames: [String] {
        [String(localized: "전주"), String(localized: "1절"), String(localized: "2절"), String(localized: "후렴"),
         String(localized: "브릿지"), String(localized: "후주")]
    }
}
