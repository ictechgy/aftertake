import AppKit
import CoreMIDI
import Foundation

enum BeatMIDIQuantize: Int, CaseIterable, Hashable {
    case off = 0, sixteenth = 1, eighth = 2

    var label: String {
        switch self {
        case .off: String(localized: "끄기")
        case .sixteenth: "1/16"
        case .eighth: "1/8"
        }
    }

    func snap(_ step: Double) -> Double {
        self == .off ? (step * 1_000).rounded() / 1_000 : (step / Double(rawValue)).rounded() * Double(rawValue)
    }
}

enum BeatMIDIRecordMode: String, Codable, CaseIterable, Hashable {
    case overdub, replace

    var label: String {
        switch self {
        case .overdub: String(localized: "오버더빙")
        case .replace: String(localized: "교체")
        }
    }
}

struct PendingMIDIRecording: Codable, Equatable {
    var clip: MidiClip
    var mode: BeatMIDIRecordMode
}

struct BeatRecoveryEnvelope: Codable {
    var pending_midi_recordings: [PendingMIDIRecording]?
}

struct BeatRecoveryDocument: Encodable {
    let beat: BeatDocument
    let pending_midi_recordings: [PendingMIDIRecording]

    private enum CodingKeys: String, CodingKey { case pending_midi_recordings }

    func encode(to encoder: Encoder) throws {
        try beat.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pending_midi_recordings, forKey: .pending_midi_recordings)
    }
}

enum BeatRecoveryError: Error {
    case invalidPendingRecording
}

enum MIDIRecordingCommitFailure: Error, Equatable {
    case missingTrack
    case clipLimit
    case invalidDocument
}

struct BeatMIDIRoute: Equatable {
    let target: String
    let parameter: AutomationParameter
}

struct BeatMIDIPortChannel: Hashable {
    let source: MIDIEndpointRef
    let channel: UInt8
}

struct BeatMIDINoteKey: Hashable {
    let port: BeatMIDIPortChannel
    let note: UInt8
}

struct BeatMIDITake {
    struct Held {
        let start: Double
        let velocity: UInt8
        var keyDown = true
    }

    let row: String
    let startBar: Int
    let limitBars: Int
    let looping: Bool
    let stepFrames: Double
    let quantize: BeatMIDIQuantize
    let mode: BeatMIDIRecordMode
    private(set) var notes: [MidiNote] = []
    var pedals: Set<BeatMIDIPortChannel> = []
    private var held: [BeatMIDINoteKey: Held] = [:]
    private var lastStep = 0.0

    init(row: String, startBar: Int, limitBars: Int, looping: Bool, stepFrames: Double,
         quantize: BeatMIDIQuantize, mode: BeatMIDIRecordMode) {
        self.row = row
        self.startBar = startBar
        self.limitBars = limitBars
        self.looping = looping
        self.stepFrames = stepFrames
        self.quantize = quantize
        self.mode = mode
    }

    private var limit: Double { Double(limitBars * 16) }

    mutating func receive(_ event: BeatMIDIEvent, port: BeatMIDIPortChannel, step: Double) {
        guard step.isFinite, step >= 0 else { return }
        lastStep = max(lastStep, step)
        switch event.message {
        case let .noteOn(note, velocity):
            guard (21...108).contains(note), looping || step < limit else { return }
            let key = BeatMIDINoteKey(port: port, note: note)
            finish(key, step: step)
            held[key] = Held(start: step, velocity: velocity)
        case .noteOff(let note):
            let key = BeatMIDINoteKey(port: port, note: note)
            if pedals.contains(port) { held[key]?.keyDown = false }
            else { finish(key, step: step) }
        case let .control(cc, value) where cc == 64:
            if value >= 64 { pedals.insert(port) }
            else {
                pedals.remove(port)
                for key in held.keys.filter({ $0.port == port && held[$0]?.keyDown == false }) {
                    finish(key, step: step)
                }
            }
        case .control(120, _), .control(123, _):
            endNotes(on: port, at: step)
        default: break
        }
    }

    mutating func endNotes(on port: BeatMIDIPortChannel, at step: Double? = nil) {
        for key in held.keys.filter({ $0.port == port }) { finish(key, step: step ?? lastStep) }
    }

    mutating func disconnect(_ sources: Set<MIDIEndpointRef>, step: Double) {
        for key in held.keys.filter({ sources.contains($0.port.source) }) { finish(key, step: step) }
        pedals = pedals.filter { !sources.contains($0.source) }
    }

