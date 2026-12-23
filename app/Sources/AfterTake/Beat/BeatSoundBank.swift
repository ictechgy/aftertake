import AVFoundation
import CryptoKit
import CTinySoundFont
import Darwin
import Foundation

/// Resolves instrument IDs and prepares offline renderers. Only the fingerprint cache is shared.
final class BeatSoundBank: @unchecked Sendable {
    enum Part {
        case keys, bass, instrument

        var defaultSound: String {
            switch self {
            case .keys: return "ep"
            case .bass: return "808"
            case .instrument: return "lead"
            }
        }
    }

    struct SoundFontID {
        let filename: String
        let preset: Int32

        init?(_ sound: String) {
            let fields = sound.split(separator: ":", omittingEmptySubsequences: false)
            guard (2...3).contains(fields.count), fields[0] == "sf2" else { return nil }
            let name = String(fields[1])
            guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), !name.contains(".."),
                  !name.utf8.contains(0), (name as NSString).pathExtension.lowercased() == "sf2",
                  let preset = fields.count == 3 ? Int32(fields[2]) : 0, preset >= 0 else { return nil }
            filename = name
            self.preset = preset
        }
    }

    struct Selection {
        let id: String
        let fingerprint: String
        fileprivate let source: Source
    }

    fileprivate enum Source {
        case synth
        case dls(URL, UInt8)
        case soundFont(URL, SoundFontStamp, Int32)
        case unavailable
    }

    struct Note {
        let voice: VoiceBuffer
        var warning: String? = nil
    }

    typealias Renderer = (_ midi: Int, _ held: Int, _ velocity: Double) -> Note

    static let shared = BeatSoundBank()
    /// AFTERTAKE_SOUNDFONTS (debug and test-hook builds): a test run lists its own folder and not the user's SoundFonts.
    static var soundfontsDirectory: URL {
        #if DEBUG || AFTERTAKE_TESTHOOKS
        if let folder = ProcessInfo.processInfo.environment["AFTERTAKE_SOUNDFONTS"], !folder.isEmpty {
            return URL(fileURLWithPath: folder, isDirectory: true)
        }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AfterTake/soundfonts", isDirectory: true)
    }
    static let dlsURL = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")

    private static let programs: [String: UInt8] = [
        "piano": 0, "rhodes": 4, "organ": 16, "marimba": 12,
        "acoustic-guitar": 25, "electric-guitar": 27,
        "upright-bass": 32, "finger-bass": 33, "synth-bass": 38,
        "strings": 48, "brass": 61, "flute": 73,
        "synth-lead": 80, "synth-pad": 88, "pad": 89,
    ]

    let directory: URL
    private let dlsURL: URL
    private let digestLock = NSLock()
    private var digests: [URL: (stamp: SoundFontStamp, digest: String)] = [:]
    private let bankLock = NSLock()
    private var loadedBanks: [URL: (stamp: SoundFontStamp, bank: LoadedSoundFont)] = [:]
    private var failedStamps: [URL: SoundFontStamp] = [:]

    init(directory: URL = BeatSoundBank.soundfontsDirectory, dlsURL: URL = BeatSoundBank.dlsURL) {
        self.directory = directory
        self.dlsURL = dlsURL
    }

    static func availableSoundFonts(in dir: URL = soundfontsDirectory) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { name in
            guard let id = SoundFontID("sf2:\(name):0"), let url = safeURL(for: id, in: dir) else { return false }
            return SoundFontStamp.at(url) != nil
        }.sorted()
    }

    private static func safeURL(for id: SoundFontID, in dir: URL) -> URL? {
        let base = dir.standardizedFileURL.resolvingSymlinksInPath()
        let url = base.appendingPathComponent(id.filename, isDirectory: false)
        let isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
        guard !isLink, url.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().path == base.path else {
            return nil
        }
        return url
    }

    func sanitized(_ sound: String, for part: Part) -> String {
        let sound = sound.trimmingCharacters(in: .whitespacesAndNewlines)
        let builtIns: [String]
        switch part {
        case .keys: builtIns = BeatVoices.keysSounds
        case .bass: builtIns = BeatVoices.bassSounds
        case .instrument: builtIns = BeatVoices.allInstrumentSounds
        }
        if builtIns.contains(sound) { return sound }
        if let id = SoundFontID(sound), Self.safeURL(for: id, in: directory) != nil { return sound }
        return part.defaultSound
    }

    static func fingerprint(for sound: String, in dir: URL) -> String {
        BeatSoundBank(directory: dir).fingerprint(for: sound)
    }

    func fingerprint(for sound: String) -> String { resolve(sound).fingerprint }

    /// Fast cache-only lookup safe for the main thread: returns `nil` if an SF2 file needs disk hashing.
    func cachedFingerprint(for sound: String) -> String? {
        let id = sound.trimmingCharacters(in: .whitespacesAndNewlines)
        if BeatVoices.builtInInstrumentSounds.contains(id) { return "synth" }
        if Self.programs[id] != nil {
            return FileManager.default.fileExists(atPath: dlsURL.path) ? "dls" : "synth"
        }
        guard let sf2 = SoundFontID(id), let url = Self.safeURL(for: sf2, in: directory),
              let stamp = SoundFontStamp.at(url) else {
            return "unavailable"
        }
        guard let cached = digestLock.withLock({ digests[url] }), cached.stamp == stamp else { return nil }
        return "sf2:\(stamp.size):\(cached.digest):\(sf2.preset)"
    }

    func resolve(_ sound: String) -> Selection {
        let id = sound.trimmingCharacters(in: .whitespacesAndNewlines)
        if BeatVoices.builtInInstrumentSounds.contains(id) { return Selection(id: id, fingerprint: "synth", source: .synth) }
        if let program = Self.programs[id] {
            let present = FileManager.default.fileExists(atPath: dlsURL.path)
            return Selection(id: id, fingerprint: present ? "dls" : "synth",
                             source: present ? .dls(dlsURL, program) : .unavailable)
        }
        guard let sf2 = SoundFontID(id), let url = Self.safeURL(for: sf2, in: directory),
              let stamp = SoundFontStamp.at(url), let digest = digest(url, stamp: stamp) else {
            return Selection(id: id, fingerprint: "unavailable", source: .unavailable)
        }
        let fingerprint = "sf2:\(stamp.size):\(digest):\(sf2.preset)"
        return Selection(id: id, fingerprint: fingerprint, source: .soundFont(url, stamp, sf2.preset))
    }

    private func loadedSoundFont(url: URL, stamp: SoundFontStamp) throws -> LoadedSoundFont {
        if let cached = try bankLock.withLock({ () throws -> LoadedSoundFont? in
            if failedStamps[url] == stamp { throw RenderError.invalidSoundFont }
            if let entry = loadedBanks[url], entry.stamp == stamp { return entry.bank }
            return nil
        }) {
            return cached
        }
        do {
            let loaded = try LoadedSoundFont(url: url, stamp: stamp)
            return bankLock.withLock {
                failedStamps.removeValue(forKey: url)
                if let existing = loadedBanks[url], existing.stamp == stamp {
                    return existing.bank
                }
                if loadedBanks.count >= 8 { loadedBanks.removeAll(keepingCapacity: true) }
                loadedBanks[url] = (stamp, loaded)
                return loaded
            }
        } catch {
            bankLock.withLock {
                loadedBanks.removeValue(forKey: url)
                failedStamps[url] = stamp
            }
            throw error
        }
    }

    private func digest(_ url: URL, stamp: SoundFontStamp) -> String? {
        if let cached = digestLock.withLock({ digests[url] }), cached.stamp == stamp { return cached.digest }
        guard let file = stamp.open(url) else { return nil }
        do {
            var hash = SHA256()
            while let data = try file.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
            guard stamp.matches(file) else { return nil }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            digestLock.withLock { digests[url] = (stamp, digest) }
            return digest
        } catch {
            return nil
        }
    }

    /// Make and use these on the build queue. A renderer owns its sampler and can be reused for a batch of notes.
    func makeRenderer(_ selection: Selection, for part: Part) -> Renderer {
        func synth(_ midi: Int, _ held: Int, _ vel: Double) -> VoiceBuffer {
            if BeatVoices.builtInInstrumentSounds.contains(selection.id) {
                return BeatVoices.synthVoice(selection.id, midi: midi, held: held, vel: vel)
            }
            return BeatVoices.synthVoice(part.defaultSound, midi: midi, held: held, vel: vel)
        }

        func warn(_ error: Error) -> String {
            NSLog("AfterTake: instrument %@ fell back to %@ (%@)", selection.id, part.defaultSound, String(describing: error))
            return String(localized: "\(BeatVoices.soundName(selection.id)) 음색을 불러오지 못해 기본 음색으로 재생해요")
        }

        let render: (Int, Int, Double) throws -> VoiceBuffer
        do {
            switch selection.source {
            case .synth: return { Note(voice: synth($0, $1, $2)) }
            case .soundFont(let url, let stamp, let preset):
                render = try SoundFontRenderer(loaded: loadedSoundFont(url: url, stamp: stamp), preset: preset).render
            case .dls(let url, let program):
                render = try DLSSampler(url: url, program: program).render
            case .unavailable:
                throw RenderError.unavailable
            }
        } catch {
            let warning = warn(error)
            return { Note(voice: synth($0, $1, $2), warning: warning) }
        }

        var warning: String?
        return { midi, held, vel in
            do {
                return Note(voice: try render(midi, held, vel))
            } catch {
                if warning == nil { warning = warn(error) }
                return Note(voice: synth(midi, held, vel), warning: warning)
            }
        }
    }
}

