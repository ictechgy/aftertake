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
    /// Optional studio room reverb send (0...1). nil preserves legacy dry projects; new templates default to 0.22.
    var room: Double? = nil
    /// Optional melodic/harmonic instrument tracks beyond the default chord keys and bass.
    var instruments: [InstrumentTrack]? = nil
    /// Optional bar-based MIDI clips edited in the Piano Roll (can target an InstrumentTrack.id, "keys", or "bass").
    var clips: [MidiClip]? = nil
    var mixer: [String: ChannelStrip]? = nil
    var delay: DelayFX? = nil
    var master: MasterBus? = nil
    var automation: [AutomationLane]? = nil
    var audio_tracks: [AudioTrack]? = nil
    var audio_clips: [AudioClip]? = nil
    var linked_song: String? = nil
    var midi_mappings: [MidiMapping]? = nil
    /// The weights licence of research stems (a local Demucs split, #327) brought into this beat from a song,
    /// so a song bounced from it still says so (stems.json `source.weights_license`, ReleaseChecklist). Only
    /// written when set; not part of the render hash.
    var stems_weights_license: String? = nil

    var mixerRowIDs: [String] { tracks.map(\.id) + ["keys", "bass"] + effectiveInstruments.map(\.id) + effectiveAudioTracks.map(\.id) }

    private enum CodingKeys: String, CodingKey {
        case schema_version, tempo, swing, key, tracks, sections, keys, bass, humanize, seed, updated
        case room, instruments, clips, mixer, delay, master, automation
        case audio_tracks, audio_clips, linked_song, midi_mappings, stems_weights_license
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema_version, forKey: .schema_version)
        try c.encode(tempo, forKey: .tempo)
        try c.encode(swing, forKey: .swing)
        try c.encode(key, forKey: .key)
        try c.encode(tracks, forKey: .tracks)
        try c.encode(sections, forKey: .sections)
        try c.encode(keys, forKey: .keys)
        try c.encode(bass, forKey: .bass)
        try c.encode(humanize, forKey: .humanize)
        try c.encode(seed, forKey: .seed)
        try c.encode(updated, forKey: .updated)
        try c.encodeIfPresent(room, forKey: .room)
        try c.encodeIfPresent(instruments, forKey: .instruments)
        try c.encodeIfPresent(clips, forKey: .clips)
        let strips = mixer?.filter { !$0.value.isEmpty }
        if let strips, !strips.isEmpty { try c.encode(strips, forKey: .mixer) }
        if let delay, !delay.isEmpty { try c.encode(delay, forKey: .delay) }
        if let master, !master.isEmpty { try c.encode(master, forKey: .master) }
        if let automation, !automation.isEmpty { try c.encode(automation, forKey: .automation) }
        if let audio_tracks, !audio_tracks.isEmpty { try c.encode(audio_tracks, forKey: .audio_tracks) }
        if let audio_clips, !audio_clips.isEmpty { try c.encode(audio_clips, forKey: .audio_clips) }
        try c.encodeIfPresent(Self.safeSlug(linked_song), forKey: .linked_song)
        if let midi_mappings, !midi_mappings.isEmpty { try c.encode(midi_mappings, forKey: .midi_mappings) }
        try c.encodeIfPresent(stems_weights_license, forKey: .stems_weights_license)
    }

    var effectiveRoom: Double {
        guard let room, room.isFinite else { return 0 }
        return min(1, max(0, room))
    }

    var effectiveInstruments: [InstrumentTrack] { instruments ?? [] }
    var effectiveClips: [MidiClip] { clips ?? [] }

    static let tempoRange: ClosedRange<Double> = 50...200
    static let swingRange: ClosedRange<Double> = 0.5...0.75
    static let maxSectionBars = 64
    static let maxSections = 32
    static let maxTracks = 24
    static let maxInstruments = 16
    static let maxClips = 128
    static let maxMIDIStartBar = maxSections * maxSectionBars + Int(maxAudioBars)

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
    func instrument(_ id: String) -> InstrumentTrack? { effectiveInstruments.first { $0.id == id } }
    func clip(_ id: String) -> MidiClip? { effectiveClips.first { $0.id == id } }

    /// Sanitize step-hit map shared by DrumPattern and DrumFill.
    static func sanitizeHits(_ rawHits: [String: [StepHit]], maxSteps: Int) -> [String: [StepHit]] {
        var hits: [String: [StepHit]] = [:]
        for (t, row) in rawHits {
            var steps = Set<Int>()
            let kept = row.filter { $0.step >= 0 && $0.step < maxSteps && $0.vel.isFinite && steps.insert($0.step).inserted }
                .map { h -> StepHit in
                    let off = h.offset.flatMap { v -> Double? in
                        guard v.isFinite else { return nil }
                        let c = min(0.45, max(-0.45, v))
                        return abs(c) < 0.005 ? nil : (c * 1000).rounded() / 1000
                    }
                    let rat: Int? = h.ratchet.flatMap { r in
                        guard r > 1 else { return nil }
                        return [2, 3, 4, 6, 8].min { abs($0 - r) < abs($1 - r) }
                    }
                    let prb = h.prob.flatMap { p -> Double? in
                        guard p.isFinite else { return nil }
                        let c = min(1.0, max(0.1, p))
                        return c >= 0.999 ? nil : (c * 100).rounded() / 100
                    }
                    return StepHit(step: h.step, vel: min(1, max(0.05, h.vel)), offset: off, ratchet: rat, prob: prb)
                }
                .sorted { $0.step < $1.step }
            if !kept.isEmpty { hits[t] = kept }
        }
        return hits
    }

    /// Normalize a custom drum sample path to a safe project-relative `"samples/<filename>"` path.
    static func sanitizeSamplePath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.hasPrefix("samples/"), !s.contains("\\"), !s.contains(".."), !s.utf8.contains(0) else { return nil }
        let name = String(s.dropFirst("samples/".count))
        guard !name.isEmpty, !name.contains("/") else { return nil }
        let ext = (name as NSString).pathExtension.lowercased()
        guard ["wav", "aif", "aiff", "mp3", "m4a", "flac", "caf"].contains(ext) else { return nil }
        return "samples/\(name)"
    }

    /// The same beat with every value in range, as the editor makes them: a file from elsewhere (or a hand edit)
    /// with tempo 0 trapped the frame math, and a 0-bar section made an empty loop that never advanced.
    func sanitized(soundBank: BeatSoundBank = .shared) -> BeatDocument {
        var d = self
        d.tempo = tempo.isFinite ? min(Self.tempoRange.upperBound, max(Self.tempoRange.lowerBound, tempo)) : 90
        d.swing = swing.isFinite ? min(Self.swingRange.upperBound, max(Self.swingRange.lowerBound, swing)) : 0.5
        d.key.root = ((key.root % 12) + 12) % 12
        if d.key.mode != "minor" { d.key.mode = "major" }
        var seen = Set<String>()
        d.tracks = Array(tracks.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }.prefix(Self.maxTracks))
        if d.tracks.isEmpty { d.tracks = Self.defaultTracks }
        var rowIDs: Set<String> = ["keys", "bass", "master"]
        var takenIDs = rowIDs.union(d.tracks.map(\.id))
        takenIDs.formUnion(effectiveInstruments.map { $0.id.trimmingCharacters(in: .whitespaces) })
        var renamedDrums: [(String, String)] = []
        for i in d.tracks.indices {
            let original = d.tracks[i].id
            if !rowIDs.insert(original).inserted {
                let id = Self.replacementRowID("drum-\(original)", taken: &takenIDs)
                d.tracks[i].id = id
                rowIDs.insert(id)
                renamedDrums.append((original, id))
            }
            d.tracks[i].gain_db = d.tracks[i].gain_db.isFinite ? min(12, max(-24, d.tracks[i].gain_db)) : 0
            d.tracks[i].pan = d.tracks[i].pan.isFinite ? min(1, max(-1, d.tracks[i].pan)) : 0
            if let p = d.tracks[i].pitch_semi {
                let c = p.isFinite ? min(24, max(-24, p)) : 0
                d.tracks[i].pitch_semi = abs(c) < 0.01 ? nil : (c * 100).rounded() / 100
            }
            d.tracks[i].sample = Self.sanitizeSamplePath(d.tracks[i].sample)
            if let rs = d.tracks[i].room_send {
                d.tracks[i].room_send = rs.isFinite ? min(1, max(0, rs)) : 0
            }
        }
        if d.sections.isEmpty {
            d.sections = [BeatSection(id: Self.newID(), name: String(localized: "1절"), bars: 8,
                                      pattern: DrumPattern(bars: 1, hits: [:]), chords: [nil])]
        }
        if d.sections.count > Self.maxSections {
            d.sections = Array(d.sections.prefix(Self.maxSections))
        }
        var sectionIDs = Set<String>()
        for i in d.sections.indices {
            var s = d.sections[i]
            if s.id.trimmingCharacters(in: .whitespaces).isEmpty || !sectionIDs.insert(s.id).inserted {
                var nid = Self.newID()
                while !sectionIDs.insert(nid).inserted { nid = Self.newID() }
                s.id = nid
            }
            s.bars = min(Self.maxSectionBars, max(1, s.bars))
            s.pattern.bars = [1, 2, 4].min { abs($0 - s.pattern.bars) < abs($1 - s.pattern.bars) }!
            s.pattern.hits = Self.sanitizeHits(s.pattern.hits, maxSteps: s.pattern.bars * 16)
            for (old, new) in renamedDrums {
                if let hits = s.pattern.hits.removeValue(forKey: old) { s.pattern.hits[new] = hits }
                if s.mute.contains(old), !s.mute.contains(new) { s.mute.append(new) }
            }
            if let rawFills = s.fills, !rawFills.isEmpty {
                var fillIDs = Set<String>()
                var cleanFills: [DrumFill] = []
                for f in rawFills {
                    var fid = f.id.trimmingCharacters(in: .whitespaces)
                    if fid.isEmpty || !fillIDs.insert(fid).inserted {
                        repeat { fid = Self.newID() } while !fillIDs.insert(fid).inserted
                    }
                    let sb = min(s.bars - 1, max(0, f.start_bar))
                    let maxBars = min(4, s.bars - sb)
                    let fb = min(maxBars, max(1, f.bars))
                    var cleanHits = Self.sanitizeHits(f.hits, maxSteps: fb * 16)
                    for (old, new) in renamedDrums {
                        if let hits = cleanHits.removeValue(forKey: old) { cleanHits[new] = hits }
                    }
                    cleanFills.append(DrumFill(id: fid, name: f.name, start_bar: sb, bars: fb, hits: cleanHits, replace: f.replace))
                }
                s.fills = cleanFills.isEmpty ? nil : cleanFills
            } else {
                s.fills = nil
            }
            if s.chords.isEmpty { s.chords = [nil] }
            if s.chords.count > 8 { s.chords = Array(s.chords.prefix(8)) }
            d.sections[i] = s
        }
        d.keys.sound = soundBank.sanitized(keys.sound, for: .keys)
        d.bass.sound = soundBank.sanitized(bass.sound, for: .bass)
        d.keys.gain_db = keys.gain_db.isFinite ? min(12, max(-24, keys.gain_db)) : 0
        d.bass.gain_db = bass.gain_db.isFinite ? min(12, max(-24, bass.gain_db)) : 0
        if let r = d.room { d.room = r.isFinite ? min(1, max(0, r)) : 0 }

        var clipTargets = ["keys": "keys", "bass": "bass"]
        if let rawInst = d.instruments, !rawInst.isEmpty {
            var cleanInst: [InstrumentTrack] = []
            for inst in rawInst where cleanInst.count < Self.maxInstruments {
                let original = inst.id.trimmingCharacters(in: .whitespaces)
                var iid = original
                if iid.isEmpty || !rowIDs.insert(iid).inserted {
                    iid = Self.replacementRowID(iid.isEmpty ? "inst-track" : "inst-\(iid)", taken: &takenIDs)
                    rowIDs.insert(iid)
                }
                if !original.isEmpty {
                    // Clips can reference instruments and the built-in parts. The first matching row owns the ID.
                    if clipTargets[original] == nil { clipTargets[original] = iid }
                    if clipTargets[inst.id] == nil { clipTargets[inst.id] = clipTargets[original] }
                }
                let oct = inst.octave.flatMap { o -> Int? in
                    let clamped = min(2, max(-2, o))
                    return clamped == 0 ? nil : clamped
                }
                cleanInst.append(InstrumentTrack(
                    id: iid,
                    name: inst.name.trimmingCharacters(in: .whitespaces).isEmpty ? BeatVoices.soundName(inst.sound) : inst.name,
                    sound: soundBank.sanitized(inst.sound, for: .instrument),
                    gain_db: inst.gain_db.isFinite ? min(12, max(-24, inst.gain_db)) : 0,
                    pan: inst.pan.isFinite ? min(1, max(-1, inst.pan)) : 0,
                    room_send: inst.room_send.isFinite ? min(1, max(0, inst.room_send)) : 0.30,
                    octave: oct,
                    color: inst.color,
                    muted: inst.muted == true ? true : nil,
                    au_instrument: inst.au_instrument?.sanitized(instrument: true)
                ))
            }
            d.instruments = cleanInst.isEmpty ? nil : cleanInst
        } else {
            d.instruments = nil
        }

        if let rawClips = d.clips, !rawClips.isEmpty {
            var clipIDs = Set<String>()
            var cleanClips: [MidiClip] = []
            for clip in rawClips where cleanClips.count < Self.maxClips {
                guard let target = clipTargets[clip.track_id] else { continue }
                var cid = clip.id.trimmingCharacters(in: .whitespaces)
                if cid.isEmpty || !clipIDs.insert(cid).inserted {
                    repeat { cid = "clip-" + Self.newID() } while !clipIDs.insert(cid).inserted
                }
                let cb = min(64, max(1, clip.bars))
                let lb = clip.loop_bars.flatMap { l -> Int? in
                    let clamped = min(cb, max(1, l))
                    return clamped >= cb ? nil : clamped
                }
                let maxNoteStep = Double((lb ?? cb) * 16)
                var noteIDs = Set<String>()
                let cleanNotes: [MidiNote] = clip.notes.compactMap { nt -> MidiNote? in
                    guard nt.step.isFinite, nt.len.isFinite, nt.vel.isFinite else { return nil }
                    let st = max(0, nt.step)
                    guard st < maxNoteStep else { return nil }
                    var nid = nt.id.trimmingCharacters(in: .whitespaces)
                    if nid.isEmpty || !noteIDs.insert(nid).inserted {
                        repeat { nid = Self.newID() } while !noteIDs.insert(nid).inserted
                    }
                    return MidiNote(
                        id: nid,
                        pitch: min(108, max(21, nt.pitch)),
                        step: (st * 1000).rounded() / 1000,
                        len: min(64, max(0.25, (nt.len * 1000).rounded() / 1000)),
                        vel: min(1.0, max(0.05, (nt.vel * 1000).rounded() / 1000))
                    )
                }.sorted { ($0.step, $0.pitch) < ($1.step, $1.pitch) }
                cleanClips.append(MidiClip(
                    id: cid,
                    track_id: target,
                    name: clip.name,
                    start_bar: min(Self.maxMIDIStartBar, max(0, clip.start_bar)),
                    bars: cb,
                    loop_bars: lb,
                    notes: cleanNotes,
                    muted: clip.muted == true ? true : nil
                ))
            }
            d.clips = cleanClips.isEmpty ? nil : cleanClips
        } else {
            d.clips = nil
        }
        d.sanitizeAudio(rows: &rowIDs, reserved: takenIDs)
        d.sanitizeMixer()
        return d
    }

    static func replacementRowID(_ base: String, taken: inout Set<String>) -> String {
        var id = base
        var suffix = 2
        while !taken.insert(id).inserted {
            id = "\(base)-\(suffix)"
            suffix += 1
        }
        return id
    }

    mutating func sanitizeMixer() {
        keys.pan = keys.pan.map { mixerClamp($0, -1...1, 0) }
        bass.pan = bass.pan.map { mixerClamp($0, -1...1, 0) }
        keys.room_send = keys.room_send.map { mixerClamp($0, 0...1, 0.35) }
        bass.room_send = bass.room_send.map { mixerClamp($0, 0...1, 0) }
        let rows = Set(mixerRowIDs)
        if let mixer {
            let strips = mixer.compactMap { id, strip -> (String, ChannelStrip)? in
                guard rows.contains(id) else { return nil }
                let clean = strip.sanitized(rows: rows, target: id)
                return clean.isEmpty ? nil : (id, clean)
            }
            self.mixer = strips.isEmpty ? nil : Dictionary(uniqueKeysWithValues: strips)
        }
        delay = delay?.sanitized()
        master = master?.sanitized(rows: rows)
        midi_mappings = MidiMapping.sanitized(midi_mappings, rows: rows.union(["master"]))
        if let automation {
            var ids = Set<String>()
            let lanes = automation.compactMap { lane -> AutomationLane? in
                guard (rows.contains(lane.target) || lane.target == "master"),
                      let clean = lane.sanitized(), ids.insert(clean.id).inserted else { return nil }
                return clean
            }
            var parametersByTarget: [String: Set<String>] = [:]
            let unique = lanes.reversed().filter { parametersByTarget[$0.target, default: []].insert($0.param).inserted }
            self.automation = unique.isEmpty ? nil : Array(unique.reversed())
        }
    }
}

