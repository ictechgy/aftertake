import AVFoundation
import CFFTConvolver
import Foundation
import os
import Synchronization

/// The control thread owns snapshots and audition buffers. The callback borrows only the pointer-only
/// render state, so neither voice starts nor snapshot changes need ARC operations on the audio thread.
final class BeatMixer {
    static let sampleRate = BeatVoices.sampleRate
    static let rampFrames = 480
    static let soloRampFrames = 240
    static let capacity = 4096
    static let maxVoices = 512
    static let maxRows = 64

    fileprivate let realtime = BeatRenderGate()
    private var poolLock = os_unfair_lock()
    private var snap: BeatSnapshot?
    private var effectGraph: BeatAUEffectGraph?
    private var retired: [BeatSnapshot] = []
    private var auditions: [VoiceBuffer] = []
    private var liveInstrument: BeatAURenderUnit?
    private var inputRows: [String] = []
    private let reclaimSnaps = UnsafeMutablePointer<Int>.allocate(capacity: maxVoices)
    private let reclaimAuditions = UnsafeMutablePointer<UnsafePointer<Float>>.allocate(capacity: maxVoices)
    private let click = BeatClick.make(accent: false)
    private let accent = BeatClick.make(accent: true)

    init() {
        realtime.state.pointee.clicks = BeatClick(
            normal: BeatVoiceSpan(data: UnsafePointer(click.data), frames: click.frames, channels: 1),
            accent: BeatVoiceSpan(data: UnsafePointer(accent.data), frames: accent.frames, channels: 1))
    }

    deinit {
        realtime.destroy()
        reclaimSnaps.deallocate()
        reclaimAuditions.deallocate()
    }

    @discardableResult
    private func with<T>(_ body: (inout BeatRenderState) throws -> T) rethrows -> T {
        os_unfair_lock_lock(realtime.lock)
        defer { os_unfair_lock_unlock(realtime.lock) }
        return try body(&realtime.state.pointee)
    }

