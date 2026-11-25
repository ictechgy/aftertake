import Accelerate
import Foundation

/// A sound made once and played many times: a drum hit, or one note of the keys or the bass at a length.
/// Interleaved float32, 1 or 2 channels. Freed only on the main thread or the build queue (never while a voice
/// plays it: a snapshot holds its buffers until no voice reads them, BeatMixer.reclaim). Never written after it is
/// made (so Sendable).
final class VoiceBuffer: @unchecked Sendable {
    let frames: Int
    let channels: Int
    let data: UnsafeMutablePointer<Float>

    init(mono: [Float]) {
        frames = mono.count
        channels = 1
        data = .allocate(capacity: max(1, mono.count))
        mono.withUnsafeBufferPointer { data.update(from: $0.baseAddress!, count: mono.count) }
    }

    init(left: [Float], right: [Float]) {
        frames = min(left.count, right.count)
        channels = 2
        data = .allocate(capacity: max(1, frames * 2))
        for i in 0..<frames {
            data[2 * i] = left[i]
            data[2 * i + 1] = right[i]
        }
    }

    deinit { data.deallocate() }

    var peak: Float {
        var m: Float = 0
        vDSP_maxmgv(data, 1, &m, vDSP_Length(frames * channels))
        return m
    }
}

/// The built-in sounds (2026-11-25, ported from the prototype the user liked: .omc/research/beat-first,
/// make_test_beat.py v2). No sound clips: the mix stage has the headroom, and a smooth limiter turns peaks down.
/// The same input always gives the same samples (noise is seeded per sound), so a render can be redone exactly.
enum BeatVoices {
    static let sampleRate = 48000.0

    /// Drum sounds, with the level each sits at in the mix (the prototype's), as the row picker lists them.
    static let drumSounds: [(id: String, gain: Float)] = [
        ("kick", 0.82), ("snare", 0.62), ("clap", 0.5), ("rim", 0.4), ("hat", 0.3), ("openhat", 0.22), ("shaker", 0.13),
    ]
    static func drumGain(_ sound: String) -> Float { drumSounds.first { $0.id == sound }?.gain ?? 0.4 }
    static func drumName(_ sound: String) -> String {
        switch sound {
        case "kick": String(localized: "킥")
        case "snare": String(localized: "스네어")
        case "clap": String(localized: "클랩")
        case "rim": String(localized: "림")
        case "hat": String(localized: "하이햇")
        case "openhat": String(localized: "오픈 햇")
        case "shaker": String(localized: "셰이커")
        default: sound
        }
    }
    static let keysGain: Float = 0.42
    static let bassGain: Float = 0.42

    static func drum(_ sound: String) -> VoiceBuffer {
        let x: [Float]
        switch sound {
        case "kick": x = kick()
        case "snare": x = snare()
        case "clap": x = clap()
        case "rim": x = rim()
        case "openhat": x = hat(open: true)
        case "shaker": x = shaker()
        default: x = hat(open: false)
        }
        return VoiceBuffer(mono: tapered(x))
    }

    /// The last 15 ms fall to zero (a sound that stops where it still rings clicks).
    static func tapered(_ x: [Float], seconds: Double = 0.015) -> [Float] {
        var y = x
        let n = min(y.count, frames(seconds))
        for i in 0..<n {
            let k = y.count - n + i
            let g = Float(n - 1 - i) / Float(max(1, n - 1))
            y[k] *= g * g * (3 - 2 * g)
        }
        return y
    }

    // MARK: drums