extension BeatDocument {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema_version = try c.decodeIfPresent(Int.self, forKey: .schema_version) ?? 1
        tempo = try c.decode(Double.self, forKey: .tempo)
        swing = try c.decode(Double.self, forKey: .swing)
        key = try c.decode(BeatKey.self, forKey: .key)
        tracks = try c.decode([BeatTrack].self, forKey: .tracks)
        sections = try c.decode([BeatSection].self, forKey: .sections)
        keys = try c.decode(KeysPart.self, forKey: .keys)
        bass = try c.decode(BassPart.self, forKey: .bass)
        humanize = try c.decode(Bool.self, forKey: .humanize)
        seed = try c.decode(Int.self, forKey: .seed)
        updated = try c.decode(String.self, forKey: .updated)
        room = try c.decodeIfPresent(Double.self, forKey: .room)
        instruments = try c.decodeIfPresent([InstrumentTrack].self, forKey: .instruments)
        clips = try c.decodeIfPresent([MidiClip].self, forKey: .clips)
        mixer = try c.decodeIfPresent([String: ChannelStrip].self, forKey: .mixer)
        delay = try c.decodeIfPresent(DelayFX.self, forKey: .delay)
        master = try c.decodeIfPresent(MasterBus.self, forKey: .master)
        automation = try c.decodeIfPresent([AutomationLane].self, forKey: .automation)
        audio_tracks = try c.decodeIfPresent([AudioTrack].self, forKey: .audio_tracks)
        audio_clips = try c.decodeIfPresent([AudioClip].self, forKey: .audio_clips)
        linked_song = try c.decodeIfPresent(String.self, forKey: .linked_song)
        midi_mappings = c.decodeOptionalList(.midi_mappings, limit: MidiMapping.limit)
        stems_weights_license = try? c.decodeIfPresent(String.self, forKey: .stems_weights_license)
    }
}

