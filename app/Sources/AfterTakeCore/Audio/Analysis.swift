import Accelerate
import CoreGraphics
import Foundation

/// Min/max of the mono mix per block of `blockSize` frames, for drawing the waveform when zoomed out.
public struct Peaks: Sendable {
    public let frames: Int
    public let blockSize: Int
    public let mins: [Float]
    public let maxs: [Float]
    /// The loudest absolute value anywhere (for drawing a part at its own scale).
    public let top: Float

    public init(_ pcm: PCM, blockSize: Int = 64) {
        self.init(interleaved: pcm.base, frames: pcm.frames, channels: pcm.channels, blockSize: blockSize)
    }

    public init(interleaved: UnsafePointer<Float>, frames: Int, channels: Int, blockSize: Int) {
        self.frames = frames
        self.blockSize = blockSize
        let n = (frames + blockSize - 1) / blockSize
        var mins = [Float](repeating: 0, count: n)
        var maxs = [Float](repeating: 0, count: n)
        let ch = channels
        let inv = 1 / Float(ch)
        for b in 0..<n {
            let a = b * blockSize, e = min(frames, a + blockSize)
            var lo: Float = .greatestFiniteMagnitude, hi: Float = -.greatestFiniteMagnitude
            for f in a..<e {
                var m: Float = 0
                for c in 0..<ch { m += interleaved[f * ch + c] }
                m *= inv
                lo = min(lo, m); hi = max(hi, m)
            }
            mins[b] = lo; maxs[b] = hi
        }
        self.mins = mins
        self.maxs = maxs
        self.top = max(maxs.max() ?? 0, -(mins.min() ?? 0))
    }
}

/// Log-frequency magnitude spectrogram (one column per hop), kept as 8-bit levels and turned into a quiet
/// grayscale image for the current appearance: louder is darker on white, lighter on black.
/// Sendable by hand: made on the decode queue and handed to the main thread, the only one that draws it (the
/// image cache is the only thing that changes).
public final class Spectrogram: @unchecked Sendable {
    public let levels: Data
    public let width: Int
    public let hop: Int
    public let sampleRate: Double
    public let rows: Int
    public let fMin: Double
    public let fMax: Double
    /// Time (s) of the left edge of column 0: columns are centred on their FFT window.
    public let timeOffset: Double
    private var images: [Bool: CGImage] = [:]

    public init(levels: Data, width: Int, hop: Int, sampleRate: Double, rows: Int, fMin: Double, fMax: Double, timeOffset: Double) {
        self.levels = levels; self.width = width; self.hop = hop; self.sampleRate = sampleRate
        self.rows = rows; self.fMin = fMin; self.fMax = fMax; self.timeOffset = timeOffset
    }

    public static func defaultStops(dark: Bool) -> [(Double, Double, Double)] {
        // quiet is close to the lane behind it; loud runs violet → magenta → amber, so a thin tone or a hiss
        // stands out (2026-12-12, the workbench look)
        dark ? [(0x1B, 0x17, 0x30), (0x2B, 0x1F, 0x4D), (0x48, 0x24, 0x6B), (0x7A, 0x2B, 0x74), (0xB5, 0x44, 0x6A),
                (0xE8, 0x79, 0x5A), (0xF7, 0xC5, 0x6B)]
             : [(0xF4, 0xF1, 0xFA), (0xE0, 0xD6, 0xF2), (0xC7, 0xB2, 0xE6), (0xB0, 0x86, 0xCF), (0xC2, 0x60, 0x9C),
                (0xE0, 0x70, 0x4F), (0xE9, 0xA9, 0x3A)]
    }