    static func kick() -> [Float] {
        let n = frames(0.5)
        var phase = 0.0
        let click = noise(n, lo: 1500, hi: 9000, seed: 11)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            phase += 2 * .pi * (47 + 118 * exp(-t / 0.032)) / sampleRate
            let body = sin(phase) * exp(-t / 0.26)
            x[i] = Float(tanh(1.7 * (body + 0.22 * Double(click[i]) * exp(-t / 0.0025))))
        }
        return normalized(x)
    }

    static func snare() -> [Float] {
        let n = frames(0.35)
        let nz = noise(n, lo: 1400, hi: 9500, seed: 12)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let tone = sin(2 * .pi * 188 * t) * exp(-t / 0.055) + 0.45 * sin(2 * .pi * 333 * t) * exp(-t / 0.035)
            x[i] = Float(tanh(1.9 * (0.55 * tone + 0.85 * Double(nz[i]) * exp(-t / 0.11))))
        }
        return normalized(x)
    }

    static func hat(open: Bool) -> [Float] {
        let n = frames(open ? 0.45 : 0.12)
        let nz = noise(n, lo: 7000, hi: 16000, seed: open ? 14 : 13)
        let tau = open ? 0.2 : 0.024
        return normalized((0..<n).map { nz[$0] * Float(exp(-Double($0) / sampleRate / tau)) })
    }

    static func shaker() -> [Float] {
        let n = frames(0.12)
        let nz = noise(n, lo: 4500, hi: 13000, seed: 15)
        return normalized((0..<n).map { i in
            let t = Double(i) / sampleRate
            return nz[i] * Float((1 - exp(-t / 0.006)) * exp(-t / 0.035))
        })
    }

    static func clap() -> [Float] {
        let n = frames(0.35)
        let nz = noise(n, lo: 900, hi: 6000, seed: 16)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            var env = 0.0
            for (k, at) in [0.0, 0.011, 0.022].enumerated() where t >= at {
                env += (k == 2 ? 1.0 : 0.8) * exp(-(t - at) / 0.0045)
            }
            if t >= 0.022 { env += 0.55 * exp(-(t - 0.022) / 0.11) }
            x[i] = Float(tanh(1.4 * Double(nz[i]) * env))
        }
        return normalized(x)
    }

    static func rim() -> [Float] {
        let n = frames(0.12)
        let nz = noise(n, lo: 2000, hi: 7000, seed: 17)
        return normalized((0..<n).map { i in
            let t = Double(i) / sampleRate
            return Float(0.6 * sin(2 * .pi * 1750 * t) * exp(-t / 0.012) + 0.5 * Double(nz[i]) * exp(-t / 0.008))
        })
    }

    // MARK: notes

    /// One note of the electric piano (FM: a body operator whose index falls to a soft tone, a short ratio-14
    /// tine for the attack, a voice 4 cents up; a stereo tremolo), held `held` frames, then a 120 ms release.
    static func ep(midi: Int, held: Int, vel: Double) -> VoiceBuffer {
        let f = 440 * pow(2, Double(midi - 69) / 12)
        let rel = frames(0.12)
        let n = held + rel + frames(0.03)
        var l = [Float](repeating: 0, count: n), r = [Float](repeating: 0, count: n)
        let detune = pow(2, 4.0 / 1200)
        let w = 2 * Double.pi * f / sampleRate
        // the exponential decays step by a constant factor per sample (the same curves, a fraction of the cost)
        func k(_ tau: Double) -> Double { exp(-1 / (tau * sampleRate)) }
        let kBody = k(0.3), kTine = k(0.015), kHarm = k(0.5), kAtt = k(0.003), kDecay = k(1.9)
        var dBody = 1.0, dTine = 1.0, dHarm = 1.0, dAtt = 1.0, dDecay = 1.0
        let tineEnd = frames(0.15)
        let wt = 2 * Double.pi * 4.6 / sampleRate
        for i in 0..<n {
            let p1 = w * Double(i), p2 = p1 * detune
            let bodyIndex = 0.9 * vel * dBody + 0.12
            let tine = i < tineEnd ? 1.1 * vel * dTine * sin(14 * p1) : 0
            var x = 0.6 * sin(p1 + bodyIndex * sin(p1) + tine) + 0.4 * sin(p2 + bodyIndex * sin(p2) + tine)
            x += 0.06 * sin(2 * p1) * dHarm
            var env = (1 - dAtt) * dDecay
            if i > held { env *= max(0, 1 - Double(i - held) / Double(rel)) }
            let trem = 0.13 * sin(wt * Double(i))
            let v = x * env * vel
            l[i] = Float(v * (1 + trem))
            r[i] = Float(v * (1 - trem))
            dBody *= kBody; dTine *= kTine; dHarm *= kHarm; dAtt *= kAtt; dDecay *= kDecay
        }
        return VoiceBuffer(left: l, right: r)
    }

    /// One 808-style bass note: a sine that settles 6% down over 30 ms, a 0.9 s decay, a soft saturation for
    /// overtones a laptop can play, held `held` frames, then a 50 ms release.
    static func bass(midi: Int, held: Int) -> VoiceBuffer {
        let f = 440 * pow(2, Double(midi - 69) / 12)
        let rel = frames(0.05)
        let n = held + rel
        var x = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            phase += 2 * .pi * f * (1 + 0.06 * exp(-t / 0.03)) / sampleRate
            var env = (1 - exp(-t / 0.003)) * exp(-t / 0.9)
            if i > held { env *= max(0, 1 - Double(i - held) / Double(rel)) }
            x[i] = Float(tanh(1.6 * sin(phase) * env))
        }
        return VoiceBuffer(mono: x)
    }

    // MARK: helpers

    static func frames(_ seconds: Double) -> Int { Int((seconds * sampleRate).rounded()) }

    static func normalized(_ x: [Float]) -> [Float] {
        var m: Float = 0
        vDSP_maxmgv(x, 1, &m, vDSP_Length(x.count))
        guard m > 0 else { return x }
        return x.map { $0 / m }
    }

    /// White noise between `lo` and `hi` Hz (two 2nd-order high-passes and two low-passes), peak 1.
    static func noise(_ n: Int, lo: Double, hi: Double, seed: UInt64) -> [Float] {
        var rng = SplitMix(seed)
        var x = (0..<n).map { _ in Float(rng.gauss()) }
        for _ in 0..<2 {
            Biquad.highPass(lo, sampleRate).run(&x)
            Biquad.lowPass(min(hi, sampleRate * 0.45), sampleRate).run(&x)
        }
        return normalized(x)
    }
}

