import AVFoundation
import Foundation
import os

/// One AVAudioSourceNode reads every source at the same frame, so A/B switches are sample-locked.
/// Source switches and loop wraps use short linear crossfades on the render thread.
/// What is heard is a "tap": a slot 0...14, or `removed(slot)` = 15...29, the slot's reference minus the slot at
/// its natural level: what a fix took out of the original, or what a codec changed in the 완성본.
final class Player {
    /// 0 = original, 1...9 = candidate slots (the number keys), 10 = a fixed version without a key, loaded
    /// when its row is clicked, 11 = the 완성본 (the chosen fixes together, song pass and loudness),
    /// 12...14 = the 완성본 through streaming codecs (코덱 미리듣기).
    static let slotCount = 15
    static let spareSlot = 10
    static let masterSlot = 11
    static let codecSlots = 12...14
    static func removed(_ slot: Int) -> Int { slot + slotCount }
    static func isCodec(_ slot: Int) -> Bool { codecSlots.contains(slot) }
    /// What a slot is heard against (the other side of `, and what its difference is taken from): the 완성본
    /// for a codec version, the original for everything else.
    static func reference(of slot: Int) -> Int { isCodec(slot) ? masterSlot : 0 }
    /// Whether a tap reads a slot (a difference tap reads its slot and that slot's reference).
    static func uses(_ tap: Int, _ slot: Int) -> Bool {
        tap < slotCount ? tap == slot : (tap - slotCount == slot || reference(of: tap - slotCount) == slot)
    }

    /// Made on the first play: until then nothing holds the output device (opening a project, or a test that
    /// makes many models, never binds one; binding while earlier engines tear down can stall in coreaudiod).
    private var engine: AVAudioEngine?
    private var node: AVAudioSourceNode!
    private let format: AVAudioFormat
    /// 이 대역만 듣기: two high-passes at the band's bottom and two low-passes at its top (24 dB/octave each
    /// side), bypassed unless a band is soloed.
    private let eq = AVAudioUnitEQ(numberOfBands: 4)
    /// 재생 속도: slower without lowering the pitch. Bypassed at 1×, so normal playback stays sample-exact.
    private let timePitch = AVAudioUnitTimePitch()
    private let state = RenderState()
    let sampleRate: Double
    let channels: Int