func mixerClamp(_ value: Double, _ range: ClosedRange<Double>, _ fallback: Double) -> Double {
    value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
}

struct ChannelStrip: Codable, Equatable {
    var eq: ChannelEQ? = nil
    var comp: ChannelComp? = nil
    var delay_send: Double? = nil
    var mute: Bool? = nil
    var au_inserts: [AUPluginDescriptor]? = nil

    var isEmpty: Bool { eq == nil && comp == nil && delay_send == nil && mute == nil && au_inserts?.isEmpty != false }

    func sanitized(rows: Set<String>, target: String) -> Self {
        Self(eq: eq?.sanitized(), comp: comp?.sanitized(rows: rows, target: target),
             delay_send: delay_send.map { mixerClamp($0, 0...1, 0) }, mute: mute,
             au_inserts: AUPluginDescriptor.inserts(au_inserts))
    }
}

extension ChannelStrip {
    private enum CodingKeys: String, CodingKey { case eq, comp, delay_send, mute, au_inserts }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eq = try c.decodeIfPresent(ChannelEQ.self, forKey: .eq)
        comp = try c.decodeIfPresent(ChannelComp.self, forKey: .comp)
        delay_send = try c.decodeIfPresent(Double.self, forKey: .delay_send)
        mute = try c.decodeIfPresent(Bool.self, forKey: .mute)
        au_inserts = c.decodeOptionalList(.au_inserts, limit: AUPluginDescriptor.insertLimit)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(eq, forKey: .eq)
        try c.encodeIfPresent(comp, forKey: .comp)
        try c.encodeIfPresent(delay_send, forKey: .delay_send)
        try c.encodeIfPresent(mute, forKey: .mute)
        if let au_inserts, !au_inserts.isEmpty { try c.encode(au_inserts, forKey: .au_inserts) }
    }
}