    mutating func finish(at step: Double, name: String) -> MidiClip? {
        let end = max(step, lastStep)
        for key in Array(held.keys) { finish(key, step: end) }
        guard !notes.isEmpty else { return nil }
        let notesEnd = notes.map { $0.step + $0.len }.max() ?? 0
        let used = min(limit, max(min(end, limit), notesEnd))
        let bars = looping ? limitBars : max(1, Int(ceil(used / 16)))
        return MidiClip(track_id: row, name: name, start_bar: startBar, bars: bars,
                        notes: notes.sorted { ($0.step, $0.pitch) < ($1.step, $1.pitch) })
    }

    private mutating func finish(_ key: BeatMIDINoteKey, step: Double) {
        guard let note = held.removeValue(forKey: key), notes.count < 8_192 else { return }
        let start = quantize.snap(note.start)
        let local = looping ? start.truncatingRemainder(dividingBy: limit) : min(limit - 0.25, start)
        let length = min(64, max(0.25, step - note.start))
        let first = min(length, limit - local)
        let velocity = max(0.05, Double(note.velocity) / 127)
        if first >= 0.25 {
            notes.append(MidiNote(pitch: Int(key.note), step: local, len: first, vel: velocity))
        }
        if looping, length - first >= 0.25 {
            notes.append(MidiNote(pitch: Int(key.note), step: 0, len: min(limit, length - first), vel: velocity))
        }
    }
}

@MainActor
final class BeatMIDILive {
    struct Route: Equatable {
        let row: String
        let index: Int16
        let sound: String
        let octave: Int
        let au: AUPluginDescriptor.RenderIdentity?

        var part: BeatSoundBank.Part { row == "keys" ? .keys : (row == "bass" ? .bass : .instrument) }
        var gain: Float { row == "bass" ? BeatVoices.bassGain : BeatVoices.keysGain }
    }

    struct Held {
        let token: Int
        let velocity: UInt8
        var keyDown = true
    }

    let queue = DispatchQueue(label: "aftertake.beat.midi.audition", qos: .userInteractive)
    let voices = BeatMIDIVoiceCache()
    var route: Route?
    var auSettings: AUPluginDescriptor?
    var held: [BeatMIDINoteKey: Held] = [:]
    var pedals: Set<BeatMIDIPortChannel> = []
    var bends: [BeatMIDIPortChannel: UInt16] = [:]
    var load: Task<Void, Never>?
    var pluginReady = false
    var voiceToken = 0
    var computerKeys: Set<UInt16> = []
    var gesture: Int?
    var idle: DispatchWorkItem?
    var enabled = false
}

/// Accessed only on the live-note build queue. Keep the sampler and a few repeated notes ready between keypresses.
final class BeatMIDIVoiceCache: @unchecked Sendable {
    private var sound: String?
    private var part: BeatSoundBank.Part?
    private var renderer: BeatSoundBank.Renderer?
    private var notes: [Int: BeatSoundBank.Note] = [:]

    func prepare(_ sound: String, part: BeatSoundBank.Part, bank: BeatSoundBank) {
        guard self.sound != sound || self.part != part else { return }
        self.sound = sound
        self.part = part
        notes.removeAll(keepingCapacity: true)
        renderer = bank.makeRenderer(bank.resolve(sound), for: part)
    }

    func render(_ pitch: Int, velocity: UInt8, sound: String, part: BeatSoundBank.Part, bank: BeatSoundBank) -> BeatSoundBank.Note? {
        prepare(sound, part: part, bank: bank)
        let key = pitch * 128 + Int(velocity)
        if let note = notes[key] { return note }
        guard let note = renderer?(pitch, BeatVoices.frames(2), Double(velocity) / 127) else { return nil }
        if notes.count >= 32 { notes.removeAll(keepingCapacity: true) }
        notes[key] = note
        return note
    }
}

extension BeatModel {
    var selectedMIDIRow: String {
        if let midiArmedTrackID, isMIDIRow(midiArmedTrackID) { return midiArmedTrackID }
        if editorTab == .pianoRoll, let track = selectedClip?.track_id { return track }
        if let selectedInstrumentID, isMIDIRow(selectedInstrumentID) { return selectedInstrumentID }
        return "keys"
    }

    func isMIDIRow(_ id: String) -> Bool { id == "keys" || id == "bass" || doc.instrument(id) != nil }

    func startMIDIHardware() {
        guard !midiLive.enabled else { return }
        midiLive.enabled = true
        if !player.headless {
            let ok = midiController.start { [weak self] event, time, input in
                self?.receiveMIDI(event, source: input, timestamp: time)
            } disconnect: { [weak self] sources in
                guard let self else { return }
                self.midiTake?.disconnect(sources, step: self.midiRecordStep() ?? 0)
                self.releaseMIDINotes(from: sources)
            }
            if !ok { showSoundWarnings([String(localized: "MIDI 기기를 열지 못했어요.")]) }
        }
    }

