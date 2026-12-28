import Foundation

/// One sound starting at a frame of the beat: a drum hit, or one note of the keys or the bass.
struct BeatEvent: BitwiseCopyable {
    var frame: Int
    /// Index into the snapshot's voices.
    var voice: Int32
    var gainL: Float
    var gainR: Float
    /// The row it belongs to, for 솔로 while listening: drum rows 0..<n, then keys (n) and bass (n + 1).
    var row: Int16
    /// The 16th of the whole beat it is on (bar * 16 + step): with the row and voice index, which hit this is,
    /// wherever swing and humanize put it (a swing change while playing must neither repeat a hit nor skip one, Grok).
    var step: Int32
    var subIndex: UInt8 = 0
    /// Pre-fader gain for channel DSP. The baked stereo gains keep legacy summation unchanged.
    var dryGain: Float? = nil

    var identity: Int64 { (Int64(row) << 40) | ((Int64(step) & 0xFFFF_FFFF) << 8) | Int64(subIndex) }
}

struct BeatVoiceSpan: BitwiseCopyable {
    var data: UnsafePointer<Float>
    var frames: Int
    var channels: Int
}

struct BeatAudioSpan: BitwiseCopyable {
    var start: Int
    var row: Int
    var voice: BeatVoiceSpan
    var end: Int { start + voice.frames }
}

/// These pointers borrow storage from the installed snapshot, whose owner lives on the control thread.
struct BeatRenderPlan: BitwiseCopyable {
    var id: Int
    var events: UnsafeBufferPointer<BeatEvent>
    var voices: UnsafeBufferPointer<BeatVoiceSpan>
    var audio: UnsafeBufferPointer<BeatAudioSpan>
    var rows: UnsafeBufferPointer<BeatStripPlan>
    var points: UnsafePointer<BeatAutomationSample>?
    var master: BeatStripPlan
    var delay: BeatDelayPlan
    var ceiling: Float
    var limiterDrive: Float
    var stepFrames: Double
    var lengthFrames: Int
    var totalFrames: Int
    var useDSP: Bool
    var roomActive: Bool
    var rowEffects: UnsafePointer<UnsafeRawPointer?>? = nil
    var masterEffect: UnsafeRawPointer? = nil

