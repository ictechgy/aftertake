import AudioToolbox
import CryptoKit
import Darwin
import Foundation

enum BeatAudioError: Error {
    case unsafePath, tooLarge, unreadable, noInput, overrun, recordingLimit
}

struct BeatAudioExportError: LocalizedError {
    let clips: [String]

    var errorDescription: String? {
        let names = clips.joined(separator: ", ")
        return String(localized: "오디오 클립을 읽을 수 없어 내보내지 못했어요. \(names)")
    }
}

/// Open files relative to pinned directories. Neither a symlinked directory nor a symlinked
/// file (including a path swapped after validation) can redirect the audio reader or writer.
enum BeatAudioFiles {
    static let maxBytes: Int64 = 512 * 1024 * 1024

    static func directory(_ url: URL) throws -> Int32 {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw BeatAudioError.unsafePath
        }
        let pinned = Darwin.open(url.resolvingSymlinksInPath().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard pinned >= 0 else { throw BeatAudioError.unsafePath }
        var opened = stat()
        guard fstat(pinned, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
            Darwin.close(pinned)
            throw BeatAudioError.unsafePath
        }
        return pinned
    }

    static func childDirectory(_ name: String, in parent: Int32, create: Bool = false) throws -> Int32 {
        guard BeatDocument.safeSlug(name) != nil else { throw BeatAudioError.unsafePath }
        if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw BeatAudioError.unsafePath }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw BeatAudioError.unsafePath
        }
        let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw BeatAudioError.unsafePath }
        var opened = stat()
        guard fstat(child, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
            Darwin.close(child)
            throw BeatAudioError.unsafePath
        }
        return child
    }

    static func input(_ name: String, in directory: Int32) throws -> FileHandle {
        guard BeatDocument.safeSlug(name) != nil else { throw BeatAudioError.unsafePath }
        var original = stat()
        guard fstatat(directory, name, &original, AT_SYMLINK_NOFOLLOW) == 0, original.st_mode & S_IFMT == S_IFREG else {
            throw BeatAudioError.unsafePath
        }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw BeatAudioError.unsafePath }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG, opened.st_size > 0,
              opened.st_dev == original.st_dev, opened.st_ino == original.st_ino else { throw BeatAudioError.unsafePath }
        guard opened.st_size <= maxBytes else { throw BeatAudioError.tooLarge }
        return file
    }

    static func input(_ relative: String, in root: URL) throws -> FileHandle {
        guard let path = BeatDocument.safeAudioPath(relative) else { throw BeatAudioError.unsafePath }
        let parts = path.split(separator: "/")
        let parent = try directory(root)
        defer { Darwin.close(parent) }
        let child = try childDirectory(String(parts[0]), in: parent)
        defer { Darwin.close(child) }
        return try input(String(parts[1]), in: child)
    }

    static func recordings(in root: URL) throws -> Int32 {
        let parent = try directory(root)
        defer { Darwin.close(parent) }
        return try childDirectory("recordings", in: parent, create: true)
    }

    static func removeRecording(_ relative: String, in root: URL) {
        guard let path = BeatDocument.safeAudioPath(relative), path.hasPrefix("recordings/"),
              let parent = try? directory(root) else { return }
        defer { Darwin.close(parent) }
        guard let dir = try? childDirectory("recordings", in: parent) else { return }
        defer { Darwin.close(dir) }
        unlinkat(dir, String(path.dropFirst("recordings/".count)), 0)
    }

    /// Per-session cache. Pin a read-only handle to our own inode, then remove the name
    /// *before* decoding. Only the loader and snapshots can retain the resulting PCM.
    static func clipBacking(in root: URL) throws -> (writer: FileHandle, reader: FileHandle) {
        let project = try directory(root)
        defer { Darwin.close(project) }
        let cache = try childDirectory("cache", in: project, create: true)
        defer { Darwin.close(cache) }
        let clips = try childDirectory("clips", in: cache, create: true)
        defer { Darwin.close(clips) }
        let name = UUID().uuidString + ".pcm"
        let fd = openat(clips, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BeatAudioError.unsafePath }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let readFD = openat(clips, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        let removed = unlinkat(clips, name, 0)
        guard readFD >= 0 else { throw BeatAudioError.unsafePath }
        let reader = FileHandle(fileDescriptor: readFD, closeOnDealloc: true)
        var a = stat(), b = stat()
        guard removed == 0, fstat(fd, &a) == 0, fstat(readFD, &b) == 0, a.st_nlink == 0,
              a.st_dev == b.st_dev, a.st_ino == b.st_ino else { throw BeatAudioError.unsafePath }
        return (writer, reader)
    }

    static func writeComp(_ voice: VoiceBuffer, in root: URL) throws -> String {
        let dir = try recordings(in: root)
        defer { Darwin.close(dir) }
        let pending = try PendingFile(directory: dir, prefix: "comp", ext: "wav")
        let header = WAV.headerFloat32(frames: voice.frames, channels: voice.channels, sampleRate: 48_000)
        // Comp gains can exceed unity. A float WAV keeps that headroom for the track and master.
        let byteCount = voice.frames * voice.channels * MemoryLayout<Float>.size
        guard header.count + byteCount <= maxBytes else { throw BeatAudioError.tooLarge }
        try pending.file.write(contentsOf: header)
        let samples = UnsafeRawPointer(voice.data)
        let chunk = 1 << 18
        for offset in stride(from: 0, to: byteCount, by: chunk) {
            try pending.file.write(contentsOf: Data(bytes: samples + offset, count: min(chunk, byteCount - offset)))
        }
        try pending.publish()
        return "recordings/" + pending.name
    }

    /// A unique file stays hidden until its complete contents are published under the final name.
    final class PendingFile {
        let file: FileHandle
        private let directory: Int32
        private let temporary: String
        let name: String

        init(directory: Int32, prefix: String, ext: String) throws {
            self.directory = directory
            name = "\(prefix)-\(UUID().uuidString.lowercased()).\(ext)"
            temporary = ".\(name).part"
            let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw BeatAudioError.unsafePath }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        func publish() throws {
            try file.synchronize()
            try file.close()
            guard renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL)) == 0 else {
                throw BeatAudioError.unsafePath
            }
        }

        deinit { unlinkat(directory, temporary, 0) }
    }
}