private enum RenderError: Error {
    case unavailable, invalidSoundFont, invalidPreset, offlineRenderFailed
}

/// Tracks renames and in-place writes, including replacements with the original size and modification time.
private struct SoundFontStamp: Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modified: String
    let changed: String

    private init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        changed = "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }

    static func at(_ url: URL) -> SoundFontStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return SoundFontStamp(info)
    }

    func matches(_ file: FileHandle) -> Bool {
        var info = stat()
        return fstat(file.fileDescriptor, &info) == 0 && SoundFontStamp(info) == self
    }

    func open(_ url: URL) -> FileHandle? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return matches(file) ? file : nil
    }
}

private final class LoadedSoundFont: @unchecked Sendable {
    private let bank: OpaquePointer
    private let refLock = NSLock()
    let presetCount: Int32

    init(url: URL, stamp: SoundFontStamp) throws {
        guard let file = stamp.open(url),
              try file.readToEnd().map(SoundFontLayout.isValid) == true, stamp.matches(file) else {
            throw RenderError.invalidSoundFont
        }
        try file.seek(toOffset: 0)
        // Load the open file, so replacing its directory entry cannot redirect the C library to another path.
        guard let bank = tsf_load_filename("/dev/fd/\(file.fileDescriptor)") else { throw RenderError.invalidSoundFont }
        guard stamp.matches(file) else {
            tsf_close(bank)
            throw RenderError.invalidSoundFont
        }
        tsf_set_output(bank, TSF_STEREO_INTERLEAVED, Int32(BeatVoices.sampleRate), -10)
        self.bank = bank
        self.presetCount = tsf_get_presetcount(bank)
    }

