import Foundation

/// Named drum patterns and chord progressions (2026-11-26 redesign): the user picks these instead of painting the
/// grid, which stays behind "드럼 직접 고치기". A preset is only what it writes into the section (a DrumPattern, a
/// chord cycle): beat.json doesn't change, and a section shows a preset's name while its pattern equals it.
struct DrumPreset: Identifiable {
    let id: String
    let name: String
    /// A word on what it suits, shown under the name.
    let hint: String
    let pattern: DrumPattern
    /// Offered as a card. 붐뱁 꽉 차게 and 로파이 stay presets (the templates use them, and the timeline names them)
    /// but no card: a cover keeps the busyness, not a shaker, and lo-fi is mostly the song's swing (Grok, DeepSeek).
    var card = true

    static func hits(_ steps: [Int: Double]) -> [StepHit] { steps.keys.sorted().map { StepHit(step: $0, vel: steps[$0]!) } }

    /// One bar's hits on both bars of a 2-bar pattern, plus hits only in the second (a fill, a ghost note).
    static func twoBars(_ bar: [Int: Double], extra: [Int: Double] = [:]) -> [StepHit] {
        var m: [Int: Double] = [:]
        for (s, v) in bar { m[s] = v; m[s + 16] = v }
        for (s, v) in extra { m[s] = v }
        return hits(m)
    }

    /// Eighth-note hats, louder on the beat (the test beat's, 2026-11-25).
    static let eighthHats: [Int: Double] = Dictionary(uniqueKeysWithValues: stride(from: 0, to: 16, by: 2).map { ($0, $0 % 4 == 0 ? 0.7 : 0.45) })
    static var boomBapHats: [Int: Double] { var h = eighthHats; h[13] = 0.3; return h }
    static let boomBapKick: [Int: Double] = [0: 1.0, 7: 0.72, 10: 0.9]