    func stopMIDIHardware() {
        midiLive.enabled = false
        releaseMIDINotes()
        midiLive.load?.cancel()
        midiLive.load = nil
        midiLive.route = nil
        midiLive.auSettings = nil
        midiLive.pluginReady = false
        midiLive.idle?.cancel()
        if let gesture = midiLive.gesture { endGesture(gesture) }
        midiLive.gesture = nil
        player.setLiveInstrument(nil)
        midiController.shutDown()
    }

    func toggleMIDIArm(_ row: String) {
        guard !recordingBusy, !isPreviewingProposal, !unreadable, isMIDIRow(row) else { return }
        midiArmedTrackID = midiArmedTrackID == row ? nil : row
        if midiArmedTrackID != nil { selectedInstrumentID = row }
        refreshMIDITarget()
        giveKeysBack()
    }

    func refreshMIDITarget() {
        guard midiLive.enabled, !isClosed else { return }
        let row = selectedMIDIRow
        let track = activeDoc.instrument(row)
        let descriptor = track?.au_instrument
        let plugin = descriptor.flatMap { $0.bypass == true ? nil : $0 }
        let index = activeDoc.mixerRowIDs.firstIndex(of: row) ?? -1
        let route = BeatMIDILive.Route(row: row, index: Int16(index), sound: soundForTrack(row),
                                      octave: (track?.octave ?? 0) * 12, au: descriptor?.renderIdentity)
        if route == midiLive.route {
            guard midiLive.auSettings != plugin else { return }
            midiLive.auSettings = plugin
            if let plugin, let instance = liveAU(at: .instrument(row), matching: plugin) {
                player.mixer.accessAU { instance.synchronize(plugin) }
            }
            return
        }
        releaseMIDINotes()
        midiLive.load?.cancel()
        midiLive.load = nil
        midiLive.pluginReady = false
        player.setLiveInstrument(nil)
        midiLive.route = route
        midiLive.auSettings = plugin
        guard let plugin else {
            let cache = midiLive.voices, bank = soundBank
            midiLive.queue.async { cache.prepare(route.sound, part: route.part, bank: bank) }
            return
        }
        let queue = midiLive.queue
        let stepFrames = BeatScheduler.stepFrames(tempo: activeDoc.tempo)
        midiLive.load = Task { [weak self] in
            do {
                let instance = try await BeatAUHost.instantiate(plugin)
                let prepared = try await withCheckedThrowingContinuation { continuation in
                    queue.async {
                        continuation.resume(with: Result { try BeatAURenderUnit(instance, instrument: true, stepFrames: stepFrames) })
                    }
                }
                guard let self, !Task.isCancelled, self.midiLive.route == route else { return }
                if let descriptor = self.midiLive.auSettings { instance.synchronize(descriptor) }
                self.midiLive.load = nil
                self.midiLive.pluginReady = true
                self.player.setLiveInstrument(prepared, row: Int(route.index), gain: route.gain)
                for (port, bend) in self.midiLive.bends { self.sendLivePitchBend(bend, channel: port.channel) }
                for port in self.midiLive.pedals { self.player.mixer.liveMIDI(0xB0 | port.channel, 64, 127) }
                for (key, note) in self.midiLive.held {
                    self.sendLiveNote(key, velocity: note.velocity, route: route)
                    if !note.keyDown { self.sendLiveNote(key, velocity: 0, route: route) }
                }
                self.auWindow.liveAUChanged()
            } catch {
                guard let self, !Task.isCancelled, self.midiLive.route == route else { return }
                self.midiLive.load = nil
                self.showSoundWarnings([BeatAUHost.warning(plugin, instrument: true)])
                for (key, note) in self.midiLive.held {
                    self.playMIDIVoice(key, note: note, route: route)
                }
                self.auWindow.liveAUChanged()
            }
        }
    }

    /// Dispatch raw bytes through the hardware parser while providing a deterministic recording position in tests.
    func injectMIDIEvent(_ status: UInt8, _ data1: UInt8, _ data2: UInt8, atStep: Double? = nil, countingIn: Bool = false) {
        guard let event = BeatMIDIEvent.decode(status: status, data1: data1, data2: data2) else { return }
        receiveMIDI(event, source: 0, timestamp: 0, injectedStep: atStep, countingIn: countingIn, audition: false)
    }

