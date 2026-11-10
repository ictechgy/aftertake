import AVFoundation
import Foundation
import os

/// One AVAudioSourceNode reads every source at the same frame, so A/B switches are sample-locked.
/// Source switches and loop wraps use short linear crossfades on the render thread.
final class Player {
    static let slotCount = 10   // 0 = original, 1...9 = candidate slots

    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode!
    private let state = RenderState()
    let sampleRate: Double
    let channels: Int

    init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = max(1, min(2, channels))
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(self.channels))!
        let st = state
        node = AVAudioSourceNode(format: fmt) { _, _, frameCount, abl -> OSStatus in
            st.render(Int(frameCount), UnsafeMutableAudioBufferListPointer(abl))
            return noErr
        }
        state.fadeFrames = max(1, Int(sampleRate * 0.005))
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        engine.prepare()
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                               queue: .main) { [weak self] _ in
            guard let self else { return }
            // output device changed: the engine stopped itself; restart if we were playing
            if self.isPlaying { try? self.engine.start() }
        }
    }

    deinit { engine.stop() }

    // MARK: control (main thread)

    func setSource(_ slot: Int, _ pcm: PCM?) {
        var old: PCM? = pcm
        state.with { s in
            swap(&old, &s.sources[slot])
            s.recomputeLength()
        }
        old = nil   // the replaced mapping is released here, outside the lock
    }

    func source(_ slot: Int) -> PCM? { state.with { $0.sources[slot] } }

    var isPlaying: Bool { state.with { $0.playing } }

    func play() {
        if !engine.isRunning { try? engine.start() }
        state.with {
            if $0.position >= $0.length, $0.loop == nil { $0.position = 0 }
            $0.playing = true
        }
    }

    /// Stops where the listener is (the render position minus output latency), so play resumes there.
    func pause() {
        let lat = Int(engine.outputNode.presentationLatency * sampleRate)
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

    /// Switch what is heard. Crossfades over 5 ms; returns false when that slot has no audio.
    @discardableResult
    func setActive(_ slot: Int) -> Bool {
        state.with { s in
            guard s.sources[slot] != nil else { return false }
            if slot != s.active {
                s.previous = s.active
                s.active = slot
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

    /// Seconds of the audio now leaving the speakers (render position minus output latency).
    var currentTime: Double {
        let lat = Int(engine.outputNode.presentationLatency * sampleRate)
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

        mutating func recomputeLength() {
            var m = 0
            for src in sources { if let f = src?.frames, f > m { m = f } }
            length = m
        }
        mutating func cancelFade() { fadeLeft = 0 }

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
        let cur = s.sources[s.active], prev = s.sources[s.previous]
        let gCur = s.gains[s.active], gPrev = s.gains[s.previous]
        let F = s.fadeFrames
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
                var v = Self.value(cur, s.position, c) * gCur
                if seamMix > 0 { v = v * (1 - seamMix) + Self.value(cur, seamFrame, c) * gCur * seamMix }
                if fade > 0 {
                    var pv = Self.value(prev, s.position, c) * gPrev
                    if seamMix > 0 { pv = pv * (1 - seamMix) + Self.value(prev, seamFrame, c) * gPrev * seamMix }
                    v = v * (1 - fade) + pv * fade
                }
                if c == 0 { p0[i] = v } else { p1[i] = v }
            }
            if s.fadeLeft > 0 { s.fadeLeft -= 1 }
            s.position += 1
        }
    }
}