    deinit { refLock.withLock { tsf_close(bank) } }

    func copy() -> OpaquePointer? {
        refLock.withLock { tsf_copy(bank) }
    }

    func closeCopy(_ copy: OpaquePointer) {
        refLock.withLock { tsf_close(copy) }
    }
}

private final class SoundFontRenderer {
    private let loaded: LoadedSoundFont
    private let preset: Int32

    init(loaded: LoadedSoundFont, preset: Int32) throws {
        guard preset >= 0, preset < loaded.presetCount else {
            throw RenderError.invalidPreset
        }
        self.loaded = loaded
        self.preset = preset
    }

    func render(_ midi: Int, _ held: Int, _ vel: Double) throws -> VoiceBuffer {
        // A copy shares the samples and presets, with fresh voice state even if the last note was still releasing.
        guard let note = loaded.copy() else { throw RenderError.offlineRenderFailed }
        defer { loaded.closeCopy(note) }
        tsf_reset(note)
        let key = Int32(max(0, min(127, midi)))
        guard tsf_note_on(note, preset, key, Float(vel)) != 0 else { throw RenderError.offlineRenderFailed }
        let limit = held + BeatVoices.frames(0.4)
        var pcm = [Float](repeating: 0, count: 2 * limit)
        let count = pcm.withUnsafeMutableBufferPointer { samples in
            let output = samples.baseAddress!
            tsf_render_float(note, output, Int32(held), 0)
            tsf_note_off(note, preset, key)
            var count = held
            while count < limit, tsf_active_voice_count(note) > 0 {
                let block = min(512, limit - count)
                tsf_render_float(note, output.advanced(by: 2 * count), Int32(block), 0)
                count += block
            }
            return count
        }
        let left = (0..<count).map { pcm[2 * $0] }
        let right = (0..<count).map { pcm[2 * $0 + 1] }
        guard left.allSatisfy(\.isFinite), right.allSatisfy(\.isFinite) else { throw RenderError.offlineRenderFailed }
        let voice = VoiceBuffer(left: BeatVoices.tapered(left), right: BeatVoices.tapered(right))
        guard voice.peak > 0 else { throw RenderError.offlineRenderFailed }
        return voice
    }
}

