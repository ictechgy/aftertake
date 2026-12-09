import AudioToolbox
import CryptoKit
import Foundation

struct AUPluginDescriptor: Codable, Hashable {
    static let insertLimit = 4
    static let maxStateBytes = 2 * 1024 * 1024
    static let maxBase64Bytes = ((maxStateBytes + 2) / 3) * 4

    var type: UInt32
    var subtype: UInt32
    var manufacturer: UInt32
    var name: String
    var manufacturer_name: String
    private var state: State?
    var state_b64: String? {
        get { state?.text }
        set { state = newValue.map(State.init) }
    }
    var bypass: Bool? = nil
    var preset_name: String? = nil

    private struct State: Hashable {
        let text: String
        let digest: String?

        init(_ text: String) {
            self.text = text
            digest = AUPluginDescriptor.stateData(text).map { Data(SHA256.hash(data: $0)).base64EncodedString() }
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.digest == rhs.digest && lhs.text == rhs.text }
        func hash(into hasher: inout Hasher) { hasher.combine(digest ?? text) }
    }

    static let encodeStateDigests = CodingUserInfoKey(rawValue: "aftertake.auStateDigests")!

    struct RenderIdentity: Equatable {
        let type: UInt32
        let subtype: UInt32
        let manufacturer: UInt32
        let bypass: Bool
    }

    var renderIdentity: RenderIdentity {
        RenderIdentity(type: type, subtype: subtype, manufacturer: manufacturer, bypass: bypass == true)
    }

    init(type: UInt32, subtype: UInt32, manufacturer: UInt32, name: String, manufacturer_name: String,
         state_b64: String? = nil, bypass: Bool? = nil, preset_name: String? = nil) {
        self.type = type
        self.subtype = subtype
        self.manufacturer = manufacturer
        self.name = name
        self.manufacturer_name = manufacturer_name
        self.state_b64 = state_b64
        self.bypass = bypass
        self.preset_name = preset_name
    }

    var componentDescription: AudioComponentDescription {
        .init(componentType: type, componentSubType: subtype, componentManufacturer: manufacturer,
              componentFlags: 0, componentFlagsMask: 0)
    }

    func matches(_ other: Self) -> Bool {
        type == other.type && subtype == other.subtype && manufacturer == other.manufacturer
    }

    func hasSameSettings(as other: Self) -> Bool {
        state == other.state && preset_name == other.preset_name
    }

    static func stateData(_ text: String?) -> Data? {
        guard let text, !text.isEmpty, text.utf8.count <= maxBase64Bytes,
              let data = Data(base64Encoded: text), data.count <= maxStateBytes,
              data.base64EncodedString() == text else { return nil }
        return data
    }

    func sanitized(instrument: Bool) -> Self? {
        let types = instrument ? [kAudioUnitType_MusicDevice] : [kAudioUnitType_Effect, kAudioUnitType_MusicEffect]
        guard types.contains(type), subtype != 0, manufacturer != 0 else { return nil }
        var result = self
        result.name = String(name.prefix(256))
        result.manufacturer_name = String(manufacturer_name.prefix(256))
        result.preset_name = preset_name.flatMap { $0.isEmpty ? nil : String($0.prefix(256)) }
        if state?.digest == nil { result.state = nil }
        return result
    }

    static func inserts(_ values: [Self]?) -> [Self]? {
        guard let values else { return nil }
        let clean = values.prefix(insertLimit).compactMap { $0.sanitized(instrument: false) }
        return clean.isEmpty ? nil : clean
    }
}