@_cdecl("aftertake_read_audio")
private func readBeatAudio(_ context: UnsafeMutableRawPointer, _ position: Int64, _ count: UInt32,
                           _ buffer: UnsafeMutableRawPointer, _ actual: UnsafeMutablePointer<UInt32>) -> OSStatus {
    let fd = context.load(as: Int32.self)
    let n = pread(fd, buffer, Int(count), position)
    guard n >= 0 else { return kAudioFileUnspecifiedError }
    actual.pointee = UInt32(n)
    return noErr
}

@_cdecl("aftertake_audio_size")
private func sizeBeatAudio(_ context: UnsafeMutableRawPointer) -> Int64 {
    var info = stat()
    return fstat(context.load(as: Int32.self), &info) == 0 ? info.st_size : 0
}

/// Decompresses via a validated file descriptor and prepares interleaved PCM on the build queue.
final class BeatAudioClipLoader: @unchecked Sendable {
    static let shared = BeatAudioClipLoader()
    static let sampleRate = 48_000.0
    static let maxFrames = 128 * 1024 * 1024
    static let maxResidentBytes = min(512 * 1024 * 1024, Int(ProcessInfo.processInfo.physicalMemory / 8))
    static let mappedThreshold = 8 * 1024 * 1024
    static let maxMappedBytes = 4 * 1024 * 1024 * 1024
    private static let sourceCacheBytes = 32 * 1024 * 1024

    struct Asset {
        let voice: VoiceBuffer
        let peaks: Peaks
        var bytes: Int { voice.frames * voice.channels * MemoryLayout<Float>.size }
        var residentBytes: Int { voice.isMapped ? 0 : bytes }
        var mappedBytes: Int { voice.isMapped ? bytes : 0 }
        var duration: Double { Double(voice.frames) / BeatAudioClipLoader.sampleRate }
    }

    private struct Stamp: Equatable {
        let device: Int32
        let inode: UInt64
        let bytes: Int64
        let sec: Int
        let nanos: Int
        let changeSec: Int
        let changeNanos: Int

        init(_ file: FileHandle) throws {
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0 else { throw BeatAudioError.unsafePath }
            device = info.st_dev; inode = info.st_ino; bytes = info.st_size
            sec = info.st_mtimespec.tv_sec; nanos = info.st_mtimespec.tv_nsec
            changeSec = info.st_ctimespec.tv_sec; changeNanos = info.st_ctimespec.tv_nsec
        }
    }

