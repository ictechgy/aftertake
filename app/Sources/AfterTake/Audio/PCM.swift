import AVFoundation
import Foundation

/// Interleaved float32 PCM, memory-mapped from a raw cache file so many full-length sources cost little RAM.
final class PCM {
    let frames: Int
    let channels: Int
    let sampleRate: Double
    private let data: Data   // keeps the mapping alive
    /// A copy of tiny data: Data keeps up to 14 bytes inline, where a pointer taken inside withUnsafeBytes
    /// does not outlive the call (a three-sample preview would play whatever is on the stack).
    private let owned: UnsafeMutableRawPointer?
    let base: UnsafePointer<Float>

    init(frames: Int, channels: Int, sampleRate: Double, data: Data) {
        self.frames = frames
        self.channels = channels
        self.sampleRate = sampleRate
        self.data = data
        if data.count <= 64 {
            let p = UnsafeMutableRawPointer.allocate(byteCount: max(data.count, 4), alignment: 16)
            data.copyBytes(to: p.assumingMemoryBound(to: UInt8.self), count: data.count)
            owned = p
            base = UnsafePointer(p.assumingMemoryBound(to: Float.self))
        } else {
            owned = nil   // a mapping or a heap buffer: its address holds as long as `data` does
            base = data.withUnsafeBytes { $0.baseAddress!.assumingMemoryBound(to: Float.self) }
        }
    }

    deinit { owned?.deallocate() }

    var duration: Double { Double(frames) / sampleRate }

    @inline(__always) func sample(_ frame: Int, _ ch: Int) -> Float {
        base[frame &* channels &+ min(ch, channels &- 1)]
    }

    /// Mono RMS over [a, b) frames.
    func rms(_ a: Int, _ b: Int) -> Double {
        let lo = max(0, a), hi = min(frames, b)
        guard hi > lo else { return 0 }
        var acc = 0.0
        for f in lo..<hi {
            var m: Float = 0
            for c in 0..<channels { m += base[f * channels + c] }
            let v = Double(m) / Double(channels)
            acc += v * v
        }
        return (acc / Double(hi - lo)).squareRoot()
    }

    enum LoadError: Error { case unreadable(String) }

    /// Maps a raw interleaved float32 file the engine wrote to be played as it is (코덱 미리듣기): no cache.
    static func map(_ url: URL, channels: Int, sampleRate: Double) throws -> PCM {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let frames = data.count / (4 * channels)
        guard frames > 0, data.count % (4 * channels) == 0 else { throw LoadError.unreadable(url.path) }
        return PCM(frames: frames, channels: channels, sampleRate: sampleRate, data: data)
    }

    /// Decodes `audio` (any format AVAudioFile reads) into `<cacheDir>/<key>.f32` once, then maps it.
    static func load(_ audio: URL, cacheDir: URL) throws -> PCM {
        let attrs = try FileManager.default.attributesOfItem(atPath: audio.path)
        let size = (attrs[.size] as? Int) ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let file = try AVAudioFile(forReading: audio)
        let fmt = file.processingFormat
        let channels = Int(fmt.channelCount)
        let sr = fmt.sampleRate
        let key = "\(audio.deletingPathExtension().lastPathComponent)-\(size)-\(Int64(mtime * 1_000_000))-\(channels)ch"
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let cache = cacheDir.appendingPathComponent(key + ".f32")
        if !FileManager.default.fileExists(atPath: cache.path) {
            try decode(file, to: cache)
            // drop stale caches of the same source name
            let prefix = audio.deletingPathExtension().lastPathComponent + "-"
            for old in (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? []
            where old.hasPrefix(prefix) && old.hasSuffix(".f32") && old != cache.lastPathComponent {
                try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(old))
            }
        }
        let data = try Data(contentsOf: cache, options: .alwaysMapped)
        let frames = data.count / (4 * channels)
        guard frames > 0 else { throw LoadError.unreadable(audio.path) }
        return PCM(frames: frames, channels: channels, sampleRate: sr, data: data)
    }

    private static func decode(_ file: AVAudioFile, to out: URL) throws {
        let fmt = file.processingFormat
        let ch = Int(fmt.channelCount)
        let tmp = out.appendingPathExtension("part")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let h = try FileHandle(forWritingTo: tmp)
        defer { try? h.close() }
        let chunk: AVAudioFrameCount = 1 << 16
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunk) else {
            throw LoadError.unreadable(file.url.path)
        }
        var inter = [Float](repeating: 0, count: Int(chunk) * ch)
        file.framePosition = 0
        let total = file.length
        while file.framePosition < total {
            let want = AVAudioFrameCount(min(Int64(chunk), total - file.framePosition))
            try file.read(into: buf, frameCount: want)
            let n = Int(buf.frameLength)
            if n == 0 { break }
            guard let src = buf.floatChannelData else { throw LoadError.unreadable(file.url.path) }
            for c in 0..<ch {
                let p = src[c]
                for f in 0..<n { inter[f * ch + c] = p[f] }
            }
            inter.withUnsafeBytes { h.write(Data(bytes: $0.baseAddress!, count: n * ch * 4)) }
        }
        try h.close()
        if FileManager.default.fileExists(atPath: out.path) { try FileManager.default.removeItem(at: out) }
        try FileManager.default.moveItem(at: tmp, to: out)
    }
}