    @discardableResult
    private func withPool<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(&poolLock)
        defer { os_unfair_lock_unlock(&poolLock) }
        return body()
    }

    // MARK: control

    var snapshot: BeatSnapshot? { with { _ in snap } }
    var playing: Bool { with { $0.playing } }
    var isActivelyPlaying: Bool { with { $0.playing && $0.stopping < 0 } }
    var renderFrame: Int { with { $0.position } }
    var isLooping: Range<Int>? { with { $0.loop } }
    var activeVoices: Int { with { $0.voiceCount } }

    func playbackState() -> (frame: Int, loop: Range<Int>?, wrapped: Bool) {
        with { ($0.position, $0.loop, $0.loopWrapped) }
    }

    func takeEnded() -> Bool {
        with { state in
            defer { state.ended = false }
            return state.ended
        }
    }

    func meterSnapshot() -> BeatMeterSnapshot? { realtime.meters.pointee.snapshot() }
    func clearClipHold() { realtime.meters.pointee.clearClip() }
    var renderLockMissCount: UInt64 { realtime.lockMisses.pointee.load(ordering: .relaxed) }

    /// Keep sounding voices while installing edited settings. Remap position when the song timebase changes.
    func install(_ s: BeatSnapshot, remap: ((Int) -> Int)? = nil, loop newLoop: Range<Int>?? = nil,
                 retimed: Bool = false, crossfade: Bool = false, offline: BeatAUEffectGraph?? = nil) {
        let old = with { state -> BeatSnapshot? in
            let old = snap
            let oldPlan = state.plan
            let before = state.position
            let mapped = remap.map { max(0, $0(before)) } ?? before
            if let newLoop { state.loop = newLoop.flatMap { $0.count > Self.rampFrames ? $0 : nil } }
            let loopEntry = state.loop.flatMap { $0.contains(mapped) ? nil : $0.lowerBound }
            let transitions = state.playing && state.stopping < 0 && (crossfade || mapped != before || loopEntry != nil)
            if transitions, let oldPlan { state.fadeAudioOut(oldPlan, at: before) }
            snap = s
            effectGraph = offline ?? s.effects
            effectGraph?.synchronize()
            state.plan = s.renderPlan
            if let offline {
                state.plan?.rowEffects = nil
                state.plan?.masterEffect = nil
                if let offline, var plan = state.plan {
                    offline.install(in: &plan)
                    state.plan = plan
                }
            }
            state.position = mapped
            if let oldPlan, oldPlan.stepFrames != s.stepFrames || mapped != before { state.restartClock() }
            state.loopWrapped = false
            state.clearRetimeWindow()
            if old?.rowIDs != s.rowIDs {
                if let old { state.remapRows(from: old.rowIDs, to: s.rowIDs) }
                state.mapMonitorRows(inputRows, to: s.rowIDs)
                state.resetMeterPeaks()
            } else if let oldPlan, !s.renderPlan.useDSP {
                state.retargetLegacyFaders(from: oldPlan, to: s.renderPlan)
            }
            state.invalidateEQ()
            if let loopEntry, state.playing {
                state.jump(to: loopEntry, oldPlan: oldPlan, fadeOldAudio: false)
                state.restartClock()
                return old
            }
            if crossfade, state.playing, state.stopping < 0 {
                state.jump(to: state.position, oldPlan: oldPlan, fadeOldAudio: false)
                return old
            }
            if retimed, state.playing, let old {
                let window = Int(s.stepFrames * 2)
                state.retimeFrom = max(0, state.position - window)
                state.retimeUntil = state.position + window
                var heard: [Int64] = []
                var i = old.firstEvent(atOrAfter: state.retimeFrom)
                while i < old.events.count, old.events[i].frame < state.position {
                    heard.append(old.events[i].identity)
                    i += 1
                }
                state.setRetimeHeard(heard.sorted())
                state.cursor = s.firstEvent(atOrAfter: state.retimeFrom)
            } else {
                state.cursor = s.firstEvent(atOrAfter: state.position)
            }
            if transitions { state.fadeAudioIn(at: state.position, includeStart: true) }
            if oldPlan?.roomActive == true, !s.renderPlan.roomActive {
                state.beginRoomFadeOut(from: state.roomLevel(oldPlan))
            }
            if let oldPlan, oldPlan.delay.frames != s.renderPlan.delay.frames {
                state.beginDelayFadeOut(oldPlan.delay)
            }
            return old
        }
        if let old { withPool { retired.append(old) } }
    }

    func play(countInBars: Int = 0, recording: Bool = false, midi: Bool = false) {
        with { state in
            guard let s = snap else { return }
            if state.position >= s.lengthFrames && state.loop == nil { state.position = 0 }
            if let l = state.loop, !l.contains(state.position) { state.position = l.lowerBound }
            state.stopping = -1
            if recording { state.voiceCount = 0 }
            if recording || (!state.playing && state.voiceCount == 0) {
                effectGraph?.reset(transport: BeatAUTransport(frame: state.position, stepFrames: s.stepFrames,
                                                               playing: true, recording: midi || recording, loop: state.loop))
                state.limiter.reset()
                state.resetRoom()
                state.resetDelay()
                state.resetChannels()
                state.limiterDrive = nil
                state.loudness.reset()
            }
            state.playing = true
            state.ended = false
            state.loopWrapped = false
            state.retimeUntil = 0
            state.countInFrames = Int((Double(min(2, max(0, countInBars)) * 16) * s.stepFrames).rounded())
            state.countInRemaining = state.countInFrames
            state.captureWaiting = recording
            state.midiRecording = midi
            state.midiElapsed = 0
            state.midiHost = 0
            state.restartClock()
            state.fadeAudioIn(at: state.position, includeStart: false)
            state.startRinging(s, from: state.position)
            state.cursor = s.firstEvent(atOrAfter: state.position)
        }
    }

    func pause(rewindFrames: Int = 0) {
        with { state in
            guard state.playing else { return }
            if state.stopping < 0 { state.audioStopFrame = state.position }
            if state.stopping < 0, rewindFrames > 0, state.countInRemaining == 0 {
                var f = state.position - rewindFrames
                if let l = state.loop, f < l.lowerBound { f = state.loopWrapped ? f + l.count : l.lowerBound }
                state.position = max(0, f)
                if let s = snap { state.cursor = s.firstEvent(atOrAfter: state.position) }
            }
            state.stopping = Self.rampFrames
            state.captureWaiting = false
            state.beginRoomFadeOut(from: state.roomLevel(state.plan))
            state.beginDelayFadeOut(state.plan?.delay ?? BeatDelayPlan())
            for i in 0..<state.voiceCount where state.voices[i].rampOut < 0 {
                state.voices[i].rampOut = Self.rampFrames
            }
        }
    }

    func setMetronome(_ enabled: Bool) { with { $0.metronome = enabled } }
    func setInputMonitor(_ enabled: Bool) { with { $0.inputMonitor = enabled } }
    func setCaptureInput(_ input: BeatCaptureInput?) {
        with { state in
            inputRows = input?.selections.map(\.id) ?? []
            state.input = input?.state
            state.resetMonitor()
            state.mapMonitorRows(inputRows, to: snap?.rowIDs ?? [])
            state.captureWaiting = false
        }
    }
    var countingIn: Bool { with { $0.playing && $0.stopping < 0 && $0.countInRemaining > 0 } }

    func midiRecordFrame(at timestamp: UInt64 = 0, latency: Double = 0) -> Int? {
        let clock = with { state -> (elapsed: Int, host: UInt64, base: Int, offset: Int, counting: Bool, stepFrames: Double)? in
            guard state.midiRecording, let plan = state.plan else { return nil }
            return (state.midiElapsed, state.midiHost, state.midiBase, state.midiOffset,
                    state.countInRemaining > 0, plan.stepFrames)
        }
        guard let clock else { return nil }
        guard timestamp != 0, clock.host != 0 else { return clock.counting ? nil : clock.elapsed }
        let delta = AVAudioTime.seconds(forHostTime: max(timestamp, clock.host) - min(timestamp, clock.host))
        let frames = delta * Self.sampleRate * (timestamp >= clock.host ? 1 : -1)
        let frame = Double(clock.base - clock.offset) + frames - (latency * Self.sampleRate).rounded()
        guard frame >= -clock.stepFrames * 0.5, frame.isFinite else { return nil }
        return Int(max(0, min(Double(clock.elapsed), frame)).rounded())
    }

    func midiClockPosition(latency: Double) -> BeatMIDIClockPosition? {
        let anchor = with { state -> (Int, Int, UInt64, Int, Double)? in
            guard state.playing, state.stopping < 0, state.countInRemaining == 0,
                  state.clockHost != 0, let plan = state.plan else { return nil }
            return (state.clockGeneration, state.clockFrame, state.clockHost, state.clockOffset, plan.stepFrames)
        }
        guard let (id, frame, host, offset, stepFrames) = anchor else { return nil }
        let audible = host + AVAudioTime.hostTime(forSeconds: latency + Double(offset) / Self.sampleRate)
        return BeatMIDIClockPosition(id: id, step: Double(frame) / stepFrames, hostTime: audible,
                                     tempo: Self.sampleRate * 60 / (stepFrames * 4))
    }

    func seek(_ frame: Int, loop newLoop: Range<Int>?? = nil) {
        with { state in
            if let newLoop { state.loop = newLoop.flatMap { $0.count > Self.rampFrames ? $0 : nil } }
            let frame = max(0, frame)
            let target = state.loop.flatMap { $0.contains(frame) ? nil : $0.lowerBound } ?? frame
            state.jump(to: target, oldPlan: state.plan)
            state.restartClock()
        }
    }

    func setLoop(_ l: Range<Int>?) {
        with { state in
            let next = l.flatMap { $0.count > Self.rampFrames ? $0 : nil }
            if next != state.loop { state.loopWrapped = false }
            state.loop = next
            if let next, state.playing, !next.contains(state.position) {
                state.jump(to: next.lowerBound, oldPlan: state.plan)
                state.restartClock()
            }
        }
    }

    /// Solo is a monitoring mask. Muted or soloed-out rows can still key an external sidechain.
    func setHeardRows(_ rows: Set<Int>?) {
        with { state in
            state.hasSolo = rows != nil
            for r in 0..<Self.maxRows { state.rowGainTarget[r] = rows.map { $0.contains(r) ? 1 : 0 } ?? 1 }
        }
    }

    func setImmediateHeardRows(_ rows: Set<Int>?) {
        with { state in
            state.hasSolo = rows != nil
            for r in 0..<Self.maxRows {
                let g: Float = rows.map { $0.contains(r) ? 1 : 0 } ?? 1
                state.rowGain[r] = g
                state.rowGainTarget[r] = g
            }
        }
    }

    @discardableResult
    func restartAfterDeviceChange() -> Bool {
        with { state in
            let was = state.playing && state.stopping < 0
            state.voiceCount = 0
            state.limiter.reset()
            state.resetRoom()
            state.resetDelay()
            state.resetChannels()
            state.limiterDrive = nil
            state.loudness.reset()
            state.resetMeterPeaks()
            state.playing = false
            state.stopping = -1
            state.loopWrapped = false
            return was
        }
    }

    func audition(_ v: VoiceBuffer, gain: Float, row: Int16 = -1, liveID: Int = 0) {
        withPool {
            auditions.append(v)
            with { state in
                var voice = BeatVoice(data: UnsafePointer(v.data), frames: v.frames, channels: v.channels,
                                      gainL: gain, gainR: gain, row: row, snap: -1)
                voice.liveID = liveID
                if liveID != 0, let plan = state.plan, plan.rows.indices.contains(Int(row)) {
                    let strip = plan.rows[Int(row)]
                    voice.dryGain = gain
                    voice.gainL = gain * strip.gain * strip.panL
                    voice.gainR = gain * strip.gain * strip.panR
                }
                state.addVoice(voice)
            }
        }
    }

    func releaseLiveNote(_ id: Int) {
        guard id != 0 else { return }
        with { state in
            for i in 0..<state.voiceCount where state.voices[i].liveID == id && state.voices[i].rampOut < 0 {
                state.voices[i].rampOut = BeatMixer.rampFrames
            }
        }
    }

    func setLiveInstrument(_ renderer: BeatAURenderUnit?, row: Int, gain: Float) {
        // The outgoing owner is released on the control thread after the render gate stops borrowing it.
        let retired = with { state in
            let previous = liveInstrument
            liveInstrument = renderer
            state.liveAU = renderer.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
            state.liveRow = row
            state.liveGain = gain
            return previous
        }
        withExtendedLifetime(retired) {}
    }

    func liveMIDI(_ status: UInt8, _ a: UInt8, _ b: UInt8) {
        with { _ in liveInstrument?.midi(status, a, b) }
    }

    func liveAU(at slot: BeatAUSlot, matching descriptor: AUPluginDescriptor) -> BeatAUInstance? {
        with { _ in
            switch slot {
            case .instrument:
                guard let instance = liveInstrument?.instance, instance.matches(descriptor) else { return nil }
                return instance
            case let .insert(row, slot):
                if row == "master" { return effectGraph?.instance(row: nil, slot: slot, matching: descriptor) }
                guard let index = snap?.rowIDs.firstIndex(of: row) else { return nil }
                return effectGraph?.instance(row: index, slot: slot, matching: descriptor)
            }
        }
    }

    func synchronizeInserts(_ document: BeatDocument) {
        with { _ in
            if let snap { effectGraph?.synchronize(document, rows: snap.rowIDs) }
        }
    }

    func accessAU<T>(_ body: () throws -> T) rethrows -> T {
        try with { _ in try body() }
    }

    /// Release owners only after the callback can no longer read their buffers.
    func reclaim() -> ([BeatSnapshot], [VoiceBuffer]) {
        withPool {
            let (snapCount, audCount) = with { state -> (Int, Int) in
                var sc = 0, ac = 0
                for i in 0..<state.voiceCount {
                    if state.voices[i].snap < 0 {
                        reclaimAuditions[ac] = state.voices[i].data
                        ac += 1
                    } else {
                        reclaimSnaps[sc] = state.voices[i].snap
                        sc += 1
                    }
                }
                return (sc, ac)
            }
            var used = Set<Int>()
            for i in 0..<snapCount { used.insert(reclaimSnaps[i]) }
            var playing = Set<UnsafePointer<Float>>()
            for i in 0..<audCount { playing.insert(reclaimAuditions[i]) }
            let free = retired.filter { !used.contains($0.id) }
            retired.removeAll { !used.contains($0.id) }
            let heard = auditions.filter { !playing.contains(UnsafePointer($0.data)) }
            auditions.removeAll { !playing.contains(UnsafePointer($0.data)) }
            return (free, heard)
        }
    }

    func render(_ n: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, hostTime: UInt64 = 0) {
        realtime.render(n, left, right, host: hostTime)
    }

    // MARK: export

    /// The whole beat from its start, as it plays (offline: a mixer of its own). Interleaved stereo.
    static func renderAll(_ s: BeatSnapshot) -> [Float] {
        renderOffline(s, heardRows: nil, effects: s.effects?.preparedForOffline())
    }

    /// Render a single track/row stem offline using the exact same mixer and room send.
    static func renderStem(_ s: BeatSnapshot, row: Int) -> [Float] {
        renderOffline(s, heardRows: [row], effects: s.effects?.preparedForOffline())
    }

    /// Render stems in the requested order with the dynamics of the full mix.
    static func renderStems(_ s: BeatSnapshot, rows: [Int]) -> [[Float]] {
        var stems: [[Float]] = []
        renderStems(s, groups: rows.map { [$0] }, effects: s.effects?.preparedForOffline(), validate: {}) { _, pcm in
            stems.append(pcm)
        }
        return stems
    }

    static func renderExport(_ s: BeatSnapshot) throws -> [Float] {
        let effects = s.effects?.preparedForOffline()
        try s.validateAudioForExport(effects: effects)
        let pcm = renderOffline(s, heardRows: nil, effects: effects)
        try effects?.validateRendered()
        return pcm
    }

    /// Export can write one stem at a time while reusing the full mix's gain curve and insert instances.
    static func renderStemExport(_ s: BeatSnapshot, groups: [[Int]], write: (Int, [Float]) throws -> Void) throws {
        let effects = s.effects?.preparedForOffline()
        try s.validateAudioForExport(effects: effects)
        try renderStems(s, groups: groups, effects: effects, validate: { try effects?.validateRendered() }, write: write)
    }

    private static func renderStems(_ s: BeatSnapshot, groups: [[Int]], effects: BeatAUEffectGraph?,
                                    validate: () throws -> Void, write: (Int, [Float]) throws -> Void) rethrows {
        guard !groups.isEmpty else { return }
        let count = s.totalFrames + Limiter.lookahead
        let gains = UnsafeMutablePointer<BeatStemGain>.allocate(capacity: count)
        gains.initialize(repeating: BeatStemGain(), count: count)
        defer { gains.deallocate() }
        _ = renderOffline(s, heardRows: nil, capture: gains, effects: effects)
        try validate()
        for (index, rows) in groups.enumerated() {
            let pcm = renderOffline(s, heardRows: Set(rows), replay: UnsafePointer(gains), effects: effects)
            try validate()
            try write(index, pcm)
        }
    }

    private static func renderOffline(_ s: BeatSnapshot, heardRows: Set<Int>?,
                                      capture: UnsafeMutablePointer<BeatStemGain>? = nil,
                                      replay: UnsafePointer<BeatStemGain>? = nil,
                                      effects: BeatAUEffectGraph?) -> [Float] {
        let m = BeatMixer()
        m.install(s, offline: .some(effects))
        m.with { $0.offlineDryAudio = s.dryAudioOnly }
        if let heardRows { m.setImmediateHeardRows(heardRows) }
        m.play()
        // The replayed curve is already aligned to the dry input, so it needs no lookahead delay.
        let latency = replay == nil ? Limiter.lookahead : 0
        let total = s.totalFrames + latency
        var out = [Float](repeating: 0, count: capture == nil ? s.totalFrames * 2 : 0)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: capacity), r = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        defer { l.deallocate(); r.deallocate() }
        var done = 0
        while done < total {
            let k = min(capacity, total - done)
            if let capture {
                m.with { $0.render(k, l, r, meters: m.realtime.meters, capture: capture.advanced(by: done), captureFrame: done) }
            } else {
                if let replay {
                    m.with { $0.render(k, l, r, meters: m.realtime.meters, replay: replay.advanced(by: done)) }
                } else {
                    m.render(k, l, r)
                }
                for i in max(0, latency - done)..<k {
                    let index = 2 * (done + i - latency)
                    out[index] = l[i]
                    out[index + 1] = r[i]
                }
            }
            done += k
        }
        return withExtendedLifetime(effects) { out }
    }
}