private final class DLSSampler {
    private static let blockSize: AVAudioFrameCount = 4096
    private let engine = AVAudioEngine()
    private let sampler = AVAudioUnitSampler()
    private let block: AVAudioPCMBuffer

    init(url: URL, program: UInt8) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: BeatVoices.sampleRate, channels: 2),
              let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.blockSize) else {
            throw RenderError.offlineRenderFailed
        }
        self.block = block
        engine.attach(sampler)
        engine.connect(sampler, to: engine.mainMixerNode, format: format)
        try sampler.loadSoundBankInstrument(at: url, program: program,
                                            bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: 0)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: Self.blockSize)
        try engine.start()
    }

    deinit { engine.stop() }

    func render(_ midi: Int, _ held: Int, _ vel: Double) throws -> VoiceBuffer {
        engine.reset()
        let key = UInt8(clamping: min(127, midi))
        let velocity = UInt8(clamping: max(1, min(127, Int((vel * 127).rounded()))))
        let end = held + BeatVoices.frames(0.65)
        var left: [Float] = [], right: [Float] = []
        left.reserveCapacity(end)
        right.reserveCapacity(end)

        func append(until frame: Int) throws {
            while left.count < frame {
                let count = AVAudioFrameCount(min(Int(Self.blockSize), frame - left.count))
                guard try engine.renderOffline(count, to: block) == .success, block.frameLength > 0,
                      let channels = block.floatChannelData else { throw RenderError.offlineRenderFailed }
                left.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: Int(block.frameLength)))
                right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: Int(block.frameLength)))
            }
        }

        sampler.startNote(key, withVelocity: velocity, onChannel: 0)
        defer { sampler.sendController(120, withValue: 0, onChannel: 0) }
        try append(until: held)
        sampler.stopNote(key, onChannel: 0)
        try append(until: end)
        guard left.allSatisfy(\.isFinite), right.allSatisfy(\.isFinite) else { throw RenderError.offlineRenderFailed }
        let voice = VoiceBuffer(left: BeatVoices.tapered(left), right: BeatVoices.tapered(right))
        guard voice.peak > 0 else { throw RenderError.offlineRenderFailed }
        return voice
    }
}