    public func image(dark: Bool) -> CGImage? {
        if let img = images[dark] { return img }
        var table = [UInt8]()
        let stops = Self.defaultStops(dark: dark)
        for i in 0..<256 {
            // keep quiet parts quiet; less so on the light ramp, where a faint high band would vanish into the paper
            let t = pow(Double(i) / 255, dark ? 1.7 : 1.15) * Double(stops.count - 1)
            let k = min(Int(t), stops.count - 2), f = t - Double(k)
            let (a, b) = (stops[k], stops[k + 1])
            table += [a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f]
                .map { UInt8(max(0, min(255, $0.rounded()))) }
        }
        guard let base = CGColorSpace(name: CGColorSpace.sRGB),
              let space = CGColorSpace(indexedBaseSpace: base, last: 255, colorTable: table),
              let provider = CGDataProvider(data: levels as CFData),
              let img = CGImage(width: width, height: rows, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                                space: space, bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                                decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        images[dark] = img
        return img
    }

    /// Row (0 = top) for a frequency, for drawing a frequency scale.
    public func row(for hz: Double) -> Double {
        let t = log(hz / fMin) / log(fMax / fMin)
        return Double(rows) * (1 - t)
    }

    public static func compute(_ pcm: PCM, fftSize: Int = 2048, hop: Int = 256, rows: Int = 256,
                               fMin: Double = 40, fMax: Double = 20000, floorDB: Float = -75) -> Spectrogram? {
        let log2n = vDSP_Length(log2(Double(fftSize)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }
        let half = fftSize / 2
        let cols = max(1, (pcm.frames - fftSize) / hop + 1)
        let fMaxC = min(fMax, pcm.sampleRate / 2)

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        // row -> bin range (log spaced), each row averages the bins it covers
        var rowLo = [Int](repeating: 0, count: rows), rowHi = [Int](repeating: 0, count: rows)
        let binHz = pcm.sampleRate / Double(fftSize)
        for r in 0..<rows {
            let t0 = Double(rows - 1 - r) / Double(rows), t1 = Double(rows - r) / Double(rows)
            let f0 = fMin * pow(fMaxC / fMin, t0), f1 = fMin * pow(fMaxC / fMin, t1)
            let b0 = max(1, Int(f0 / binHz)), b1 = max(b0 + 1, Int(ceil(f1 / binHz)))
            rowLo[r] = min(b0, half - 1); rowHi[r] = min(b1, half)
        }

        var dbs = [Float](repeating: -200, count: cols * rows)
        var frame = [Float](repeating: 0, count: fftSize)
        var re = [Float](repeating: 0, count: half), im = [Float](repeating: 0, count: half)
        var mag = [Float](repeating: 0, count: half)
        let ch = pcm.channels
        let scale: Float = 1 / Float(fftSize)

        for col in 0..<cols {
            let start = col * hop
            for i in 0..<fftSize {
                let f = start + i
                var m: Float = 0
                if f < pcm.frames { for c in 0..<ch { m += pcm.base[f * ch + c] } }
                frame[i] = m / Float(ch) * window[i]
            }
            re.withUnsafeMutableBufferPointer { rp in
                im.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    frame.withUnsafeBufferPointer { fp in
                        fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &mag, 1, vDSP_Length(half))
                }
            }
            for r in 0..<rows {
                var acc: Float = 0
                for b in rowLo[r]..<rowHi[r] { acc = max(acc, mag[b]) }
                dbs[r * cols + col] = 10 * log10(acc * scale * scale + 1e-20)
            }
        }

        // map [loudest - range, loudest] to 0...255 (range = -floorDB), so every song gets full contrast
        let top = dbs.max() ?? 0
        let range = -floorDB
        var pixels = [UInt8](repeating: 0, count: cols * rows)
        for i in 0..<dbs.count {
            let v = (dbs[i] - (top - range)) / range
            pixels[i] = UInt8(max(0, min(255, v * 255)))
        }

        return Spectrogram(levels: Data(pixels), width: cols, hop: hop, sampleRate: pcm.sampleRate, rows: rows,
                           fMin: fMin, fMax: fMaxC, timeOffset: Double(fftSize / 2 - hop / 2) / pcm.sampleRate)
    }
}