    static let all: [DrumPreset] = {
        let shaker = Dictionary(uniqueKeysWithValues: (0..<16).map { ($0, $0 % 2 == 0 ? 1.0 : 0.6) })
        var hookHats = boomBapHats; hookHats[6] = nil; hookHats[14] = nil
        var lofiHats = eighthHats; lofiHats[15] = 0.25
        let sixteenths = Dictionary(uniqueKeysWithValues: (0..<16).map { ($0, $0 % 4 == 0 ? 0.6 : ($0 % 2 == 0 ? 0.45 : 0.3)) })
        let softHats = eighthHats.mapValues { $0 * 0.6 }
        return [
            DrumPreset(id: "boombap", name: String(localized: "붐뱁"), hint: String(localized: "힙합, R&B의 기본"),
                       pattern: DrumPattern(bars: 2, hits: [
                        "kick": twoBars(boomBapKick), "snare": twoBars([4: 1, 12: 1], extra: [31: 0.23]), "hat": twoBars(boomBapHats)])),
            DrumPreset(id: "boombap-full", name: String(localized: "붐뱁 꽉 차게"), hint: String(localized: "붐뱁에 셰이커, 오픈 햇"),
                       pattern: DrumPattern(bars: 2, hits: [
                        "kick": twoBars(boomBapKick), "snare": twoBars([4: 1, 12: 1], extra: [31: 0.23]), "hat": twoBars(hookHats),
                        "openhat": twoBars([6: 0.75, 14: 0.75]), "shaker": twoBars(shaker)]), card: false),
            DrumPreset(id: "lofi", name: String(localized: "로파이"), hint: String(localized: "느슨하고 잔잔하게"),
                       pattern: DrumPattern(bars: 1, hits: [
                        "kick": hits([0: 1.0, 9: 0.8]), "snare": hits([4: 0.9, 12: 0.9]), "hat": hits(lofiHats), "rim": hits([14: 0.35])]), card: false),
            DrumPreset(id: "halftime", name: String(localized: "하프타임"), hint: String(localized: "스네어가 한 마디에 한 번"),
                       pattern: DrumPattern(bars: 1, hits: [
                        "kick": hits([0: 1.0, 11: 0.75]), "snare": hits([8: 1.0]), "hat": hits(eighthHats)])),
            DrumPreset(id: "trap", name: String(localized: "트랩"), hint: String(localized: "하이햇이 잘게"),
                       pattern: DrumPattern(bars: 2, hits: [
                        "kick": hits([0: 1.0, 10: 0.85, 16: 1.0, 23: 0.8, 26: 0.85]),
                        "snare": twoBars([8: 1.0]), "clap": twoBars([8: 0.7]), "hat": twoBars(sixteenths)])),
            DrumPreset(id: "four", name: String(localized: "네 박 킥"), hint: String(localized: "킥이 박마다. 댄스, 신나는 팝"),
                       pattern: DrumPattern(bars: 1, hits: [
                        "kick": hits([0: 1.0, 4: 0.95, 8: 1.0, 12: 0.95]), "clap": hits([4: 0.9, 12: 0.9]),
                        "openhat": hits([2: 0.6, 6: 0.6, 10: 0.6, 14: 0.6])])),
            DrumPreset(id: "ballad", name: String(localized: "잔잔하게"), hint: String(localized: "약한 킥과 림. 발라드"),
                       pattern: DrumPattern(bars: 1, hits: [
                        "kick": hits([0: 0.85, 10: 0.6]), "rim": hits([4: 0.6, 12: 0.6]), "hat": hits(softHats)])),
            DrumPreset(id: "kick-hat", name: String(localized: "킥과 하이햇"), hint: String(localized: "드럼이 다 들어오기 전"),
                       pattern: DrumPattern(bars: 1, hits: ["kick": hits([0: 1.0, 8: 0.85]), "hat": hits(eighthHats)])),
            DrumPreset(id: "hats", name: String(localized: "하이햇만"), hint: String(localized: "전주, 후주"),
                       pattern: DrumPattern(bars: 1, hits: ["hat": hits(boomBapHats)])),
            DrumPreset(id: "none", name: String(localized: "드럼 없음"), hint: String(localized: "건반과 베이스만"),
                       pattern: DrumPattern(bars: 1, hits: [:])),
            DrumPreset(id: "pop", name: String(localized: "팝 기본"), hint: String(localized: "산뜻한 팝"),
                       pattern: DrumPattern(bars: 1, hits: [
                        "kick": hits([0: 0.95, 8: 0.9, 10: 0.7]), "snare": hits([4: 0.9, 12: 0.9]),
                        "hat": hits(eighthHats)]), card: false),
            DrumPreset(id: "ballad-full", name: String(localized: "잔잔하게 꽉 차게"), hint: String(localized: "발라드 후렴"),
                       pattern: DrumPattern(bars: 1, hits: [
                        "kick": hits([0: 0.9, 6: 0.55, 10: 0.75]), "snare": hits([4: 0.78, 12: 0.82]),
                        "hat": hits(eighthHats), "openhat": hits([14: 0.55]),
                        "shaker": hits(shaker.mapValues { $0 * 0.6 })]), card: false),
            DrumPreset(id: "lofi-full", name: String(localized: "로파이 꽉 차게"), hint: String(localized: "로파이 후렴"),
                       pattern: DrumPattern(bars: 1, hits: {
                        var h = lofiHats; h[14] = nil
                        return ["kick": hits([0: 1.0, 9: 0.8]), "snare": hits([4: 0.9, 12: 0.9]),
                                "hat": hits(h), "openhat": hits([14: 0.6]), "rim": hits([14: 0.35]),
                                "shaker": hits(shaker.mapValues { $0 * 0.7 })]
                       }()), card: false),
            DrumPreset(id: "trap-full", name: String(localized: "트랩 꽉 차게"), hint: String(localized: "트랩 후렴"),
                       pattern: DrumPattern(bars: 2, hits: [
                        "kick": hits([0: 1.0, 10: 0.85, 16: 1.0, 23: 0.8, 26: 0.85]),
                        "snare": twoBars([8: 1.0]), "clap": twoBars([8: 0.7]), "hat": twoBars(sixteenths),
                        "openhat": twoBars([4: 0.65]), "rim": twoBars([14: 0.4])]), card: false),
        ]
    }()

    static var cards: [DrumPreset] { all.filter(\.card) }

    static func named(_ id: String) -> DrumPreset { all.first { $0.id == id }! }

    /// The preset this pattern is, if it is one (else the user edited it: 직접 고친 패턴).
    static func matching(_ p: DrumPattern) -> DrumPreset? { all.first { $0.pattern == p } }
}

/// A chord progression in any key: steps above the key's root and the chord quality, one per bar.
struct ChordProgression: Identifiable {
    let id: String
    let name: String
    /// The scale steps as Korean songwriters say them ("4536"), shown small: Roman numerals are a second language
    /// (Grok), and the chords themselves come first.
    let numerals: String
    let chords: [(Int, String)]

    func symbols(_ key: BeatKey) -> [String?] {
        chords.map { Chord(root: key.root + $0.0, quality: $0.1).symbol(flats: key.prefersFlats) }
    }