    func receiveMIDI(_ event: BeatMIDIEvent, source: MIDIEndpointRef, timestamp: MIDITimeStamp,
                     injectedStep: Double? = nil, countingIn: Bool = false, audition: Bool = true) {
        guard !isClosed else { return }
        let port = BeatMIDIPortChannel(source: source, channel: event.channel)
        if !countingIn, let step = injectedStep ?? midiRecordStep(timestamp: timestamp) {
            midiTake?.receive(event, port: port, step: step)
        } else if case let .control(64, value) = event.message {
            if value >= 64 { midiTake?.pedals.insert(port) }
            else { midiTake?.pedals.remove(port) }
        } else if case .control(let cc, _) = event.message, cc == 120 || cc == 123 {
            midiTake?.endNotes(on: port)
        }
        if case let .control(cc, value) = event.message {
            applyMIDICC(Int(cc), channel: Int(event.channel), value: Int(value))
        }
        if audition {
            refreshMIDITarget()
            auditionMIDI(event.message, port: port)
        }
    }

    private func auditionMIDI(_ message: BeatMIDIEvent.Message, port: BeatMIDIPortChannel) {
        guard let route = midiLive.route else { return }
        switch message {
        case let .noteOn(pitch, velocity):
            let key = BeatMIDINoteKey(port: port, note: pitch)
            endLiveVoice(key, route: route)
            midiLive.voiceToken &+= 1
            let note = BeatMIDILive.Held(token: midiLive.voiceToken, velocity: velocity)
            midiLive.held[key] = note
            if midiLive.pluginReady { sendLiveNote(key, velocity: velocity, route: route) }
            else if midiLive.load == nil { playMIDIVoice(key, note: note, route: route) }
        case .noteOff(let pitch):
            let key = BeatMIDINoteKey(port: port, note: pitch)
            guard midiLive.held[key] != nil else { return }
            if midiLive.pluginReady { sendLiveNote(key, velocity: 0, route: route) }
            if midiLive.pedals.contains(port) { midiLive.held[key]?.keyDown = false }
            else { endLiveVoice(key, route: route, sendOff: false) }
        case let .control(cc, value):
            if midiLive.pluginReady { player.mixer.liveMIDI(0xB0 | port.channel, cc, value) }
            if cc == 64 {
                if value >= 64 { midiLive.pedals.insert(port) }
                else {
                    midiLive.pedals.remove(port)
                    for key in midiLive.held.keys.filter({ $0.port == port && midiLive.held[$0]?.keyDown == false }) {
                        endLiveVoice(key, route: route, sendOff: false)
                    }
                }
            } else if cc == 120 || cc == 123 {
                for key in midiLive.held.keys.filter({ $0.port == port }) { endLiveVoice(key, route: route, sendOff: false) }
            }
        case .pitchBend(let value):
            midiLive.bends[port] = value
            if midiLive.pluginReady { sendLivePitchBend(value, channel: port.channel) }
        }
    }

    private func sendLiveNote(_ key: BeatMIDINoteKey, velocity: UInt8, route: BeatMIDILive.Route) {
        let pitch = UInt8(clamping: min(127, Int(key.note) + route.octave))
        player.mixer.liveMIDI((velocity > 0 ? 0x90 : 0x80) | key.port.channel, pitch, velocity)
    }

    private func sendLivePitchBend(_ bend: UInt16, channel: UInt8) {
        player.mixer.liveMIDI(0xE0 | channel, UInt8(bend & 0x7F), UInt8((bend >> 7) & 0x7F))
    }

    private func endLiveVoice(_ key: BeatMIDINoteKey, route: BeatMIDILive.Route, sendOff: Bool = true) {
        guard let note = midiLive.held.removeValue(forKey: key) else { return }
        if midiLive.pluginReady {
            if sendOff { sendLiveNote(key, velocity: 0, route: route) }
        } else {
            player.mixer.releaseLiveNote(note.token)
        }
    }

    private func playMIDIVoice(_ key: BeatMIDINoteKey, note: BeatMIDILive.Held, route: BeatMIDILive.Route) {
        let bank = soundBank
        let cache = midiLive.voices
        let pitch = min(127, max(0, Int(key.note) + route.octave))
        midiLive.queue.async { [weak self] in
            guard let voice = cache.render(pitch, velocity: note.velocity, sound: route.sound, part: route.part, bank: bank) else { return }
            DispatchQueue.main.async {
                guard let self, self.midiLive.held[key]?.token == note.token else { return }
                self.player.audition(voice.voice, gain: route.gain, row: route.index, liveID: note.token)
                if let warning = voice.warning { self.showSoundWarnings([warning]) }
            }
        }
    }

