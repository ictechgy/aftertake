import AVFoundation
import Foundation
import os

/// Plays a beat: the sounds of a snapshot start at their frames and ring for as long as they last, through a bar
/// line, a section loop's wrap or an edit (2026-11-25). Nothing is synthesized here: every sound was made before.
/// A loop wraps at its exact frame (the song Player's 10 ms seam would pull each downbeat early), starting and
/// stopping fade over 10 ms, and a smooth lookahead limiter turns peaks down instead of clipping them.
/// The same code renders the export, so the file Suno gets is the beat as it was heard.
final class BeatMixer {
    static let sampleRate = BeatVoices.sampleRate
    static let rampFrames = Int(sampleRate * 0.010)
    static let capacity = 4096
    static let maxVoices = 256
    static let maxRows = 64

    struct Voice {
        var data: UnsafePointer<Float>
        var frames: Int
        var channels: Int
        var pos: Int
        var gainL: Float
        var gainR: Float
        var row: Int16
        /// The snapshot that holds the sound (-1: an audition sound the mixer holds).
        var snap: Int
        /// Frames of fade-in left (a sound that was already ringing where playback starts).
        var rampIn: Int
        /// Frames of fade-out left; -1 while not stopping.
        var rampOut: Int
    }

    private var lock = os_unfair_lock()
    private var snap: BeatSnapshot?
    private var retired: [BeatSnapshot] = []
    private var auditions: [VoiceBuffer] = []
    private let voices = UnsafeMutablePointer<Voice>.allocate(capacity: maxVoices)
    private var voiceCount = 0
    private let rowGain = UnsafeMutablePointer<Float>.allocate(capacity: maxRows)
    private let mixL = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let mixR = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private var limiter = Limiter()

    private(set) var playing = false
    /// The next frame of the beat to render.
    private var position = 0
    private var cursor = 0
    private var loop: Range<Int>?
    /// A pause in progress: frames left of the fade-out, then everything stops.
    private var stopping = -1
    /// Playback reached the end by itself (read and cleared by the main thread).
    private var ended = false
    /// After swing or humanize changed while playing: the hits heard just before the change (row and 16th), and
    /// the frames around the play head where a hit may have moved across it (it plays once, not twice or never).
    private var retimeHeard = Set<Int64>()
    private var retimeFrom = 0
    private var retimeUntil = 0

    init() {
        rowGain.initialize(repeating: 1, count: Self.maxRows)
    }

    deinit {
        voices.deallocate(); rowGain.deallocate(); mixL.deallocate(); mixR.deallocate()
    }