    init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = max(1, min(2, channels))
        format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(self.channels))!
        let st = state
        node = AVAudioSourceNode(format: format) { _, _, frameCount, abl -> OSStatus in
            st.render(Int(frameCount), UnsafeMutableAudioBufferListPointer(abl))
            return noErr
        }
        state.fadeFrames = max(1, Int(sampleRate * 0.005))
        for (i, b) in eq.bands.enumerated() {
            b.filterType = i < 2 ? .highPass : .lowPass
            b.bypass = true
        }
        timePitch.bypass = true
    }

    deinit { engine?.stop() }

    private func makeEngine() -> AVAudioEngine {
        if let engine { return engine }
        let e = AVAudioEngine()
        e.attach(node)
        e.attach(eq)
        e.attach(timePitch)
        e.connect(node, to: timePitch, format: format)
        e.connect(timePitch, to: eq, format: format)
        e.connect(eq, to: e.mainMixerNode, format: format)
        e.prepare()
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e,
                                               queue: .main) { [weak self] _ in
            guard let self else { return }
            // output device changed: the engine stopped itself; restart if we were playing
            if self.isPlaying { try? self.engine?.start() }
        }
        engine = e
        return e
    }

    /// Source frames between the render position and the speakers: the output latency, scaled by the speed
    /// (at half speed the output's latency covers half as much of the song).
    /// The time-stretch unit buffers audio of its own when it is on; that is counted too.
    private var latencyFrames: Int {
        let out = (engine?.outputNode.presentationLatency ?? 0) + (timePitch.bypass ? 0 : timePitch.latency)
        return Int(out * sampleRate * Double(rate))
    }

    /// Playback speed (0.5, 0.75, 1). The pitch stays.
    var rate: Float {
        get { timePitch.bypass ? 1 : timePitch.rate }
        set {
            let r = min(1, max(0.25, newValue))
            timePitch.rate = r
            timePitch.bypass = r == 1
        }
    }

    // MARK: control (main thread)

    func setSource(_ slot: Int, _ pcm: PCM?) {
        var old: PCM? = pcm
        state.with { s in s.replaceSource(slot, &old) }
        old = nil   // the replaced mapping is released here, outside the lock
    }

    func source(_ slot: Int) -> PCM? { state.with { $0.sources[slot] } }

    /// Hear only `band` (Hz), or everything with nil.
    func setBand(_ band: ClosedRange<Double>?) {
        let nyquist = Float(sampleRate / 2 * 0.95)
        for (i, b) in eq.bands.enumerated() {
            guard let band else { b.bypass = true; continue }
            // at the engine's 1/6-octave edges, so the band itself is not turned down (each section is -3 dB
            // at its frequency, two together -6 dB)
            let edge = pow(2.0, 1.0 / 6)
            b.frequency = min(nyquist, max(20, Float(i < 2 ? band.lowerBound / edge : band.upperBound * edge)))
            b.bypass = false
        }
    }

    var soloedBand: ClosedRange<Double>? {
        guard let lo = eq.bands.first, !lo.bypass, let hi = eq.bands.last else { return nil }
        let edge = pow(2.0, 1.0 / 6)
        return Double(lo.frequency) * edge...Double(hi.frequency) / edge
    }

    var isPlaying: Bool { state.with { $0.playing } }

    func play() {
        let e = makeEngine()
        if !e.isRunning { try? e.start() }
        state.with {
            if $0.position >= $0.length, $0.loop == nil { $0.position = 0 }
            $0.playing = true
        }
    }

    /// Stops where the listener is (the render position minus output latency), so play resumes there.
    func pause() {
        let lat = latencyFrames
        state.with { s in
            guard s.playing else { return }
            s.playing = false
            s.position = s.heard(latency: lat)
        }
    }

    func seek(_ seconds: Double) {
        let f = max(0, Int(seconds * sampleRate))
        state.with { $0.position = f; $0.cancelFade() }
    }

    /// Switch what is heard (a slot, or `removed(slot)`). Crossfades over 5 ms; false when there is no audio.
    @discardableResult
    func setActive(_ tap: Int) -> Bool {
        state.with { s in
            guard s.has(tap) else { return false }
            if tap != s.active {
                s.previous = s.active
                s.active = tap
                s.fadeLeft = s.fadeFrames
            }
            return true
        }
    }

    var active: Int { state.with { $0.active } }

    func setLoop(_ range: ClosedRange<Double>?) {
        state.with { s in
            if let r = range, r.upperBound - r.lowerBound > 0.02 {
                let a = Int(r.lowerBound * sampleRate), b = Int(r.upperBound * sampleRate)
                s.loop = a..<b
                if s.position < a || s.position >= b { s.position = a }
            } else {
                s.loop = nil
            }
        }
    }

    func setGain(_ slot: Int, _ gain: Float) { state.with { $0.gains[slot] = gain } }

    // MARK: stems (악기별 듣기)
    static let stemCount = 13

    func setStem(_ i: Int, _ pcm: PCM?) {
        var old: PCM? = pcm
        state.with { swap(&old, &$0.stems[i]) }
        old = nil
    }

    func stem(_ i: Int) -> PCM? { state.with { $0.stems[i] } }

    /// What is heard becomes `base · tap + Σ coef[i] · stem[i]`. Normal: base 1, all 0. Hearing some parts
    /// (만 듣기, or every part but some for 빼기): base 0, those parts 1. Changes glide over 5 ms.
    /// A removed tap (what a fix took out) is never mixed with stems.
    func setStemMix(base: Float, coefs: [Float]) {
        state.with { s in
            s.baseTarget = base
            for i in 0..<Player.stemCount { s.coefTarget[i] = i < coefs.count ? coefs[i] : 0 }
        }
    }

    /// Seconds of the audio now leaving the speakers (render position minus output latency).
    var currentTime: Double {
        let lat = latencyFrames
        let pos = state.with { s in s.playing ? s.heard(latency: lat) : s.position }
        return Double(pos) / sampleRate
    }
}

/// Everything the render thread touches. Guarded by an unfair lock held only for short updates.
final class RenderState {
    struct S {
        var sources = [PCM?](repeating: nil, count: Player.slotCount)
        var gains = [Float](repeating: 1, count: Player.slotCount)
        var active = 0
        var previous = 0
        var fadeLeft = 0
        var fadeFrames = 240
        var playing = false
        var position = 0
        var length = 0
        var loop: Range<Int>?
        var stems = [PCM?](repeating: nil, count: Player.stemCount)
        var base: Float = 1, baseTarget: Float = 1
        var coef = [Float](repeating: 0, count: Player.stemCount)
        var coefTarget = [Float](repeating: 0, count: Player.stemCount)
        var stemsActive: Bool { base != 1 || baseTarget != 1 || coef.contains { $0 != 0 } || coefTarget.contains { $0 != 0 } }

        mutating func recomputeLength() {
            var m = 0
            for src in sources { if let f = src?.frames, f > m { m = f } }
            length = m
        }
        mutating func cancelFade() { fadeLeft = 0 }

        /// A slot's audio replaced. A fade still reading it on the way out would mix the old pair's other half
        /// with the new audio (a paused difference resumed into +0.6, Codex), so that fade ends here. A slot
        /// emptied keeps its fade: its outgoing tap is silence, and the switch fades in from there.
        mutating func replaceSource(_ slot: Int, _ pcm: inout PCM?) {
            let replacing = pcm != nil
            swap(&pcm, &sources[slot])
            if replacing, fadeLeft > 0, Player.uses(previous, slot) { fadeLeft = 0 }
            recomputeLength()
        }

        func has(_ tap: Int) -> Bool {
            if tap < Player.slotCount { return sources[tap] != nil }
            let slot = tap - Player.slotCount
            return slot > 0 && slot < Player.slotCount && sources[Player.reference(of: slot)] != nil && sources[slot] != nil
        }