    func releaseMIDINotes(from sources: Set<MIDIEndpointRef>? = nil) {
        guard let route = midiLive.route else { return }
        for key in midiLive.held.keys.filter({ sources?.contains($0.port.source) ?? true }) {
            endLiveVoice(key, route: route)
        }
        for port in midiLive.pedals.filter({ sources?.contains($0.source) ?? true }) {
            midiLive.pedals.remove(port)
            if midiLive.pluginReady { player.mixer.liveMIDI(0xB0 | port.channel, 64, 0) }
        }
        midiLive.bends = midiLive.bends.filter { !(sources?.contains($0.key.source) ?? true) }
        if sources == nil || sources?.contains(Self.computerMIDISource) == true { midiLive.computerKeys.removeAll() }
    }

    private static var computerMIDISource: MIDIEndpointRef { .max }
    private static let computerNotes: [UInt16: UInt8] = [
        6: 60, 1: 61, 7: 62, 2: 63, 8: 64, 9: 65, 5: 66, 11: 67, 4: 68, 45: 69, 38: 70, 46: 71,
        43: 72, 40: 73, 47: 74,
    ]

    func typeMIDINote(_ event: NSEvent, allowNewNotes: Bool) -> Bool {
        guard let pitch = Self.computerNotes[event.keyCode] else { return false }
        let time = mach_absolute_time()
        if event.type == .keyUp {
            guard midiLive.computerKeys.remove(event.keyCode) != nil else { return false }
            receiveMIDI(.init(channel: 0, message: .noteOff(pitch)), source: Self.computerMIDISource, timestamp: time)
            return true
        }
        guard midiTyping, allowNewNotes,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if !event.isARepeat, midiLive.computerKeys.insert(event.keyCode).inserted {
            receiveMIDI(.init(channel: 0, message: .noteOn(pitch, 108)), source: Self.computerMIDISource, timestamp: time)
        }
        return true
    }

    func releaseMIDITyping() {
        let sources: Set<MIDIEndpointRef> = [Self.computerMIDISource]
        midiTake?.disconnect(sources, step: midiRecordStep() ?? 0)
        releaseMIDINotes(from: sources)
    }

    func startMIDIRecordingWhenReady() {
        guard midiRecordWhenReady, let row = midiArmedTrackID, let (snap, frame, loop) = recordingPlan else { return }
        let start = Int((Double(frame) / (snap.stepFrames * 16)).rounded())
        let length = loop.map { Int((Double($0.count) / (snap.stepFrames * 16)).rounded()) }
            ?? (doc.arrangementBars - start)
        beginMIDITake(row: row, startBar: start, limitBars: length, looping: loop != nil, stepFrames: snap.stepFrames)
        if midiTake != nil { startRecordingPlayback(frame: frame, loop: loop, midi: true) }
    }

    func beginMIDITake(row: String, startBar: Int, limitBars: Int, looping: Bool, stepFrames: Double) {
        midiRecordWhenReady = false
        if !pendingMIDIRecordings.isEmpty, !retryPendingMIDIRecordings() { return }
        guard isMIDIRow(row), startBar >= 0, startBar <= BeatDocument.maxMIDIStartBar, limitBars > 0, stepFrames.isFinite, stepFrames > 0 else { return }
        var take = BeatMIDITake(row: row, startBar: startBar, limitBars: min(64, limitBars), looping: looping,
                               stepFrames: stepFrames, quantize: midiQuantize, mode: midiRecordMode)
        take.pedals = midiLive.pedals
        midiTake = take
        midiRecordingTrackID = row
    }

    private func midiRecordStep(timestamp: MIDITimeStamp = 0) -> Double? {
        let latency = timestamp == 0 ? 0 : player.latency
        guard let take = midiTake, let frame = player.mixer.midiRecordFrame(at: timestamp, latency: latency) else { return nil }
        return Double(frame) / take.stepFrames
    }

    func updateMIDITransport() {
        if midiLive.enabled {
            midiController.syncClock(player.mixer.midiClockPosition(latency: player.latency))
        }
        if let take = midiTake, let step = midiRecordStep(),
           (!playing || (!take.looping && step >= Double(take.limitBars * 16))) {
            stopMIDIRecording(atStep: step)
        }
    }