struct ChannelEQ: Codable, Equatable {
    var hp_hz: Double? = nil
    var low_db: Double = 0
    var low_hz: Double? = nil
    var mid_db: Double = 0
    var mid_hz: Double? = nil
    var mid_q: Double? = nil
    var high_db: Double = 0
    var high_hz: Double? = nil
    var bypass: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case hp_hz, low_db, low_hz, mid_db, mid_hz, mid_q, high_db, high_hz, bypass
    }

    func sanitized() -> Self {
        Self(hp_hz: hp_hz.map { mixerClamp($0, 20...500, 20) },
             low_db: mixerClamp(low_db, -12...12, 0), low_hz: low_hz.map { mixerClamp($0, 40...400, 100) },
             mid_db: mixerClamp(mid_db, -12...12, 0), mid_hz: mid_hz.map { mixerClamp($0, 250...6000, 1000) },
             mid_q: mid_q.map { mixerClamp($0, 0.3...8, 1) }, high_db: mixerClamp(high_db, -12...12, 0),
             high_hz: high_hz.map { mixerClamp($0, 2000...16000, 6000) }, bypass: bypass)
    }
}

extension ChannelEQ {
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hp_hz = try c.decodeIfPresent(Double.self, forKey: .hp_hz)
        low_db = try c.decodeIfPresent(Double.self, forKey: .low_db) ?? low_db
        low_hz = try c.decodeIfPresent(Double.self, forKey: .low_hz)
        mid_db = try c.decodeIfPresent(Double.self, forKey: .mid_db) ?? mid_db
        mid_hz = try c.decodeIfPresent(Double.self, forKey: .mid_hz)
        mid_q = try c.decodeIfPresent(Double.self, forKey: .mid_q)
        high_db = try c.decodeIfPresent(Double.self, forKey: .high_db) ?? high_db
        high_hz = try c.decodeIfPresent(Double.self, forKey: .high_hz)
        bypass = try c.decodeIfPresent(Bool.self, forKey: .bypass)
    }
}