    func firstEvent(atOrAfter frame: Int) -> Int {
        var low = 0, high = events.count
        while low < high {
            let mid = (low + high) / 2
            if events[mid].frame < frame { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

private final class BeatRenderBuffer<Element: BitwiseCopyable> {
    let view: UnsafeBufferPointer<Element>

    init(_ elements: [Element]) {
        let base = UnsafeMutablePointer<Element>.allocate(capacity: max(1, elements.count))
        elements.withUnsafeBufferPointer {
            if let source = $0.baseAddress { base.initialize(from: source, count: $0.count) }
        }
        view = UnsafeBufferPointer(start: base, count: elements.count)
    }

    deinit { view.baseAddress?.deallocate() }
}

/// Owns the inserts behind the borrowed render-plan pointers. Offline passes use separate prepared units.
final class BeatAUEffectGraph {
    struct Channel {
        let chain: BeatAUEffectChain
        let descriptors: [AUPluginDescriptor]
    }

    private let chains: [Channel?]
    private let master: Channel?
    private let rows: BeatRenderBuffer<UnsafeRawPointer?>
    private let offline: Bool
    private let stepFrames: Double
    let hasActiveEffects: Bool
    let tailFrames: Int

    init?(rows: [Channel?], master: Channel?, offline: Bool, stepFrames: Double) {
        guard rows.contains(where: { $0 != nil }) || master != nil else { return nil }
        chains = rows
        self.master = master
        self.rows = BeatRenderBuffer(rows.map(Self.pointer))
        self.offline = offline
        self.stepFrames = stepFrames
        hasActiveEffects = rows.contains(where: { $0?.chain.isEmpty == false }) || master?.chain.isEmpty == false
        tailFrames = min(BeatVoices.frames(6), (rows.compactMap { $0?.chain.tailFrames }.max() ?? 0) + (master?.chain.tailFrames ?? 0))
    }

    private static func pointer(_ channel: Channel?) -> UnsafeRawPointer? {
        guard let chain = channel?.chain, !chain.isEmpty else { return nil }
        return UnsafeRawPointer(Unmanaged.passUnretained(chain).toOpaque())
    }

    func install(in plan: inout BeatRenderPlan) {
        plan.rowEffects = hasActiveEffects ? rows.view.baseAddress : nil
        plan.masterEffect = Self.pointer(master)
    }

    func preparedForOffline() -> BeatAUEffectGraph? {
        if offline { return self }
        func copy(_ channel: Channel?) -> Channel? {
            guard let channel else { return nil }
            return Channel(chain: BeatAUEffectChain(channel.descriptors, offline: true, stepFrames: stepFrames),
                           descriptors: channel.descriptors)
        }
        return BeatAUEffectGraph(rows: chains.map(copy), master: copy(master), offline: true, stepFrames: stepFrames)
    }

    func instance(row: Int?, slot: Int, matching descriptor: AUPluginDescriptor) -> BeatAUInstance? {
        let chain = row.flatMap { chains.indices.contains($0) ? chains[$0]?.chain : nil }
        return (row == nil ? master?.chain : chain)?.instance(at: slot, matching: descriptor)
    }

    func synchronize() {
        for channel in chains + [master] {
            if let channel { channel.chain.synchronize(channel.descriptors) }
        }
    }

    func synchronize(_ document: BeatDocument, rows: [String]) {
        for (chain, row) in zip(chains, rows) {
            if let inserts = document.mixer?[row]?.au_inserts { chain?.chain.synchronize(inserts) }
        }
        if let inserts = document.master?.au_inserts { master?.chain.synchronize(inserts) }
    }

    var loadFailures: [AUPluginDescriptor] {
        (chains + [master]).flatMap { $0?.chain.failures ?? [] }
    }

    func validateRendered() throws {
        let failed = (chains + [master]).compactMap { $0?.chain.renderFailure }
        if !failed.isEmpty { throw BeatAUExportError(plugins: Set(failed).sorted()) }
    }

    func reset(transport: BeatAUTransport) {
        for channel in chains { channel?.chain.reset(transport: transport) }
        master?.chain.reset(transport: transport)
    }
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
    let rowIDs: [String]
    let warnings: [String]
    let unavailableAudioClips: [String]
    let unavailableAUInstruments: Set<AUPluginDescriptor>
    let roomAmount: Float
    let rowRoomSend: [Float]
    let clipPeaks: [String: Peaks]
    let renderPlan: BeatRenderPlan
    let dryAudioOnly: Bool
    let effects: BeatAUEffectGraph?
    var activeRows: Set<Int> { Set(events.map { Int($0.row) }).union(renderPlan.audio.map(\.row)) }
    private let renderEvents: BeatRenderBuffer<BeatEvent>
    private let renderVoices: BeatRenderBuffer<BeatVoiceSpan>
    private let renderRows: BeatRenderBuffer<BeatStripPlan>
    private let renderPoints: BeatRenderBuffer<BeatAutomationSample>
    private let renderAudio: BeatRenderBuffer<BeatAudioSpan>
    private let audioVoices: [VoiceBuffer]

    init(id: Int, events: [BeatEvent], voices: [VoiceBuffer], lengthFrames: Int, stepFrames: Double,
         sectionStarts: [Int], rowCount: Int, rowIDs: [String] = [], warnings: [String] = [],
         roomAmount: Float = 0, rowRoomSend: [Float] = [], mixDocument doc: BeatDocument? = nil,
         audio: [(id: String, frame: Int, row: Int, buffer: VoiceBuffer)] = [], clipPeaks: [String: Peaks] = [:],
         unavailableAudioClips: [String] = [], unavailableAUInstruments: Set<AUPluginDescriptor> = [],
         effects: BeatAUEffectGraph? = nil) {
        self.id = id
        self.events = events
        self.voices = voices
        self.lengthFrames = lengthFrames
        let longest = voices.map(\.frames).max() ?? 0
        maxVoiceFrames = longest
        let count = min(BeatMixer.maxRows, max(0, rowCount))
        let ids = Array(rowIDs.prefix(count))
        let indices = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let masterBus = doc?.master
        let masterComp = masterBus?.comp?.sidechain_source.flatMap { indices[$0] } ?? -1
        var master = BeatStripPlan(gainDB: masterBus?.gain_db ?? 0, pan: masterBus?.pan ?? 0, room: roomAmount,
                                   strip: ChannelStrip(eq: masterBus?.eq, comp: masterBus?.comp, delay_send: masterBus?.delay_send ?? 1),
                                   sidechainRow: masterComp)
        var rows: [BeatStripPlan] = []
        for r in 0..<count {
            let id = r < ids.count ? ids[r] : ""
            var strip = doc?.mixer?[id]
            let compRow = strip?.comp?.sidechain_source.flatMap { indices[$0] } ?? -1
            let gain: Double, pan: Double
            if let doc, r < doc.tracks.count {
                gain = doc.tracks[r].gain_db
                pan = doc.tracks[r].pan
            } else if id == "keys" {
                gain = doc?.keys.gain_db ?? 0
                pan = doc?.keys.pan ?? 0
            } else if id == "bass" {
                gain = doc?.bass.gain_db ?? 0
                pan = doc?.bass.pan ?? 0
            } else if let track = doc?.audioTrack(id) {
                gain = track.gain_db
                pan = track.pan
                if track.muted == true {
                    var muted = strip ?? ChannelStrip()
                    muted.mute = true
                    strip = muted
                }
            } else {
                let inst = doc?.instrument(id)
                gain = inst?.gain_db ?? 0
                pan = inst?.pan ?? 0
            }
            rows.append(BeatStripPlan(gainDB: gain, pan: pan, room: r < rowRoomSend.count ? rowRoomSend[r] : 0,
                                      strip: strip, sidechainRow: compRow == r ? -1 : compRow))
        }
        var points: [BeatAutomationSample] = []
        for lane in doc?.automation ?? [] where lane.muted != true && !lane.points.isEmpty {
            guard let parameter = AutomationParameter(rawValue: lane.param) else { continue }
            let row = indices[lane.target]
            guard row != nil || lane.target == "master" else { continue }
            let span = BeatAutomationSpan(start: points.count, count: lane.points.count)
            for point in lane.points {
                points.append(BeatAutomationSample(step: point.step, value: Float(point.value),
                                                  curve: AutomationCurve(rawValue: point.curve ?? "") ?? .linear))
            }
            if lane.target == "master" {
                master.automation.set(parameter, span: span)
            } else if let row {
                rows[row].automation.set(parameter, span: span)
            }
        }
        let delay = BeatDelayPlan(doc?.delay, stepFrames: stepFrames)
        let roomActive = roomAmount > 0.0001 || !master.automation.room.isEmpty
        let hasNativeStrip = doc?.mixer?.values.contains {
            $0.eq != nil || $0.comp != nil || $0.delay_send != nil || $0.mute != nil
        } ?? false
        var nativeMaster = masterBus
        nativeMaster?.au_inserts = nil
        let useDSP = hasNativeStrip || nativeMaster?.isEmpty == false || effects?.hasActiveEffects == true
            || delay.frames > 0 || !points.isEmpty
            || doc?.keys.pan != nil || doc?.bass.pan != nil || !audio.isEmpty
        // A fresh offline instance with no tails or automation can skip identity strips.
        // One span per row in summation order keeps rounding identical to processRows.
        dryAudioOnly = !audio.isEmpty && events.isEmpty && !hasNativeStrip && nativeMaster?.isEmpty != false
            && effects?.hasActiveEffects != true && delay.frames == 0 && points.isEmpty
            && (!roomActive || audio.allSatisfy { rows[$0.row].room == 0 })
            && zip(audio, audio.dropFirst()).allSatisfy { $0.row < $1.row }
        // Where the dry voices and the configured returns have decayed.
        let lastAudioEnd = audio.map { $0.frame + $0.buffer.frames }.max() ?? 0
        let lastDryEnd = max(lastAudioEnd, events.map { $0.frame + voices[Int($0.voice)].frames }.max() ?? 0)
        var lastRoomEnd = 0
        if roomActive {
            lastRoomEnd = events.compactMap { e -> Int? in
                let r = Int(e.row)
                guard rows.indices.contains(r), rows[r].room > 0 || !rows[r].automation.room.isEmpty else { return nil }
                return e.frame + voices[Int(e.voice)].frames + BeatRoomIR.frames
            }.max() ?? 0
            for clip in audio where rows[clip.row].room > 0 || !rows[clip.row].automation.room.isEmpty {
                lastRoomEnd = max(lastRoomEnd, clip.frame + clip.buffer.frames + BeatRoomIR.frames)
            }
        }
        var lastDelayEnd = 0
        let delayTail = delay.tailFrames
        if delayTail > 0 {
            lastDelayEnd = events.compactMap { e -> Int? in
                let r = Int(e.row)
                guard rows.indices.contains(r), rows[r].delay > 0 || !rows[r].automation.delay.isEmpty else { return nil }
                return e.frame + voices[Int(e.voice)].frames + delayTail
            }.max() ?? 0
            for clip in audio where rows[clip.row].delay > 0 || !rows[clip.row].automation.delay.isEmpty {
                lastDelayEnd = max(lastDelayEnd, clip.frame + clip.buffer.frames + delayTail)
            }
        }
        let roomEnd = min(lengthFrames + Int(BeatVoices.sampleRate * 1.6), lastRoomEnd)
        let delayEnd = min(lengthFrames + Int(BeatVoices.sampleRate * 6), lastDelayEnd)
        let baseEnd = max(lastDryEnd, roomEnd, delayEnd)
        totalFrames = max(lengthFrames, baseEnd + (baseEnd > 0 ? effects?.tailFrames ?? 0 : 0))
        self.stepFrames = stepFrames
        self.sectionStarts = sectionStarts
        self.rowCount = count
        self.rowIDs = rowIDs
        self.warnings = warnings
        self.unavailableAUInstruments = unavailableAUInstruments
        self.unavailableAudioClips = unavailableAudioClips
        self.roomAmount = roomAmount
        self.rowRoomSend = rowRoomSend
        audioVoices = audio.map(\.buffer)
        self.clipPeaks = clipPeaks
        renderAudio = BeatRenderBuffer(audio.map {
            BeatAudioSpan(start: $0.frame, row: $0.row,
                          voice: BeatVoiceSpan(data: UnsafePointer($0.buffer.data), frames: $0.buffer.frames,
                                               channels: $0.buffer.channels))
        })
        renderEvents = BeatRenderBuffer(events)
        renderVoices = BeatRenderBuffer(voices.map {
            BeatVoiceSpan(data: UnsafePointer($0.data), frames: $0.frames, channels: $0.channels)
        })
        renderRows = BeatRenderBuffer(rows)
        renderPoints = BeatRenderBuffer(points)
        self.effects = effects
        var plan = BeatRenderPlan(id: id, events: renderEvents.view, voices: renderVoices.view, audio: renderAudio.view,
                                    rows: renderRows.view, points: renderPoints.view.baseAddress,
                                    master: master, delay: delay,
                                    ceiling: masterBus?.limiter_ceiling_db.map { beatLinearGain(Float($0)) } ?? Limiter.ceiling,
                                    limiterDrive: beatLinearGain(Float(masterBus?.limiter_drive_db ?? 0)),
                                    stepFrames: stepFrames, lengthFrames: lengthFrames, totalFrames: totalFrames,
                                    useDSP: useDSP, roomActive: roomActive)
        effects?.install(in: &plan)
        renderPlan = plan
    }

    /// The first event at or after `frame`.
    func firstEvent(atOrAfter frame: Int) -> Int {
        renderPlan.firstEvent(atOrAfter: frame)
    }

    func validateAudioForExport(effects: BeatAUEffectGraph? = nil) throws {
        if !unavailableAudioClips.isEmpty { throw BeatAudioExportError(clips: unavailableAudioClips) }
        let plugins = Set((effects ?? self.effects)?.loadFailures ?? []).union(unavailableAUInstruments)
        if !plugins.isEmpty { throw BeatAUExportError(plugins: Set(plugins.map(BeatAUHost.pluginName)).sorted()) }
        // A stereo 24-bit WAV must fit the same file limit as a Song counterpart's reader.
        // The stem pass holds the gain curve, one mix buffer and temporarily two WAV encodings.
        guard totalFrames <= (BeatAudioFiles.maxBytes - 44) / 6,
              UInt64(totalFrames) <= ProcessInfo.processInfo.physicalMemory / (4 * (8 + 8 + 6 + 6)) else {
            throw BeatAudioError.tooLarge
        }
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

    typealias Instruments = (keys: BeatSoundBank.Selection, bass: BeatSoundBank.Selection)

    private let soundBank: BeatSoundBank
    private let projectRoot: URL?
    private let sampleLoader: BeatSampleLoader
    private var drums: [String: VoiceBuffer] = [:]
    private var notes: [String: BeatSoundBank.Note] = [:]
    private struct AUClipKey: Hashable {
        let descriptor: AUPluginDescriptor
        let tempo: Double
        let octave: Int
        let startFrame: Int
        let events: [BeatAUClipEvent]
    }
    private var auClips: [AUClipKey: VoiceBuffer] = [:]
    private var effectChains: [String: BeatAUEffectChain] = [:]
    private var nextID = 1

    init(soundBank: BeatSoundBank = .shared, projectRoot: URL? = nil, sampleLoader: BeatSampleLoader = .shared) {
        self.soundBank = soundBank
        self.projectRoot = projectRoot
        self.sampleLoader = sampleLoader
    }

    /// Frames from the start to step `step` (0-based) of bar `bar`, before swing and humanize.
    static func stepFrames(tempo: Double) -> Double { sampleRate * 60 / tempo / 4 }

    func build(_ document: BeatDocument, instruments: Instruments? = nil, offline: Bool = false) -> BeatSnapshot {
        buildCancellable(document, instruments: instruments, offline: offline, isCancelled: nil)!
    }

    func buildCancellable(_ document: BeatDocument, instruments: Instruments? = nil, offline: Bool = false,
                          isCancelled: (() -> Bool)? = nil) -> BeatSnapshot? {
        if isCancelled?() == true { return nil }
        var doc = document
        doc.sanitizeAudio()
        doc.sanitizeMixer()
        let sf = Self.stepFrames(tempo: doc.tempo)
        let swingFrames = (doc.swing - 0.5) * 2 * sf
        let (keys, bass) = instruments ?? (soundBank.resolve(doc.keys.sound), soundBank.resolve(doc.bass.sound))
        var keysRenderer: BeatSoundBank.Renderer?
        var bassRenderer: BeatSoundBank.Renderer?
        var instRenderers: [String: (sel: BeatSoundBank.Selection, render: BeatSoundBank.Renderer)] = [:]
        for inst in doc.effectiveInstruments {
            if isCancelled?() == true { return nil }
            if instRenderers[inst.sound] == nil {
                let sel = soundBank.resolve(inst.sound)
                instRenderers[inst.sound] = (sel, soundBank.makeRenderer(sel, for: .instrument))
            }
        }
        var warnings = Set<String>()
        var bakedClips: [(String, Int, Int, VoiceBuffer)] = []
        var nextAUClips: [AUClipKey: VoiceBuffer] = [:]
        var auRenderers: [AUPluginDescriptor: BeatAURenderUnit] = [:]
        var failedAU = Set<AUPluginDescriptor>()
        var unavailableAUInstruments = Set<AUPluginDescriptor>()
        func auRenderer(_ descriptor: AUPluginDescriptor) throws -> BeatAURenderUnit {
            guard !failedAU.contains(descriptor) else { throw BeatAUError.unavailable }
            if let renderer = auRenderers[descriptor] { return renderer }
            let instance = try BeatAUHost.instantiateForRender(descriptor)
            let renderer = try BeatAURenderUnit(instance, instrument: true, offline: true, stepFrames: sf)
            auRenderers[descriptor] = renderer
            return renderer
        }
        func warnAUInstrument(_ descriptor: AUPluginDescriptor, error: Error) {
            if !(error is BeatAudioError) { failedAU.insert(descriptor) }
            unavailableAUInstruments.insert(descriptor)
            warnings.insert(BeatAUHost.warning(descriptor, instrument: true))
        }
        var auBytes = BeatAudioClipLoader.maxResidentBytes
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
        func note(_ key: String, _ make: () -> BeatSoundBank.Note) -> VoiceBuffer {
            usedNotes.insert(key)
            if let note = notes[key] { return note.voice }
            let note = make()
            notes[key] = note
            if let warning = note.warning { warnings.insert(warning) }
            return note.voice
        }
        func drumVoice(_ track: BeatTrack, variant: Int, vel: Double) -> VoiceBuffer {
            let pitchCents = Int(((track.pitch_semi ?? 0) * 100).rounded())
            if let samplePath = track.sample {
                let (buf, warn) = sampleLoader.load(relativePath: samplePath, in: projectRoot, pitchSemi: track.pitch_semi ?? 0)
                if let warn { warnings.insert(warn) }
                if let buf { return buf }
            }
            let baseKey = "\(track.sound):\(variant):\(Int((vel * 4).rounded()))"
            let base: VoiceBuffer
            if let cached = drums[baseKey] {
                base = cached
            } else {
                let created = BeatVoices.drum(track.sound, variant: variant, vel: vel)
                drums[baseKey] = created
                base = created
            }
            guard pitchCents != 0 else { return base }
            let pitchKey = "\(baseKey):p\(pitchCents)"
            if let pitched = drums[pitchKey] { return pitched }
            let shifted = BeatSampleLoader.pitchShift(base, semitones: Double(pitchCents) / 100.0)
            drums[pitchKey] = shifted
            return shifted
        }
        let n = doc.tracks.count
        let keysRow = Int16(n), bassRow = Int16(n + 1)
        let extraInsts = doc.effectiveInstruments
        var instRowMap: [String: (row: Int16, track: InstrumentTrack)] = [:]
        for (idx, inst) in extraInsts.enumerated() {
            instRowMap[inst.id] = (Int16(n + 2 + idx), inst)
        }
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
        func atFrac(_ bar: Int, _ stepFrac: Double, _ salt: Int, minFrame: Int) -> Int {
            var f = (Double(bar * 16) + stepFrac) * sf
            let roundedStep = stepFrac.rounded()
            if abs(stepFrac - roundedStep) < 0.02, Int(roundedStep) % 2 == 1 {
                f += swingFrames
            }
            if doc.humanize {
                var r = SplitMix.hash(doc.seed, bar, Int(roundedStep), salt)
                f += max(-2, min(2, r.gauss())) * Self.timingSpread * Self.sampleRate
            }
            return max(minFrame, Int(f.rounded()))
        }
        func noteFrame(_ bar: Int, _ step: Double, _ salt: Int, minFrame: Int) -> Int {
            // Fractional MIDI positions already contain the performance timing, even near an odd step.
            guard step == step.rounded() else { return max(minFrame, Int(((Double(bar * 16) + step) * sf).rounded())) }
            return atFrac(bar, step, salt, minFrame: minFrame)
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

        var keysClipBars = Set<Int>()
        var bassClipBars = Set<Int>()
        for clip in doc.effectiveClips where clip.muted != true {
            if clip.track_id == "keys" {
                for b in clip.start_bar..<(clip.start_bar + clip.bars) { keysClipBars.insert(b) }
            } else if clip.track_id == "bass" {
                for b in clip.start_bar..<(clip.start_bar + clip.bars) { bassClipBars.insert(b) }
            }
        }

        var events: [BeatEvent] = []
        var starts: [Int] = []
        var barSectionStart: [Int] = []
        var barMuted: [Set<String>] = []
        /// The bass is nudged as the kick is, so on a shared step the two land together.
        let kickTrackID = doc.tracks.first { $0.sound == "kick" || $0.sound == "808-kick" }?.id
        let kickSalt = kickTrackID.map { Self.salt($0) } ?? 998
        var bar = 0
        var held: Chord?
        for section in doc.sections {
            if isCancelled?() == true { return nil }
            sectionStart = Int((Double(bar * 16) * sf).rounded())
            starts.append(sectionStart)
            let muted = Set(section.mute)
            let fills = section.effectiveFills
            for j in 0..<section.bars {
                if isCancelled?() == true { return nil }
                barSectionStart.append(sectionStart)
                barMuted.append(muted)
                let pBar = j % max(1, section.pattern.bars)
                let replaceFill = fills.last { $0.replace && j >= $0.start_bar && j < $0.start_bar + $0.bars }
                let layerFills = fills.filter { !$0.replace && j >= $0.start_bar && j < $0.start_bar + $0.bars }

                func emitDrumHits(from hitMap: [String: [StepHit]], localBar: Int, subBase: Int) -> Bool {
                    for (ti, track) in doc.tracks.enumerated() where !muted.contains(track.id) {
                        if isCancelled?() == true { return false }
                        guard let row = hitMap[track.id] else { continue }
                        let (pl, pr) = pan(track.pan)
                        let sourceGain = BeatVoices.drumGain(track.sound)
                        let g = sourceGain * db(track.gain_db)
                        let salt = Self.salt(track.id)
                        let pocket = (doc.humanize && doc.tempo <= 105 && (track.sound == "snare" || track.sound == "clap"))
                            ? Int((0.004 * Self.sampleRate).rounded()) : 0
                        for h in row where h.step / 16 == localBar {
                            if isCancelled?() == true { return false }
                            let s = h.step % 16
                            if let p = h.prob, p < 0.999 {
                                var prng = SplitMix.hash(doc.seed &+ 91, bar, s, salt &+ subBase)
                                if prng.unit() > p { continue }
                            }
                            let rr: Int
                            if doc.humanize {
                                var rrRng = SplitMix.hash(doc.seed &+ 31, bar, s, salt)
                                rr = Int(rrRng.next() % 6)
                            } else {
                                rr = 0
                            }
                            let velBin = doc.humanize ? min(3, max(0, Int((h.vel * 4.0).rounded(.down)))) : 3
                            let velTimbre = velBin == 3 ? 1.0 : Double(velBin + 1) / 4.0
                            let v = drumVoice(track, variant: rr, vel: velTimbre)
                            let vi = use(v)
                            let baseOff = h.offset ?? 0
                            let nSub = max(1, h.ratchet ?? 1)
                            for k in 0..<nSub {
                                let stepFrac = Double(s) + baseOff + Double(k) / Double(nSub)
                                let ratchetScale = nSub == 1 ? 1.0 : (0.72 + 0.28 * Double(k) / Double(max(1, nSub - 1)))
                                var gain = g * Float(h.vel * ratchetScale)
                                var dry = sourceGain * Float(h.vel * ratchetScale)
                                if track.sound == "hat" || track.sound == "shaker" {
                                    let variation = jitter(bar, s, salt, 0.85)
                                    gain *= variation
                                    dry *= variation
                                }
                                let frame = (baseOff == 0 && nSub == 1)
                                    ? at(bar, s, salt) + pocket
                                    : atFrac(bar, stepFrac, salt, minFrame: sectionStart) + pocket
                                events.append(BeatEvent(
                                    frame: frame, voice: vi, gainL: gain * pl, gainR: gain * pr,
                                    row: Int16(ti), step: Int32(bar * 16 + s),
                                    subIndex: UInt8(min(255, subBase + k)), dryGain: dry
                                ))
                            }
                        }
                    }
                    return true
                }

                if let rf = replaceFill {
                    guard emitDrumHits(from: rf.hits, localBar: j - rf.start_bar, subBase: 0) else { return nil }
                } else {
                    guard emitDrumHits(from: section.pattern.hits, localBar: pBar, subBase: 0) else { return nil }
                }
                for (li, lf) in layerFills.enumerated() {
                    guard emitDrumHits(from: lf.hits, localBar: j - lf.start_bar, subBase: min(240, 32 + li * 16)) else { return nil }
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
                    if !muted.contains("keys"), !keysClipBars.contains(bar) {
                        let gain = BeatVoices.keysGain * db(doc.keys.gain_db)
                        for strike in Self.keysRhythm(doc.keys.rhythm) {
                            if isCancelled?() == true { return nil }
                            let heldFrames = max(1, Int((Double(strike.len) * sf - 0.02 * Self.sampleRate).rounded()))
                            let velQ = (strike.vel * 16).rounded() / 16
                            for (k, m) in c.voicing.enumerated() {
                                if isCancelled?() == true { return nil }
                                let v = note("keys:\(doc.keys.sound):\(keys.fingerprint):\(m):\(heldFrames):\(velQ)") {
                                    let render = keysRenderer ?? soundBank.makeRenderer(keys, for: .keys)
                                    keysRenderer = render
                                    return render(m, heldFrames, velQ)
                                }
                                let jit = jitter(bar, strike.step, 1000 + m, 0.92)
                                let f = at(bar, strike.step, 999) + Int((0.009 * Self.sampleRate).rounded()) * k
                                events.append(BeatEvent(frame: f, voice: use(v), gainL: gain * jit, gainR: gain * jit, row: keysRow,
                                                        step: Int32(bar * 16 + strike.step), subIndex: UInt8(k),
                                                        dryGain: BeatVoices.keysGain * jit))
                            }
                        }
                    }
                    if !muted.contains("bass"), !bassClipBars.contains(bar) {
                        let gain = BeatVoices.bassGain * db(doc.bass.gain_db)
                        let kickSteps = (kickTrackID.flatMap { section.pattern.hits[$0] } ?? []).filter { $0.step / 16 == pBar }.map { $0.step % 16 }
                        for nt in Self.bassRhythm(doc.bass.rhythm, kicks: kickSteps) {
                            if isCancelled?() == true { return nil }
                            let heldFrames = max(1, Int((Double(nt.len) * sf - 0.01 * Self.sampleRate).rounded()))
                            let m = c.bassNote
                            let velQ = (nt.vel * 16).rounded() / 16
                            let v = note("bass:\(doc.bass.sound):\(bass.fingerprint):\(m):\(heldFrames):\(velQ)") {
                                let render = bassRenderer ?? soundBank.makeRenderer(bass, for: .bass)
                                bassRenderer = render
                                return render(m, heldFrames, velQ)
                            }
                            let g = gain * Float(nt.vel)
                            events.append(BeatEvent(frame: at(bar, nt.step, kickSalt), voice: use(v), gainL: g, gainR: g, row: bassRow,
                                                    step: Int32(bar * 16 + nt.step), dryGain: BeatVoices.bassGain * Float(nt.vel)))
                        }
                    }
                }
                bar += 1
            }
        }

        let totalSongBars = bar
        if !doc.effectiveClips.isEmpty && totalSongBars > 0 {
            var stepNoteSubIndex: [Int64: Int] = [:]
            for clip in doc.effectiveClips where clip.muted != true && clip.start_bar >= 0 && clip.start_bar < totalSongBars {
                if isCancelled?() == true { return nil }
                let targetRow: Int16
                let soundID: String
                let partKind: BeatSoundBank.Part
                let gainDB: Double
                let panVal: Double
                let octaveShift: Int
                let sel: BeatSoundBank.Selection
                if clip.track_id == "keys" {
                    targetRow = keysRow
                    soundID = doc.keys.sound
                    partKind = .keys
                    gainDB = doc.keys.gain_db
                    panVal = 0
                    octaveShift = 0
                    sel = keys
                } else if clip.track_id == "bass" {
                    targetRow = bassRow
                    soundID = doc.bass.sound
                    partKind = .bass
                    gainDB = doc.bass.gain_db
                    panVal = 0
                    octaveShift = 0
                    sel = bass
                } else if let entry = instRowMap[clip.track_id] {
                    if entry.track.muted == true { continue }
                    targetRow = entry.row
                    soundID = entry.track.sound
                    partKind = .instrument
                    gainDB = entry.track.gain_db
                    panVal = entry.track.pan
                    octaveShift = (entry.track.octave ?? 0) * 12
                    sel = instRenderers[soundID]?.sel ?? soundBank.resolve(soundID)
                } else {
                    continue
                }
                let (pl, pr) = pan(panVal)
                let sourceGain = clip.track_id == "bass" ? BeatVoices.bassGain : BeatVoices.keysGain
                let baseGain = sourceGain * db(gainDB)
                let salt = Self.salt(clip.track_id)
                let loopBars = clip.effectiveLoopBars
                let loopSteps = Double(loopBars * 16)
                let clipEndStep = Double(min(totalSongBars, clip.start_bar + clip.bars) * 16)
                let reps = max(1, (clip.bars + loopBars - 1) / loopBars)

                if let descriptor = instRowMap[clip.track_id]?.track.au_instrument, descriptor.bypass != true {
                    var midi: [BeatAUClipEvent] = []
                    let clipEndFrame = Int((clipEndStep * sf).rounded())
                    for rep in 0..<reps {
                        if isCancelled?() == true { return nil }
                        for nt in clip.notes where nt.step < loopSteps && nt.step.isFinite
                            && nt.len.isFinite && nt.len > 0 && nt.vel.isFinite {
                            let step = Double((clip.start_bar + rep * loopBars) * 16) + nt.step
                            guard step >= 0, step < clipEndStep else { continue }
                            let bar = Int(step / 16)
                            let localStep = step - Double(bar * 16)
                            let start = noteFrame(bar, localStep, salt, minFrame: barSectionStart[bar])
                            let duration = max(1, Int((min(nt.len, clipEndStep - step) * sf).rounded()))
                            let note = UInt8(max(0, min(127, min(127, max(0, nt.pitch)) + octaveShift)))
                            let velocity = max(1, min(127, (nt.vel * 127).rounded()))
                            midi.append(BeatAUClipEvent(frame: start, status: 0x90, note: note, velocity: UInt8(velocity)))
                            let release = max(start + 1, min(clipEndFrame, start + duration))
                            midi.append(BeatAUClipEvent(frame: release, status: 0x80, note: note, velocity: 0))
                        }
                    }
                    if midi.isEmpty { continue }
                    midi.sort { ($0.frame, $0.status, $0.note) < ($1.frame, $1.status, $1.note) }
                    let first = midi[0].frame
                    let key = AUClipKey(descriptor: descriptor, tempo: doc.tempo, octave: octaveShift, startFrame: first, events: midi.map {
                        BeatAUClipEvent(frame: $0.frame - first, status: $0.status, note: $0.note, velocity: $0.velocity)
                    })
                    do {
                        let buffer: VoiceBuffer
                        if let cached = nextAUClips[key] ?? auClips[key] {
                            buffer = cached
                        } else {
                            if isCancelled?() == true { return nil }
                            let renderer = try auRenderer(descriptor)
                            buffer = try BeatAUHost.renderClip(key.events, startFrame: first, stepFrames: sf,
                                                              maxFrames: auBytes / (2 * MemoryLayout<Float>.stride),
                                                              to: renderer, gain: sourceGain)
                        }
                        if nextAUClips[key] == nil {
                            let bytes = buffer.frames * 2 * MemoryLayout<Float>.stride
                            guard bytes <= auBytes else { throw BeatAudioError.tooLarge }
                            auBytes -= bytes
                            nextAUClips[key] = buffer
                        }
                        bakedClips.append((clip.id, first, Int(targetRow), buffer))
                        continue
                    } catch {
                        warnAUInstrument(descriptor, error: error)
                    }
                }

                for rep in 0..<reps {
                    if isCancelled?() == true { return nil }
                    let repOffsetBars = clip.start_bar + rep * loopBars
                    for nt in clip.notes where nt.step < loopSteps {
                        if isCancelled?() == true { return nil }
                        let globalStep = Double(repOffsetBars * 16) + nt.step
                        guard globalStep >= 0, globalStep < clipEndStep else { continue }
                        let noteBar = min(totalSongBars - 1, max(0, Int((globalStep / 16.0).rounded(.down))))
                        if (clip.track_id == "keys" || clip.track_id == "bass"),
                           barMuted[noteBar].contains(clip.track_id) {
                            continue
                        }
                        let localStep = globalStep - Double(noteBar * 16)
                        let maxDurSteps = clipEndStep - globalStep
                        let effLen = max(0.25, min(nt.len, maxDurSteps))
                        let rawHeld = max(1, Int((effLen * sf - 0.015 * Self.sampleRate).rounded()))
                        // Quantize held frames to 5ms buckets so identical notes in Piano Roll share VoiceBuffers
                        let bucket = max(48, Int((0.005 * Self.sampleRate).rounded()))
                        let heldFrames = max(bucket, ((rawHeld + bucket / 2) / bucket) * bucket)
                        let midi = min(108, max(21, nt.pitch + octaveShift))
                        let velQ = (nt.vel * 16).rounded() / 16
                        let cacheKey = "\(partKind):\(soundID):\(sel.fingerprint):\(midi):\(heldFrames):\(velQ)"
                        if isCancelled?() == true { return nil }
                        let v = note(cacheKey) {
                            switch partKind {
                            case .keys:
                                let render = keysRenderer ?? soundBank.makeRenderer(keys, for: .keys)
                                keysRenderer = render
                                return render(midi, heldFrames, velQ)
                            case .bass:
                                let render = bassRenderer ?? soundBank.makeRenderer(bass, for: .bass)
                                bassRenderer = render
                                return render(midi, heldFrames, velQ)
                            case .instrument:
                                let render = instRenderers[soundID]?.render ?? soundBank.makeRenderer(sel, for: .instrument)
                                return render(midi, heldFrames, velQ)
                            }
                        }
                        let minF = barSectionStart[noteBar]
                        let frame = noteFrame(noteBar, localStep, salt, minFrame: minF)
                        let jit: Float = localStep == localStep.rounded() ? jitter(noteBar, Int(localStep), salt &+ midi, 0.93) : 1
                        let g = baseGain * Float(nt.vel) * jit
                        let stepInt = Int32(globalStep.rounded(.down))
                        let bucketKey = (Int64(targetRow) << 32) | Int64(stepInt)
                        let subIdx = stepNoteSubIndex[bucketKey, default: 0]
                        stepNoteSubIndex[bucketKey] = subIdx + 1
                        events.append(BeatEvent(
                            frame: frame, voice: use(v), gainL: g * pl, gainR: g * pr,
                            row: targetRow, step: stepInt, subIndex: UInt8(min(255, subIdx)),
                            dryGain: sourceGain * Float(nt.vel) * jit
                        ))
                    }
                }
            }
        }

        let sectionEnd = Int((Double(bar * 16) * sf).rounded())
        starts.append(sectionEnd)
        let length = max(sectionEnd, Int((doc.arrangementEndBar * 16 * sf).rounded()))
        events.sort { $0.frame < $1.frame }
        if isCancelled?() == true { return nil }
        // Earlier snapshots keep their own buffers. Retry failed instruments on the next build.
        let clips = doc.effectiveAudioClips
        if isCancelled?() == true { return nil }
        let drumRoom = doc.tracks.map { Float(min(1, max(0, $0.room_send ?? $0.defaultRoomSend))) }
        let instRoom: [Float] = extraInsts.map { Float(min(1, max(0, $0.room_send))) }
        let audioRoom = doc.effectiveAudioTracks.map { Float($0.room_send ?? 0) }
        let rowRoomSend = drumRoom + [Float(doc.keys.room_send ?? 0.35), Float(doc.bass.room_send ?? 0)] + instRoom + audioRoom
        let rowIDs = doc.mixerRowIDs
        let audioRows = Dictionary(rowIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var audio = bakedClips
        var clipPeaks: [String: Peaks] = [:]
        var unavailableAudioClips: [String] = []
        var remainingBytes = BeatAudioClipLoader.maxResidentBytes
        var mappedBytes = BeatAudioClipLoader.maxMappedBytes
        func audible(_ clip: AudioClip) -> Bool {
            clip.muted != true && doc.audioTrack(clip.track_id)?.muted != true && doc.mixer?[clip.track_id]?.mute != true
        }
        if isCancelled?() == true { return nil }
        if let projectRoot { BeatAudioClipLoader.shared.prune(in: projectRoot, keeping: Set(clips.map(\.id))) }
        // Fit audible tracks before clips used only for a waveform or a muted sidechain.
        for clip in clips.filter(audible) + clips.filter({ !audible($0) }) {
            if isCancelled?() == true { return nil }
            do {
                guard let root = projectRoot, let row = audioRows[clip.track_id], row < BeatMixer.maxRows else {
                    throw BeatAudioError.unreadable
                }
                guard let asset = try BeatAudioClipLoader.shared.flattened(clip, secondsPerBar: 240 / doc.tempo,
                                                                          in: root, byteLimit: remainingBytes,
                                                                          mappedLimit: mappedBytes) else { continue }
                clipPeaks[clip.id] = asset.peaks
                if clip.muted == true { continue }
                remainingBytes -= asset.residentBytes
                mappedBytes -= asset.mappedBytes
                audio.append((clip.id, Int((clip.start_bar * 16 * sf).rounded()), row, asset.voice))
            } catch {
                let name = clip.name ?? clip.id
                if audible(clip) { unavailableAudioClips.append(name) }
                warnings.insert(String(localized: "오디오 클립을 재생할 수 없어요. \(name)"))
            }
        }
        // Keep previous variants within the same budget so switching A/B can reuse their baked audio.
        for (key, voice) in auClips where nextAUClips[key] == nil {
            let bytes = voice.frames * 2 * MemoryLayout<Float>.stride
            if bytes <= auBytes {
                nextAUClips[key] = voice
                auBytes -= bytes
            }
        }
        if isCancelled?() == true { return nil }
        if offline {
            // An insert or instrument may be configured on a muted or empty row. Validate it on export as well.
            for descriptor in doc.effectiveInstruments.compactMap(\.au_instrument) where descriptor.bypass != true
                && !unavailableAUInstruments.contains(descriptor) {
                if isCancelled?() == true { return nil }
                do { _ = try auRenderer(descriptor) }
                catch { warnAUInstrument(descriptor, error: error) }
            }
        }
        if isCancelled?() == true { return nil }
        var nextEffects: [String: BeatAUEffectChain] = [:]
        func chain(_ row: String, _ descriptors: [AUPluginDescriptor]?) -> BeatAUEffectGraph.Channel? {
            guard let descriptors, !descriptors.isEmpty else { return nil }
            let previous = offline ? nil : effectChains[row]
            let result: BeatAUEffectChain
            if let previous, previous.identity == descriptors.map(\.renderIdentity) { result = previous }
            else { result = BeatAUEffectChain(descriptors, offline: offline, stepFrames: sf, reusing: previous) }
            for failure in result.failures { warnings.insert(BeatAUHost.warning(failure, instrument: false)) }
            if result.failures.isEmpty { nextEffects[row] = result }
            return BeatAUEffectGraph.Channel(chain: result, descriptors: descriptors)
        }
        let rowEffects = rowIDs.prefix(BeatMixer.maxRows).map { chain($0, doc.mixer?[$0]?.au_inserts) }
        let effects = BeatAUEffectGraph(rows: rowEffects, master: chain("master", doc.master?.au_inserts),
                                       offline: offline, stepFrames: sf)
        if isCancelled?() == true { return nil }
        // Commit long-lived scheduler state only after cancellation can no longer abort this build.
        notes = notes.filter { usedNotes.contains($0.key) && $0.value.warning == nil }
        auClips = nextAUClips
        if !offline { effectChains = nextEffects }
        let snap = BeatSnapshot(id: nextID, events: events, voices: voices, lengthFrames: length, stepFrames: sf,
                                sectionStarts: starts, rowCount: rowIDs.count, rowIDs: rowIDs,
                                warnings: warnings.sorted(), roomAmount: Float(doc.effectiveRoom),
                                rowRoomSend: rowRoomSend, mixDocument: doc, audio: audio, clipPeaks: clipPeaks,
                                unavailableAudioClips: unavailableAudioClips, unavailableAUInstruments: unavailableAUInstruments,
                                effects: effects)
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