    @discardableResult
    private func with<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return body()
    }

    // MARK: control (main thread)

    /// A new snapshot. `remap` moves the play head and the loop when the time base changed (tempo, swing, bars
    /// added before it): what was ringing goes on with the sounds it had.
    /// `retimed`: only swing or humanize changed, so hits near the play head may have moved across it.
    func install(_ s: BeatSnapshot, remap: ((Int) -> Int)? = nil, loop newLoop: Range<Int>?? = nil, retimed: Bool = false) {
        with {
            let old = snap
            if let old { retired.append(old) }
            snap = s
            if let remap { position = max(0, remap(position)) }
            if let newLoop { loop = newLoop.flatMap { $0.count > Self.rampFrames ? $0 : nil } }
            if let l = loop, !l.contains(position), playing {
                // the loop moved away from the play head: the same 10 ms change of place as a seek (Grok)
                position = l.lowerBound
                if stopping < 0 {
                    for i in 0..<voiceCount where voices[i].snap >= 0 && voices[i].rampOut < 0 { voices[i].rampOut = Self.rampFrames }
                    startRinging(s, from: position)
                }
                cursor = s.firstEvent(atOrAfter: position)
                return
            }
            if retimed, playing, let old {
                let window = Int(s.stepFrames * 2)   // swing moves a hit up to half a 16th, humanize 6 ms
                retimeFrom = max(0, position - window)
                retimeUntil = position + window
                var heard = Set<Int64>()
                var i = old.firstEvent(atOrAfter: retimeFrom)
                while i < old.events.count, old.events[i].frame < position { heard.insert(old.events[i].identity); i += 1 }
                retimeHeard = heard
                cursor = s.firstEvent(atOrAfter: retimeFrom)
            } else {
                retimeUntil = 0
                cursor = s.firstEvent(atOrAfter: position)
            }
        }
    }

    var snapshot: BeatSnapshot? { with { snap } }

    func play() {
        with {
            guard let s = snap else { return }
            if position >= s.lengthFrames && loop == nil { position = 0 }
            if let l = loop, !l.contains(position) { position = l.lowerBound }
            stopping = -1
            if !playing { limiter.reset() }
            playing = true
            ended = false
            retimeUntil = 0
            startRinging(s, from: position)
            cursor = s.firstEvent(atOrAfter: position)
        }
    }

    func pause() {
        with {
            guard playing else { return }
            stopping = Self.rampFrames
            for i in 0..<voiceCount where voices[i].rampOut < 0 { voices[i].rampOut = Self.rampFrames }
        }
    }

    /// Move the play head, and with `newLoop` change the loop in the same step. Playing, what rings fades out
    /// over 10 ms while the new place comes in.
    func seek(_ frame: Int, loop newLoop: Range<Int>?? = nil) {
        with {
            if let newLoop { loop = newLoop.flatMap { $0.count > Self.rampFrames ? $0 : nil } }
            retimeUntil = 0
            var f = max(0, frame)
            if let l = loop, !l.contains(f) { f = l.lowerBound }
            if playing && stopping < 0 {
                for i in 0..<voiceCount where voices[i].snap >= 0 && voices[i].rampOut < 0 { voices[i].rampOut = Self.rampFrames }
                position = f
                if let s = snap {
                    startRinging(s, from: f)
                    cursor = s.firstEvent(atOrAfter: f)
                }
            } else {
                position = f
                if let s = snap { cursor = s.firstEvent(atOrAfter: f) }
            }
        }
    }

    func setLoop(_ l: Range<Int>?) {
        with {
            loop = l.flatMap { $0.count > Self.rampFrames ? $0 : nil }
            if let lp = loop, playing, !lp.contains(position) {
                for i in 0..<voiceCount where voices[i].snap >= 0 && voices[i].rampOut < 0 { voices[i].rampOut = Self.rampFrames }
                position = lp.lowerBound
                if let s = snap { startRinging(s, from: position); cursor = s.firstEvent(atOrAfter: position) }
            }
        }
    }

    /// 솔로 while listening: which rows are heard (nil: all).
    func setHeardRows(_ rows: Set<Int>?) {
        with {
            for r in 0..<Self.maxRows { rowGain[r] = rows.map { $0.contains(r) ? 1 : 0 } ?? 1 }
        }
    }

    /// After the output device changed (the engine stopped mid-sound): nothing from before goes on, and if it was
    /// playing it starts again where it was, the ringing sounds fading in. Returns whether it was playing.
    @discardableResult
    func restartAfterDeviceChange() -> Bool {
        with {
            let was = playing && stopping < 0
            voiceCount = 0
            limiter.reset()
            playing = false
            stopping = -1
            return was
        }
    }

    /// Play a sound now, playing or not (a chord picked, a row's name clicked).
    func audition(_ v: VoiceBuffer, gain: Float, row: Int16 = -1) {
        with {
            auditions.append(v)
            addVoice(Voice(data: UnsafePointer(v.data), frames: v.frames, channels: v.channels, pos: 0, gainL: gain,
                           gainR: gain, row: row, snap: -1, rampIn: 0, rampOut: -1))
        }
    }

    /// The beat frame being rendered now (the limiter's 5 ms come on top; the caller adds the device's).
    var renderFrame: Int { with { position } }
    var isLooping: Range<Int>? { with { loop } }
    var activeVoices: Int { with { voiceCount } }

    /// Whether playback stopped at the end by itself since the last call.
    func takeEnded() -> Bool { with { defer { ended = false }; return ended } }

    /// Snapshots and audition sounds no voice plays any more, to release on the caller's thread.
    func reclaim() -> ([BeatSnapshot], [VoiceBuffer]) {
        with {
            var used = Set<Int>()
            var playing = Set<UnsafePointer<Float>>()
            for i in 0..<voiceCount { if voices[i].snap < 0 { playing.insert(voices[i].data) } else { used.insert(voices[i].snap) } }
            let free = retired.filter { !used.contains($0.id) }
            retired.removeAll { !used.contains($0.id) }
            let heard = auditions.filter { !playing.contains(UnsafePointer($0.data)) }
            auditions.removeAll { !playing.contains(UnsafePointer($0.data)) }
            return (free, heard)
        }
    }

    // MARK: render (audio thread, or the export)

    /// Fills `n` frames of each channel. Holds the lock for the buffer and allocates nothing.
    func render(_ n: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        var done = 0
        while done < n {
            let k = min(Self.capacity, n - done)
            renderChunk(k)
            for i in 0..<k {
                var l = mixL[i] * BeatScheduler.masterGain, r = mixR[i] * BeatScheduler.masterGain
                limiter.process(&l, &r)
                left[done + i] = l
                right[done + i] = r
            }
            if stopping >= 0 {
                // the pause's fade: the voices fade on their own; once they are gone everything stops
                stopping -= k
                if stopping < 0 || voiceCount == 0 { stopAll() }
            }
            done += k
        }
    }

    private func stopAll() {
        playing = false
        stopping = -1
        var keep = 0
        for i in 0..<voiceCount where voices[i].snap < 0 { voices[keep] = voices[i]; keep += 1 }   // auditions ring on
        voiceCount = keep
    }

    private func renderChunk(_ k: Int) {
        mixL.update(repeating: 0, count: k)
        mixR.update(repeating: 0, count: k)
        // what already rings, over the whole chunk
        var i = 0
        while i < voiceCount {
            if mix(&voices[i], from: 0, to: k) { i += 1 } else { voiceCount -= 1; voices[i] = voices[voiceCount] }
        }
        guard playing, stopping < 0, let s = snap else { return }
        // what starts in it, from its own frame
        var off = 0
        while off < k {
            if let l = loop, !l.contains(position) {   // a loop changed under the play head: go to its start
                position = l.lowerBound
                cursor = s.firstEvent(atOrAfter: position)
            }
            var end = position + (k - off)
            if let l = loop { end = min(end, l.upperBound) }
            guard end > position else { break }   // never spin under the lock
            while cursor < s.events.count, s.events[cursor].frame < end {
                let e = s.events[cursor]
                cursor += 1
                var at = off + (e.frame - position)
                if position < retimeUntil {
                    if retimeHeard.contains(e.identity) { continue }   // heard before the change: not again
                    if e.frame < position {
                        guard e.frame >= retimeFrom else { continue }
                        at = off   // moved to just before the play head and not heard yet: now
                    }
                } else if e.frame < position {
                    continue
                }
                let v = s.voices[Int(e.voice)]
                var voice = Voice(data: UnsafePointer(v.data), frames: v.frames, channels: v.channels, pos: 0,
                                  gainL: e.gainL, gainR: e.gainR, row: e.row, snap: s.id, rampIn: 0, rampOut: -1)
                if mix(&voice, from: at, to: k) { addVoice(voice) }
            }
            off += end - position
            position = end
            if let l = loop, position >= l.upperBound {
                position = l.lowerBound   // the exact frame: no seam, no early downbeat; what rings rings on
                cursor = s.firstEvent(atOrAfter: position)
            } else if loop == nil, position >= s.totalFrames {
                ended = true
                stopAll()
                return
            }
        }
    }

    /// Adds a voice's audio into the chunk's [from, to). False once it has finished.
    private func mix(_ v: inout Voice, from: Int, to: Int) -> Bool {
        let rg = v.row >= 0 && Int(v.row) < Self.maxRows ? rowGain[Int(v.row)] : 1
        var j = from
        while j < to {
            if v.pos >= v.frames || v.rampOut == 0 { return false }
            var g: Float = rg
            if v.rampIn > 0 { g *= 1 - Float(v.rampIn) / Float(Self.rampFrames); v.rampIn -= 1 }
            if v.rampOut > 0 { g *= Float(v.rampOut) / Float(Self.rampFrames); v.rampOut -= 1 }
            if v.channels == 2 {
                mixL[j] += v.data[2 * v.pos] * v.gainL * g
                mixR[j] += v.data[2 * v.pos + 1] * v.gainR * g
            } else {
                let x = v.data[v.pos] * g
                mixL[j] += x * v.gainL
                mixR[j] += x * v.gainR
            }
            v.pos += 1
            j += 1
        }
        return v.pos < v.frames && v.rampOut != 0
    }

    /// Full (many seeks in a row), a voice fading out gives its place; with none fading, the new one is dropped.
    private func addVoice(_ v: Voice) {
        if voiceCount < Self.maxVoices {
            voices[voiceCount] = v
            voiceCount += 1
        } else if let i = (0..<voiceCount).first(where: { voices[$0].rampOut >= 0 }) {
            voices[i] = v
        }
    }

    /// Start the sounds that began before `frame` and still ring there, fading in (a start mid-sound clicks).
    private func startRinging(_ s: BeatSnapshot, from frame: Int) {
        var i = s.firstEvent(atOrAfter: frame) - 1
        while i >= 0, s.events[i].frame > frame - s.maxVoiceFrames {
            let e = s.events[i]
            let v = s.voices[Int(e.voice)]
            let into = frame - e.frame
            if into < v.frames, loop.map({ e.frame >= $0.lowerBound || !$0.contains(frame) }) ?? true {
                addVoice(Voice(data: UnsafePointer(v.data), frames: v.frames, channels: v.channels, pos: into,
                               gainL: e.gainL, gainR: e.gainR, row: e.row, snap: s.id, rampIn: Self.rampFrames,
                               rampOut: -1))
            }
            i -= 1
        }
    }

    // MARK: export

    /// The whole beat from its start, as it plays (offline: a mixer of its own). Interleaved stereo.
    static func renderAll(_ s: BeatSnapshot) -> [Float] {
        let m = BeatMixer()
        m.install(s)
        m.play()
        let total = s.totalFrames + Limiter.lookahead
        var out = [Float](repeating: 0, count: total * 2)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: capacity), r = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        defer { l.deallocate(); r.deallocate() }
        var done = 0
        while done < total {
            let k = min(capacity, total - done)
            m.render(k, l, r)
            for i in 0..<k {
                out[2 * (done + i)] = l[i]
                out[2 * (done + i) + 1] = r[i]
            }
            done += k
        }
        // the limiter delays everything by its lookahead: line the file up with the beat
        return Array(out.dropFirst(Limiter.lookahead * 2))
    }
}