struct ChannelComp: Codable, Equatable {
    var threshold_db: Double = -18
    var ratio: Double = 3
    var attack_ms: Double = 10
    var release_ms: Double = 100
    var makeup_db: Double? = nil
    var sidechain_source: String? = nil
    var bypass: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case threshold_db, ratio, attack_ms, release_ms, makeup_db, sidechain_source, bypass
    }

    func sanitized(rows: Set<String>, target: String) -> Self {
        Self(threshold_db: mixerClamp(threshold_db, -48...0, -18), ratio: mixerClamp(ratio, 1...20, 3),
             attack_ms: mixerClamp(attack_ms, 0.5...100, 10), release_ms: mixerClamp(release_ms, 20...1000, 100),
             makeup_db: makeup_db.map { mixerClamp($0, 0...24, 0) },
             sidechain_source: sidechain_source.flatMap { $0 != target && rows.contains($0) ? $0 : nil }, bypass: bypass)
    }
}

extension ChannelComp {
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        threshold_db = try c.decodeIfPresent(Double.self, forKey: .threshold_db) ?? threshold_db
        ratio = try c.decodeIfPresent(Double.self, forKey: .ratio) ?? ratio
        attack_ms = try c.decodeIfPresent(Double.self, forKey: .attack_ms) ?? attack_ms
        release_ms = try c.decodeIfPresent(Double.self, forKey: .release_ms) ?? release_ms
        makeup_db = try c.decodeIfPresent(Double.self, forKey: .makeup_db)
        sidechain_source = try c.decodeIfPresent(String.self, forKey: .sidechain_source)
        bypass = try c.decodeIfPresent(Bool.self, forKey: .bypass)
    }
}

struct DelayFX: Codable, Equatable {
    static let divisions = ["1/4", "1/8", "1/8d", "1/16", "1/4t"]
    var enabled: Bool? = nil
    var division: String? = nil
    var feedback: Double? = nil
    var mix: Double? = nil
    var hp_hz: Double? = nil
    var lp_hz: Double? = nil
    var ping_pong: Bool? = nil

    var isEmpty: Bool {
        enabled == nil && division == nil && feedback == nil && mix == nil && hp_hz == nil && lp_hz == nil && ping_pong == nil
    }

    func sanitized() -> Self? {
        let clean = Self(enabled: enabled, division: division.flatMap { Self.divisions.contains($0) ? $0 : nil },
                         feedback: feedback.map { mixerClamp($0, 0...0.85, 0.35) },
                         mix: mix.map { mixerClamp($0, 0...1, 0.25) }, hp_hz: hp_hz.map { mixerClamp($0, 40...1000, 120) },
                         lp_hz: lp_hz.map { mixerClamp($0, 1000...16000, 6000) }, ping_pong: ping_pong)
        return clean.isEmpty ? nil : clean
    }
}

struct MasterBus: Codable, Equatable {
    var gain_db: Double? = nil
    var eq: ChannelEQ? = nil
    var comp: ChannelComp? = nil
    var limiter_ceiling_db: Double? = nil
    var limiter_drive_db: Double? = nil
    var au_inserts: [AUPluginDescriptor]? = nil
    var pan: Double? = nil
    var delay_send: Double? = nil

    var isEmpty: Bool {
        gain_db == nil && eq == nil && comp == nil && limiter_ceiling_db == nil && limiter_drive_db == nil
            && au_inserts?.isEmpty != false && pan == nil && delay_send == nil
    }

    func sanitized(rows: Set<String>) -> Self? {
        let clean = Self(gain_db: gain_db.map { mixerClamp($0, -12...6, 0) }, eq: eq?.sanitized(),
                         comp: comp?.sanitized(rows: rows, target: "master"),
                         limiter_ceiling_db: limiter_ceiling_db.map { mixerClamp($0, -3...0, -1.0005) },
                         limiter_drive_db: limiter_drive_db.map { mixerClamp($0, 0...12, 0) },
                         au_inserts: AUPluginDescriptor.inserts(au_inserts),
                         pan: pan.map { mixerClamp($0, -1...1, 0) },
                         delay_send: delay_send.map { mixerClamp($0, 0...1, 1) })
        return clean.isEmpty ? nil : clean
    }
}

extension MasterBus {
    private enum CodingKeys: String, CodingKey {
        case gain_db, eq, comp, limiter_ceiling_db, limiter_drive_db, au_inserts, pan, delay_send
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gain_db = try c.decodeIfPresent(Double.self, forKey: .gain_db)
        eq = try c.decodeIfPresent(ChannelEQ.self, forKey: .eq)
        comp = try c.decodeIfPresent(ChannelComp.self, forKey: .comp)
        limiter_ceiling_db = try c.decodeIfPresent(Double.self, forKey: .limiter_ceiling_db)
        limiter_drive_db = try c.decodeIfPresent(Double.self, forKey: .limiter_drive_db)
        au_inserts = c.decodeOptionalList(.au_inserts, limit: AUPluginDescriptor.insertLimit)
        pan = try? c.decodeIfPresent(Double.self, forKey: .pan)
        delay_send = try? c.decodeIfPresent(Double.self, forKey: .delay_send)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(gain_db, forKey: .gain_db)
        try c.encodeIfPresent(eq, forKey: .eq)
        try c.encodeIfPresent(comp, forKey: .comp)
        try c.encodeIfPresent(limiter_ceiling_db, forKey: .limiter_ceiling_db)
        try c.encodeIfPresent(limiter_drive_db, forKey: .limiter_drive_db)
        if let au_inserts, !au_inserts.isEmpty { try c.encode(au_inserts, forKey: .au_inserts) }
        try c.encodeIfPresent(pan, forKey: .pan)
        try c.encodeIfPresent(delay_send, forKey: .delay_send)
    }
}