    static func sanitizePendingMIDIRecordings(_ raw: [PendingMIDIRecording]) throws -> [PendingMIDIRecording] {
        var seenIDs = Set<String>()
        return try raw.map { entry in
            var clip = entry.clip
            guard clip.start_bar >= 0,
                  clip.start_bar <= BeatDocument.maxMIDIStartBar,
                  clip.bars >= 1,
                  clip.bars <= 64,
                  !clip.start_bar.addingReportingOverflow(clip.bars).overflow else {
                throw BeatRecoveryError.invalidPendingRecording
            }
            var cid = clip.id.trimmingCharacters(in: .whitespaces)
            if cid.isEmpty || !seenIDs.insert(cid).inserted {
                repeat { cid = "clip-" + BeatDocument.newID() } while !seenIDs.insert(cid).inserted
            }
            clip.id = cid
            clip.loop_bars = clip.loop_bars.flatMap { l -> Int? in
                let clamped = min(clip.bars, max(1, l))
                return clamped >= clip.bars ? nil : clamped
            }
            let maxNoteStep = Double((clip.loop_bars ?? clip.bars) * 16)
            var noteIDs = Set<String>()
            let cleanNotes: [MidiNote] = clip.notes.compactMap { nt -> MidiNote? in
                guard nt.step.isFinite, nt.len.isFinite, nt.vel.isFinite else { return nil }
                let st = max(0, nt.step)
                guard st < maxNoteStep else { return nil }
                var nid = nt.id.trimmingCharacters(in: .whitespaces)
                if nid.isEmpty || !noteIDs.insert(nid).inserted {
                    repeat { nid = BeatDocument.newID() } while !noteIDs.insert(nid).inserted
                }
                return MidiNote(
                    id: nid,
                    pitch: min(108, max(21, nt.pitch)),
                    step: (st * 1000).rounded() / 1000,
                    len: min(64, max(0.25, (nt.len * 1000).rounded() / 1000)),
                    vel: min(1.0, max(0.05, (nt.vel * 1000).rounded() / 1000))
                )
            }.sorted { ($0.step, $0.pitch) < ($1.step, $1.pitch) }
            guard !cleanNotes.isEmpty else {
                throw BeatRecoveryError.invalidPendingRecording
            }
            clip.notes = cleanNotes
            return PendingMIDIRecording(clip: clip, mode: entry.mode)
        }
    }

    func applyMIDIRecording(_ pending: PendingMIDIRecording,
                            to base: BeatDocument) -> Result<(clips: [MidiClip], selection: String), MIDIRecordingCommitFailure> {
        var recorded = pending.clip
        let row = recorded.track_id
        guard row == "keys" || row == "bass" || base.instrument(row) != nil else {
            return .failure(.missingTrack)
        }
        guard recorded.start_bar >= 0,
              recorded.start_bar <= BeatDocument.maxMIDIStartBar,
              recorded.bars >= 1,
              recorded.bars <= 64 else {
            return .failure(.invalidDocument)
        }
        let (rangeEnd, rangeOverflow) = recorded.start_bar.addingReportingOverflow(recorded.bars)
        guard !rangeOverflow, rangeEnd >= recorded.start_bar else {
            return .failure(.invalidDocument)
        }
        var clips = base.effectiveClips
        let range = recorded.start_bar..<rangeEnd
        var selection = recorded.id
        if pending.mode == .overdub,
           let index = clips.firstIndex(where: { clip in
               guard clip.track_id == row, clip.muted != true, clip.start_bar >= 0, clip.bars >= 1 else { return false }
               let (clipEnd, overflow) = clip.start_bar.addingReportingOverflow(clip.bars)
               return !overflow && clip.start_bar <= range.lowerBound && clipEnd >= range.upperBound
           }) {
            let (existingEnd, existingOverflow) = clips[index].start_bar.addingReportingOverflow(clips[index].bars)
            guard !existingOverflow, existingEnd >= clips[index].start_bar else {
                return .failure(.invalidDocument)
            }
            let existing = expandedMIDIClip(clips[index], in: clips[index].start_bar..<existingEnd)
            let offset = Double((recorded.start_bar - existing.start_bar) * 16)
            clips[index] = existing
            clips[index].notes += recorded.notes.map { note in
                var note = note
                note.step += offset
                return note
            }
            clips[index].notes.sort { ($0.step, $0.pitch) < ($1.step, $1.pitch) }
            selection = existing.id
        } else {
            if pending.mode == .replace {
                clips = clips.flatMap { clip -> [MidiClip] in
                    guard clip.track_id == row, clip.start_bar >= 0, clip.bars >= 1 else { return [clip] }
                    let (end, overflow) = clip.start_bar.addingReportingOverflow(clip.bars)
                    guard !overflow, clip.start_bar < range.upperBound, end > range.lowerBound else { return [clip] }
                    var pieces: [MidiClip] = []
                    if clip.start_bar < range.lowerBound {
                        pieces.append(expandedMIDIClip(clip, in: clip.start_bar..<range.lowerBound))
                    }
                    if end > range.upperBound {
                        var right = expandedMIDIClip(clip, in: range.upperBound..<end)
                        if !pieces.isEmpty { right.id = "clip-" + BeatDocument.newID() }
                        pieces.append(right)
                    }
                    return pieces
                }
            }
            guard clips.count < BeatDocument.maxClips else {
                return .failure(.clipLimit)
            }
            if clips.contains(where: { $0.id == recorded.id }) {
                recorded.id = "clip-" + BeatDocument.newID()
                selection = recorded.id
            }
            clips.append(recorded)
        }
        var candidate = base
        candidate.clips = clips
        let sanitized = candidate.sanitized(soundBank: soundBank)
        guard sanitized.clip(selection) != nil,
              sanitized.effectiveClips.count == clips.count else {
            return .failure(.invalidDocument)
        }
        return .success((clips, selection))
    }