/// A peak limiter that looks 5 ms ahead: the gain drops before a peak arrives (0.5 ms smoothing) and comes back
/// over 120 ms, so peaks are turned down, never cut off. Output is delayed by the lookahead. Per sample, so the
/// result does not depend on how the audio is cut into buffers.
struct Limiter {
    static let lookahead = Int(BeatVoices.sampleRate * 0.005)
    static let ceiling: Float = 0.891   // -1 dBFS
    /// 0.5 ms: within the 5 ms lookahead the gain is all the way down when the peak arrives (1 ms left a few
    /// hundred samples a hair over, cut by the safety clamp)
    private let attack = Float(exp(-1 / (0.0005 * BeatVoices.sampleRate)))
    private let release = Float(exp(-1 / (0.12 * BeatVoices.sampleRate)))
    /// The delay line: what comes out was put in exactly `lookahead` samples before.
    private var ringL = [Float](repeating: 0, count: lookahead)
    private var ringR = [Float](repeating: 0, count: lookahead)
    /// Sliding minimum of the needed gain over the last lookahead + 1 samples (a monotonic queue).
    private var qIndex = [Int](repeating: 0, count: lookahead + 2)
    private var qValue = [Float](repeating: 1, count: lookahead + 2)
    private var qHead = 0, qCount = 0
    private var gain: Float = 1
    private var n = 0