    private let lock = NSLock()
    private var assets: [String: (Stamp, Asset)] = [:]
    private var cacheOrder: [String] = []
    private struct ClipKey: Hashable {
        let root: String
        let id: String
    }
    private struct CachedClip {
        let clip: AudioClip
        let frames: Int
        let stamps: [String: Stamp]
        let asset: Asset
    }
    private var clips: [ClipKey: CachedClip] = [:]
    private var clipOrder: [ClipKey] = []
    private var clipBytes = 0, mappedBytes = 0
    private var digests: [String: (Stamp, String)] = [:]

    func load(_ relative: String, in root: URL) throws -> Asset {
        let key = root.path + "/" + relative
        let file = try BeatAudioFiles.input(relative, in: root)
        let stamp = try Stamp(file)
        if let cached = lock.withLock({ assets[key] }), cached.0 == stamp { return cached.1 }
        let decoder = try Decoder(file)
        let bytes = decoder.frames * decoder.channels * MemoryLayout<Float>.size
        guard decoder.frames <= Self.maxFrames, bytes <= Self.maxResidentBytes else { throw BeatAudioError.tooLarge }
        let voice = VoiceBuffer(frames: decoder.frames, channels: decoder.channels)
        try decoder.read(0..<voice.frames) { start, count, pcm in
            let out = voice.data + start * voice.channels
            for i in 0..<(count * voice.channels) { out[i] = beatClean(pcm[i]) }
        }
        guard try Stamp(file) == stamp else { throw BeatAudioError.unreadable }
        let asset = Asset(voice: voice, peaks: Self.peaks(for: voice))
        lock.withLock {
            guard asset.bytes <= Self.sourceCacheBytes else { return }
            cacheOrder.removeAll { $0 == key }
            assets[key] = (stamp, asset)
            cacheOrder.append(key)
            var bytes = assets.values.reduce(0) { $0 + $1.1.bytes }
            while bytes > Self.sourceCacheBytes, !cacheOrder.isEmpty {
                bytes -= assets.removeValue(forKey: cacheOrder.removeFirst())?.1.bytes ?? 0
            }
        }
        return asset
    }