/// Check the SF2 chunk, table and sample bounds TinySoundFont uses when loading and playing a bank.
private enum SoundFontLayout {
    static func isValid(_ data: Data) -> Bool {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func fourCC(_ offset: Int) -> String { String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self) }
            func u16(_ offset: Int) -> Int { Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))) }
            func u32(_ offset: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }

            func chunks(in range: Range<Int>) -> [String: Range<Int>]? {
                var chunks: [String: Range<Int>] = [:]
                var offset = range.lowerBound
                while offset < range.upperBound {
                    guard range.upperBound - offset >= 8 else { return nil }
                    var id = fourCC(offset)
                    let size = u32(offset + 4)
                    var start = offset + 8
                    let end = start + size
                    offset = end + size % 2
                    guard offset <= range.upperBound else { return nil }
                    if id == "LIST" {
                        guard size >= 4 else { return nil }
                        id = fourCC(start)
                        start += 4
                    }
                    guard chunks.updateValue(start..<end, forKey: id) == nil else { return nil }
                }
                return chunks
            }

            guard bytes.count >= 12, fourCC(0) == "RIFF", fourCC(8) == "sfbk",
                  u32(4) >= 4, u32(4) <= bytes.count - 8,
                  let lists = chunks(in: 12..<(u32(4) + 8)),
                  let sampleList = lists["sdta"], let samples = chunks(in: sampleList)?["smpl"],
                  samples.count >= 4, samples.count.isMultiple(of: 2),
                  let presetList = lists["pdta"], let tables = chunks(in: presetList) else { return false }

            func table(_ id: String, stride: Int, minimum: Int = 1) -> Range<Int>? {
                guard let table = tables[id], table.count >= stride * minimum, table.count.isMultiple(of: stride) else { return nil }
                return table
            }
            func orderedIndices(_ table: Range<Int>, width: Int, field: Int, below limit: Int) -> Bool {
                var previous = 0
                for row in stride(from: table.lowerBound, to: table.upperBound, by: width) {
                    let index = u16(row + field)
                    guard index >= previous, index < limit else { return false }
                    previous = index
                }
                return true
            }

            guard let phdr = table("phdr", stride: 38, minimum: 2), let pbag = table("pbag", stride: 4),
                  let pgen = table("pgen", stride: 4), table("pmod", stride: 10) != nil,
                  let inst = table("inst", stride: 22, minimum: 2), let ibag = table("ibag", stride: 4),
                  let igen = table("igen", stride: 4), table("imod", stride: 10) != nil,
                  let shdr = table("shdr", stride: 46, minimum: 2),
                  orderedIndices(phdr, width: 38, field: 24, below: pbag.count / 4),
                  orderedIndices(pbag, width: 4, field: 0, below: pgen.count / 4),
                  orderedIndices(inst, width: 22, field: 20, below: ibag.count / 4),
                  orderedIndices(ibag, width: 4, field: 0, below: igen.count / 4) else { return false }

            // Generators that adjust the four sample positions, in samples or blocks of 32768 samples.
            let addresses = [0: (0, 1), 1: (1, 1), 2: (2, 1), 3: (3, 1),
                             4: (0, 32768), 12: (1, 32768), 45: (2, 32768), 50: (3, 32768)]
            for index in stride(from: pgen.lowerBound, to: pgen.upperBound, by: 4) {
                let op = u16(index), value = u16(index + 2)
                if op == 41 && value >= inst.count / 22 - 1 { return false }
                if addresses[op] != nil && value != 0 { return false }   // instrument-only generators
            }

            let sampleCount = samples.count / 2
            for index in stride(from: shdr.lowerBound, to: shdr.upperBound - 46, by: 46) {
                let start = u32(index + 20), end = u32(index + 24)
                let loopStart = u32(index + 28), loopEnd = u32(index + 32)
                guard start < end, end + 1 < sampleCount, u32(index + 36) > 0,
                      loopStart <= loopEnd, loopEnd <= end else { return false }
            }

            // An instrument's first zone may set offsets and a loop mode inherited by its sample zones.
            for instrument in stride(from: inst.lowerBound, to: inst.upperBound - 22, by: 22) {
                let firstBag = u16(instrument + 20), lastBag = u16(instrument + 42)
                var globalOffsets = SIMD4<Int>(repeating: 0)
                var globalLoop = false
                for bag in firstBag..<lastBag {
                    var offsets = globalOffsets
                    var loops = globalLoop
                    let start = igen.lowerBound + 4 * u16(ibag.lowerBound + 4 * bag)
                    let end = igen.lowerBound + 4 * u16(ibag.lowerBound + 4 * (bag + 1))
                    var hasSample = false
                    for index in stride(from: start, to: end, by: 4) {
                        let op = u16(index), value = u16(index + 2)
                        if let (position, scale) = addresses[op] {
                            offsets[position] += scale * Int(Int16(bitPattern: UInt16(value)))
                        } else if op == 54 {
                            loops = value & 1 == 1
                        } else if op == 53 {
                            guard value < shdr.count / 46 - 1, index + 4 == end else { return false }
                            let sample = shdr.lowerBound + value * 46
                            let start = u32(sample + 20) + offsets[0], end = u32(sample + 24) + offsets[1]
                            let loopStart = u32(sample + 28) + offsets[2], loopEnd = u32(sample + 32) + offsets[3]
                            // Linear interpolation reads one more sample after the final position.
                            guard start >= 0, start < end, end + 1 < sampleCount else { return false }
                            if loops && !(start <= loopStart && loopStart < loopEnd && loopEnd <= end) { return false }
                            hasSample = true
                        }
                    }
                    if !hasSample && bag == firstBag {
                        globalOffsets = offsets
                        globalLoop = loops
                    }
                }
            }
            return true
        }
    }
}
