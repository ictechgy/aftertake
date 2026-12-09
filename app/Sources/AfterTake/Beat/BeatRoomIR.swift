import Accelerate
import Foundation

/// Procedural MIT deterministic studio room impulse response (48 kHz, 0.55 s) for Beat mixer cohesion.
/// Uses seeded velvet-noise early reflections plus an exponentially damped diffuse tail pre-filtered with
/// a 120 Hz high-pass (keeps 808/kick punch clean) and an 8.5 kHz low-pass (warm analog air).
enum BeatRoomIR {
    static let sampleRate = BeatVoices.sampleRate
    static let frames = Int(sampleRate * 0.55)

    static let stereo: (left: [Float], right: [Float]) = build()

    private static func build() -> ([Float], [Float]) {
        var l = [Float](repeating: 0, count: frames)
        var r = [Float](repeating: 0, count: frames)
        var rngL = SplitMix(0xA7E4_7A4E_0101)
        var rngR = SplitMix(0xA7E4_7A4E_0202)

        // Sparse early reflections in 14..48 ms for natural stereo studio placement
        let erStart = Int(0.014 * sampleRate)
        let erEnd = Int(0.048 * sampleRate)
        for idx in 0..<18 {
            let tFrac = Double(idx) / 18.0
            let posL = erStart + Int((tFrac + 0.04 * rngL.unit()) * Double(erEnd - erStart))
            let posR = erStart + Int((tFrac + 0.04 * rngR.unit()) * Double(erEnd - erStart))
            let signL: Float = (idx % 2 == 0) ? 1 : -1
            let signR: Float = ((idx + 1) % 2 == 0) ? 1 : -1
            let amp = Float(0.32 * exp(-tFrac * 1.4))
            if posL < frames { l[posL] += signL * amp }
            if posR < frames { r[posR] += signR * amp }
        }

        // Decorrelated velvet-noise diffuse tail from 28 ms to end (~0.55 s RT60)
        let tailStart = Int(0.028 * sampleRate)
        let decayTau = 0.165
        var pos = tailStart
        while pos < frames {
            let stepL = 18 + Int(rngL.unit() * 26.0)
            let stepR = 18 + Int(rngR.unit() * 26.0)
            let env = Float(exp(-Double(pos - tailStart) / (decayTau * sampleRate)))
            if pos < frames {
                l[pos] += (rngL.unit() < 0.5 ? 1 : -1) * Float(0.18 + 0.10 * rngL.unit()) * env
            }
            let rPos = pos + (stepR - stepL) / 2
            if rPos >= tailStart && rPos < frames {
                r[rPos] += (rngR.unit() < 0.5 ? 1 : -1) * Float(0.18 + 0.10 * rngR.unit()) * env
            }
            pos += max(12, stepL)
        }

        // Tone shaping: clean low cut + gentle high-frequency damping
        Biquad.highPass(120, sampleRate).run(&l)
        Biquad.highPass(120, sampleRate).run(&r)
        Biquad.lowPass(8500, sampleRate).run(&l)
        Biquad.lowPass(8500, sampleRate).run(&r)

        // Normalize total IR energy so room = 1.0 stays controlled around unity wet gain
        var energyL: Float = 0, energyR: Float = 0
        vDSP_svesq(l, 1, &energyL, vDSP_Length(frames))
        vDSP_svesq(r, 1, &energyR, vDSP_Length(frames))
        let scale = Float(0.35 / max(1e-6, Double((energyL + energyR) * 0.5).squareRoot()))
        var s = scale
        vDSP_vsmul(l, 1, &s, &l, 1, vDSP_Length(frames))
        vDSP_vsmul(r, 1, &s, &r, 1, vDSP_Length(frames))
        return (l, r)
    }
}