    static let major: [ChordProgression] = [
        ChordProgression(id: "jazzy", name: String(localized: "재즈풍 힙합"), numerals: "2516",
                         chords: [(2, "m9"), (7, "13"), (0, "maj9"), (9, "m9")]),
        ChordProgression(id: "royal", name: String(localized: "아련한 발라드"), numerals: "4536",
                         chords: [(5, "maj7"), (7, "7"), (4, "m7"), (9, "m7")]),
        ChordProgression(id: "pop", name: String(localized: "밝은 팝"), numerals: "1564",
                         chords: [(0, ""), (7, ""), (9, "m"), (5, "")]),
        ChordProgression(id: "sad", name: String(localized: "감성 팝"), numerals: "6415",
                         chords: [(9, "m"), (5, ""), (0, ""), (7, "")]),
        ChordProgression(id: "lofi", name: String(localized: "내려가는 로파이"), numerals: "4321",
                         chords: [(5, "maj9"), (4, "m7"), (2, "m9"), (0, "maj9")]),
        ChordProgression(id: "two", name: String(localized: "두 코드 (랩 벌스)"), numerals: "41",
                         chords: [(5, "maj7"), (0, "maj7")]),
    ]

    static let minor: [ChordProgression] = [
        ChordProgression(id: "epic", name: String(localized: "어둡고 웅장하게"), numerals: "1637",
                         chords: [(0, "m7"), (8, "maj7"), (3, "maj7"), (10, "7")]),
        ChordProgression(id: "drill", name: String(localized: "두 코드 (랩 벌스)"), numerals: "16",
                         chords: [(0, "m9"), (8, "maj7")]),
        ChordProgression(id: "andalusian", name: String(localized: "내려가는 진행"), numerals: "1765",
                         chords: [(0, "m"), (10, ""), (8, ""), (7, "7")]),
        ChordProgression(id: "soul", name: String(localized: "소울"), numerals: "1451",
                         chords: [(0, "m9"), (5, "m7"), (7, "m7"), (0, "m9")]),
    ]

    static func offered(_ key: BeatKey) -> [ChordProgression] { key.isMinor ? minor : major }
}

// MARK: easy mode (2026-12-04 beginner UX)

/// How full a section sounds in Easy Mode (maps cleanly to DrumPreset + keys/bass mutes without changing beat.json).
enum BeatEnergy: String, CaseIterable, Identifiable {
    case quiet, normal, full
    var id: String { rawValue }

    var label: String {
        switch self {
        case .quiet: String(localized: "조용히")
        case .normal: String(localized: "보통")
        case .full: String(localized: "꽉 차게")
        }
    }

    var hint: String {
        switch self {
        case .quiet: String(localized: "잔잔하게, 도입·쉬어가는 곳")
        case .normal: String(localized: "리듬이 잡히는 구간")
        case .full: String(localized: "후렴처럼 풍성하게")
        }
    }

    /// 0.22 ... 1.0 visual fullness computed from the actual hits and active instruments in the section.
    static func density(of section: BeatSection) -> Double {
        let muted = Set(section.mute)
        let weights: [String: Double] = [
            "kick": 1.4, "snare": 1.0, "clap": 0.9, "openhat": 1.0, "rim": 0.6, "hat": 0.3, "shaker": 0.3,
        ]
        var drumScore = 0.0
        for (trackID, hits) in section.pattern.hits where !muted.contains(trackID) {
            drumScore += Double(hits.count) * (weights[trackID] ?? 0.5)
        }
        drumScore /= Double(max(1, section.pattern.bars))
        let sounding = section.chords.contains { $0 != Chord.noChord }
        let keysScore = (sounding && !muted.contains("keys")) ? 1.5 : 0.0
        let bassScore = (sounding && !muted.contains("bass")) ? 2.0 : 0.0
        let total = drumScore + keysScore + bassScore
        return min(1.0, max(0.22, 0.20 + total / 24.0))
    }
}

enum BeatTempoStep: String, CaseIterable, Identifiable {
    case slow, normal, fast
    var id: String { rawValue }

    var label: String {
        switch self {
        case .slow: String(localized: "느리게")
        case .normal: String(localized: "보통")
        case .fast: String(localized: "빠르게")
        }
    }
}

/// Plain-language mood wrapping major/minor + chord progression in Easy Mode.
struct BeatMood: Identifiable, Equatable {
    let id: String
    let name: String
    let isMinor: Bool
    let progressionID: String
    let primary: Bool

    var progression: ChordProgression {
        (ChordProgression.major + ChordProgression.minor).first { $0.id == progressionID }!
    }

    func symbols(root: Int) -> [String?] {
        progression.symbols(BeatKey(root: root, mode: isMinor ? "minor" : "major"))
    }