struct BeatStemGain: BitwiseCopyable {
    var left: Float = 1
    var right: Float = 1
}

fileprivate struct BeatRenderGate: BitwiseCopyable {
    let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    let state = UnsafeMutablePointer<BeatRenderState>.allocate(capacity: 1)
    let meters = UnsafeMutablePointer<BeatMeterExchange>.allocate(capacity: 1)
    let lockMisses = UnsafeMutablePointer<Atomic<UInt64>>.allocate(capacity: 1)

    init() {
        lock.initialize(to: os_unfair_lock())
        meters.initialize(to: BeatMeterExchange())
        state.initialize(to: BeatRenderState())
        lockMisses.initialize(to: Atomic(0))
    }

    func destroy() {
        state.deinitialize(count: 1)
        meters.deinitialize(count: 1)
        lockMisses.deinitialize(count: 1)
        state.deallocate()
        meters.deallocate()
        lockMisses.deallocate()
        lock.deallocate()
    }

    func render(_ n: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, host: UInt64 = 0) {
        guard n > 0 else { return }
        guard os_unfair_lock_trylock(lock) else {
            lockMisses.pointee.wrappingAdd(1, ordering: .relaxed)
            l.update(repeating: 0, count: n)
            r.update(repeating: 0, count: n)
            return
        }
        state.pointee.render(n, l, r, meters: meters, host: host)
        os_unfair_lock_unlock(lock)
    }
}

private struct BeatClick: BitwiseCopyable {
    let normal: BeatVoiceSpan
    let accent: BeatVoiceSpan

    static func make(accent: Bool) -> VoiceBuffer {
        let count = 960
        let frequency = accent ? 1760.0 : 1175.0
        let level = accent ? 0.30 : 0.18
        return VoiceBuffer(mono: (0..<count).map { i in
            let envelope = min(1, Double(i) / 24) * pow(Double(count - i) / Double(count), 3)
            return Float(sin(Double(i) * 2 * .pi * frequency / BeatMixer.sampleRate) * envelope * level)
        })
    }

    func sample(at frame: Int, quarter: Double) -> Float {
        let beat = Int((Double(frame) + 0.5) / quarter)
        let span = beat & 3 == 0 ? accent : normal
        let offset = frame - Int((Double(beat) * quarter).rounded())
        return offset >= 0 && offset < span.frames ? span.data[offset] : 0
    }
}

private struct BeatVoice: BitwiseCopyable {
    var data: UnsafePointer<Float>
    var frames: Int
    var channels: Int
    var pos = 0
    var gainL: Float
    var gainR: Float
    var dryGain: Float? = nil
    var targetL: Float = 0
    var targetR: Float = 0
    var faderRamp = 0
    var orphanRoom: Float = 0
    var orphanDelay: Float = 0
    var row: Int16
    /// The snapshot owner ID. -1 is an audition.
    var snap: Int
    var rampIn = 0
    var rampOut = -1
    var liveID = 0

    init(data: UnsafePointer<Float>, frames: Int, channels: Int, gainL: Float, gainR: Float, row: Int16, snap: Int) {
        self.data = data
        self.frames = frames
        self.channels = channels
        self.gainL = gainL
        self.gainR = gainR
        self.row = row
        self.snap = snap
    }

    init(_ e: BeatEvent, _ v: BeatVoiceSpan, snapshotID: Int) {
        self.init(data: v.data, frames: v.frames, channels: v.channels, gainL: e.gainL, gainR: e.gainR, row: e.row, snap: snapshotID)
        dryGain = e.dryGain
    }
}