extension AUPluginDescriptor {
    private enum CodingKeys: String, CodingKey {
        case type, subtype, manufacturer, name, manufacturer_name, state_b64, bypass, preset_name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(UInt32.self, forKey: .type)
        subtype = try c.decode(UInt32.self, forKey: .subtype)
        manufacturer = try c.decode(UInt32.self, forKey: .manufacturer)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        manufacturer_name = (try? c.decodeIfPresent(String.self, forKey: .manufacturer_name)) ?? ""
        if let text = try? c.decodeIfPresent(String.self, forKey: .state_b64) {
            let decoded = State(text)
            if decoded.digest != nil { state = decoded }
        }
        bypass = try? c.decodeIfPresent(Bool.self, forKey: .bypass)
        preset_name = try? c.decodeIfPresent(String.self, forKey: .preset_name)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encode(subtype, forKey: .subtype)
        try c.encode(manufacturer, forKey: .manufacturer)
        try c.encode(name, forKey: .name)
        try c.encode(manufacturer_name, forKey: .manufacturer_name)
        let encodedState = encoder.userInfo[Self.encodeStateDigests] as? Bool == true ? state?.digest : state?.text
        if let encodedState, !encodedState.isEmpty { try c.encode(encodedState, forKey: .state_b64) }
        try c.encodeIfPresent(bypass, forKey: .bypass)
        if let preset_name, !preset_name.isEmpty { try c.encode(preset_name, forKey: .preset_name) }
    }
}

struct MidiMapping: Codable, Equatable, Identifiable {
    static let limit = 64

    var id: String
    var cc: Int
    var channel: Int? = nil
    var target: String
    var param: String
    var min_val: Double? = nil
    var max_val: Double? = nil

    func conflicts(with other: Self) -> Bool {
        id == other.id || (cc == other.cc && channel == other.channel)
            || (target == other.target && param == other.param)
    }

    static func sanitized(_ values: [Self]?, rows: Set<String>) -> [Self]? {
        guard let values else { return nil }
        var result: [Self] = []
        for var mapping in values.prefix(limit) {
            guard !mapping.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, (0...127).contains(mapping.cc),
                  mapping.channel.map({ (0...15).contains($0) }) ?? true, rows.contains(mapping.target),
                  let parameter = AutomationParameter(rawValue: mapping.param),
                  !result.contains(where: { $0.conflicts(with: mapping) }) else { continue }
            let range = parameter.range(master: mapping.target == "master")
            mapping.min_val = mapping.min_val.map { mixerClamp($0, range, range.lowerBound) }
            mapping.max_val = mapping.max_val.map { mixerClamp($0, range, range.upperBound) }
            result.append(mapping)
        }
        return result.isEmpty ? nil : result
    }
}

extension MidiMapping {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        cc = try c.decode(Int.self, forKey: .cc)
        channel = try c.decodeIfPresent(Int.self, forKey: .channel)
        target = try c.decode(String.self, forKey: .target)
        param = try c.decode(String.self, forKey: .param)
        min_val = try? c.decodeIfPresent(Double.self, forKey: .min_val)
        max_val = try? c.decodeIfPresent(Double.self, forKey: .max_val)
    }
}

extension KeyedDecodingContainer {
    /// Consume malformed optional records without losing the surrounding beat or changing other fields.
    func decodeOptionalList<T: Decodable>(_ key: Key, limit: Int) -> [T]? {
        guard var list = try? nestedUnkeyedContainer(forKey: key) else { return nil }
        var result: [T] = []
        while !list.isAtEnd, list.currentIndex < limit {
            guard let item = try? list.superDecoder() else { break }
            if let value = try? T(from: item) { result.append(value) }
        }
        return result.isEmpty ? nil : result
    }
}

struct AudioTrack: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var gain_db: Double = 0
    var pan: Double = 0
    var room_send: Double? = nil
    var color: String? = nil
    var muted: Bool? = nil
    var input_channel: Int? = nil
    var monitor: Bool? = nil
}

struct AudioClip: Codable, Equatable, Identifiable {
    var id: String
    var track_id: String
    var name: String? = nil
    var start_bar: Double
    var length_bars: Double
    var offset_s: Double? = nil
    var gain_db: Double? = nil
    var fade_in_ms: Double? = nil
    var fade_out_ms: Double? = nil
    var muted: Bool? = nil
    var file: String? = nil
    var takes: [AudioTake]? = nil
    var active_take_id: String? = nil
    var comp: [CompSegment]? = nil

    var activeTake: AudioTake? {
        takes?.first { $0.id == active_take_id } ?? (file == nil ? takes?.first : nil)
    }
    var mediaPaths: [String] {
        (file.map { [$0] } ?? []) + (takes ?? []).map(\.file)
    }
}

struct AudioTake: Codable, Equatable, Identifiable {
    var id: String
    var file: String
    var name: String? = nil
    var recorded_at: String? = nil
    var duration_s: Double
    var latency_comp_ms: Double? = nil
    var gain_db: Double? = nil