/// SplitMix64: a small seeded generator, the same numbers on every machine.
struct SplitMix {
    private var s: UInt64
    init(_ seed: UInt64) { s = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// 0 ..< 1.
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func gauss() -> Double {
        let u = max(unit(), 1e-12), v = unit()
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
    /// A number for (seed, a, b, c) without keeping state: the same hit gets the same nudge on every render.
    static func hash(_ seed: Int, _ a: Int, _ b: Int, _ c: Int) -> SplitMix {
        var m = SplitMix(UInt64(bitPattern: Int64(seed)))
        var h = m.next() ^ UInt64(bitPattern: Int64(a)) &* 0x100_0000_01B3
        h = (h ^ UInt64(bitPattern: Int64(b))) &* 0x100_0000_01B3
        h = (h ^ UInt64(bitPattern: Int64(c))) &* 0x100_0000_01B3
        return SplitMix(h)
    }
}

/// RBJ cookbook 2nd-order filter (Q 0.707), run in place.
struct Biquad {
    var b0, b1, b2, a1, a2: Double

    static func lowPass(_ f: Double, _ sr: Double) -> Biquad {
        let w = 2 * Double.pi * f / sr, c = cos(w), al = sin(w) / (2 * 0.7071)
        let a0 = 1 + al
        return Biquad(b0: (1 - c) / 2 / a0, b1: (1 - c) / a0, b2: (1 - c) / 2 / a0, a1: -2 * c / a0, a2: (1 - al) / a0)
    }

    static func highPass(_ f: Double, _ sr: Double) -> Biquad {
        let w = 2 * Double.pi * f / sr, c = cos(w), al = sin(w) / (2 * 0.7071)
        let a0 = 1 + al
        return Biquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0, a1: -2 * c / a0, a2: (1 - al) / a0)
    }

    func run(_ x: inout [Float]) {
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<x.count {
            let v = Double(x[i])
            let y = b0 * v + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = v; y2 = y1; y1 = y
            x[i] = Float(y)
        }
    }
}