    func commitSingleMIDIRecording(_ pending: PendingMIDIRecording) -> Bool {
        guard !unreadable, !recordingBusy else { return false }
        switch applyMIDIRecording(pending, to: doc) {
        case .success(let (clips, selection)):
            change(String(localized: "MIDI 녹음")) { $0.clips = clips }
            guard doc.clip(selection) != nil else { return false }
            selectedClipID = selection
            editorTab = .pianoRoll
            return true
        case .failure(.clipLimit):
            showSoundWarnings([String(localized: "MIDI 클립은 최대 \(BeatDocument.maxClips)개까지 넣을 수 있어요")])
            return false
        case .failure(.missingTrack):
            showSoundWarnings([String(localized: "녹음한 악기 트랙이 삭제되어 MIDI 테이크를 반영하지 못했어요. 실행 취소(⌘Z)로 트랙을 되돌리거나 복구 사본을 저장하세요")])
            return false
        case .failure(.invalidDocument):
            showSoundWarnings([String(localized: "MIDI 녹음을 비트 문서에 반영하지 못했어요. 복구 사본을 저장해 두세요")])
            return false
        }
    }

    @discardableResult
    func stopMIDIRecording(atStep step: Double? = nil) -> Bool {
        midiRecordWhenReady = false
        guard var take = midiTake else { return !hasPendingRecordingFailure }
        let end = step ?? midiRecordStep() ?? 0
        midiTake = nil
        midiRecordingTrackID = nil
        stopRecordingPlayback()
        guard let recorded = take.finish(at: end, name: trackName(for: take.row)) else {
            giveKeysBack()
            return !hasPendingRecordingFailure
        }
        var pending = PendingMIDIRecording(clip: recorded, mode: take.mode)
        if !pendingMIDIRecordings.isEmpty, !retryPendingMIDIRecordings() {
            while pendingMIDIRecordings.contains(where: { $0.clip.id == pending.clip.id }) {
                pending.clip.id = "clip-" + BeatDocument.newID()
            }
            pendingMIDIRecordings.append(pending)
            giveKeysBack()
            return false
        }
        guard commitSingleMIDIRecording(pending) else {
            while pendingMIDIRecordings.contains(where: { $0.clip.id == pending.clip.id }) {
                pending.clip.id = "clip-" + BeatDocument.newID()
            }
            pendingMIDIRecordings.append(pending)
            giveKeysBack()
            return false
        }
        giveKeysBack()
        return !audioRecordingCommitFailed
    }

    private func expandedMIDIClip(_ clip: MidiClip, in bars: Range<Int>) -> MidiClip {
        let loop = clip.effectiveLoopBars
        let start = Double((bars.lowerBound - clip.start_bar) * 16)
        let end = Double((bars.upperBound - clip.start_bar) * 16)
        var result = clip
        result.start_bar = bars.lowerBound
        result.bars = bars.count
        result.loop_bars = nil
        result.notes = []
        for bar in stride(from: 0, to: clip.bars, by: loop) {
            for note in clip.notes {
                let onset = Double(bar * 16) + note.step
                let a = max(start, onset), b = min(end, onset + note.len)
                if b - a >= 0.25 {
                    let id = bar == 0 ? note.id : BeatDocument.newID()
                    result.notes.append(MidiNote(id: id, pitch: note.pitch, step: a - start, len: b - a, vel: note.vel))
                }
            }
        }
        return result
    }

    func toggleMIDILearn(_ target: String, _ parameter: AutomationParameter) {
        let route = BeatMIDIRoute(target: target, parameter: parameter)
        midiLearn = midiLearn == route ? nil : route
        giveKeysBack()
    }

