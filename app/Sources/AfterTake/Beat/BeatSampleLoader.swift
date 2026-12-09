import AVFoundation
import CryptoKit
import Darwin
import Foundation

enum BeatSampleError: Error {
    case invalidSource, unsafePath, tooLarge, unreadableAudio
}

/// Safely imports, caches, and pitch-shifts custom audio one-shot samples stored inside `<project>/samples/`.
final class BeatSampleLoader: @unchecked Sendable {
    static let shared = BeatSampleLoader()
    static let maxFileBytes: Int64 = 25 * 1024 * 1024
    static let maxFrames: Int = Int(BeatVoices.sampleRate * 12)   // 12 seconds max for beat triggers
    static let allowedExtensions: Set<String> = ["wav", "aif", "aiff", "mp3", "m4a", "flac", "caf"]

    private struct CacheKey: Hashable {
        let url: URL
        let pitchCents: Int
    }

    private struct SampleStamp: Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modified: String
        let changed: String

        private init?(_ info: stat) {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= BeatSampleLoader.maxFileBytes else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
            changed = "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
        }

        static func at(_ url: URL) -> SampleStamp? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            return SampleStamp(info)
        }

        func matches(_ file: FileHandle) -> Bool {
            var info = stat()
            return fstat(file.fileDescriptor, &info) == 0 && SampleStamp(info) == self
        }

        func open(_ url: URL) -> FileHandle? {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            return matches(file) ? file : nil
        }
    }

    private let lock = NSLock()
    private var baseCache: [URL: (stamp: SampleStamp, buffer: VoiceBuffer)] = [:]
    private var pitchedCache: [CacheKey: (stamp: SampleStamp, buffer: VoiceBuffer)] = [:]
    private var digests: [URL: (stamp: SampleStamp, digest: String)] = [:]

    init() {}

    /// Resolve a project-relative `"samples/<filename>"` path only if both `samples/` and the file are non-symlinks
    /// contained inside `projectRoot/samples/`.
    static func safeSampleURL(relativePath: String, in projectRoot: URL) -> URL? {
        guard let clean = BeatDocument.sanitizeSamplePath(relativePath) else { return nil }
        let filename = String(clean.dropFirst("samples/".count))
        let rootResolved = projectRoot.standardizedFileURL.resolvingSymlinksInPath()
        let samplesDir = rootResolved.appendingPathComponent("samples", isDirectory: true)
        var dirInfo = stat()
        guard lstat(samplesDir.path, &dirInfo) == 0, (dirInfo.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let dirResolved = samplesDir.resolvingSymlinksInPath()
        let candidate = dirResolved.appendingPathComponent(filename, isDirectory: false)
        var fileInfo = stat()
        guard lstat(candidate.path, &fileInfo) == 0, (fileInfo.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard candidate.resolvingSymlinksInPath().deletingLastPathComponent().path == dirResolved.path else { return nil }
        return candidate
    }

    /// Copy an external audio file atomically into `<projectRoot>/samples/` and return `"samples/<filename>"`.
    static func importSample(from sourceURL: URL, into projectRoot: URL) throws -> String {
        let src = sourceURL.standardizedFileURL
        let ext = src.pathExtension.lowercased()
        guard allowedExtensions.contains(ext) else { throw BeatSampleError.invalidSource }
        let attrs = try FileManager.default.attributesOfItem(atPath: src.path)
        guard let bytes = attrs[.size] as? NSNumber, bytes.int64Value > 0 else { throw BeatSampleError.invalidSource }
        guard bytes.int64Value <= maxFileBytes else { throw BeatSampleError.tooLarge }
        // Validate audio readability before copying into the project folder.
        let probe = try AVAudioFile(forReading: src)
        guard probe.length > 0, probe.processingFormat.sampleRate > 0 else { throw BeatSampleError.unreadableAudio }

        let rootResolved = projectRoot.standardizedFileURL.resolvingSymlinksInPath()
        let samplesDir = rootResolved.appendingPathComponent("samples", isDirectory: true)
        try FileManager.default.createDirectory(at: samplesDir, withIntermediateDirectories: true)

        let rawStem = src.deletingPathExtension().lastPathComponent
        let cleanStem = rawStem.replacingOccurrences(of: #"[^A-Za-z0-9가-힣_\-]"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let stem = cleanStem.isEmpty ? "sample" : String(cleanStem.prefix(32))
        let name = "\(stem)-\(UUID().uuidString.prefix(8).lowercased()).\(ext)"
        let dst = samplesDir.appendingPathComponent(name, isDirectory: false)
        let tmp = samplesDir.appendingPathComponent(".\(name).tmp")
        let data = try Data(contentsOf: src)
        do {
            try data.write(to: tmp, options: .atomic)
            try FileManager.default.moveItem(at: tmp, to: dst)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        return "samples/\(name)"
    }

    /// Compute a content-based fingerprint for a custom sample path (for `BeatModel.hash`).
    func fingerprint(relativePath: String, in projectRoot: URL?) -> String {
        guard let projectRoot,
              let url = Self.safeSampleURL(relativePath: relativePath, in: projectRoot),
              let stamp = SampleStamp.at(url) else {
            return "missing:\(relativePath)"
        }
        if let cached = lock.withLock({ digests[url] }), cached.stamp == stamp {
            return "sample:\(stamp.size):\(cached.digest)"
        }
        guard let file = stamp.open(url) else { return "missing:\(relativePath)" }
        do {
            var hash = SHA256()
            while let data = try file.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
            guard stamp.matches(file) else { return "missing:\(relativePath)" }
            let hex = hash.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
            lock.withLock { digests[url] = (stamp, hex) }
            return "sample:\(stamp.size):\(hex)"
        } catch {
            return "missing:\(relativePath)"
        }
    }

    /// Load and optionally pitch-shift a custom drum sample cleanly off the audio thread.
    func load(relativePath: String, in projectRoot: URL?, pitchSemi: Double = 0) -> (voice: VoiceBuffer?, warning: String?) {
        guard let projectRoot,
              let url = Self.safeSampleURL(relativePath: relativePath, in: projectRoot),
              let stamp = SampleStamp.at(url) else {
            let name = URL(fileURLWithPath: relativePath).lastPathComponent
            return (nil, String(localized: "커스텀 샘플을 찾지 못해 기본 소리로 재생해요: \(name)"))
        }
        let clampedPitch = min(24.0, max(-24.0, pitchSemi.isFinite ? pitchSemi : 0))
        let cents = Int((clampedPitch * 100).rounded())
        let cacheKey = CacheKey(url: url, pitchCents: cents)
        if let cached = lock.withLock({ pitchedCache[cacheKey] }), cached.stamp == stamp {
            return (cached.buffer, nil)
        }

        let baseBuffer: VoiceBuffer
        if let cachedBase = lock.withLock({ baseCache[url] }), cachedBase.stamp == stamp {
            baseBuffer = cachedBase.buffer
        } else {
            do {
                let decoded = try decode(url: url, stamp: stamp)
                lock.withLock {
                    if baseCache.count >= 64 { baseCache.removeAll(keepingCapacity: true) }
                    baseCache[url] = (stamp, decoded)
                }
                baseBuffer = decoded
            } catch {
                let name = url.lastPathComponent
                return (nil, String(localized: "커스텀 샘플을 읽지 못해 기본 소리로 재생해요: \(name)"))
            }
        }

        let result = cents == 0 ? baseBuffer : Self.pitchShift(baseBuffer, semitones: Double(cents) / 100.0)
        lock.withLock {
            if pitchedCache.count >= 128 { pitchedCache.removeAll(keepingCapacity: true) }
            pitchedCache[cacheKey] = (stamp, result)
        }
        return (result, nil)
    }

    private func decode(url: URL, stamp: SampleStamp) throws -> VoiceBuffer {
        let file = try AVAudioFile(forReading: url)
        guard SampleStamp.at(url) == stamp else { throw BeatSampleError.unsafePath }
        let srcFmt = file.processingFormat
        let channels = AVAudioChannelCount(min(2, max(1, Int(srcFmt.channelCount))))
        guard let dstFmt = AVAudioFormat(standardFormatWithSampleRate: BeatVoices.sampleRate, channels: channels) else {
            throw BeatSampleError.unreadableAudio
        }

        var left: [Float] = []
        var right: [Float] = []
        let chunkFrames: AVAudioFrameCount = 8192

        if abs(srcFmt.sampleRate - BeatVoices.sampleRate) < 1 && srcFmt.channelCount == channels {
            guard let buf = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: chunkFrames) else {
                throw BeatSampleError.unreadableAudio
            }
            while left.count < Self.maxFrames {
                try file.read(into: buf)
                guard buf.frameLength > 0, let data = buf.floatChannelData else { break }
                let take = min(Int(buf.frameLength), Self.maxFrames - left.count)
                left.append(contentsOf: UnsafeBufferPointer(start: data[0], count: take))
                if channels == 2 {
                    right.append(contentsOf: UnsafeBufferPointer(start: data[1], count: take))
                }
                if Int(buf.frameLength) < Int(chunkFrames) { break }
            }
        } else {
            guard let converter = AVAudioConverter(from: srcFmt, to: dstFmt),
                  let inBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: chunkFrames),
                  let outBuf = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: chunkFrames) else {
                throw BeatSampleError.unreadableAudio
            }
            var reachedEOF = false
            while left.count < Self.maxFrames {
                var convertError: NSError?
                let status = converter.convert(to: outBuf, error: &convertError) { requested, outStatus in
                    if reachedEOF {
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    do {
                        let toRead = min(requested, chunkFrames)
                        try file.read(into: inBuf, frameCount: toRead)
                        if inBuf.frameLength == 0 {
                            reachedEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        outStatus.pointee = .haveData
                        return inBuf
                    } catch {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if let convertError { throw convertError }
                if outBuf.frameLength > 0, let data = outBuf.floatChannelData {
                    let take = min(Int(outBuf.frameLength), Self.maxFrames - left.count)
                    left.append(contentsOf: UnsafeBufferPointer(start: data[0], count: take))
                    if channels == 2 {
                        right.append(contentsOf: UnsafeBufferPointer(start: data[1], count: take))
                    }
                }
                if status == .endOfStream || outBuf.frameLength == 0 { break }
            }
        }

        guard SampleStamp.at(url) == stamp else { throw BeatSampleError.unsafePath }
        guard !left.isEmpty, left.allSatisfy(\.isFinite), right.allSatisfy(\.isFinite) else {
            throw BeatSampleError.unreadableAudio
        }
        // Prevent internal sample clipping above unity while preserving quiet samples cleanly.
        let maxPeak = max(left.map(abs).max() ?? 0, right.map(abs).max() ?? 0)
        if maxPeak > 1.0 {
            let s = 1.0 / maxPeak
            left = left.map { $0 * s }
            right = right.map { $0 * s }
        }
        if channels == 2 {
            return VoiceBuffer(left: BeatVoices.tapered(left, seconds: 0.01),
                               right: BeatVoices.tapered(right, seconds: 0.01))
        }
        return VoiceBuffer(mono: BeatVoices.tapered(left, seconds: 0.01))
    }

    /// Resample a VoiceBuffer cleanly by `semitones` (-24...24) using linear interpolation.
    static func pitchShift(_ buffer: VoiceBuffer, semitones: Double) -> VoiceBuffer {
        let clamped = min(24.0, max(-24.0, semitones))
        guard abs(clamped) >= 0.01, buffer.frames > 1 else { return buffer }
        let ratio = pow(2.0, clamped / 12.0)
        let outFrames = max(1, min(Self.maxFrames, Int((Double(buffer.frames) / ratio).rounded(.down))))
        if buffer.channels == 2 {
            var l = [Float](repeating: 0, count: outFrames)
            var r = [Float](repeating: 0, count: outFrames)
            for i in 0..<outFrames {
                let src = Double(i) * ratio
                let idx = Int(src)
                let frac = Float(src - Double(idx))
                if idx + 1 < buffer.frames {
                    l[i] = buffer.data[2 * idx] * (1 - frac) + buffer.data[2 * (idx + 1)] * frac
                    r[i] = buffer.data[2 * idx + 1] * (1 - frac) + buffer.data[2 * (idx + 1) + 1] * frac
                } else if idx < buffer.frames {
                    l[i] = buffer.data[2 * idx] * (1 - frac)
                    r[i] = buffer.data[2 * idx + 1] * (1 - frac)
                }
            }
            return VoiceBuffer(left: BeatVoices.tapered(l, seconds: 0.01),
                               right: BeatVoices.tapered(r, seconds: 0.01))
        } else {
            var m = [Float](repeating: 0, count: outFrames)
            for i in 0..<outFrames {
                let src = Double(i) * ratio
                let idx = Int(src)
                let frac = Float(src - Double(idx))
                if idx + 1 < buffer.frames {
                    m[i] = buffer.data[idx] * (1 - frac) + buffer.data[idx + 1] * frac
                } else if idx < buffer.frames {
                    m[i] = buffer.data[idx] * (1 - frac)
                }
            }
            return VoiceBuffer(mono: BeatVoices.tapered(m, seconds: 0.01))
        }
    }
}