fileprivate struct BeatRenderState: ~Copyable {
    private static let dspBlockFrames = 64
    private static let meterInterval = 1600
    private static let rowBufferFrames = BeatMixer.maxRows * BeatMixer.capacity

    var plan: BeatRenderPlan?
    var playing = false
    var position = 0
    var cursor = 0
    var loop: Range<Int>?
    var loopWrapped = false
    var stopping = -1
    var ended = false
    var clicks: BeatClick?
    var metronome = false
    var countInFrames = 0
    var countInRemaining = 0
    var input: UnsafeMutablePointer<BeatCaptureState>?
    var inputMonitor = false
    var captureWaiting = false
    var audioStopFrame = 0
    var offlineDryAudio = false
    var midiRecording = false
    var midiElapsed = 0
    var midiHost: UInt64 = 0
    var midiBase = 0
    var midiOffset = 0
    var clockGeneration = 0
    var clockHost: UInt64 = 0
    var clockFrame = 0
    var clockOffset = 0
    var liveAU: UnsafeRawPointer?
    var liveRow = -1
    var liveGain: Float = 1
    private var audioFadeRemaining = 0
    private var audioFadeThrough = -1
    var retimeFrom = 0
    var retimeUntil = 0
    private var retimeHeard = UnsafeBufferPointer<Int64>(start: nil, count: 0)

    let voices = UnsafeMutablePointer<BeatVoice>.allocate(capacity: BeatMixer.maxVoices)
    var voiceCount = 0
    let rowGain = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.maxRows)
    let rowGainTarget = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.maxRows)
    var hasSolo = false
    private let rowL = UnsafeMutablePointer<Float>.allocate(capacity: rowBufferFrames)
    private let rowR = UnsafeMutablePointer<Float>.allocate(capacity: rowBufferFrames)
    private var channels = UnsafeMutablePointer<BeatStripDSP>.allocate(capacity: BeatMixer.maxRows)
    private var remappedChannels = UnsafeMutablePointer<BeatStripDSP>.allocate(capacity: BeatMixer.maxRows)
    private let rowMeters = UnsafeMutablePointer<BeatRowMeter>.allocate(capacity: BeatMixer.maxRows)
    private let monitors = UnsafeMutablePointer<BeatMonitorState>.allocate(capacity: BeatMixer.maxRows)
    private var master = BeatStripDSP()
    private var masterMeter = BeatRowMeter()
    private var meterFrames = 0
    private let mixL = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.capacity)
    private let mixR = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.capacity)
    private let sendL = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.capacity)
    private let sendR = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.capacity)
    private let wetL = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.capacity)
    private let wetR = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.capacity)
    private let delayL = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.capacity)
    private let delayR = UnsafeMutablePointer<Float>.allocate(capacity: BeatMixer.capacity)
    private let convL: OpaquePointer?
    private let convR: OpaquePointer?
    private var roomFadeOut = -1
    private var roomFadeLevel: Float = 0
    private var delayLine = BeatDelayLine()
    private var delayFadeOut = 0
    private var fadingDelay = BeatDelayPlan()
    private var delayFadeLevel: Float = 1
    var limiter = Limiter()
    var limiterDrive: Float?
    var loudness = BeatLoudness()

    init() {
        rowGain.initialize(repeating: 1, count: BeatMixer.maxRows)
        rowGainTarget.initialize(repeating: 1, count: BeatMixer.maxRows)
        rowL.initialize(repeating: 0, count: Self.rowBufferFrames)
        rowR.initialize(repeating: 0, count: Self.rowBufferFrames)
        channels.initialize(repeating: BeatStripDSP(), count: BeatMixer.maxRows)
        remappedChannels.initialize(repeating: BeatStripDSP(), count: BeatMixer.maxRows)
        rowMeters.initialize(repeating: BeatRowMeter(), count: BeatMixer.maxRows)
        monitors.initialize(repeating: BeatMonitorState(), count: BeatMixer.maxRows)
        for buffer in [mixL, mixR, sendL, sendR, wetL, wetR, delayL, delayR] {
            buffer.initialize(repeating: 0, count: BeatMixer.capacity)
        }
        convL = BeatRoomIR.stereo.left.withUnsafeBufferPointer {
            at_convolver_create(BeatMixer.capacity, $0.baseAddress, $0.count)
        }
        convR = BeatRoomIR.stereo.right.withUnsafeBufferPointer {
            at_convolver_create(BeatMixer.capacity, $0.baseAddress, $0.count)
        }
    }

    deinit {
        at_convolver_destroy(convL)
        at_convolver_destroy(convR)
        voices.deallocate()
        rowGain.deallocate()
        rowGainTarget.deallocate()
        rowL.deallocate()
        rowR.deallocate()
        channels.deallocate()
        remappedChannels.deallocate()
        rowMeters.deallocate()
        monitors.deallocate()
        mixL.deallocate()
        mixR.deallocate()
        sendL.deallocate()
        sendR.deallocate()
        wetL.deallocate()
        wetR.deallocate()
        delayL.deallocate()
        delayR.deallocate()
        retimeHeard.baseAddress?.deallocate()
    }

    mutating func setRetimeHeard(_ sorted: [Int64]) {
        let base = UnsafeMutablePointer<Int64>.allocate(capacity: max(1, sorted.count))
        sorted.withUnsafeBufferPointer {
            if let source = $0.baseAddress { base.initialize(from: source, count: $0.count) }
        }
        retimeHeard = UnsafeBufferPointer(start: base, count: sorted.count)
    }

    mutating func clearRetimeWindow() {
        retimeUntil = 0
        retimeHeard.baseAddress?.deallocate()
        retimeHeard = UnsafeBufferPointer(start: nil, count: 0)
    }

    private func heardDuringRetime(_ identity: Int64) -> Bool {
        var low = 0, high = retimeHeard.count
        while low < high {
            let mid = (low + high) / 2
            let candidate = retimeHeard[mid]
            if candidate == identity { return true }
            if candidate < identity { low = mid + 1 } else { high = mid }
        }
        return false
    }

    mutating func remapRows(from old: [String], to new: [String]) {
        let oldRows = old.prefix(BeatMixer.maxRows), newRows = new.prefix(BeatMixer.maxRows)
        let newRowGain: Float = hasSolo ? 0 : 1
        withUnsafeTemporaryAllocation(of: Int.self, capacity: oldRows.count) { destinations in
            withUnsafeTemporaryAllocation(of: (Float, Float).self, capacity: oldRows.count) { gains in
                for r in oldRows.indices {
                    destinations[r] = newRows.firstIndex(of: oldRows[r]) ?? -1
                    gains[r] = (rowGain[r], rowGainTarget[r])
                }
                for r in newRows.indices {
                    if let source = oldRows.firstIndex(of: newRows[r]) {
                        remappedChannels[r] = channels[source]
                        (rowGain[r], rowGainTarget[r]) = gains[source]
                    } else {
                        remappedChannels[r] = BeatStripDSP()
                        rowGain[r] = newRowGain
                        rowGainTarget[r] = newRowGain
                    }
                }
            }
            for i in 0..<voiceCount {
                let r = Int(voices[i].row)
                if oldRows.indices.contains(r) {
                    let target = destinations[r]
                    voices[i].row = Int16(target)
                    if target < 0 { voices[i].rampOut = BeatMixer.rampFrames }
                } else if r >= newRows.count, r >= 0 {
                    voices[i].row = -1
                    voices[i].rampOut = BeatMixer.rampFrames
                }
            }
        }
        swap(&channels, &remappedChannels)
    }

    /// Baked legacy events keep their original rounding. Already sounding notes can follow a fader edit
    /// without restarting their envelope or waiting for the next scheduled event.
    mutating func retargetLegacyFaders(from before: BeatRenderPlan, to after: BeatRenderPlan) {
        for i in 0..<voiceCount {
            let row = Int(voices[i].row)
            guard let dry = voices[i].dryGain, row >= 0, row < before.rows.count, row < after.rows.count else { continue }
            let a = before.rows[row], b = after.rows[row]
            if before.useDSP || a.gain != b.gain || a.panL != b.panL || a.panR != b.panR {
                voices[i].targetL = dry * b.gain * b.panL
                voices[i].targetR = dry * b.gain * b.panR
                voices[i].faderRamp = BeatMixer.soloRampFrames
            }
        }
    }

    mutating func resetChannels() {
        channels.update(repeating: BeatStripDSP(), count: BeatMixer.maxRows)
        master = BeatStripDSP()
    }

    mutating func invalidateEQ() {
        for r in 0..<(plan?.rows.count ?? 0) { channels[r].invalidateEQ() }
        master.invalidateEQ()
    }

    mutating func resetMeterPeaks() {
        rowMeters.update(repeating: BeatRowMeter(), count: BeatMixer.maxRows)
        masterMeter = BeatRowMeter()
        meterFrames = 0
    }

    func roomLevel(_ s: BeatRenderPlan?) -> Float {
        guard let s else { return 0 }
        return s.useDSP ? master.room : s.master.room
    }

    mutating func resetRoom() {
        at_convolver_reset(convL)
        at_convolver_reset(convR)
        roomFadeOut = -1
        roomFadeLevel = 0
    }

    mutating func beginRoomFadeOut(from level: Float) {
        guard level > 0.0001 else {
            resetRoom()
            return
        }
        if roomFadeOut > 0 {
            roomFadeLevel *= Float(roomFadeOut) / Float(BeatMixer.rampFrames)
        } else {
            roomFadeLevel = level
        }
        roomFadeOut = BeatMixer.rampFrames
    }

    mutating func resetDelay() {
        delayLine.reset()
        delayFadeOut = 0
        delayFadeLevel = 1
    }

    mutating func beginDelayFadeOut(_ delay: BeatDelayPlan) {
        if delayFadeOut > 0 {
            delayFadeLevel *= Float(delayFadeOut) / Float(BeatMixer.rampFrames)
        } else {
            let mix = delayLine.returnMix ?? delay.mix
            guard delay.frames > 0, mix > 0 else {
                resetDelay()
                return
            }
            fadingDelay = delay
            fadingDelay.mix = mix
            delayFadeLevel = 1
        }
        delayFadeOut = BeatMixer.rampFrames
    }

    func resetMonitor() {
        monitors.update(repeating: BeatMonitorState(), count: BeatMixer.maxRows)
    }

    func mapMonitorRows(_ inputs: [String], to rows: [String]) {
        for (i, id) in inputs.prefix(BeatMixer.maxRows).enumerated() {
            monitors[i].row = rows.firstIndex(of: id) ?? -1
        }
    }

    private func monitorSample(_ input: UnsafeMutablePointer<BeatCaptureState>, plan: BeatRenderPlan?) -> (Float, Float) {
        let ratio = input.pointee.sampleRate / BeatMixer.sampleRate
        var slot = 0
        var l: Float = 0, r: Float = 0
        while slot < min(input.pointee.count, BeatMixer.maxRows) {
            let source = input.pointee.slots + slot
            if source.pointee.monitors {
                let state = monitors + slot
                let row = state.pointee.row
                var left: Float = 0, right: Float = 0
                if inputMonitor, let plan, row >= 0, row < plan.rows.count {
                    let strip = plan.rows[row]
                    if !strip.mute {
                        left = strip.gain * strip.panL
                        right = strip.gain * strip.panR
                    }
                }
                let sample = state.pointee.sample(source.pointee.monitor, ratio: ratio, left: left, right: right)
                l += sample.0
                r += sample.1
            }
            slot += 1
        }
        return (max(-0.5, min(0.5, l)), max(-0.5, min(0.5, r)))
    }

    mutating func fadeAudioIn(at frame: Int, includeStart: Bool) {
        audioFadeRemaining = BeatMixer.rampFrames
        audioFadeThrough = includeStart ? frame : frame - 1
    }

    /// Retire clip cursors as pointer-only voices. They share the same channel/send path and
    /// snapshot lifetime as event voices, including when several jumps happen within one ramp.
    mutating func fadeAudioOut(_ plan: BeatRenderPlan, at frame: Int) {
        guard countInRemaining == 0 else { return }
        var i = 0
        while i < plan.audio.count {
            let span = plan.audio[i]
            if span.start < frame, frame < span.end {
                let gain = span.start <= audioFadeThrough ? 1 - Float(audioFadeRemaining) / Float(BeatMixer.rampFrames) : 1
                if gain > 0 {
                    let strip = channels[span.row]
                    let level = gain * rowGain[span.row]
                    let pcm = span.voice
                    var tail = BeatVoice(data: pcm.data, frames: pcm.frames, channels: pcm.channels,
                                         gainL: level * strip.gainL, gainR: level * strip.gainR,
                                         row: Int16(span.row), snap: plan.id)
                    tail.pos = frame - span.start
                    tail.dryGain = gain
                    tail.orphanRoom = strip.room
                    tail.orphanDelay = strip.delay
                    tail.rampOut = BeatMixer.rampFrames
                    addVoice(tail)
                }
            }
            i += 1
        }
    }

    mutating func jump(to frame: Int, oldPlan: BeatRenderPlan?, fadeOldAudio: Bool = true) {
        retimeUntil = 0
        loopWrapped = false
        if playing && stopping < 0 {
            if fadeOldAudio, let oldPlan { fadeAudioOut(oldPlan, at: position) }
            fadeAudioIn(at: frame, includeStart: true)
            for i in 0..<voiceCount where voices[i].snap >= 0 && voices[i].rampOut < 0 {
                voices[i].rampOut = BeatMixer.rampFrames
            }
            let hasAudio = (oldPlan?.audio.count ?? 0) > 0 || (plan?.audio.count ?? 0) > 0
            if !hasAudio || oldPlan?.roomActive != plan?.roomActive { beginRoomFadeOut(from: roomLevel(oldPlan)) }
            if !hasAudio || oldPlan?.delay.frames != plan?.delay.frames { beginDelayFadeOut(oldPlan?.delay ?? BeatDelayPlan()) }
            if let plan { startRinging(plan, from: frame, longest: plan.voices.reduce(0) { max($0, $1.frames) }) }
        } else {
            resetDelay()
        }
        position = frame
        invalidateEQ()
        cursor = plan?.firstEvent(atOrAfter: frame) ?? 0
    }

    mutating func addVoice(_ v: BeatVoice) {
        if voiceCount < BeatMixer.maxVoices {
            voices[voiceCount] = v
            voiceCount += 1
        } else {
            var i = 0
            while i < voiceCount {
                if voices[i].rampOut < 0 {
                    i += 1
                    continue
                }
                voices[i] = v
                break
            }
        }
    }

    mutating func startRinging(_ s: BeatSnapshot, from frame: Int) {
        startRinging(s.renderPlan, from: frame, longest: s.maxVoiceFrames)
    }

    private mutating func startRinging(_ s: BeatRenderPlan, from frame: Int, longest: Int) {
        var i = s.firstEvent(atOrAfter: frame) - 1
        while i >= 0, s.events[i].frame > frame - longest {
            let event = s.events[i]
            let v = s.voices[Int(event.voice)]
            let into = frame - event.frame
            if into < v.frames, loop.map({ event.frame >= $0.lowerBound || !$0.contains(frame) }) ?? true {
                var voice = BeatVoice(event, v, snapshotID: s.id)
                voice.pos = into
                voice.rampIn = BeatMixer.rampFrames
                addVoice(voice)
            }
            i -= 1
        }
    }

    mutating func render(_ n: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>,
                         meters: UnsafeMutablePointer<BeatMeterExchange>, capture: UnsafeMutablePointer<BeatStemGain>? = nil,
                         captureFrame: Int = 0, replay: UnsafePointer<BeatStemGain>? = nil, host: UInt64 = 0) {
        let s = plan
        let ceiling = s?.ceiling ?? Limiter.ceiling
        let targetDrive = s?.limiterDrive ?? 1
        var done = 0
        while done < n {
            var k = min(BeatMixer.capacity, n - done)
            let counting = playing && countInRemaining > 0
            if counting { k = min(k, countInRemaining) }
            else if captureWaiting, playing, stopping < 0, let input {
                input.pointee.start(host == 0 ? mach_absolute_time() : host, intoBuffer: done)
                captureWaiting = false
            }
            if roomFadeOut > 0 { k = min(k, roomFadeOut) }
            if delayFadeOut > 0 { k = min(k, delayFadeOut) }
            let active = !counting && (playing || voiceCount > 0 || roomFadeOut > 0 || delayFadeOut > 0 || liveAU != nil)
            let useDSP = active && s?.useDSP == true
            if useDSP || metronome, let s {
                if playing && stopping < 0 {
                    let end = loop?.upperBound ?? s.totalFrames
                    if position < end { k = min(k, end - position) }
                } else if stopping > 0 {
                    k = min(k, stopping)
                }
            }
            if playing && stopping < 0 {
                if midiRecording {
                    midiHost = host
                    midiBase = counting ? -countInRemaining : midiElapsed
                    midiOffset = done
                    if !counting { midiElapsed += k }
                }
                if !counting, host != 0, clockHost == 0 {
                    clockHost = host
                    clockFrame = position
                    clockOffset = done
                }
            }
            let frame = position
            let guideFrame = counting ? countInFrames - countInRemaining : frame
            let guide = playing && stopping < 0 && (counting || metronome) ? clicks : nil
            let captureBlock = capture?.advanced(by: done)
            let replayBlock = replay?.advanced(by: done)
            mixL.update(repeating: 0, count: k)
            mixR.update(repeating: 0, count: k)
            if active {
                renderChunk(k, s, useDSP: useDSP, frame: frame, capture: captureBlock, linearMaster: replayBlock != nil)
            }
            var clipped = false
            // Explicit counters keep unspecialized Swift range iterators out of debug audio callbacks.
            var i = 0
            while i < k {
                // The legacy path uses the original per-voice summation and multiplication order.
                var l = beatClean(useDSP ? mixL[i] : mixL[i] * BeatScheduler.masterGain)
                var r = beatClean(useDSP ? mixR[i] : mixR[i] * BeatScheduler.masterGain)
                if let replayBlock {
                    l *= replayBlock[i].left
                    r *= replayBlock[i].right
                } else {
                    if max(abs(l), abs(r)) >= 1 { clipped = true }
                    let drive = beatFollow(limiterDrive ?? targetDrive, targetDrive)
                    limiterDrive = drive
                    if drive != 1 {
                        l = beatClean(l * drive)
                        r = beatClean(r * drive)
                    }
                    var outputGain: UnsafeMutablePointer<BeatStemGain>?
                    if let captureBlock {
                        captureBlock[i].left *= drive
                        captureBlock[i].right *= drive
                        // The limiter outputs the input sample from lookahead frames ago.
                        if captureFrame + done + i >= Limiter.lookahead {
                            outputGain = captureBlock.advanced(by: i - Limiter.lookahead)
                        }
                    }
                    limiter.process(&l, &r, ceiling: ceiling, outputGain: outputGain)
                }
                if !offlineDryAudio {
                    loudness.accumulate(l, r)
                    masterMeter.measure(l, r, reduction: useDSP ? master.reduction : 0)
                }
                if let guide, let s, counting || guideFrame + i < s.lengthFrames {
                    let value = guide.sample(at: guideFrame + i, quarter: s.stepFrames * 4)
                    l += value
                    r += value
                }
                if let input {
                    let (monitorL, monitorR) = monitorSample(input, plan: s)
                    l += monitorL
                    r += monitorR
                }
                if guide != nil || input != nil {
                    l = min(1, max(-1, l))
                    r = min(1, max(-1, r))
                }
                left[done + i] = l
                right[done + i] = r
                i += 1
            }
            if clipped { meters.pointee.latchClip() }
            if counting { countInRemaining -= k }
            meterFrames += k
            if meterFrames >= Self.meterInterval {
                meters.pointee.publish(id: s?.id ?? 0, rows: UnsafePointer(rowMeters), count: s?.rows.count ?? 0,
                                       master: masterMeter, momentary: loudness.momentary, shortTerm: loudness.shortTerm)
                resetMeterPeaks()
            }
            if stopping >= 0 {
                stopping -= k
                if useDSP ? stopping <= 0 : stopping < 0 || voiceCount == 0 { stopAll() }
            } else if useDSP, playing, let s, loop == nil, position >= s.totalFrames {
                ended = true
                stopAll()
            }
            var row = 0
            let soloStep = Float(k) / Float(BeatMixer.soloRampFrames)
            while row < BeatMixer.maxRows {
                let current = rowGain[row], target = rowGainTarget[row]
                if current != target {
                    rowGain[row] = target > current ? min(target, current + soloStep) : max(target, current - soloStep)
                }
                row += 1
            }
            done += k
        }
    }

    private mutating func stopAll() {
        playing = false
        stopping = -1
        countInRemaining = 0
        captureWaiting = false
        loopWrapped = false
        var keep = 0
        var i = 0
        while i < voiceCount {
            if voices[i].snap < 0 {
                voices[keep] = voices[i]
                keep += 1
            }
            i += 1
        }
        voiceCount = keep
        if voiceCount == 0 {
            resetRoom()
            resetDelay()
            resetChannels()
        }
    }

    mutating func restartClock() {
        clockGeneration &+= 1
        clockHost = 0
    }

    private mutating func renderChunk(_ k: Int, _ s: BeatRenderPlan?, useDSP: Bool, frame: Int,
                                      capture: UnsafeMutablePointer<BeatStemGain>?, linearMaster: Bool) {
        // Stem replay can skip every unheard file when no sidechain, effect or event
        // needs it. Use the normal master limiter, gain capture and replay below.
        if offlineDryAudio, let s {
            var index = 0
            while index < s.audio.count {
                let span = s.audio[index]
                index += 1
                let strip = s.rows[span.row]
                if strip.mute || rowGain[span.row] == 0 { continue }
                let gainL = strip.gain * strip.panL, gainR = strip.gain * strip.panR
                let channels = span.voice.channels
                let end = min(k, span.end - frame)
                var i = max(0, span.start - frame)
                while i < end {
                    let src = (frame + i - span.start) * channels
                    mixL[i] += beatClean(beatClean(span.voice.data[src]) * gainL)
                    mixR[i] += beatClean(beatClean(span.voice.data[src + channels - 1]) * gainR)
                    i += 1
                }
            }
            var i = 0
            while i < k {
                mixL[i] *= BeatScheduler.masterGain
                mixR[i] *= BeatScheduler.masterGain
                i += 1
            }
            position += k
            return
        }
        let rowCount = s?.rows.count ?? 0
        let fadingRoom = roomFadeOut > 0
        let roomSend = !fadingRoom && s?.roomActive == true
        var row = 0
        while row < rowCount {
            (rowL + row * BeatMixer.capacity).update(repeating: 0, count: k)
            (rowR + row * BeatMixer.capacity).update(repeating: 0, count: k)
            row += 1
        }
        if fadingRoom || roomSend {
            sendL.update(repeating: 0, count: k)
            sendR.update(repeating: 0, count: k)
        }
        if useDSP {
            delayL.update(repeating: 0, count: k)
            delayR.update(repeating: 0, count: k)
        }
        var i = 0
        while i < voiceCount {
            if mix(&voices[i], from: 0, to: k, s, dsp: useDSP, room: roomSend) {
                i += 1
            } else {
                voiceCount -= 1
                voices[i] = voices[voiceCount]
            }
        }
        if playing, stopping < 0, let s {
            mixAudio(k, s, at: frame)
            audioFadeRemaining = max(0, audioFadeRemaining - k)
            advanceEvents(k, s, useDSP: useDSP, room: roomSend)
        } else if stopping >= 0, let s {
            mixAudio(k, s, at: audioStopFrame, stopping: stopping)
            audioFadeRemaining = max(0, audioFadeRemaining - k)
            audioStopFrame += k
        }
        if let liveAU {
            let renderer = Unmanaged<BeatAURenderUnit>.fromOpaque(liveAU).takeUnretainedValue()
            let transport = auTransport(frame: frame, plan: s)
            if useDSP, liveRow >= 0, liveRow < rowCount {
                let offset = liveRow * BeatMixer.capacity
                renderer.mixLive(k, rowL + offset, rowR + offset, gain: liveGain, transport: transport)
            } else {
                let strip = liveRow >= 0 && liveRow < rowCount ? s?.rows[liveRow] : nil
                renderer.mixLive(k, mixL, mixR, gain: liveGain * (strip?.gain ?? 1),
                                 panL: strip?.panL ?? 1, panR: strip?.panR ?? 1, transport: transport)
            }
        }
        if useDSP, let s {
            processRows(k, s, frame: frame, roomSend: roomSend)
        } else {
            row = 0
            while row < rowCount {
                let l = rowL + row * BeatMixer.capacity, r = rowR + row * BeatMixer.capacity
                var j = 0
                while j < k {
                    rowMeters[row].measure(l[j], r[j])
                    j += 1
                }
                row += 1
            }
        }

        let hasWet: Bool
        if fadingRoom || roomSend, let cL = convL, let cR = convR {
            at_convolver_process(cL, sendL, wetL, k)
            at_convolver_process(cR, sendR, wetR, k)
            hasWet = true
        } else {
            hasWet = false
        }
        if useDSP, let s {
            processMaster(k, s, frame: frame, hasWet: hasWet, fadingRoom: fadingRoom, capture: capture, linearOnly: linearMaster)
        } else {
            if hasWet {
                var j = 0
                while j < k {
                    let g = fadingRoom ? roomFadeGain(at: j) : s?.master.room ?? 0
                    mixL[j] += wetL[j] * g
                    mixR[j] += wetR[j] * g
                    j += 1
                }
            }
            if delayFadeOut > 0 {
                var j = 0
                while j < k {
                    let (l, r) = delaySample(0, 0, plan: BeatDelayPlan())
                    mixL[j] += l
                    mixR[j] += r
                    j += 1
                }
            }
        }
        if fadingRoom, roomFadeOut > 0 {
            roomFadeOut -= k
            if roomFadeOut <= 0 { resetRoom() }
        }
    }

    private func mixAudio(_ count: Int, _ plan: BeatRenderPlan, at frame: Int, stopping: Int? = nil) {
        // The render loop splits DSP blocks at loop wraps. Indexing the source from the transport
        // keeps long clips in phase across seek, resume and repeat without restarting an event voice.
        var clip = 0
        while clip < plan.audio.count {
            let span = plan.audio[clip]
            let end = min(frame + count, span.end)
            var at = max(frame, span.start)
            let left = rowL + span.row * BeatMixer.capacity
            let right = rowR + span.row * BeatMixer.capacity
            while at < end {
                var gain: Float = 1
                if let stopping { gain = Float(max(0, stopping - (at - frame))) / Float(BeatMixer.rampFrames) }
                if audioFadeRemaining > 0, span.start <= audioFadeThrough {
                    gain *= 1 - Float(max(0, audioFadeRemaining - (at - frame))) / Float(BeatMixer.rampFrames)
                }
                let source = (at - span.start) * span.voice.channels
                left[at - frame] += span.voice.data[source] * gain
                right[at - frame] += span.voice.data[source + span.voice.channels - 1] * gain
                at += 1
            }
            clip += 1
        }
    }

    private func roomFadeGain(at frame: Int) -> Float {
        roomFadeLevel * Float(roomFadeOut - frame) * (1 / Float(BeatMixer.rampFrames))
    }

    private mutating func delaySample(_ l: Float, _ r: Float, plan: BeatDelayPlan) -> (Float, Float) {
        if delayFadeOut > 0 {
            let (wetL, wetR) = delayLine.process(0, 0, fadingDelay)
            let gain = delayFadeLevel * Float(delayFadeOut) * (1 / Float(BeatMixer.rampFrames))
            delayFadeOut -= 1
            if delayFadeOut == 0 { resetDelay() }
            return (wetL * gain, wetR * gain)
        }
        return delayLine.process(l, r, plan)
    }

    private func rawKey(_ row: Int, _ index: Int, count: Int) -> Float? {
        guard row >= 0, row < count else { return nil }
        let i = row * BeatMixer.capacity + index
        return max(abs(beatClean(rowL[i])), abs(beatClean(rowR[i])))
    }

    private mutating func processRows(_ k: Int, _ s: BeatRenderPlan, frame: Int, roomSend: Bool) {
        if let effects = s.rowEffects {
            let transport = auTransport(frame: frame, plan: s)
            var row = 0
            while row < s.rows.count {
                BeatAUEffectChain.process(effects[row], frames: k, left: rowL + row * BeatMixer.capacity,
                                          right: rowR + row * BeatMixer.capacity, transport: transport)
                row += 1
            }
        }
        let delaySend = s.delay.frames > 0
        let stepFrames = max(1, s.stepFrames)
        var r = 0
        while r < s.rows.count {
            let strip = s.rows[r]
            let l = rowL + r * BeatMixer.capacity, rr = rowR + r * BeatMixer.capacity
            let dsp = channels + r
            var j = 0
            while j < k {
                let start = frame + j
                let phase = start % Self.dspBlockFrames
                let block = start - phase
                let end = min(k, j + Self.dspBlockFrames - phase)
                dsp.pointee.setEQ(strip, frame: block, step: Double(block) / stepFrames, points: s.points)
                var fader = BeatFaderAutomation(strip, at: Double(start) / stepFrames, points: s.points)
                while j < end {
                    dsp.pointee.configureFader(fader.targets(at: Double(frame + j) / stepFrames))
                    var left = beatClean(l[j]), right = beatClean(rr[j])
                    let key = rawKey(strip.comp.sidechainRow, j, count: s.rows.count)
                    dsp.pointee.process(&left, &right, comp: strip.comp, externalKey: key)
                    let solo = soloGain(r, at: j)
                    left = beatClean(left * dsp.pointee.gainL * solo)
                    right = beatClean(right * dsp.pointee.gainR * solo)
                    rowMeters[r].measure(left, right, reduction: dsp.pointee.reduction)
                    mixL[j] += left
                    mixR[j] += right
                    if roomSend {
                        sendL[j] += left * dsp.pointee.room
                        sendR[j] += right * dsp.pointee.room
                    }
                    if delaySend {
                        delayL[j] += left * dsp.pointee.delay
                        delayR[j] += right * dsp.pointee.delay
                    }
                    j += 1
                }
            }
            r += 1
        }
    }

    private mutating func processMaster(_ k: Int, _ s: BeatRenderPlan, frame: Int, hasWet: Bool, fadingRoom: Bool,
                                        capture: UnsafeMutablePointer<BeatStemGain>?, linearOnly: Bool) {
        let p = s.master
        let stepFrames = max(1, s.stepFrames)
        var j = 0
        while j < k {
            let start = frame + j
            let phase = start % Self.dspBlockFrames
            let block = start - phase
            let end = min(k, j + Self.dspBlockFrames - phase)
            master.setEQ(p, frame: block, step: Double(block) / stepFrames, points: s.points)
            var fader = BeatFaderAutomation(p, at: Double(start) / stepFrames, points: s.points)
            while j < end {
                master.configureFader(fader.targets(at: Double(frame + j) / stepFrames))
                let room = fadingRoom ? roomFadeGain(at: j) : master.room
                let (echoL, echoR) = delaySample(delayL[j] * master.delay, delayR[j] * master.delay, plan: s.delay)
                var l = mixL[j] + echoL
                var r = mixR[j] + echoR
                if hasWet {
                    l += wetL[j] * room
                    r += wetR[j] * room
                }
                l = beatClean(l * BeatScheduler.masterGain * master.gainL)
                r = beatClean(r * BeatScheduler.masterGain * master.gainR)
                master.processEQ(&l, &r)
                if !linearOnly && s.masterEffect == nil {
                    let key = rawKey(p.comp.sidechainRow, j, count: s.rows.count)
                    let gain = master.processCompressor(&l, &r, plan: p.comp, externalKey: key)
                    if let capture { capture[j] = BeatStemGain(left: gain, right: gain) }
                    masterMeter.reductionDB = max(masterMeter.reductionDB, master.reduction)
                }
                mixL[j] = l
                mixR[j] = r
                j += 1
            }
        }
        if let effect = s.masterEffect {
            BeatAUEffectChain.process(effect, frames: k, left: mixL, right: mixR, transport: auTransport(frame: frame, plan: s))
            if !linearOnly {
                var i = 0
                while i < k {
                    let key = rawKey(p.comp.sidechainRow, i, count: s.rows.count)
                    var left = beatClean(mixL[i]), right = beatClean(mixR[i])
                    let gain = master.processCompressor(&left, &right, plan: p.comp, externalKey: key)
                    mixL[i] = left
                    mixR[i] = right
                    if let capture { capture[i] = BeatStemGain(left: gain, right: gain) }
                    masterMeter.reductionDB = max(masterMeter.reductionDB, master.reduction)
                    i += 1
                }
            }
        }
    }

    private func auTransport(frame: Int, plan: BeatRenderPlan?) -> BeatAUTransport {
        BeatAUTransport(frame: frame, stepFrames: plan?.stepFrames ?? BeatScheduler.stepFrames(tempo: 90),
                        playing: playing && stopping < 0, recording: midiRecording, loop: loop)
    }

    private mutating func advanceEvents(_ k: Int, _ s: BeatRenderPlan, useDSP: Bool, room: Bool) {
        var offset = 0
        while offset < k {
            if let l = loop, !l.contains(position) {
                position = l.lowerBound
                loopWrapped = false
                cursor = s.firstEvent(atOrAfter: position)
            }
            var end = position + (k - offset)
            if let l = loop { end = min(end, l.upperBound) }
            guard end > position else { break }
            while cursor < s.events.count, s.events[cursor].frame < end {
                let e = s.events[cursor]
                cursor += 1
                var at = offset + e.frame - position
                if position < retimeUntil {
                    if heardDuringRetime(e.identity) { continue }
                    if e.frame < position {
                        guard e.frame >= retimeFrom else { continue }
                        at = offset
                    }
                } else if e.frame < position {
                    continue
                }
                var voice = BeatVoice(e, s.voices[Int(e.voice)], snapshotID: s.id)
                if mix(&voice, from: at, to: k, s, dsp: useDSP, room: room) { addVoice(voice) }
            }
            offset += end - position
            position = end
            if let l = loop, position >= l.upperBound {
                fadeAudioOut(s, at: position)
                fadeAudioIn(at: l.lowerBound, includeStart: true)
                position = l.lowerBound
                loopWrapped = true
                retimeUntil = 0
                cursor = s.firstEvent(atOrAfter: position)
            } else if !useDSP, loop == nil, position >= s.totalFrames {
                ended = true
                stopAll()
                return
            }
        }
    }

    private func soloGain(_ r: Int, at frame: Int) -> Float {
        let start = rowGain[r], target = rowGainTarget[r]
        if start == target { return target }
        let delta = Float(frame + 1) * (1 / Float(BeatMixer.soloRampFrames))
        return target > start ? min(target, start + delta) : max(target, start - delta)
    }

    private func mix(_ v: inout BeatVoice, from: Int, to: Int, _ s: BeatRenderPlan?, dsp: Bool, room: Bool) -> Bool {
        let row = Int(v.row)
        let validRow = row >= 0 && row < BeatMixer.maxRows
        let scratch = validRow && row < (s?.rows.count ?? 0)
        let raw = dsp && scratch
        let roomCoeff: Float
        if raw || !room { roomCoeff = 0 }
        else if scratch { roomCoeff = s?.rows[row].room ?? 0 }
        else { roomCoeff = v.orphanRoom }
        let delayCoeff = dsp && !scratch && (s?.delay.frames ?? 0) > 0 ? v.orphanDelay : 0
        let rawGain = raw ? v.dryGain : nil
        let offset = row * BeatMixer.capacity
        var j = from
        while j < to {
            if v.pos >= v.frames || v.rampOut == 0 { return false }
            var g: Float = validRow && !raw ? soloGain(row, at: j) : 1
            if v.rampIn > 0 {
                g *= 1 - Float(v.rampIn) / Float(BeatMixer.rampFrames)
                v.rampIn -= 1
            }
            if v.rampOut > 0 {
                g *= Float(v.rampOut) / Float(BeatMixer.rampFrames)
                v.rampOut -= 1
            }
            if v.faderRamp > 0 {
                v.gainL += (v.targetL - v.gainL) / Float(v.faderRamp)
                v.gainR += (v.targetR - v.gainR) / Float(v.faderRamp)
                v.faderRamp -= 1
            }
            let gainL = rawGain ?? v.gainL
            let gainR = rawGain ?? v.gainR
            let l: Float, r: Float
            if v.channels == 2 {
                l = beatClean(v.data[2 * v.pos] * gainL * g)
                r = beatClean(v.data[2 * v.pos + 1] * gainR * g)
            } else {
                let x = v.data[v.pos] * g
                l = beatClean(x * gainL)
                r = beatClean(x * gainR)
            }
            if scratch {
                rowL[offset + j] += l
                rowR[offset + j] += r
            }
            if !raw {
                mixL[j] += l
                mixR[j] += r
            }
            if roomCoeff > 0 {
                sendL[j] += l * roomCoeff
                sendR[j] += r * roomCoeff
            }
            if delayCoeff > 0 {
                delayL[j] += l * delayCoeff
                delayR[j] += r * delayCoeff
            }
            v.pos += 1
            j += 1
        }
        return v.pos < v.frames && v.rampOut != 0
    }
}

