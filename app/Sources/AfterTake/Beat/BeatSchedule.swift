import Foundation

/// One sound starting at a frame of the beat: a drum hit, or one note of the keys or the bass.
struct BeatEvent {
    var frame: Int
    /// Index into the snapshot's voices.
    var voice: Int32
    var gainL: Float
    var gainR: Float
    /// The row it belongs to, for 솔로 while listening: drum rows 0..<n, then keys (n) and bass (n + 1).
    var row: Int16
    /// The 16th of the whole beat it is on (bar * 16 + step): with the row, which hit this is, wherever swing and
    /// humanize put it (a swing change while playing must neither repeat a hit nor skip one, Grok).
    var step: Int32

    var identity: Int64 { Int64(row) << 32 | Int64(step) }
}

/// Everything the mixer needs to play a beat as it stands: the hits in time order and the sounds they play.
/// Made off the main thread for each edit and handed to the mixer whole; never changed after (so Sendable).
final class BeatSnapshot: @unchecked Sendable {
    let id: Int
    let events: [BeatEvent]
    let voices: [VoiceBuffer]
    /// Where the last bar ends.
    let lengthFrames: Int
    /// Where the last sound has died away (the end of an export).
    let totalFrames: Int
    /// The longest sound, for starting the ones that ring through a place the play head lands on.
    let maxVoiceFrames: Int
    let stepFrames: Double
    /// Where each section starts, then where the beat ends.
    let sectionStarts: [Int]
    let rowCount: Int

    init(id: Int, events: [BeatEvent], voices: [VoiceBuffer], lengthFrames: Int, stepFrames: Double,
         sectionStarts: [Int], rowCount: Int) {
        self.id = id
        self.events = events
        self.voices = voices
        self.lengthFrames = lengthFrames
        let longest = voices.map(\.frames).max() ?? 0
        maxVoiceFrames = longest
        // where the last sound has died away, or the last bar's end if that is later
        let lastEnd = events.map { $0.frame + voices[Int($0.voice)].frames }.max() ?? 0
        totalFrames = max(lengthFrames, lastEnd)
        self.stepFrames = stepFrames
        self.sectionStarts = sectionStarts
        self.rowCount = rowCount
    }