        /// The tap as `a * gain - b`: a slot is (source, its gain, nil); removed is (its reference, 1, the slot):
        /// the original minus a candidate, or the 완성본 minus a codec version.
        func parts(_ tap: Int) -> (PCM?, Float, PCM?) {
            if tap < Player.slotCount { return (sources[tap], gains[tap], nil) }
            // a removed tap whose candidate was just cleared is silence, so the switch away fades in
            // instead of jumping from the quiet removed sound to the full original
            // and one whose reference is gone (a 완성본 being replaced) is silence too, not the slot upside down
            let slot = tap - Player.slotCount
            guard let cand = sources[slot], let ref = sources[Player.reference(of: slot)] else { return (nil, 1, nil) }
            return (ref, 1, cand)
        }

        /// The frame now audible: render position minus `latency`, wrapped into the loop however short it is.
        func heard(latency: Int) -> Int {
            let p = position - latency
            if let l = loop, l.count > 0, p < l.lowerBound {
                let k = (p - l.lowerBound) % l.count
                return l.lowerBound + (k < 0 ? k + l.count : k)
            }
            return max(0, p)
        }
    }

    private var lock = os_unfair_lock()
    private var s = S()

    var fadeFrames: Int {
        get { with { $0.fadeFrames } }
        set { with { $0.fadeFrames = newValue } }
    }

    @discardableResult
    func with<T>(_ body: (inout S) -> T) -> T {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return body(&s)
    }

    @inline(__always)
    private static func value(_ src: PCM?, _ frame: Int, _ ch: Int) -> Float {
        guard let p = src, frame >= 0, frame < p.frames else { return 0 }
        return p.sample(frame, ch)
    }

    @inline(__always)
    private static func tapValue(_ t: (PCM?, Float, PCM?), _ frame: Int, _ ch: Int) -> Float {
        let v = value(t.0, frame, ch) * t.1
        return t.2 == nil ? v : v - value(t.2, frame, ch)
    }

    func render(_ n: Int, _ out: UnsafeMutableAudioBufferListPointer) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let chans = out.count
        guard s.playing, s.length > 0 else {
            for b in out { memset(b.mData, 0, Int(b.mDataByteSize)) }
            return
        }
        // no allocation on the render thread: at most two output channels
        let p0 = out[0].mData!.assumingMemoryBound(to: Float.self)
        let p1 = chans > 1 ? out[1].mData!.assumingMemoryBound(to: Float.self) : p0
        let cur = s.parts(s.active), prev = s.parts(s.previous)
        let F = s.fadeFrames
        // stems mix into what is heard, except a removed tap (and a fade from or to one stays plain too; once the
        // fade is over, the removed tap it came from no longer matters)
        let mixStems = s.stemsActive && s.active < Player.slotCount && (s.fadeLeft == 0 || s.previous < Player.slotCount)
        let step = 1 / Float(F)
        @inline(__always) func glide(_ v: inout Float, _ t: Float) {
            if v < t { v = min(t, v + step) } else if v > t { v = max(t, v - step) }
        }
        func glideStems() {
            glide(&s.base, s.baseTarget)
            for k in 0..<Player.stemCount where s.coef[k] != s.coefTarget[k] { glide(&s.coef[k], s.coefTarget[k]) }
        }
        for i in 0..<n {
            if let l = s.loop, s.position >= l.upperBound {
                // the seam below already played the loop's first F frames under the tail
                s.position = l.lowerBound + (l.count > 4 * F ? F : 0)
            }
            if s.loop == nil, s.position >= s.length {
                s.playing = false
                p0[i] = 0; p1[i] = 0
                continue
            }
            // loop seam: over the last F frames, crossfade into the loop's first F frames (works from 0 s too)
            var seamMix: Float = 0
            var seamFrame = 0
            if let l = s.loop, l.count > 4 * F, s.position >= l.upperBound - F {
                let k = s.position - (l.upperBound - F)
                seamMix = Float(k + 1) / Float(F + 1)
                seamFrame = l.lowerBound + k
            }
            let fade: Float = s.fadeLeft > 0 ? Float(s.fadeLeft) / Float(F) : 0
            for c in 0..<min(chans, 2) {
                var v = Self.tapValue(cur, s.position, c)
                if seamMix > 0 { v = v * (1 - seamMix) + Self.tapValue(cur, seamFrame, c) * seamMix }
                if fade > 0 {
                    var pv = Self.tapValue(prev, s.position, c)
                    if seamMix > 0 { pv = pv * (1 - seamMix) + Self.tapValue(prev, seamFrame, c) * seamMix }
                    v = v * (1 - fade) + pv * fade
                }
                if mixStems {
                    v *= s.base
                    for k in 0..<Player.stemCount where s.coef[k] != 0 {
                        v += s.coef[k] * Self.value(s.stems[k], s.position, c)
                    }
                    v = max(-1, min(1, v))   // level-matched stems added up can pass full scale
                }
                if c == 0 { p0[i] = v } else { p1[i] = v }
            }
            if mixStems { glideStems() }
            if s.fadeLeft > 0 { s.fadeLeft -= 1 }
            s.position += 1
        }
    }
}