enum AutomationParameter: String, CaseIterable {
    case gain_db, pan, room_send, delay_send, eq_low_db, eq_mid_db, eq_high_db, hp_hz

    func range(master: Bool) -> ClosedRange<Double> {
        switch self {
        case .gain_db: return master ? -12...6 : -24...12
        case .pan: return -1...1
        case .room_send, .delay_send: return 0...1
        case .eq_low_db, .eq_mid_db, .eq_high_db: return -12...12
        case .hp_hz: return 20...500
        }
    }

    var defaultValue: Double { self == .hp_hz ? 20 : 0 }
}

enum AutomationCurve: String, CaseIterable {
    case linear, step, exp
}

struct AutomationPoint: Codable, Equatable, Identifiable {
    var id: String
    var step: Double
    var value: Double
    var curve: String? = nil
}

struct AutomationLane: Codable, Equatable, Identifiable {
    var id: String
    var target: String
    var param: String
    var points: [AutomationPoint]
    var muted: Bool? = nil

    func sanitized() -> Self? {
        guard !id.isEmpty, let parameter = AutomationParameter(rawValue: param) else { return nil }
        var ids = Set<String>()
        var clean = self
        clean.points = points.compactMap { p in
            guard !p.id.isEmpty, p.step.isFinite, p.value.isFinite, ids.insert(p.id).inserted else { return nil }
            return AutomationPoint(id: p.id, step: max(0, p.step),
                                   value: mixerClamp(p.value, parameter.range(master: target == "master"), parameter.defaultValue),
                                   curve: p.curve.flatMap { AutomationCurve(rawValue: $0)?.rawValue })
        }.sorted { ($0.step, $0.id) < ($1.step, $1.id) }
        return clean
    }
}

struct BeatKey: Codable, Equatable {
    /// Pitch class, C = 0.
    var root: Int
    /// "major" or "minor".
    var mode: String

    var isMinor: Bool { mode == "minor" }
    /// Semitone intervals of the current diatonic scale.
    var scaleIntervals: [Int] { isMinor ? [0, 2, 3, 5, 7, 8, 10] : [0, 2, 4, 5, 7, 9, 11] }
    func containsPitchClass(_ pc: Int) -> Bool {
        let rel = (((pc - root) % 12) + 12) % 12
        return scaleIntervals.contains(rel)
    }
    func snapToScale(_ midi: Int) -> Int {
        let clamped = min(108, max(21, midi))
        if containsPitchClass(clamped) { return clamped }
        for d in 1...6 {
            if clamped + d <= 108, containsPitchClass(clamped + d) { return clamped + d }
            if clamped - d >= 21, containsPitchClass(clamped - d) { return clamped - d }
        }
        return clamped
    }
    /// Spell with flats (F, B♭, E♭ … majors and their relative minors) or sharps.
    var prefersFlats: Bool {
        let major = isMinor ? (root + 3) % 12 : root
        return [5, 10, 3, 8, 1, 6].contains(major)
    }
    var name: String { Chord.noteName(root, flats: prefersFlats) + (isMinor ? "m" : "") }
}

/// A drum row. `sound` names a built-in voice (BeatVoices.drumSounds) or carries a custom `sample` path.
struct BeatTrack: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var sound: String
    var gain_db: Double = 0
    /// -1 (left) ... 1 (right).
    var pan: Double = 0
    var pitch_semi: Double? = nil
    var sample: String? = nil
    var color: String? = nil
    var room_send: Double? = nil

    var defaultRoomSend: Double {
        switch sound {
        case "kick", "808-kick": return 0
        case "snare", "clap", "rim", "tom-hi", "tom-lo": return 0.32
        case "crash": return 0.42
        default: return 0.18
        }
    }
}

/// A bar-specific drum fill or transition pattern inside a section.
struct DrumFill: Codable, Equatable, Identifiable {
    var id: String
    var name: String = ""
    var start_bar: Int
    var bars: Int
    var hits: [String: [StepHit]]
    var replace: Bool = true

    init(id: String, name: String = "", start_bar: Int, bars: Int, hits: [String: [StepHit]], replace: Bool = true) {
        self.id = id; self.name = name; self.start_bar = start_bar; self.bars = bars
        self.hits = hits; self.replace = replace
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        start_bar = try c.decode(Int.self, forKey: .start_bar)
        bars = try c.decodeIfPresent(Int.self, forKey: .bars) ?? 1
        hits = try c.decodeIfPresent([String: [StepHit]].self, forKey: .hits) ?? [:]
        replace = try c.decodeIfPresent(Bool.self, forKey: .replace) ?? true
    }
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
    /// Optional bar-specific drum fills/transitions inside this section.
    var fills: [DrumFill]? = nil