    var latencySeconds: Double { (latency_comp_ms ?? 0) / 1000 }
}

struct CompSegment: Codable, Equatable, Identifiable {
    var id: String
    var take_id: String
    var start_s: Double
    var end_s: Double
    var fade_ms: Double? = nil

    static let defaultFadeMS = 8.0
}

extension AudioTrack {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        gain_db = try c.decodeIfPresent(Double.self, forKey: .gain_db) ?? 0
        pan = try c.decodeIfPresent(Double.self, forKey: .pan) ?? 0
        room_send = try c.decodeIfPresent(Double.self, forKey: .room_send)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted)
        input_channel = try c.decodeIfPresent(Int.self, forKey: .input_channel)
        monitor = try c.decodeIfPresent(Bool.self, forKey: .monitor)
    }
}

extension AudioClip {
    private enum CodingKeys: String, CodingKey {
        case id, track_id, name, start_bar, length_bars, offset_s, gain_db, fade_in_ms, fade_out_ms, muted
        case file, takes, active_take_id, comp
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        track_id = try c.decodeIfPresent(String.self, forKey: .track_id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name)
        start_bar = try c.decodeIfPresent(Double.self, forKey: .start_bar) ?? 0
        length_bars = try c.decodeIfPresent(Double.self, forKey: .length_bars) ?? 1
        offset_s = try c.decodeIfPresent(Double.self, forKey: .offset_s)
        gain_db = try c.decodeIfPresent(Double.self, forKey: .gain_db)
        fade_in_ms = try c.decodeIfPresent(Double.self, forKey: .fade_in_ms)
        fade_out_ms = try c.decodeIfPresent(Double.self, forKey: .fade_out_ms)
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted)
        file = try c.decodeIfPresent(String.self, forKey: .file)
        takes = try c.decodeIfPresent([AudioTake].self, forKey: .takes)
        active_take_id = try c.decodeIfPresent(String.self, forKey: .active_take_id)
        comp = try c.decodeIfPresent([CompSegment].self, forKey: .comp)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(track_id, forKey: .track_id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(start_bar, forKey: .start_bar)
        try c.encode(length_bars, forKey: .length_bars)
        try c.encodeIfPresent(offset_s, forKey: .offset_s)
        try c.encodeIfPresent(gain_db, forKey: .gain_db)
        try c.encodeIfPresent(fade_in_ms, forKey: .fade_in_ms)
        try c.encodeIfPresent(fade_out_ms, forKey: .fade_out_ms)
        try c.encodeIfPresent(muted, forKey: .muted)
        try c.encodeIfPresent(file, forKey: .file)
        if let takes, !takes.isEmpty { try c.encode(takes, forKey: .takes) }
        try c.encodeIfPresent(active_take_id, forKey: .active_take_id)
        if let comp, !comp.isEmpty { try c.encode(comp, forKey: .comp) }
    }
}

extension AudioTake {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        file = try c.decodeIfPresent(String.self, forKey: .file) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name)
        recorded_at = try c.decodeIfPresent(String.self, forKey: .recorded_at)
        duration_s = try c.decodeIfPresent(Double.self, forKey: .duration_s) ?? 0
        latency_comp_ms = try c.decodeIfPresent(Double.self, forKey: .latency_comp_ms)
        gain_db = try c.decodeIfPresent(Double.self, forKey: .gain_db)
    }
}

extension CompSegment {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        take_id = try c.decodeIfPresent(String.self, forKey: .take_id) ?? ""
        start_s = try c.decodeIfPresent(Double.self, forKey: .start_s) ?? 0
        end_s = try c.decodeIfPresent(Double.self, forKey: .end_s) ?? 0
        fade_ms = try c.decodeIfPresent(Double.self, forKey: .fade_ms)
    }
}

extension BeatDocument {
    static let maxAudioTracks = 16
    static let maxAudioClips = 128
    static let maxTakes = 32
    static let maxCompSegments = 256
    static let maxAudioBars = 256.0
    static let maxAudioStartBar = Double(maxSections * maxSectionBars)
    // Bound frame arithmetic independently of the file or tempo.
    static let maxAudioSeconds = maxAudioBars * 240 / tempoRange.lowerBound + 1
    static let minAudioSeconds = 1 / 48_000.0