    static let all: [BeatMood] = [
        BeatMood(id: "warm", name: String(localized: "따뜻하게"), isMinor: false, progressionID: "jazzy", primary: true),
        BeatMood(id: "wistful", name: String(localized: "아련하게"), isMinor: false, progressionID: "royal", primary: true),
        BeatMood(id: "bright", name: String(localized: "밝게"), isMinor: false, progressionID: "pop", primary: true),
        BeatMood(id: "dark", name: String(localized: "어둡게"), isMinor: true, progressionID: "epic", primary: true),
        BeatMood(id: "tender", name: String(localized: "애틋하게"), isMinor: false, progressionID: "sad", primary: false),
        BeatMood(id: "chill", name: String(localized: "나른하게"), isMinor: false, progressionID: "lofi", primary: false),
        BeatMood(id: "calm", name: String(localized: "담담하게"), isMinor: false, progressionID: "two", primary: false),
        BeatMood(id: "cool", name: String(localized: "서늘하게"), isMinor: true, progressionID: "drill", primary: false),
        BeatMood(id: "lonely", name: String(localized: "쓸쓸하게"), isMinor: true, progressionID: "andalusian", primary: false),
        BeatMood(id: "deep", name: String(localized: "묵직하게"), isMinor: true, progressionID: "soul", primary: false),
    ]

    static func named(_ id: String) -> BeatMood { all.first { $0.id == id }! }

    static func matching(chords: [String?], key: BeatKey) -> BeatMood? {
        let sameMode = all.filter { $0.isMinor == key.isMinor }
        if let m = sameMode.first(where: { $0.symbols(root: key.root) == chords }) { return m }
        return all.first { $0.symbols(root: key.root) == chords }
    }

    static func isKnownProgression(_ chords: [String?], root: Int) -> Bool {
        if all.contains(where: { $0.symbols(root: root) == chords }) { return true }
        let emptyStarter = [(0, ""), (9, "m"), (5, ""), (7, "")]
        let syms = emptyStarter.map { Chord(root: root + $0.0, quality: $0.1).symbol(flats: BeatKey(root: root, mode: "major").prefersFlats) as String? }
        return syms == chords
    }
}

/// Whole-song style preset for Easy Mode: bundles tempo, swing, keys/bass rhythms, mood, and 3-level section energy recipes.
struct BeatVibe: Identifiable, Equatable {
    struct EnergyRecipe: Equatable {
        let drumID: String
        let mute: [String]
    }

    let id: String
    let name: String
    let hint: String
    let slowTempo: Double
    let normalTempo: Double
    let fastTempo: Double
    let swing: Double
    let keysRhythm: String
    let bassRhythm: String
    let defaultMoodID: String
    let quiet: EnergyRecipe
    let normal: EnergyRecipe
    let full: EnergyRecipe

    var defaultMood: BeatMood { BeatMood.named(defaultMoodID) }

    func tempo(for step: BeatTempoStep) -> Double {
        switch step {
        case .slow: slowTempo
        case .normal: normalTempo
        case .fast: fastTempo
        }
    }

    func recipe(for energy: BeatEnergy) -> EnergyRecipe {
        switch energy {
        case .quiet: quiet
        case .normal: normal
        case .full: full
        }
    }

    func energy(of section: BeatSection) -> BeatEnergy? {
        for e in BeatEnergy.allCases {
            let r = recipe(for: e)
            if section.pattern == DrumPreset.named(r.drumID).pattern && Set(section.mute) == Set(r.mute) {
                return e
            }
        }
        return nil
    }

    func makeDocument(seed: Int = Int.random(in: 1...999_999)) -> BeatDocument {
        let mood = defaultMood
        let key = BeatKey(root: 0, mode: mood.isMinor ? "minor" : "major")
        let chords = mood.symbols(root: 0)
        func sec(_ name: String, bars: Int, _ e: BeatEnergy) -> BeatSection {
            let r = recipe(for: e)
            return BeatSection(id: BeatDocument.newID(), name: name, bars: bars,
                               pattern: DrumPreset.named(r.drumID).pattern, chords: chords, mute: r.mute)
        }
        return BeatDocument(
            tempo: normalTempo, swing: swing, key: key, tracks: BeatDocument.defaultTracks,
            sections: [
                sec(String(localized: "전주"), bars: 4, .quiet),
                sec(String(localized: "1절"), bars: 16, .normal),
                sec(String(localized: "후렴"), bars: 8, .full),
                sec(String(localized: "후주"), bars: 4, .quiet),
            ],
            keys: KeysPart(sound: "ep", rhythm: keysRhythm, gain_db: 0),
            bass: BassPart(sound: "808", rhythm: bassRhythm, gain_db: 0),
            humanize: true, seed: seed, updated: ISO.now()
        )
    }