    var effectiveFills: [DrumFill] { fills ?? [] }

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
        let prev = row.first { $0.step == step }
        row.removeAll { $0.step == step }
        if let vel {
            row.append(StepHit(step: step, vel: min(1, max(0.05, vel)),
                               offset: prev?.offset, ratchet: prev?.ratchet, prob: prev?.prob))
        }
        row.sort { $0.step < $1.step }
        hits[track] = row.isEmpty ? nil : row
    }

    mutating func setHit(_ track: String, _ step: Int, offset: Double?, ratchet: Int?, prob: Double?) {
        var row = hits[track] ?? []
        guard let idx = row.firstIndex(where: { $0.step == step }) else { return }
        row[idx].offset = offset
        row[idx].ratchet = ratchet
        row[idx].prob = prob
        hits[track] = row
    }

    /// Longer: the bars there are repeat; shorter: the steps past the end go.
    mutating func resize(_ newBars: Int) {
        let n = max(1, newBars)
        let old = bars * 16
        var out: [String: [StepHit]] = [:]
        for (t, row) in hits {
            var r: [StepHit] = []
            for rep in 0..<max(1, (n * 16 + old - 1) / old) {
                for h in row where h.step + rep * old < n * 16 {
                    r.append(StepHit(step: h.step + rep * old, vel: h.vel,
                                     offset: h.offset, ratchet: h.ratchet, prob: h.prob))
                }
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
    /// Micro-timing offset as a fraction of a 16th step (-0.45 ... 0.45).
    var offset: Double? = nil
    /// Subdivisions per step (2, 3, 4, 6, 8) for trap hi-hat rolls & snare ratchets.
    var ratchet: Int? = nil
    /// Deterministic trigger probability (0.1 ... 1.0).
    var prob: Double? = nil
}

/// An arbitrary melodic/polyphonic instrument track for Piano Roll MIDI clips.
struct InstrumentTrack: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var sound: String = "lead"
    var gain_db: Double = 0
    var pan: Double = 0
    var room_send: Double = 0.30
    var octave: Int? = nil
    var color: String? = nil
    var muted: Bool? = nil

    static let palette = ["indigo", "amber", "emerald", "rose", "cyan", "violet"]
    var au_instrument: AUPluginDescriptor? = nil

    init(id: String, name: String, sound: String = "lead", gain_db: Double = 0, pan: Double = 0,
         room_send: Double = 0.30, octave: Int? = nil, color: String? = nil, muted: Bool? = nil,
         au_instrument: AUPluginDescriptor? = nil) {
        self.id = id; self.name = name; self.sound = sound; self.gain_db = gain_db; self.pan = pan
        self.room_send = room_send; self.octave = octave; self.color = color; self.muted = muted
        self.au_instrument = au_instrument
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let s = try c.decodeIfPresent(String.self, forKey: .sound) ?? "lead"
        sound = s
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? s
        gain_db = try c.decodeIfPresent(Double.self, forKey: .gain_db) ?? 0
        pan = try c.decodeIfPresent(Double.self, forKey: .pan) ?? 0
        room_send = try c.decodeIfPresent(Double.self, forKey: .room_send) ?? 0.30
        octave = try c.decodeIfPresent(Int.self, forKey: .octave)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted)
        au_instrument = try? c.decodeIfPresent(AUPluginDescriptor.self, forKey: .au_instrument)
    }
}

struct MidiNote: Codable, Equatable, Identifiable {
    var id: String
    /// MIDI pitch 21 (A0) ... 108 (C8).
    var pitch: Int
    /// Start in 16th steps relative to clip start.
    var step: Double
    /// Duration in 16th steps (0.25 ... 64).
    var len: Double
    /// Velocity 0.05 ... 1.0.
    var vel: Double

    init(id: String = BeatDocument.newID(), pitch: Int, step: Double, len: Double, vel: Double = 0.85) {
        self.id = id; self.pitch = pitch; self.step = step; self.len = len; self.vel = vel
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? BeatDocument.newID()
        pitch = try c.decode(Int.self, forKey: .pitch)
        step = try c.decode(Double.self, forKey: .step)
        len = try c.decode(Double.self, forKey: .len)
        vel = try c.decodeIfPresent(Double.self, forKey: .vel) ?? 0.85
    }
}

struct MidiClip: Codable, Equatable, Identifiable {
    var id: String
    var track_id: String
    var name: String = ""
    /// 0-based start bar on the whole beat timeline.
    var start_bar: Int
    var bars: Int
    /// Optional internal loop length in bars; when < bars, `notes` tile across `bars`.
    var loop_bars: Int? = nil
    var notes: [MidiNote] = []
    var muted: Bool? = nil

    var effectiveLoopBars: Int { max(1, min(bars, loop_bars ?? bars)) }

    init(id: String = "clip-" + BeatDocument.newID(), track_id: String, name: String = "",
         start_bar: Int, bars: Int = 4, loop_bars: Int? = nil, notes: [MidiNote] = [], muted: Bool? = nil) {
        self.id = id; self.track_id = track_id; self.name = name; self.start_bar = start_bar
        self.bars = bars; self.loop_bars = loop_bars; self.notes = notes; self.muted = muted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ("clip-" + BeatDocument.newID())
        track_id = try c.decode(String.self, forKey: .track_id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        start_bar = try c.decodeIfPresent(Int.self, forKey: .start_bar) ?? 0
        bars = try c.decodeIfPresent(Int.self, forKey: .bars) ?? 4
        loop_bars = try c.decodeIfPresent(Int.self, forKey: .loop_bars)
        notes = try c.decodeIfPresent([MidiNote].self, forKey: .notes) ?? []
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted)
    }
}

struct KeysPart: Codable, Equatable {
    /// An instrument ID from BeatVoices.keysSounds, or an sf2 selection.
    var sound = "ep"
    /// "hold" 길게, "comp" 리듬 (1 and the & of 3), "stabs" 짧게, "half" 반 마디씩.
    var rhythm = "comp"
    var gain_db: Double = 0
    var pan: Double? = nil
    var room_send: Double? = nil
}

