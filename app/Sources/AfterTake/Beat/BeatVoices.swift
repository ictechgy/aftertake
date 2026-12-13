import Accelerate
import Foundation
import Darwin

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
        if mono.isEmpty {
            data.initialize(to: 0)
        } else {
            mono.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress { data.initialize(from: base, count: mono.count) }
            }
        }
    }

    init(left: [Float], right: [Float]) {
        frames = min(left.count, right.count)
        channels = 2
        data = .allocate(capacity: max(1, frames * 2))
        data.initialize(repeating: 0, count: max(1, frames * 2))
        for i in 0..<frames {
            data[2 * i] = left[i]
            data[2 * i + 1] = right[i]
        }
    }

    init(frames: Int, channels: Int) {
        self.frames = frames
        self.channels = channels
        data = .allocate(capacity: max(1, frames * channels))
        data.initialize(repeating: 0, count: max(1, frames * channels))
    }

    convenience init(stereoFrames frames: Int, fill: (UnsafeMutablePointer<Float>) -> Void) {
        self.init(frames: frames, channels: 2)
        fill(data)
    }

    private var backing: FileHandle?
    var isMapped: Bool { backing != nil }

    /// Only the build queue creates these. The writer is closed and the file has no directory
    /// entry, so neither a cache sweep nor an in-place replacement can truncate a live mapping.
    init(mapping file: FileHandle, frames: Int, channels: Int) throws {
        let bytes = frames * channels * MemoryLayout<Float>.stride
        var info = stat()
        guard bytes > 0, fstat(file.fileDescriptor, &info) == 0, info.st_size == bytes,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 0,
              let base = mmap(nil, bytes, PROT_READ, MAP_SHARED, file.fileDescriptor, 0),
              base != MAP_FAILED else { throw BeatAudioError.unreadable }
        self.frames = frames
        self.channels = channels
        backing = file
        data = base.assumingMemoryBound(to: Float.self)
        madvise(base, bytes, MADV_SEQUENTIAL)
    }

    deinit {
        if backing != nil {
            munmap(data, frames * channels * MemoryLayout<Float>.stride)
        } else {
            data.deallocate()
        }
    }

    var peak: Float {
        guard frames > 0 else { return 0 }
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
        ("kick", 0.82), ("808-kick", 0.85), ("snare", 0.62), ("clap", 0.5), ("rim", 0.4),
        ("tom-hi", 0.52), ("tom-lo", 0.56), ("hat", 0.3), ("openhat", 0.22), ("crash", 0.28),
        ("shaker", 0.13), ("perc", 0.38),
    ]
    static func drumGain(_ sound: String) -> Float { drumSounds.first { $0.id == sound }?.gain ?? 0.4 }
    static func drumName(_ sound: String) -> String {
        switch sound {
        case "kick": String(localized: "킥")
        case "808-kick": String(localized: "808 킥")
        case "snare": String(localized: "스네어")
        case "clap": String(localized: "클랩")
        case "rim": String(localized: "림")
        case "tom-hi": String(localized: "하이 탐")
        case "tom-lo": String(localized: "로우 탐")
        case "hat": String(localized: "하이햇")
        case "openhat": String(localized: "오픈 햇")
        case "crash": String(localized: "크래시")
        case "shaker": String(localized: "셰이커")
        case "perc": String(localized: "퍼커션")
        default: sound
        }
    }
    static let keysGain: Float = 0.42
    static let bassGain: Float = 0.42
    static let builtInInstrumentSounds = ["lead", "pluck", "pad-synth", "bell", "ep", "808", "sub-bass"]
    static let dlsInstrumentSounds = [
        "piano", "rhodes", "pad", "acoustic-guitar", "electric-guitar",
        "strings", "flute", "brass", "organ", "marimba", "synth-lead", "synth-pad",
        "finger-bass", "synth-bass", "upright-bass",
    ]
    static let keysSounds = ["ep", "piano", "rhodes", "pad", "acoustic-guitar"]
    static let bassSounds = ["808", "sub-bass", "finger-bass", "synth-bass", "upright-bass"]
    static let allInstrumentSounds = builtInInstrumentSounds + dlsInstrumentSounds

    static func soundName(_ sound: String) -> String {
        switch sound {
        case "lead": String(localized: "신스 리드")
        case "pluck": String(localized: "플럭 신스")
        case "pad-synth": String(localized: "신스 패드")
        case "bell": String(localized: "벨")
        case "ep": String(localized: "일렉 피아노")
        case "piano": String(localized: "그랜드 피아노")
        case "rhodes": String(localized: "로즈 피아노")
        case "pad": String(localized: "웜 패드")
        case "acoustic-guitar": String(localized: "어쿠스틱 기타")
        case "electric-guitar": String(localized: "일렉 기타")
        case "strings": String(localized: "스트링")
        case "flute": String(localized: "플루트")
        case "brass": String(localized: "브라스")
        case "organ": String(localized: "오르간")
        case "marimba": String(localized: "마림바")
        case "synth-lead": String(localized: "GM 리드")
        case "synth-pad": String(localized: "GM 패드")
        case "808": String(localized: "808 베이스")
        case "sub-bass": String(localized: "서브 베이스")
        case "finger-bass": String(localized: "핑거 베이스")
        case "synth-bass": String(localized: "신스 베이스")
        case "upright-bass": String(localized: "업라이트 베이스")
        default:
            if let sf2 = BeatSoundBank.SoundFontID(sound) {
                sf2.preset == 0 ? sf2.filename : String(localized: "\(sf2.filename) · 프리셋 \(sf2.preset)")
            } else {
                sound
            }
        }
    }

    static func drum(_ sound: String) -> VoiceBuffer { drum(sound, variant: 0, vel: 1.0) }

    static func drum(_ sound: String, variant: Int, vel: Double = 1.0) -> VoiceBuffer {
        let vIdx = ((variant % 6) + 6) % 6
        let cutoffScale = vIdx == 0 ? 1.0 : (1.0 + 0.04 * Double(vIdx - 2))
        let seedOff = UInt64(vIdx) * 97
        var x: [Float]
        switch sound {
        case "kick": x = kick(seedOff: seedOff, cutoffScale: cutoffScale)
        case "808-kick": x = kick808(seedOff: seedOff, cutoffScale: cutoffScale)
        case "snare": x = snare(seedOff: seedOff, cutoffScale: cutoffScale)
        case "clap": x = clap(seedOff: seedOff, cutoffScale: cutoffScale)
        case "rim": x = rim(seedOff: seedOff, cutoffScale: cutoffScale)
        case "tom-hi": x = tom(freqHi: 210, freqLo: 132, seedOff: seedOff)
        case "tom-lo": x = tom(freqHi: 135, freqLo: 78, seedOff: seedOff)
        case "openhat": x = hat(open: true, seedOff: seedOff, cutoffScale: cutoffScale)
        case "crash": x = crash(seedOff: seedOff, cutoffScale: cutoffScale)
        case "shaker": x = shaker(seedOff: seedOff, cutoffScale: cutoffScale)
        case "perc": x = perc(seedOff: seedOff)
        default: x = hat(open: false, seedOff: seedOff, cutoffScale: cutoffScale)
        }
        let clippedVel = max(0.05, min(1.0, vel))
        if clippedVel < 0.99 && !x.isEmpty {
            let alpha = Float(0.28 + 0.72 * clippedVel)
            var prev = x[0]
            for i in 1..<x.count {
                prev += alpha * (x[i] - prev)
                x[i] = prev
            }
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

    static func kick(seedOff: UInt64 = 0, cutoffScale: Double = 1.0) -> [Float] {
        let n = frames(0.5)
        var phase = 0.0
        let click = noise(n, lo: 1500, hi: 9000 * cutoffScale, seed: 11 + seedOff)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            phase += 2 * .pi * (47 + 118 * exp(-t / 0.032)) / sampleRate
            let body = sin(phase) * exp(-t / 0.26)
            x[i] = Float(tanh(1.7 * (body + 0.22 * Double(click[i]) * exp(-t / 0.0025))))
        }
        return normalized(x)
    }

    static func snare(seedOff: UInt64 = 0, cutoffScale: Double = 1.0) -> [Float] {
        let n = frames(0.35)
        let nz = noise(n, lo: 1400, hi: 9500 * cutoffScale, seed: 12 + seedOff)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let tone = sin(2 * .pi * 188 * t) * exp(-t / 0.055) + 0.45 * sin(2 * .pi * 333 * t) * exp(-t / 0.035)
            x[i] = Float(tanh(1.9 * (0.55 * tone + 0.85 * Double(nz[i]) * exp(-t / 0.11))))
        }
        return normalized(x)
    }

    static func hat(open: Bool, seedOff: UInt64 = 0, cutoffScale: Double = 1.0) -> [Float] {
        let n = frames(open ? 0.45 : 0.12)
        let nz = noise(n, lo: 7000 * cutoffScale, hi: 16000 * cutoffScale, seed: (open ? 14 : 13) + seedOff)
        let tau = open ? 0.2 : 0.024
        return normalized((0..<n).map { nz[$0] * Float(exp(-Double($0) / sampleRate / tau)) })
    }

    static func shaker(seedOff: UInt64 = 0, cutoffScale: Double = 1.0) -> [Float] {
        let n = frames(0.12)
        let nz = noise(n, lo: 4500 * cutoffScale, hi: 13000 * cutoffScale, seed: 15 + seedOff)
        return normalized((0..<n).map { i in
            let t = Double(i) / sampleRate
            return nz[i] * Float((1 - exp(-t / 0.006)) * exp(-t / 0.035))
        })
    }

    static func clap(seedOff: UInt64 = 0, cutoffScale: Double = 1.0) -> [Float] {
        let n = frames(0.35)
        let nz = noise(n, lo: 900, hi: 6000 * cutoffScale, seed: 16 + seedOff)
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

    static func rim(seedOff: UInt64 = 0, cutoffScale: Double = 1.0) -> [Float] {
        let n = frames(0.12)
        let nz = noise(n, lo: 2000, hi: 7000 * cutoffScale, seed: 17 + seedOff)
        return normalized((0..<n).map { i in
            let t = Double(i) / sampleRate
            return Float(0.6 * sin(2 * .pi * 1750 * t) * exp(-t / 0.012) + 0.5 * Double(nz[i]) * exp(-t / 0.008))
        })
    }

    static func kick808(seedOff: UInt64 = 0, cutoffScale: Double = 1.0) -> [Float] {
        let n = frames(0.75)
        var phase = 0.0
        let click = noise(n, lo: 1200, hi: 6500 * cutoffScale, seed: 18 + seedOff)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            phase += 2 * .pi * (41 + 98 * exp(-t / 0.036)) / sampleRate
            let body = sin(phase) * exp(-t / 0.42)
            x[i] = Float(tanh(1.85 * (body + 0.14 * Double(click[i]) * exp(-t / 0.002))))
        }
        return normalized(x)
    }

    static func tom(freqHi: Double, freqLo: Double, seedOff: UInt64 = 0) -> [Float] {
        let n = frames(0.32)
        var phase = 0.0
        let click = noise(n, lo: 700, hi: 3800, seed: 19 + seedOff)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let f = freqLo + (freqHi - freqLo) * exp(-t / 0.045)
            phase += 2 * .pi * f / sampleRate
            let body = sin(phase) * exp(-t / 0.14)
            x[i] = Float(tanh(1.35 * (body + 0.18 * Double(click[i]) * exp(-t / 0.005))))
        }
        return normalized(x)
    }

    static func crash(seedOff: UInt64 = 0, cutoffScale: Double = 1.0) -> [Float] {
        let n = frames(1.25)
        let nz = noise(n, lo: 2800, hi: 15500 * cutoffScale, seed: 20 + seedOff)
        return normalized((0..<n).map { i in
            let t = Double(i) / sampleRate
            let shimmer = 1.0 + 0.14 * sin(2 * .pi * 11 * t)
            let env = (1 - exp(-t / 0.003)) * (0.65 * exp(-t / 0.35) + 0.35 * exp(-t / 0.95))
            return nz[i] * Float(env * shimmer)
        })
    }

    static func perc(seedOff: UInt64 = 0) -> [Float] {
        let n = frames(0.16)
        var phase = 0.0
        let snap = noise(n, lo: 1500, hi: 6500, seed: 21 + seedOff)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            phase += 2 * .pi * (380 + 240 * exp(-t / 0.012)) / sampleRate
            x[i] = Float(sin(phase) * exp(-t / 0.048) + 0.25 * Double(snap[i]) * exp(-t / 0.006))
        }
        return normalized(x)
    }

    // MARK: notes

    static func synthVoice(_ id: String, midi: Int, held: Int, vel: Double) -> VoiceBuffer {
        switch id {
        case "lead": return lead(midi: midi, held: held, vel: vel)
        case "pluck": return pluck(midi: midi, held: held, vel: vel)
        case "pad-synth": return padSynth(midi: midi, held: held, vel: vel)
        case "bell": return bell(midi: midi, held: held, vel: vel)
        case "sub-bass": return subBass(midi: midi, held: held, vel: vel)
        case "808": return bass(midi: midi, held: held, vel: vel)
        default: return ep(midi: midi, held: held, vel: vel)
        }
    }

    /// Detuned dual-oscillator analog-style synth lead with dynamic filter decay and light vibrato.
    static func lead(midi: Int, held: Int, vel: Double) -> VoiceBuffer {
        let f = 440 * pow(2, Double(midi - 69) / 12)
        let rel = frames(0.18)
        let n = max(1, held + rel)
        var l = [Float](repeating: 0, count: n), r = [Float](repeating: 0, count: n)
        let detune = pow(2, 7.0 / 1200)
        var p1 = 0.0, p2 = 0.0
        var lpL = 0.0, lpR = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let vib = t > 0.14 ? 0.004 * sin(2 * .pi * 5.2 * (t - 0.14)) : 0
            p1 += (f * (1 + vib)) / sampleRate; p1 -= floor(p1)
            p2 += (f * detune * (1 + vib)) / sampleRate; p2 -= floor(p2)
            let saw1 = 2 * p1 - 1
            let saw2 = 2 * p2 - 1
            let tri = 2 * abs(2 * p1 - 1) - 1
            let rawL = 0.55 * saw1 + 0.25 * saw2 + 0.2 * tri
            let rawR = 0.25 * saw1 + 0.55 * saw2 + 0.2 * tri
            let cutoffAlpha = min(0.85, 0.08 + 0.35 * vel * exp(-t / 0.28) + 0.14)
            lpL += cutoffAlpha * (rawL - lpL)
            lpR += cutoffAlpha * (rawR - lpR)
            var env = (1 - exp(-t / 0.008)) * (0.72 + 0.28 * exp(-t / 0.6))
            if i > held { env *= max(0, 1 - Double(i - held) / Double(rel)) }
            let scale = env * max(0.05, min(1.0, vel)) * 0.65
            l[i] = Float(tanh(lpL * scale))
            r[i] = Float(tanh(lpR * scale))
        }
        return VoiceBuffer(left: tapered(l, seconds: 0.01), right: tapered(r, seconds: 0.01))
    }

    /// Snappy FM + low-pass harmonic pluck.
    static func pluck(midi: Int, held: Int, vel: Double) -> VoiceBuffer {
        let f = 440 * pow(2, Double(midi - 69) / 12)
        let rel = frames(0.28)
        let n = max(1, held + rel)
        var l = [Float](repeating: 0, count: n), r = [Float](repeating: 0, count: n)
        let w = 2 * .pi * f / sampleRate
        let det = pow(2, 5.0 / 1200)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let modIdx = (1.6 * vel) * exp(-t / 0.065)
            let ph = w * Double(i)
            let s1 = sin(ph + modIdx * sin(2 * ph))
            let s2 = sin(ph * det + modIdx * sin(2 * ph * det))
            let env = (1 - exp(-t / 0.002)) * exp(-t / 0.32)
            let relEnv = i > held ? max(0, 1 - Double(i - held) / Double(rel)) : 1.0
            let amp = env * relEnv * vel * 0.72
            l[i] = Float((0.68 * s1 + 0.32 * s2) * amp)
            r[i] = Float((0.32 * s1 + 0.68 * s2) * amp)
        }
        return VoiceBuffer(left: tapered(l, seconds: 0.01), right: tapered(r, seconds: 0.01))
    }

    /// Warm 3-voice stereo synth pad with gentle attack and long tail.
    static func padSynth(midi: Int, held: Int, vel: Double) -> VoiceBuffer {
        let f = 440 * pow(2, Double(midi - 69) / 12)
        let rel = frames(0.45)
        let n = max(1, held + rel)
        var l = [Float](repeating: 0, count: n), r = [Float](repeating: 0, count: n)
        let detA = pow(2, -8.0 / 1200), detB = pow(2, 8.0 / 1200)
        var lpL = 0.0, lpR = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let p0 = 2 * .pi * f * t
            let pA = p0 * detA
            let pB = p0 * detB
            let c0 = sin(p0) + 0.25 * sin(2 * p0) + 0.1 * sin(3 * p0)
            let cA = sin(pA) + 0.22 * sin(2 * pA)
            let cB = sin(pB) + 0.22 * sin(2 * pB)
            let alpha = 0.08 + 0.05 * sin(2 * .pi * 0.45 * t)
            lpL += alpha * ((0.5 * c0 + 0.5 * cA) - lpL)
            lpR += alpha * ((0.5 * c0 + 0.5 * cB) - lpR)
            let atk = 1 - exp(-t / 0.14)
            let sus = 0.8 + 0.2 * exp(-t / 1.4)
            let relEnv = i > held ? max(0, 1 - Double(i - held) / Double(rel)) : 1.0
            let amp = atk * sus * relEnv * vel * 0.48
            l[i] = Float(lpL * amp)
            r[i] = Float(lpR * amp)
        }
        return VoiceBuffer(left: tapered(l, seconds: 0.015), right: tapered(r, seconds: 0.015))
    }

    /// Harmonic FM bell / celesta chime.
    static func bell(midi: Int, held: Int, vel: Double) -> VoiceBuffer {
        let f = 440 * pow(2, Double(midi - 69) / 12)
        let rel = frames(0.55)
        let n = max(1, held + rel)
        var l = [Float](repeating: 0, count: n), r = [Float](repeating: 0, count: n)
        let w = 2 * .pi * f / sampleRate
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let chime = sin(w * Double(i) + 1.4 * exp(-t / 0.18) * sin(3.5 * w * Double(i)))
            let over = 0.28 * sin(2 * w * Double(i)) * exp(-t / 0.22)
            let env = (1 - exp(-t / 0.002)) * exp(-t / 0.65)
            let relEnv = i > held ? max(0, 1 - Double(i - held) / Double(rel)) : 1.0
            let pan = 0.12 * sin(2 * .pi * 2.2 * t)
            let amp = (chime + over) * env * relEnv * vel * 0.58
            l[i] = Float(amp * (1 + pan))
            r[i] = Float(amp * (1 - pan))
        }
        return VoiceBuffer(left: tapered(l, seconds: 0.01), right: tapered(r, seconds: 0.01))
    }

    /// Focused sub-bass with clean fundamental and light 2nd harmonic warmth.
    static func subBass(midi: Int, held: Int, vel: Double = 1.0) -> VoiceBuffer {
        let f = 440 * pow(2, Double(midi - 69) / 12)
        let rel = frames(0.06)
        let n = max(1, held + rel)
        var x = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            phase += 2 * .pi * f / sampleRate
            let env = (1 - exp(-t / 0.004)) * exp(-t / 1.35)
            let relEnv = i > held ? max(0, 1 - Double(i - held) / Double(rel)) : 1.0
            let tone = sin(phase) + 0.18 * sin(2 * phase) * exp(-t / 0.22)
            x[i] = Float(tanh(1.1 * tone * env * relEnv * max(0.05, min(1.0, vel))))
        }
        return VoiceBuffer(mono: tapered(x, seconds: 0.01))
    }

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

    /// One 808-style bass note: a sine that settles 6% down over 30 ms, a 0.9 s decay, velocity-coupled soft
    /// saturation for overtones, held `held` frames, then a 50 ms release.
    static func bass(midi: Int, held: Int, vel: Double = 1.0) -> VoiceBuffer {
        let f = 440 * pow(2, Double(midi - 69) / 12)
        let rel = frames(0.05)
        let n = held + rel
        let drive = 1.15 + 0.45 * max(0.05, min(1.0, vel))
        var x = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            phase += 2 * .pi * f * (1 + 0.06 * exp(-t / 0.03)) / sampleRate
            var env = (1 - exp(-t / 0.003)) * exp(-t / 0.9)
            if i > held { env *= max(0, 1 - Double(i - held) / Double(rel)) }
            x[i] = Float(tanh(drive * sin(phase) * env))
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