/// A peak limiter that looks 5 ms ahead: the gain drops before a peak arrives (0.5 ms smoothing) and comes back
/// over 120 ms, so peaks are turned down, never cut off. Output is delayed by the lookahead. Per sample, so the
/// result does not depend on how the audio is cut into buffers.
struct Limiter: ~Copyable {
    static let lookahead = 240
    static let ceiling: Float = 0.891   // -1 dBFS
    /// 0.5 ms: within the 5 ms lookahead the gain is all the way down when the peak arrives (1 ms left a few
    /// hundred samples a hair over, cut by the safety clamp)
    private let attack = Float(exp(-1 / (0.0005 * BeatVoices.sampleRate)))
    private let release = Float(exp(-1 / (0.12 * BeatVoices.sampleRate)))
    /// The delay line: what comes out was put in exactly `lookahead` samples before.
    private let ringL = UnsafeMutablePointer<Float>.allocate(capacity: lookahead)
    private let ringR = UnsafeMutablePointer<Float>.allocate(capacity: lookahead)
    /// Sliding minimum of the needed gain over the last lookahead + 1 samples (a monotonic queue).
    private let qIndex = UnsafeMutablePointer<Int>.allocate(capacity: lookahead + 2)
    private let qValue = UnsafeMutablePointer<Float>.allocate(capacity: lookahead + 2)
    private var qHead = 0, qCount = 0
    private var gain: Float = 1
    private var n = 0
    private var currentCeiling: Float?