struct BassPart: Codable, Equatable {
    /// An instrument ID from BeatVoices.bassSounds, or an sf2 selection.
    var sound = "808"
    /// "kick" 킥 따라 (on the kick's steps, held until the next one), "root" 마디마다, "half" 반 마디씩, "eighth" 8분.
    var rhythm = "kick"
    var gain_db: Double = 0
    var pan: Double? = nil
    var room_send: Double? = nil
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
    /// Its sections use the named drum patterns (DrumPreset), so the timeline shows their names.
    static func template(_ t: Template, seed: Int = Int.random(in: 1...999_999)) -> BeatDocument {
        let p = { (id: String) in DrumPreset.named(id).pattern }
        switch t {
        case .empty:
            return BeatDocument(tempo: 90, swing: 0.5, key: BeatKey(root: 0, mode: "major"), tracks: defaultTracks,
                                sections: [BeatSection(id: newID(), name: String(localized: "1절"), bars: 8,
                                                       pattern: p("none"), chords: ["C", "Am", "F", "G"])],
                                keys: KeysPart(), bass: BassPart(), humanize: true, seed: seed, updated: ISO.now(), room: 0.22)
        case .boomBap:
            let chords: [String?] = ["Dm9", "G13", "Cmaj9", "Am9"]
            return BeatDocument(
                tempo: 90, swing: 0.57, key: BeatKey(root: 0, mode: "major"), tracks: defaultTracks,
                sections: [
                    BeatSection(id: newID(), name: String(localized: "전주"), bars: 4, pattern: p("hats"), chords: chords,
                                mute: ["bass"]),
                    BeatSection(id: newID(), name: String(localized: "1절"), bars: 16, pattern: p("boombap"), chords: chords),
                    BeatSection(id: newID(), name: String(localized: "후렴"), bars: 8, pattern: p("boombap-full"), chords: chords),
                    BeatSection(id: newID(), name: String(localized: "후주"), bars: 4, pattern: p("hats"), chords: chords,
                                mute: ["bass"]),
                ],
                keys: KeysPart(), bass: BassPart(), humanize: true, seed: seed, updated: ISO.now(), room: 0.22)
        case .lofi:
            let chords: [String?] = ["Fmaj9", "Em7", "Dm9", "Cmaj9"]
            return BeatDocument(
                tempo: 80, swing: 0.62, key: BeatKey(root: 0, mode: "major"), tracks: defaultTracks,
                sections: [
                    BeatSection(id: newID(), name: String(localized: "전주"), bars: 4, pattern: p("hats"), chords: chords,
                                mute: ["bass"]),
                    BeatSection(id: newID(), name: String(localized: "1절"), bars: 16, pattern: p("lofi"), chords: chords),
                    BeatSection(id: newID(), name: String(localized: "후렴"), bars: 8, pattern: p("lofi"), chords: chords),
                ],
                keys: KeysPart(sound: "ep", rhythm: "hold", gain_db: 0), bass: BassPart(sound: "808", rhythm: "root", gain_db: -2),
                humanize: true, seed: seed, updated: ISO.now(), room: 0.22)
        }
    }

    /// Section names offered when adding one (the song's words, as lyrics.json and the take projects use them).
    static var sectionNames: [String] {
        [String(localized: "전주"), String(localized: "1절"), String(localized: "2절"), String(localized: "후렴"),
         String(localized: "브릿지"), String(localized: "간주"), String(localized: "후주")]
    }
}

/// Engine-written AI beat edit proposal (`beat_proposals.json`): auditioned in-app and applied or dismissed
/// cleanly via `app.json` (`handled_proposals`).
struct BeatProposal: Codable, Equatable, Identifiable {
    var id: String
    var label: String
    var note: String = ""
    var created: String = ""
    var base_updated: String = ""
    var beat: BeatDocument
    var audio_base: BeatProposalAudio? = nil

    init(id: String, label: String, note: String = "", created: String = "", base_updated: String = "", beat: BeatDocument) {
        self.id = id; self.label = label; self.note = note; self.created = created
        self.base_updated = base_updated; self.beat = beat
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        created = try c.decodeIfPresent(String.self, forKey: .created) ?? ""
        base_updated = try c.decodeIfPresent(String.self, forKey: .base_updated) ?? ""
        beat = try c.decode(BeatDocument.self, forKey: .beat)
        audio_base = try c.decodeIfPresent(BeatProposalAudio.self, forKey: .audio_base)
    }
}

private struct SkipBeatEntry: Decodable {}

struct BeatProposalsFile: Codable, Equatable {
    var schema_version: Int = 1
    var proposals: [BeatProposal] = []

    init(schema_version: Int = 1, proposals: [BeatProposal] = []) {
        self.schema_version = schema_version; self.proposals = proposals
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema_version = try c.decodeIfPresent(Int.self, forKey: .schema_version) ?? 1
        var list: [BeatProposal] = []
        if c.contains(.proposals) {
            var arr = try c.nestedUnkeyedContainer(forKey: .proposals)
            while !arr.isAtEnd {
                if let p = try? arr.decode(BeatProposal.self) {
                    list.append(p)
                } else if (try? arr.decode(SkipBeatEntry.self)) == nil {
                    break
                }
            }
        }
        proposals = list
    }
}

/// Beat-project app-owned state (`app.json`): receipts for proposals already applied or dismissed so they never return.
struct BeatAppState: Codable, Equatable {
    var schema_version: Int = 1
    var handled_proposals: [String: String] = [:]

    init(schema_version: Int = 1, handled_proposals: [String: String] = [:]) {
        self.schema_version = schema_version; self.handled_proposals = handled_proposals
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema_version = try c.decodeIfPresent(Int.self, forKey: .schema_version) ?? 1
        handled_proposals = try c.decodeIfPresent([String: String].self, forKey: .handled_proposals) ?? [:]
    }
}