    mutating func reset() {
        for i in 0..<ringL.count { ringL[i] = 0; ringR[i] = 0 }
        qHead = 0; qCount = 0; gain = 1; n = 0
    }

    mutating func process(_ l: inout Float, _ r: inout Float) {
        // the window is the sample going out (put in `lookahead` ago) through the one coming in
        let size = Self.lookahead + 1
        let peak = max(abs(l), abs(r))
        let need: Float = peak > Self.ceiling ? Self.ceiling / peak : 1
        // the queue holds increasing gains; drop the ones this sample beats, and the ones out of the window
        let cap = qIndex.count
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
        l = max(-Self.ceiling, min(Self.ceiling, outL * gain))
        r = max(-Self.ceiling, min(Self.ceiling, outR * gain))
        n += 1
    }
}

/// The beat's output: an AVAudioSourceNode on its own engine, made on the first sound (opening a beat binds no
/// device, as the song Player does).
final class BeatPlayer {
    let mixer = BeatMixer()
    private var engine: AVAudioEngine?
    private var node: AVAudioSourceNode?
    private var observer: NSObjectProtocol?

    private func ensureEngine() {
        guard engine == nil else { if !(engine?.isRunning ?? false) { try? engine?.start() }; return }
        let fmt = AVAudioFormat(standardFormatWithSampleRate: BeatMixer.sampleRate, channels: 2)!
        let m = mixer
        let n = AVAudioSourceNode(format: fmt) { _, _, frameCount, abl -> OSStatus in
            let b = UnsafeMutableAudioBufferListPointer(abl)
            guard b.count >= 2, let l = b[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = b[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            m.render(Int(frameCount), l, r)
            return noErr
        }
        let e = AVAudioEngine()
        e.attach(n)
        e.connect(n, to: e.mainMixerNode, format: fmt)
        e.prepare()
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e,
                                                          queue: .main) { [weak self] _ in
            guard let self else { return }
            let was = self.mixer.restartAfterDeviceChange()
            try? self.engine?.start()
            if was { self.mixer.play() }
        }
        node = n
        engine = e
        try? e.start()
    }

    func play() { ensureEngine(); mixer.play() }
    func pause() { mixer.pause() }
    func audition(_ v: VoiceBuffer, gain: Float) { ensureEngine(); mixer.audition(v, gain: gain) }

    /// Seconds between the frame being rendered and the speakers: the device's latency and the limiter's.
    var latency: Double {
        (engine?.outputNode.presentationLatency ?? 0) + Double(Limiter.lookahead) / BeatMixer.sampleRate
    }

    func shutDown() {
        mixer.pause()
        engine?.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine = nil
        node = nil
    }

    deinit { engine?.stop() }
}