    init() {
        ringL.initialize(repeating: 0, count: Self.lookahead)
        ringR.initialize(repeating: 0, count: Self.lookahead)
        qIndex.initialize(repeating: 0, count: Self.lookahead + 2)
        qValue.initialize(repeating: 1, count: Self.lookahead + 2)
    }

    deinit {
        ringL.deallocate()
        ringR.deallocate()
        qIndex.deallocate()
        qValue.deallocate()
    }

    mutating func reset() {
        ringL.update(repeating: 0, count: Self.lookahead)
        ringR.update(repeating: 0, count: Self.lookahead)
        qHead = 0; qCount = 0; gain = 1; n = 0
        currentCeiling = nil
    }

    mutating func process(_ l: inout Float, _ r: inout Float, ceiling targetCeiling: Float = Self.ceiling,
                          outputGain: UnsafeMutablePointer<BeatStemGain>? = nil) {
        let ceiling = beatFollow(currentCeiling ?? targetCeiling, targetCeiling)
        currentCeiling = ceiling
        // the window is the sample going out (put in `lookahead` ago) through the one coming in
        let size = Self.lookahead + 1
        let peak = max(abs(l), abs(r))
        let need: Float = peak > ceiling ? ceiling / peak : 1
        // the queue holds increasing gains; drop the ones this sample beats, and the ones out of the window
        let cap = Self.lookahead + 2
        while qCount > 0, qValue[(qHead + qCount - 1) % cap] >= need { qCount -= 1 }
        qIndex[(qHead + qCount) % cap] = n
        qValue[(qHead + qCount) % cap] = need
        qCount += 1
        while qCount > 0, qIndex[qHead] <= n - size { qHead = (qHead + 1) % cap; qCount -= 1 }
        let target = qValue[qHead]
        gain = target < gain ? target + (gain - target) * attack : target + (gain - target) * release
        let slot = n % Self.lookahead
        let outL = ringL[slot], outR = ringR[slot]
        ringL[slot] = l
        ringR[slot] = r
        let limitedL = outL * gain, limitedR = outR * gain
        l = max(-ceiling, min(ceiling, limitedL))
        r = max(-ceiling, min(ceiling, limitedR))
        if let outputGain {
            // Include the per-channel safety clamp if the lookahead gain has not settled in time.
            outputGain.pointee.left *= l == limitedL ? gain : ceiling / abs(outL)
            outputGain.pointee.right *= r == limitedR ? gain : ceiling / abs(outR)
        }
        n += 1
    }
}

