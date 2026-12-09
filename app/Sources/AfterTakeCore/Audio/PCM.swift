import AVFoundation
import Foundation

/// Interleaved float32 PCM, memory-mapped from a raw cache file so many full-length sources cost little RAM.
public final class PCM {
    public let frames: Int
    public let channels: Int
    public let sampleRate: Double
    private let backing: NSData   // keeps the mapping/buffer alive
    /// A copy of tiny data: Data keeps up to 14 bytes inline, where a pointer taken inside withUnsafeBytes
    /// does not outlive the call (a three-sample preview would play whatever is on the stack).
    private let owned: UnsafeMutableRawPointer?
    public let base: UnsafePointer<Float>

    public convenience init(frames: Int, channels: Int, sampleRate: Double, data: Data) {
        self.init(frames: frames, channels: channels, sampleRate: sampleRate, mapped: data as NSData)
    }

    private init(frames: Int, channels: Int, sampleRate: Double, mapped: NSData) {
        self.frames = frames
        self.channels = channels
        self.sampleRate = sampleRate
        self.backing = mapped
        if mapped.length <= 64 {
            let p = UnsafeMutableRawPointer.allocate(byteCount: max(mapped.length, 4), alignment: 16)
            p.initializeMemory(as: UInt8.self, repeating: 0, count: max(mapped.length, 4))
            if mapped.length > 0 { mapped.getBytes(p, length: mapped.length) }
            owned = p
            base = UnsafePointer(p.assumingMemoryBound(to: Float.self))
        } else {
            owned = nil   // a mapping or a heap buffer: its address holds as long as `backing` does
            base = mapped.bytes.assumingMemoryBound(to: Float.self)
        }
    }

    deinit { owned?.deallocate() }

    public var duration: Double { Double(frames) / sampleRate }

    @inline(__always) public func sample(_ frame: Int, _ ch: Int) -> Float {
        base[frame &* channels &+ min(ch, channels &- 1)]
    }

    /// Mono RMS over [a, b) frames.
    public func rms(_ a: Int, _ b: Int) -> Double {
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

    public enum LoadError: Error { case unreadable(String) }

    /// Maps a raw interleaved float32 file the engine wrote to be played as it is (코덱 미리듣기): no cache.
    public static func map(_ url: URL, channels: Int, sampleRate: Double) throws -> PCM {
        guard channels > 0, sampleRate > 0 else { throw LoadError.unreadable(url.path) }
        let data = try NSData(contentsOf: url, options: .alwaysMapped)
        let frames = data.length / (4 * channels)
        guard frames > 0, data.length % (4 * channels) == 0 else { throw LoadError.unreadable(url.path) }
        return PCM(frames: frames, channels: channels, sampleRate: sampleRate, mapped: data)
    }

    /// Decodes `audio` (any format AVAudioFile reads) into `<cacheDir>/<key>.f32` once, then maps it.
    /// Loads of one file at once (another caller asking before the first is done) each decode into a temp file of
    /// their own; the first to finish puts its file in place and the others map that one.
    public static func load(_ audio: URL, cacheDir: URL) throws -> PCM {
        let attrs = try FileManager.default.attributesOfItem(atPath: audio.path)
        let size = (attrs[.size] as? Int) ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let file = try AVAudioFile(forReading: audio)
        let fmt = file.processingFormat
        let channels = Int(fmt.channelCount)
        let sr = fmt.sampleRate
        guard channels > 0, sr > 0 else { throw LoadError.unreadable(audio.path) }
        let key = "\(audio.deletingPathExtension().lastPathComponent)-\(size)-\(Int64(mtime * 1_000_000))-\(channels)ch"
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let cache = cacheDir.appendingPathComponent(key + ".f32")
        guard !FileManager.default.fileExists(atPath: cache.path) else {
            return try mapCache(cache, channels: channels, sampleRate: sr, source: audio)
        }
        try decode(file, to: cache)
        // mapped before anything is cleaned up: a mapping holds its file even if another load removes it later
        let pcm = try mapCache(cache, channels: channels, sampleRate: sr, source: audio)
        // drop stale caches of the same source name, and temp files a decode left behind (the app quit mid-way)
        let prefix = audio.deletingPathExtension().lastPathComponent + "-"
        let hourAgo = Date().addingTimeInterval(-3600)
        for old in (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? [] {
            let url = cacheDir.appendingPathComponent(old)
            let stale = old.hasPrefix(prefix) && old.hasSuffix(".f32") && old != cache.lastPathComponent
            let leftover = (old.hasPrefix(prefix) || old.hasPrefix("." + prefix)) && old.hasSuffix(".part")
                && ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantFuture) < hourAgo
            if stale || leftover { try? FileManager.default.removeItem(at: url) }
        }
        return pcm
    }

    private static func mapCache(_ cache: URL, channels: Int, sampleRate: Double, source: URL) throws -> PCM {
        guard channels > 0, sampleRate > 0 else { throw LoadError.unreadable(source.path) }
        let data = try NSData(contentsOf: cache, options: .alwaysMapped)
        let frames = data.length / (4 * channels)
        guard frames > 0 else { throw LoadError.unreadable(source.path) }
        return PCM(frames: frames, channels: channels, sampleRate: sampleRate, mapped: data)
    }

    private static func decode(_ file: AVAudioFile, to out: URL) throws {
        let fmt = file.processingFormat
        let ch = Int(fmt.channelCount)
        guard ch > 0 else { throw LoadError.unreadable(file.url.path) }
        // a temp file of its own: two decodes of one file at once wrote into one shared temp file and moved (or
        // deleted) each other's half-written audio, so a fix never loaded, or loaded cut short
        let tmp = out.deletingLastPathComponent()
            .appendingPathComponent(".\(out.lastPathComponent).\(UUID().uuidString.prefix(8).lowercased()).part")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        var placed = false
        defer { if !placed { try? FileManager.default.removeItem(at: tmp) } }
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
            try inter.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                let view = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: n * ch * 4, deallocator: .none)
                try h.write(contentsOf: view)
            }
        }
        try h.close()
        do {
            try FileManager.default.moveItem(at: tmp, to: out)
            placed = true
        } catch {
            // another decode of the same audio finished first: its file is complete and the same, so it stays
            guard FileManager.default.fileExists(atPath: out.path) else { throw error }
        }
    }
}