    func fingerprint(_ relative: String, in root: URL?) -> String {
        guard let root, let file = try? BeatAudioFiles.input(relative, in: root),
              let stamp = try? Stamp(file) else { return "missing" }
        let key = root.path + "/" + relative
        if let cached = lock.withLock({ digests[key] }), cached.0 == stamp { return cached.1 }
        do {
            var hash = SHA256()
            var bytes: Int64 = 0
            while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
                bytes += Int64(data.count)
                guard bytes <= stamp.bytes else { return "missing" }
                hash.update(data: data)
            }
            guard bytes == stamp.bytes, try Stamp(file) == stamp else { return "missing" }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            lock.withLock {
                if digests.count >= 4096 { digests.removeAll(keepingCapacity: true) }
                digests[key] = (stamp, digest)
            }
            return digest
        } catch { return "missing" }
    }

    static func importFile(_ url: URL, into root: URL) throws -> (path: String, duration: Double) {
        let parent = try BeatAudioFiles.directory(url.deletingLastPathComponent())
        defer { Darwin.close(parent) }
        let file = try BeatAudioFiles.input(url.lastPathComponent, in: parent)
        return try importFile(file, ext: url.pathExtension, into: root)
    }

    static func importFile(_ file: FileHandle, ext: String, into root: URL) throws -> (path: String, duration: Double) {
        let ext = ext.lowercased()
        guard BeatSampleLoader.allowedExtensions.contains(ext) else { throw BeatAudioError.unreadable }
        let before = try Stamp(file)
        let decoder = try Decoder(file)
        guard decoder.frames <= maxFrames else { throw BeatAudioError.tooLarge }
        try decoder.read(0..<decoder.frames) { _, _, _ in }
        try file.seek(toOffset: 0)
        let dst = try BeatAudioFiles.recordings(in: root)
        defer { Darwin.close(dst) }
        let tmp = try BeatAudioFiles.PendingFile(directory: dst, prefix: "import", ext: ext)
        var bytes: Int64 = 0
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
            bytes += Int64(data.count)
            guard bytes <= before.bytes else { throw BeatAudioError.tooLarge }
            try tmp.file.write(contentsOf: data)
        }
        guard bytes == before.bytes, try Stamp(file) == before else { throw BeatAudioError.unreadable }
        try tmp.publish()
        return ("recordings/" + tmp.name, Double(decoder.frames) / sampleRate)
    }

    private final class Decoder {
        let file: FileHandle
        let stamp: Stamp
        let frames: Int
        let channels: Int
        private let audioFile: AudioFileID
        private let ext: ExtAudioFileRef
        private let context: UnsafeMutablePointer<Int32>
        private let nativeRate: Double
        private var hasRead = false

        init(_ file: FileHandle) throws {
            self.file = file
            stamp = try Stamp(file)
            let context = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
            context.initialize(to: file.fileDescriptor)
            var opened = false
            defer { if !opened { context.deallocate() } }
            var af: AudioFileID?
            guard AudioFileOpenWithCallbacks(context, readBeatAudio, nil, sizeBeatAudio, nil, 0, &af) == noErr,
                  let af else { throw BeatAudioError.unreadable }
            defer { if !opened { AudioFileClose(af) } }
            var wrapped: ExtAudioFileRef?
            guard ExtAudioFileWrapAudioFileID(af, false, &wrapped) == noErr, let wrapped else {
                throw BeatAudioError.unreadable
            }
            defer { if !opened { ExtAudioFileDispose(wrapped) } }
            var source = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard ExtAudioFileGetProperty(wrapped, kExtAudioFileProperty_FileDataFormat, &size, &source) == noErr,
                  source.mSampleRate.isFinite, (1...1_000_000).contains(source.mSampleRate),
                  source.mChannelsPerFrame > 0 else { throw BeatAudioError.unreadable }
            let channels = min(2, source.mChannelsPerFrame)
            var format = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: channels * 4, mFramesPerPacket: 1,
                mBytesPerFrame: channels * 4, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
            guard ExtAudioFileSetProperty(wrapped, kExtAudioFileProperty_ClientDataFormat, size, &format) == noErr else {
                throw BeatAudioError.unreadable
            }
            var nativeFrames: Int64 = 0
            size = UInt32(MemoryLayout<Int64>.size)
            guard ExtAudioFileGetProperty(wrapped, kExtAudioFileProperty_FileLengthFrames, &size, &nativeFrames) == noErr,
                  nativeFrames > 0 else { throw BeatAudioError.unreadable }
            let expected = (Double(nativeFrames) * sampleRate / source.mSampleRate).rounded(.up)
            guard expected < Double(Int.max / 8) else { throw BeatAudioError.tooLarge }
            frames = Int(expected)
            self.channels = Int(channels)
            nativeRate = source.mSampleRate
            self.audioFile = af
            self.ext = wrapped
            self.context = context
            opened = true
        }

        deinit {
            ExtAudioFileDispose(ext)
            AudioFileClose(audioFile)
            context.deallocate()
        }

        /// The range is on the 48 kHz timeline. For SRC, seek to an aligned native frame
        /// before the range so the filter has history and retains its phase across adjacent reads.
        func read(_ range: Range<Int>, consume: (Int, Int, UnsafePointer<Float>) -> Void) throws {
            guard !range.isEmpty else { return }
            var nativeStart = range.lowerBound
            if nativeRate != sampleRate {
                let ratio = nativeRate / sampleRate
                nativeStart = Int(Double(max(0, range.lowerBound - 2048)) * ratio)
                if nativeRate.rounded() == nativeRate {
                    var a = Int(nativeRate), b = Int(sampleRate)
                    while b != 0 { (a, b) = (b, a % b) }
                    let alignment = Int(nativeRate) / a
                    nativeStart -= nativeStart % alignment
                }
            }
            if hasRead || nativeStart > 0 {
                guard ExtAudioFileSeek(ext, Int64(nativeStart)) == noErr else { throw BeatAudioError.unreadable }
            }
            hasRead = true
            var position = Int((Double(nativeStart) * sampleRate / nativeRate).rounded())
            try withUnsafeTemporaryAllocation(of: Float.self, capacity: 4096 * channels) { pcm in
                let samples = pcm.baseAddress!
                while position < range.upperBound {
                    var count = UInt32(min(4096, range.upperBound - position))
                    var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(channels), mDataByteSize: count * UInt32(channels * 4), mData: samples))
                    guard ExtAudioFileRead(ext, &count, &buffers) == noErr else { throw BeatAudioError.unreadable }
                    if count == 0 {
                        // The reported duration rounds up. A converter can round its final frame down.
                        guard nativeRate != sampleRate, range.upperBound == frames,
                              position >= frames - 1, position > range.lowerBound else { throw BeatAudioError.unreadable }
                        break
                    }
                    let first = max(range.lowerBound, position)
                    let end = position + Int(count)
                    if first < end { consume(first, end - first, UnsafePointer(samples + (first - position) * channels)) }
                    position = end
                }
            }
        }
    }

    /// A song stem uses the same sample clock and seek history as an imported beat clip.
    static func window(_ file: FileHandle, frames range: Range<Int>) throws -> VoiceBuffer {
        let decoder = try Decoder(file)
        // project.json reports song duration rounded to four decimal places (up to 2.4 frames).
        guard range.lowerBound >= 0, range.lowerBound < decoder.frames, range.upperBound <= decoder.frames + 3,
              range.count <= maxFrames, range.count * decoder.channels * 4 <= maxResidentBytes else {
            throw BeatAudioError.unreadable
        }
        let voice = VoiceBuffer(frames: range.count, channels: decoder.channels)
        try decoder.read(range.lowerBound..<min(range.upperBound, decoder.frames)) { start, count, pcm in
            (voice.data + (start - range.lowerBound) * voice.channels).update(from: pcm, count: count * voice.channels)
        }
        guard try Stamp(file) == decoder.stamp else { throw BeatAudioError.unreadable }
        return voice
    }

    static func peaks(for voice: VoiceBuffer) -> Peaks {
        Peaks(interleaved: UnsafePointer(voice.data), frames: voice.frames, channels: voice.channels,
              blockSize: max(64, voice.frames / 1500))
    }

    private struct Source: Equatable {
        let path: String
        let shift: Int
        let gain: Float
        let take: Bool

        init(path: String, take: AudioTake? = nil) {
            self.path = path
            shift = BeatAudioClipLoader.frames(take?.latencySeconds ?? 0)
            gain = beatLinearGain(Float(take?.gain_db ?? 0))
            self.take = take != nil
        }
    }

    private struct Span {
        var start: Int
        var end: Int
        let source: Source?
        let fade: Int
    }

    func prune(in root: URL, keeping ids: Set<String>) {
        lock.withLock {
            clipOrder.removeAll { key in
                guard key.root == root.path, !ids.contains(key.id) else { return false }
                if let old = clips.removeValue(forKey: key)?.asset {
                    clipBytes -= old.residentBytes
                    mappedBytes -= old.mappedBytes
                }
                return true
            }
        }
    }

    func flattened(_ clip: AudioClip, secondsPerBar: Double, in root: URL,
                   byteLimit: Int = maxResidentBytes, mappedLimit: Int = maxMappedBytes) throws -> Asset? {
        let key = ClipKey(root: root.path, id: clip.id)
        // Moves, labels, mutes and tempo edits preserving the source frame count have
        // no effect on flattened audio, even while the previous snapshot is playing.
        var content = clip
        content.name = nil
        content.muted = nil
        content.track_id = ""
        content.start_bar = 0
        content.length_bars = 0
        let frames = Self.frames(clip.length_bars * secondsPerBar)
        if let cached = lock.withLock({ clips[key] }), cached.clip == content, cached.frames == frames,
           cached.stamps.allSatisfy({ path, stamp in
               guard let file = try? BeatAudioFiles.input(path, in: root) else { return false }
               return (try? Stamp(file)) == stamp
           }) {
            guard cached.asset.residentBytes <= byteLimit, cached.asset.mappedBytes <= mappedLimit else { throw BeatAudioError.tooLarge }
            lock.withLock {
                if clips[key]?.asset.voice === cached.asset.voice {
                    clipOrder.removeAll { $0 == key }
                    clipOrder.append(key)
                }
            }
            return cached.asset
        }
        var decoders: [String: Decoder] = [:]
        func decoder(for source: Source) throws -> Decoder {
            if let decoder = decoders[source.path] { return decoder }
            let decoder = try Decoder(BeatAudioFiles.input(source.path, in: root))
            decoders[source.path] = decoder
            return decoder
        }
        guard let voice = try flatten(clip, secondsPerBar: secondsPerBar, byteLimit: byteLimit,
                                      mappedLimit: mappedLimit, root: root, decoder: decoder(for:)) else { return nil }
        let stamps = try decoders.mapValues { decoder in
            guard try Stamp(decoder.file) == decoder.stamp else { throw BeatAudioError.unreadable }
            return decoder.stamp
        }
        let asset = Asset(voice: voice, peaks: Self.peaks(for: voice))
        return lock.withLock {
            if let existing = clips[key], existing.clip == content, existing.frames == frames,
               existing.stamps == stamps,
               existing.asset.residentBytes <= byteLimit, existing.asset.mappedBytes <= mappedLimit {
                clipOrder.removeAll { $0 == key }
                clipOrder.append(key)
                return existing.asset
            }
            let cached = CachedClip(clip: content, frames: frames, stamps: stamps, asset: asset)
            let old = clips.updateValue(cached, forKey: key)?.asset
            clipBytes += asset.residentBytes - (old?.residentBytes ?? 0)
            mappedBytes += asset.mappedBytes - (old?.mappedBytes ?? 0)
            clipOrder.removeAll { $0 == key }
            clipOrder.append(key)
            while clipBytes > Self.maxResidentBytes || mappedBytes > Self.maxMappedBytes
                    || clipOrder.count > BeatDocument.maxAudioClips {
                if let old = clips.removeValue(forKey: clipOrder.removeFirst())?.asset {
                    clipBytes -= old.residentBytes
                    mappedBytes -= old.mappedBytes
                }
            }
            return asset
        }
    }

    func flatten(_ clip: AudioClip, secondsPerBar: Double, in root: URL) throws -> VoiceBuffer? {
        try flattened(clip, secondsPerBar: secondsPerBar, in: root)?.voice
    }

    /// Comp ranges use untrimmed clip time. Decode only the visible portions of the selected
    /// ranges and the neighbouring seam samples, accumulating straight into the final buffer.
    private func flatten(_ clip: AudioClip, secondsPerBar: Double, byteLimit: Int,
                         mappedLimit: Int, root: URL, decoder: (Source) throws -> Decoder) throws -> VoiceBuffer? {
        guard clip.file != nil || clip.activeTake != nil || clip.comp?.isEmpty == false else {
            throw BeatAudioError.unreadable
        }
        let fallback = clip.activeTake.map { Source(path: $0.file, take: $0) } ?? clip.file.map { Source(path: $0) }
        let takes = Dictionary((clip.takes ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let offset = Self.frames(clip.offset_s ?? 0)
        let requested = max(1, Self.frames(clip.length_bars * secondsPerBar))
        let limit = offset + requested
        var selections: [Span] = []
        for segment in clip.comp ?? [] {
            guard let take = takes[segment.take_id] else { continue }
            let start = Self.frames(segment.start_s)
            let end = Self.frames(segment.end_s)
            guard start < end, start < limit else { continue }
            let chosen = Source(path: take.file, take: take)
            let fade = Self.frames((segment.fade_ms ?? CompSegment.defaultFadeMS) / 1000)
            // Later selections take precedence in intersections; keep the uncovered portions.
            var next: [Span] = []
            for old in selections {
                if old.end <= start || old.start >= end { next.append(old); continue }
                if old.start < start {
                    var left = old
                    left.end = start
                    next.append(left)
                }
                if old.end > end {
                    var right = old
                    right.start = end
                    next.append(right)
                }
            }
            next.append(Span(start: start, end: end, source: chosen, fade: fade))
            selections = next
        }
        var spans: [Span] = []
        var cursor = 0
        for span in selections.sorted(by: { $0.start < $1.start }) {
            if span.start > cursor { spans.append(Span(start: cursor, end: span.start, source: fallback, fade: span.fade)) }
            spans.append(span)
            cursor = span.end
        }
        var sourceEnd = cursor
        if cursor < limit, let fallback { sourceEnd = max(sourceEnd, try decoder(fallback).frames - fallback.shift) }
        let count = min(requested, max(0, sourceEnd - offset))
        guard count > 0 else { return nil }
        if cursor < offset + count {
            spans.append(Span(start: cursor, end: offset + count, source: fallback,
                              fade: Self.frames(CompSegment.defaultFadeMS / 1000)))
        }
        func halfWidth(_ a: Span, _ b: Span) -> Int {
            guard a.source != b.source else { return 0 }
            return max(1, min(max(a.fade, b.fade) / 2, (a.end - a.start) / 2, (b.end - b.start) / 2))
        }
        var reads: [(source: Source, decoder: Decoder, range: Range<Int>, span: Span, incoming: Int, outgoing: Int)] = []
        var channels = 1
        for (i, span) in spans.enumerated() {
            guard let source = span.source else { continue }
            let incoming = i > 0 ? halfWidth(spans[i - 1], span) : 0
            let outgoing = i + 1 < spans.count ? halfWidth(span, spans[i + 1]) : 0
            let start = max(offset, span.start - incoming)
            let end = min(offset + count, span.end + outgoing)
            guard start < end else { continue }
            let input = try decoder(source)
            let first = max(0, start + source.shift)
            let last = min(input.frames, end + source.shift)
            guard first < last else { continue }
            channels = max(channels, input.channels)
            reads.append((source, input, first..<last, span, incoming, outgoing))
        }
        let bytes = count * channels * MemoryLayout<Float>.stride
        let mapped = bytes >= Self.mappedThreshold
        guard count <= Self.maxFrames, bytes <= (mapped ? mappedLimit : byteLimit) else {
            throw BeatAudioError.tooLarge
        }
        let backing = mapped ? try BeatAudioFiles.clipBacking(in: root) : nil
        // Keep the same summation order and global fade positions at every window boundary.
        // Write instead of dirtying a writable mapping: disk-full becomes a recoverable error.
        let window = mapped ? min(count, 524_288) : count
        let voice = VoiceBuffer(frames: window, channels: channels)
        let amp = beatLinearGain(Float(clip.gain_db ?? 0))
        let attack = Self.frames((clip.fade_in_ms ?? 2) / 1000)
        let release = Self.frames((clip.fade_out_ms ?? 2) / 1000)
        for base in stride(from: 0, to: count, by: window) {
            let end = min(count, base + window)
            if base > 0 { voice.data.update(repeating: 0, count: (end - base) * channels) }
            for read in reads {
                let source = read.source, span = read.span
                let input = read.decoder
                let inEnd = span.start + read.incoming, outStart = span.end - read.outgoing
                let shift = source.shift + offset
                let lower = max(read.range.lowerBound, base + shift)
                let upper = min(read.range.upperBound, end + shift)
                guard lower < upper else { continue }
                try input.read(lower..<upper) { first, n, pcm in
                    let dest = first - source.shift - offset
                    for i in 0..<n {
                        let time = dest + i + offset
                        let edge = source.take ? min(1, Float(min(first + i, input.frames - 1 - first - i)) / 96) : 1
                        var gain = source.gain * edge
                        if time < inEnd, read.incoming > 0 {
                            gain *= Float(sin(Double(time - span.start + read.incoming) * .pi / Double(4 * read.incoming)))
                        } else if time >= outStart, read.outgoing > 0 {
                            gain *= Float(cos(Double(time - outStart) * .pi / Double(4 * read.outgoing)))
                        }
                        let out = (dest + i - base) * channels
                        let sample = i * input.channels
                        voice.data[out] += beatClean(pcm[sample]) * gain
                        if channels == 2 { voice.data[out + 1] += beatClean(pcm[sample + input.channels - 1]) * gain }
                    }
                }
            }
            func applyEnvelope(in range: Range<Int>) {
                for i in range {
                    let fadeIn = attack > 0 ? min(1, Float(i) / Float(attack)) : 1
                    let fadeOut = release > 0 ? min(1, Float(count - 1 - i) / Float(release)) : 1
                    let envelope = amp * min(fadeIn, fadeOut)
                    voice.data[(i - base) * channels] *= envelope
                    if channels == 2 { voice.data[(i - base) * channels + 1] *= envelope }
                }
            }
            let attackEnd = min(end, max(base, attack))
            let releaseStart = min(end, max(attackEnd, count - release))
            applyEnvelope(in: base..<attackEnd)
            if amp != 1 {
                for i in ((attackEnd - base) * channels)..<((releaseStart - base) * channels) { voice.data[i] *= amp }
            }
            applyEnvelope(in: releaseStart..<end)
            if let backing {
                try backing.writer.write(contentsOf: Data(bytesNoCopy: voice.data,
                    count: (end - base) * channels * MemoryLayout<Float>.stride, deallocator: .none))
            }
        }
        if let backing {
            try backing.writer.close()
            return try VoiceBuffer(mapping: backing.reader, frames: count, channels: channels)
        }
        return voice
    }

    static func frames(_ seconds: Double) -> Int { Int((seconds * sampleRate).rounded()) }
}