    static let all: [BeatVibe] = [
        BeatVibe(id: "hiphop", name: String(localized: "새벽 감성 힙합"), hint: String(localized: "고개가 까딱까딱"),
                 slowTempo: 82, normalTempo: 90, fastTempo: 98, swing: 0.57, keysRhythm: "comp", bassRhythm: "kick",
                 defaultMoodID: "warm",
                 quiet: EnergyRecipe(drumID: "hats", mute: ["bass"]),
                 normal: EnergyRecipe(drumID: "boombap", mute: []),
                 full: EnergyRecipe(drumID: "boombap-full", mute: [])),
        BeatVibe(id: "ballad", name: String(localized: "잔잔한 발라드"), hint: String(localized: "천천히, 건반 위주"),
                 slowTempo: 64, normalTempo: 72, fastTempo: 80, swing: 0.5, keysRhythm: "hold", bassRhythm: "root",
                 defaultMoodID: "wistful",
                 quiet: EnergyRecipe(drumID: "none", mute: ["bass"]),
                 normal: EnergyRecipe(drumID: "ballad", mute: []),
                 full: EnergyRecipe(drumID: "ballad-full", mute: [])),
        BeatVibe(id: "lofi", name: String(localized: "느긋한 로파이"), hint: String(localized: "나른하고 포근하게"),
                 slowTempo: 72, normalTempo: 80, fastTempo: 88, swing: 0.62, keysRhythm: "hold", bassRhythm: "root",
                 defaultMoodID: "chill",
                 quiet: EnergyRecipe(drumID: "hats", mute: ["bass"]),
                 normal: EnergyRecipe(drumID: "lofi", mute: []),
                 full: EnergyRecipe(drumID: "lofi-full", mute: [])),
        BeatVibe(id: "pop", name: String(localized: "밝은 팝"), hint: String(localized: "산뜻하고 가볍게"),
                 slowTempo: 100, normalTempo: 112, fastTempo: 122, swing: 0.5, keysRhythm: "half", bassRhythm: "half",
                 defaultMoodID: "bright",
                 quiet: EnergyRecipe(drumID: "kick-hat", mute: ["bass"]),
                 normal: EnergyRecipe(drumID: "pop", mute: []),
                 full: EnergyRecipe(drumID: "four", mute: [])),
        BeatVibe(id: "dance", name: String(localized: "신나는 댄스"), hint: String(localized: "쿵쿵, 몸이 들썩"),
                 slowTempo: 116, normalTempo: 124, fastTempo: 132, swing: 0.5, keysRhythm: "stabs", bassRhythm: "eighth",
                 defaultMoodID: "tender",
                 quiet: EnergyRecipe(drumID: "kick-hat", mute: ["bass"]),
                 normal: EnergyRecipe(drumID: "pop", mute: []),
                 full: EnergyRecipe(drumID: "four", mute: [])),
        BeatVibe(id: "dark", name: String(localized: "어두운 랩"), hint: String(localized: "묵직하고 서늘하게"),
                 slowTempo: 82, normalTempo: 92, fastTempo: 102, swing: 0.5, keysRhythm: "comp", bassRhythm: "kick",
                 defaultMoodID: "dark",
                 quiet: EnergyRecipe(drumID: "hats", mute: ["bass"]),
                 normal: EnergyRecipe(drumID: "halftime", mute: []),
                 full: EnergyRecipe(drumID: "trap-full", mute: [])),
    ]

    static func named(_ id: String) -> BeatVibe { all.first { $0.id == id }! }

    static func matching(_ doc: BeatDocument) -> BeatVibe? {
        var best: (score: Int, tempoDiff: Double, vibe: BeatVibe)?
        for v in all {
            let sectionMatches = doc.sections.filter { v.energy(of: $0) != nil }.count
            guard sectionMatches > 0 else { continue }
            var score = sectionMatches * 10
            if doc.keys.rhythm == v.keysRhythm { score += 3 }
            if doc.bass.rhythm == v.bassRhythm { score += 3 }
            if abs(doc.swing - v.swing) < 0.03 { score += 2 }
            let diff = abs(doc.tempo - v.normalTempo)
            if best == nil || score > best!.score || (score == best!.score && diff < best!.tempoDiff) {
                best = (score, diff, v)
            }
        }
        return best?.vibe
    }

    static func inferredEnergy(of section: BeatSection, preferred: BeatVibe) -> BeatEnergy? {
        if let e = preferred.energy(of: section) { return e }
        for v in all {
            if let e = v.energy(of: section) { return e }
        }
        return nil
    }
}