    var effectiveAudioTracks: [AudioTrack] { audio_tracks ?? [] }
    var effectiveAudioClips: [AudioClip] { audio_clips ?? [] }
    var arrangementEndBar: Double {
        max(Double(totalBars), effectiveAudioClips.map { $0.start_bar + $0.length_bars }.max() ?? 0)
    }
    var arrangementBars: Int { Int(ceil(arrangementEndBar)) }

    func audioTrack(_ id: String) -> AudioTrack? { effectiveAudioTracks.first { $0.id == id } }
    func audioClip(_ id: String) -> AudioClip? { effectiveAudioClips.first { $0.id == id } }

    static func safeSlug(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value != ".", value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.contains("/"), !value.contains("\\"), !value.contains(".."), !value.utf8.contains(0) else { return nil }
        return value
    }

    static func safeAudioPath(_ value: String?) -> String? {
        guard let value else { return nil }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "recordings" || parts[0] == "samples",
              let name = safeSlug(String(parts[1])),
              BeatSampleLoader.allowedExtensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
        return value
    }

    mutating func sanitizeAudio() {
        var rows = Set(tracks.map(\.id) + effectiveInstruments.map(\.id) + ["keys", "bass", "master"])
        let reserved = rows
        sanitizeAudio(rows: &rows, reserved: reserved)
    }

    mutating func sanitizeAudio(rows: inout Set<String>, reserved: Set<String>) {
        linked_song = Self.safeSlug(linked_song)
        var targets: [String: String] = [:]
        var used = reserved.union(rows)
        used.formUnion(effectiveAudioTracks.map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) })
        let audio = effectiveAudioTracks.prefix(Self.maxAudioTracks).map { raw -> AudioTrack in
            var track = raw
            let original = track.id.trimmingCharacters(in: .whitespacesAndNewlines)
            track.id = original
            if original.isEmpty || !rows.insert(original).inserted {
                track.id = Self.replacementRowID(original.isEmpty ? "audio-track" : "audio-\(original)", taken: &used)
                rows.insert(track.id)
            }
            if !original.isEmpty {
                let target = targets[original] ?? track.id
                targets[original] = target
                targets[raw.id] = targets[raw.id] ?? target
            }
            if track.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                track.name = String(localized: "오디오 트랙")
            }
            track.gain_db = mixerClamp(track.gain_db, -24...12, 0)
            track.pan = mixerClamp(track.pan, -1...1, 0)
            track.room_send = track.room_send.map { mixerClamp($0, 0...1, 0) }
            track.input_channel = track.input_channel.map { max(0, $0) }
            return track
        }
        audio_tracks = audio.isEmpty ? nil : audio
        var clipIDs = Set(effectiveAudioClips.map(\.id))
        var seen = Set<String>()
        let clips = effectiveAudioClips.prefix(Self.maxAudioClips).compactMap { raw -> AudioClip? in
            guard let target = targets[raw.track_id] else { return nil }
            var clip = raw
            if clip.id.isEmpty || !seen.insert(clip.id).inserted {
                clip.id = Self.replacementRowID("audio-clip", taken: &clipIDs)
                seen.insert(clip.id)
            }
            clip.track_id = target
            clip.start_bar = mixerClamp(clip.start_bar, 0...Self.maxAudioStartBar, 0)
            clip.length_bars = mixerClamp(clip.length_bars, 0.000_01...Self.maxAudioBars, 1)
            clip.offset_s = clip.offset_s.map { mixerClamp($0, 0...Self.maxAudioSeconds, 0) }
            clip.gain_db = clip.gain_db.map { mixerClamp($0, -24...12, 0) }
            clip.fade_in_ms = clip.fade_in_ms.map { mixerClamp($0, 0...5000, 0) }
            clip.fade_out_ms = clip.fade_out_ms.map { mixerClamp($0, 0...5000, 0) }
            clip.file = Self.safeAudioPath(clip.file)
            clip.sanitizeTakes()
            return clip
        }
        audio_clips = clips.isEmpty ? nil : clips
    }
}