    func removeMIDIMapping(_ id: String) {
        change(String(localized: "MIDI 매핑 삭제")) { $0.midi_mappings?.removeAll { $0.id == id } }
        giveKeysBack()
    }

    private func applyMIDICC(_ cc: Int, channel: Int, value: Int) {
        guard !unreadable, !isPreviewingProposal else { return }
        let mappings = doc.midi_mappings ?? []
        var next = mappings
        let mapping: MidiMapping
        if let learn = midiLearn, cc != 64, cc < 120 {
            midiLearn = nil
            guard learn.target == "master" || doc.mixerRowIDs.contains(learn.target) else { return }
            mapping = MidiMapping(id: "midi-" + BeatDocument.newID(), cc: cc, channel: channel,
                                  target: learn.target, param: learn.parameter.rawValue)
            next.removeAll { $0.conflicts(with: mapping) }
            guard next.count < MidiMapping.limit else {
                showSoundWarnings([String(localized: "MIDI 매핑은 최대 \(MidiMapping.limit)개까지 넣을 수 있어요.")])
                return
            }
            next.append(mapping)
        } else {
            guard let match = mappings.first(where: { $0.cc == cc && $0.channel == channel })
                    ?? mappings.first(where: { $0.cc == cc && $0.channel == nil }) else { return }
            mapping = match
        }
        guard let parameter = AutomationParameter(rawValue: mapping.param) else { return }
        let range = parameter.range(master: mapping.target == "master")
        let lo = mapping.min_val ?? range.lowerBound, hi = mapping.max_val ?? range.upperBound
        let scaled = lo + (hi - lo) * Double(value) / 127
        if midiLive.gesture == nil { midiLive.gesture = beginGesture() }
        let gesture = midiLive.gesture
        change(String(localized: "MIDI 컨트롤 바꾸기"), gesture: gesture, duringMIDIRecording: true) { beat in
            beat.midi_mappings = next
            beat.setMIDIMixerValue(scaled, row: mapping.target, parameter: parameter)
        }
        midiLive.idle?.cancel()
        let idle = DispatchWorkItem { [weak self] in
            guard let self, let gesture else { return }
            self.endGesture(gesture)
            self.midiLive.gesture = nil
        }
        midiLive.idle = idle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: idle)
    }
}

private extension BeatDocument {
    mutating func setMIDIMixerValue(_ value: Double, row: String, parameter: AutomationParameter) {
        switch parameter {
        case .gain_db, .pan, .room_send:
            let gain = parameter == .gain_db, pan = parameter == .pan
            if row == "master" {
                if gain { master = master ?? MasterBus(); master?.gain_db = value }
                else if pan { master = master ?? MasterBus(); master?.pan = value }
                else { room = value }
            } else if row == "keys" {
                if gain { keys.gain_db = value } else if pan { keys.pan = value } else { keys.room_send = value }
            } else if row == "bass" {
                if gain { bass.gain_db = value } else if pan { bass.pan = value } else { bass.room_send = value }
            } else if let i = tracks.firstIndex(where: { $0.id == row }) {
                if gain { tracks[i].gain_db = value } else if pan { tracks[i].pan = value } else { tracks[i].room_send = value }
            } else if let i = instruments?.firstIndex(where: { $0.id == row }) {
                if gain { instruments?[i].gain_db = value } else if pan { instruments?[i].pan = value } else { instruments?[i].room_send = value }
            } else if let i = audio_tracks?.firstIndex(where: { $0.id == row }) {
                if gain { audio_tracks?[i].gain_db = value } else if pan { audio_tracks?[i].pan = value } else { audio_tracks?[i].room_send = value }
            }
        case .delay_send:
            if row == "master" {
                master = master ?? MasterBus()
                master?.delay_send = value
            } else {
                var strip = mixer?[row] ?? ChannelStrip()
                strip.delay_send = value
                mixer = mixer ?? [:]
                mixer?[row] = strip
            }
        case .eq_low_db, .eq_mid_db, .eq_high_db, .hp_hz:
            var eq = (row == "master" ? master?.eq : mixer?[row]?.eq) ?? ChannelEQ()
            switch parameter {
            case .eq_low_db: eq.low_db = value
            case .eq_mid_db: eq.mid_db = value
            case .eq_high_db: eq.high_db = value
            case .hp_hz: eq.hp_hz = value
            default: break
            }
            if row == "master" {
                master = master ?? MasterBus()
                master?.eq = eq
            } else {
                var strip = mixer?[row] ?? ChannelStrip()
                strip.eq = eq
                mixer = mixer ?? [:]
                mixer?[row] = strip
            }
        }
    }
}