/// The beat's output: an AVAudioSourceNode on its own engine, made on the first sound (opening a beat binds no
/// device, as the song Player does).
final class BeatPlayer {
    let mixer = BeatMixer()
    var headless = false
    private var engine: AVAudioEngine?
    private var node: AVAudioSourceNode?
    private var sink: AVAudioSinkNode?
    private(set) var capture: BeatCaptureInput?
    var inputInterrupted: (() -> Void)?
    private var observer: NSObjectProtocol?

    private func ensureEngine() {
        guard engine == nil else { if !(engine?.isRunning ?? false) { try? engine?.start() }; return }
        let fmt = AVAudioFormat(standardFormatWithSampleRate: BeatMixer.sampleRate, channels: 2)!
        let realtime = mixer.realtime
        let n = AVAudioSourceNode(format: fmt) { _, time, frameCount, abl -> OSStatus in
            let b = UnsafeMutableAudioBufferListPointer(abl)
            guard b.count >= 2, let l = b[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = b[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let host = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : 0
            realtime.render(Int(frameCount), l, r, host: host)
            return noErr
        }
        let e = AVAudioEngine()
        e.attach(n)
        e.connect(n, to: e.mainMixerNode, format: fmt)
        #if DEBUG || AFTERTAKE_TESTHOOKS
        if ProcessInfo.processInfo.environment["AFTERTAKE_SILENT"] == "1" { e.mainMixerNode.outputVolume = 0 }   // scripted run
        #endif
        e.prepare()
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e,
                                                          queue: .main) { [weak self] _ in
            guard let self else { return }
            let interrupted = self.capture != nil
            if interrupted { self.removeInput() }
            let was = self.mixer.restartAfterDeviceChange()
            try? self.engine?.start()
            if was { self.mixer.play() }
            if interrupted { self.inputInterrupted?() }
        }
        node = n
        engine = e
        try? e.start()
    }

    func play(countInBars: Int = 0, recording: Bool = false, midi: Bool = false) {
        if !headless { ensureEngine() }
        mixer.play(countInBars: countInBars, recording: recording, midi: midi)
    }

    func inputFormat() throws -> AVAudioFormat {
        ensureEngine()
        guard let node = engine?.inputNode else { throw BeatAudioError.noInput }
        let format = node.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0, format.commonFormat == .pcmFormatFloat32 else {
            throw BeatAudioError.noInput
        }
        return format
    }

    var inputLatency: Double {
        guard let input = engine?.inputNode else { return 0 }
        return max(input.latency, input.presentationLatency)
    }
    var outputLatency: Double { engine?.outputNode.presentationLatency ?? 0 }

    func installInput(_ input: BeatCaptureInput, format: AVAudioFormat) throws {
        guard let engine else { throw BeatAudioError.noInput }
        engine.stop()
        removeInput()
        let context = input.state
        let sink = AVAudioSinkNode { time, frames, buffers in
            let host = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : mach_absolute_time()
            context.pointee.receive(host, frames: Int(frames), list: buffers)
            return noErr
        }
        engine.attach(sink)
        engine.connect(engine.inputNode, to: sink, format: format)
        self.sink = sink
        capture = input
        mixer.setCaptureInput(input)
        do { try engine.start() }
        catch {
            removeInput()
            try? engine.start()
            throw error
        }
    }

    func removeInput(restart: Bool = false) {
        guard let sink else { return }
        engine?.stop()
        mixer.setCaptureInput(nil)
        engine?.disconnectNodeInput(sink)
        engine?.detach(sink)
        self.sink = nil
        capture = nil
        if restart { try? engine?.start() }
    }
    func pause() { mixer.pause(rewindFrames: headless ? 0 : Int(latency * BeatMixer.sampleRate)) }
    func audition(_ v: VoiceBuffer, gain: Float, row: Int16 = -1, liveID: Int = 0) {
        if !headless { ensureEngine() }
        mixer.audition(v, gain: gain, row: row, liveID: liveID)
    }

    func setLiveInstrument(_ renderer: BeatAURenderUnit?, row: Int = -1, gain: Float = 1) {
        if renderer != nil, !headless { ensureEngine() }
        mixer.setLiveInstrument(renderer, row: row, gain: gain)
    }

    /// Seconds between the frame being rendered and the speakers: the device's latency and the limiter's.
    var latency: Double {
        (engine?.outputNode.presentationLatency ?? 0) + Double(Limiter.lookahead) / BeatMixer.sampleRate
    }

    func shutDown() {
        mixer.pause()
        engine?.stop()
        mixer.setLiveInstrument(nil, row: -1, gain: 1)
        removeInput()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine = nil
        node = nil
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine?.stop()
    }
}