struct BeatProposalAudio: Codable, Equatable {
    var audio_tracks: [AudioTrack]? = nil
    var audio_clips: [AudioClip]? = nil
}

extension BeatProposal {
    /// A proposal carries the audio state it edited. Concurrent local changes win for the affected item.
    func mergedAudio(with current: BeatDocument) -> BeatDocument {
        var next = beat
        next.linked_song = current.linked_song
        guard let audio_base else {
            next.audio_tracks = current.audio_tracks
            next.audio_clips = current.audio_clips
            next.sanitizeAudio()
            return next
        }
        func merge<T: Identifiable & Equatable>(_ live: [T], _ base: [T], _ proposed: [T], limit: Int) -> [T] {
            let old = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let new = Dictionary(proposed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let liveIDs = Set(live.map(\.id))
            var combined = live.compactMap { item -> T? in
                old[item.id] == item ? new[item.id] : item
            }
            combined += proposed.filter { old[$0.id] == nil && !liveIDs.contains($0.id) }
                .prefix(max(0, limit - combined.count))
            return combined
        }
        var tracks = merge(current.effectiveAudioTracks, audio_base.audio_tracks ?? [], beat.effectiveAudioTracks,
                           limit: BeatDocument.maxAudioTracks)
        let clips = merge(current.effectiveAudioClips, audio_base.audio_clips ?? [], beat.effectiveAudioClips,
                          limit: BeatDocument.maxAudioClips)
        let required = Set(clips.map(\.track_id))
        let present = Set(tracks.map(\.id))
        for live in current.effectiveAudioTracks where !present.contains(live.id) && required.contains(live.id) {
            if tracks.count == BeatDocument.maxAudioTracks,
               let replace = tracks.lastIndex(where: { current.audioTrack($0.id) == nil }) { tracks.remove(at: replace) }
            if tracks.count < BeatDocument.maxAudioTracks { tracks.append(live) }
        }
        let targets = Set(tracks.map(\.id))
        next.audio_tracks = tracks.isEmpty ? nil : tracks
        next.audio_clips = clips.filter { targets.contains($0.track_id) }
        if next.audio_clips?.isEmpty == true { next.audio_clips = nil }
        next.sanitizeAudio()
        return next
    }
}

extension AudioClip {
    private mutating func cleanActiveTake(_ ids: Set<String>) {
        if let active_take_id, !ids.contains(active_take_id) { self.active_take_id = nil }
    }

    mutating func sanitizeTakes() {
        var takeIDs: Set<String> = []
        let valid = (takes ?? []).prefix(BeatDocument.maxTakes).compactMap { raw -> AudioTake? in
            guard let file = BeatDocument.safeAudioPath(raw.file), raw.duration_s.isFinite, raw.duration_s > 0,
                  !raw.id.isEmpty, takeIDs.insert(raw.id).inserted else { return nil }
            var take = raw
            take.file = file
            take.duration_s = min(BeatDocument.maxAudioSeconds, take.duration_s)
            take.latency_comp_ms = take.latency_comp_ms.map { mixerClamp($0, -500...500, 0) }
            take.gain_db = take.gain_db.map { mixerClamp($0, -24...12, 0) }
            return take
        }
        takes = valid.isEmpty ? nil : valid
        cleanActiveTake(takeIDs)
        var segmentIDs: Set<String> = []
        let durations = Dictionary(uniqueKeysWithValues: valid.map { ($0.id, $0.duration_s - $0.latencySeconds) })
        let segments = (comp ?? []).prefix(BeatDocument.maxCompSegments)
            .filter { $0.start_s.isFinite && $0.end_s.isFinite }
            .sorted { ($0.start_s, $0.id) < ($1.start_s, $1.id) }
            .compactMap { raw -> CompSegment? in
                guard let duration = durations[raw.take_id], !raw.id.isEmpty else { return nil }
                var segment = raw
                segment.start_s = max(0, raw.start_s)
                segment.end_s = min(duration, raw.end_s)
                guard segment.end_s > segment.start_s, segmentIDs.insert(segment.id).inserted else { return nil }
                segment.fade_ms = raw.fade_ms.map { mixerClamp($0, 0...200, CompSegment.defaultFadeMS) }
                return segment
            }
        comp = segments.isEmpty ? nil : segments
    }
}