    /// The first event at or after `frame`.
    func firstEvent(atOrAfter frame: Int) -> Int {
        var lo = 0, hi = events.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if events[mid].frame < frame { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/// Turns a BeatDocument into a snapshot. Keeps the sounds it made, so an edit only makes the notes that are new
/// (a step toggle makes none). Use from one queue at a time (BeatModel's build queue; unchecked Sendable for that).
final class BeatScheduler: @unchecked Sendable {
    static let sampleRate = BeatVoices.sampleRate
    /// Every sound into the limiter at this gain (the prototype's v2 level: its mix normalized to -1 dBFS, then
    /// +5 dB into the limiter, is about this for the template).
    static let masterGain: Float = 0.58
    /// Humanize: timing spread (s, one standard deviation, kept within two) and the velocity spread of hats.
    static let timingSpread = 0.003

    private var drums: [String: VoiceBuffer] = [:]
    private var notes: [String: VoiceBuffer] = [:]
    private var nextID = 1

    /// Frames from the start to step `step` (0-based) of bar `bar`, before swing and humanize.
    static func stepFrames(tempo: Double) -> Double { sampleRate * 60 / tempo / 4 }

    func build(_ doc: BeatDocument) -> BeatSnapshot {
        let sf = Self.stepFrames(tempo: doc.tempo)
        let swingFrames = (doc.swing - 0.5) * 2 * sf
        var voices: [VoiceBuffer] = []
        var voiceIndex: [ObjectIdentifier: Int32] = [:]
        func use(_ v: VoiceBuffer) -> Int32 {
            if let i = voiceIndex[ObjectIdentifier(v)] { return i }
            voices.append(v)
            let i = Int32(voices.count - 1)
            voiceIndex[ObjectIdentifier(v)] = i
            return i
        }
        var usedNotes: Set<String> = []
        func note(_ key: String, _ make: () -> VoiceBuffer) -> VoiceBuffer {
            usedNotes.insert(key)
            if let v = notes[key] { return v }
            let v = make()
            notes[key] = v
            return v
        }
        func drum(_ sound: String) -> VoiceBuffer {
            if let v = drums[sound] { return v }
            let v = BeatVoices.drum(sound)
            drums[sound] = v
            return v
        }
        let n = doc.tracks.count
        let keysRow = Int16(n), bassRow = Int16(n + 1)
        /// Where a hit sounds: its step, swung, nudged by humanize (the same nudge on every render), never before
        /// its section starts: a loop starts there, and a downbeat nudged early would be skipped on every wrap.
        var sectionStart = 0
        func at(_ bar: Int, _ step: Int, _ salt: Int) -> Int {
            var f = Double(bar * 16 + step) * sf
            if step % 2 == 1 { f += swingFrames }
            if doc.humanize {
                var r = SplitMix.hash(doc.seed, bar, step, salt)
                f += max(-2, min(2, r.gauss())) * Self.timingSpread * Self.sampleRate
            }
            return max(sectionStart, Int(f.rounded()))
        }
        func jitter(_ bar: Int, _ step: Int, _ salt: Int, _ lo: Double) -> Float {
            guard doc.humanize else { return 1 }
            var r = SplitMix.hash(doc.seed &+ 7, bar, step, salt)
            return Float(lo + (1 - lo) * r.unit())
        }
        func pan(_ p: Double) -> (Float, Float) {
            let a = (max(-1, min(1, p)) + 1) * .pi / 4
            return (Float(cos(a) * 2.0.squareRoot()), Float(sin(a) * 2.0.squareRoot()))
        }
        func db(_ d: Double) -> Float { Float(pow(10, d / 20)) }

        var events: [BeatEvent] = []
        var starts: [Int] = []
        /// The bass is nudged as the kick is, so on a shared step the two land together.
        let kickSalt = doc.tracks.first { $0.sound == "kick" }.map { Self.salt($0.id) } ?? 998
        var bar = 0
        var held: Chord?
        for section in doc.sections {
            sectionStart = Int((Double(bar * 16) * sf).rounded())
            starts.append(sectionStart)
            let muted = Set(section.mute)
            for j in 0..<section.bars {
                let pBar = j % max(1, section.pattern.bars)
                // drums
                for (ti, track) in doc.tracks.enumerated() where !muted.contains(track.id) {
                    guard let row = section.pattern.hits[track.id] else { continue }
                    let v = drum(track.sound)
                    let vi = use(v)
                    let (pl, pr) = pan(track.pan)
                    let g = BeatVoices.drumGain(track.sound) * db(track.gain_db)
                    let salt = Self.salt(track.id)
                    for h in row where h.step / 16 == pBar {
                        let s = h.step % 16
                        var gain = g * Float(h.vel)
                        if track.sound == "hat" || track.sound == "shaker" { gain *= jitter(bar, s, salt, 0.85) }
                        events.append(BeatEvent(frame: at(bar, s, salt), voice: vi, gainL: gain * pl, gainR: gain * pr,
                                                row: Int16(ti), step: Int32(bar * 16 + s)))
                    }
                }
                // the chord of this bar
                let slot = section.chordSlot(j)
                var chord: Chord? = held
                var rest = false
                if slot < section.chords.count, let sym = section.chords[slot] {
                    if sym == Chord.noChord { rest = true; chord = nil } else if let c = Chord(sym) { chord = c }
                }
                held = rest ? nil : chord
                if let c = chord, !rest {
                    if !muted.contains("keys") {
                        let gain = BeatVoices.keysGain * db(doc.keys.gain_db)
                        for strike in Self.keysRhythm(doc.keys.rhythm) {
                            let heldFrames = max(1, Int((Double(strike.len) * sf - 0.02 * Self.sampleRate).rounded()))
                            let velQ = (strike.vel * 16).rounded() / 16
                            for (k, m) in c.voicing.enumerated() {
                                let v = note("ep:\(m):\(heldFrames):\(velQ)") { BeatVoices.ep(midi: m, held: heldFrames, vel: velQ) }
                                let jit = jitter(bar, strike.step, 1000 + m, 0.92)
                                let f = at(bar, strike.step, 999) + Int((0.009 * Self.sampleRate).rounded()) * k
                                events.append(BeatEvent(frame: f, voice: use(v), gainL: gain * jit, gainR: gain * jit, row: keysRow,
                                                        step: Int32(bar * 16 + strike.step)))
                            }
                        }
                    }
                    if !muted.contains("bass") {
                        let gain = BeatVoices.bassGain * db(doc.bass.gain_db)
                        let kickSteps = (section.pattern.hits["kick"] ?? []).filter { $0.step / 16 == pBar }.map { $0.step % 16 }
                        for nt in Self.bassRhythm(doc.bass.rhythm, kicks: kickSteps) {
                            let heldFrames = max(1, Int((Double(nt.len) * sf - 0.01 * Self.sampleRate).rounded()))
                            let m = c.bassNote
                            let v = note("bass:\(m):\(heldFrames)") { BeatVoices.bass(midi: m, held: heldFrames) }
                            let g = gain * Float(nt.vel)
                            events.append(BeatEvent(frame: at(bar, nt.step, kickSalt), voice: use(v), gainL: g, gainR: g, row: bassRow,
                                                    step: Int32(bar * 16 + nt.step)))
                        }
                    }
                }
                bar += 1
            }
        }
        let length = Int((Double(bar * 16) * sf).rounded())
        starts.append(length)
        events.sort { $0.frame < $1.frame }
        // notes no snapshot from here on uses (snapshots made before keep their own)
        notes = notes.filter { usedNotes.contains($0.key) }
        let snap = BeatSnapshot(id: nextID, events: events, voices: voices, lengthFrames: length, stepFrames: sf,
                                sectionStarts: starts, rowCount: n + 2)
        nextID += 1
        return snap
    }

    /// The strikes of the keys in a bar: (step, length in steps, velocity).
    static func keysRhythm(_ name: String) -> [(step: Int, len: Int, vel: Double)] {
        switch name {
        case "hold": [(0, 16, 0.85)]
        case "stabs": [(0, 2, 0.85), (6, 2, 0.6), (10, 2, 0.75)]
        case "half": [(0, 8, 0.85), (8, 8, 0.7)]
        default: [(0, 10, 0.9), (10, 6, 0.55)]   // comp: the prototype's
        }
    }

    /// The bass notes of a bar: on the kick's steps (each held to the next kick or the bar's end), or a preset.
    static func bassRhythm(_ name: String, kicks: [Int]) -> [(step: Int, len: Int, vel: Double)] {
        switch name {
        case "root": return [(0, 16, 1)]
        case "half": return [(0, 8, 1), (8, 8, 0.85)]
        case "eighth": return (0..<8).map { (2 * $0, 2, $0 % 2 == 0 ? 1 : 0.75) }
        default:
            let ks = Array(Set(kicks)).sorted()
            guard !ks.isEmpty else { return [(0, 16, 1)] }
            return ks.enumerated().map { i, s in (s, (i + 1 < ks.count ? ks[i + 1] : 16) - s, 1) }
        }
    }

    /// A stable number for a row id (Swift's hashValue changes from run to run).
    static func salt(_ id: String) -> Int {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for b in id.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01B3 }
        return Int(truncatingIfNeeded: h & 0x7FFF_FFFF)
    }
}
