import AVFoundation
import Darwin
import Foundation
import Synchronization

/// One producer and one consumer. Neither side enters Foundation or owns an audio object.
struct BeatInputRing: ~Copyable {
    let capacity: Int
    private let data: UnsafeMutablePointer<Float>
    private let head = Atomic<UInt64>(0)
    private let tail = Atomic<UInt64>(0)

    init(capacity: Int) {
        precondition(capacity > 0 && capacity.nonzeroBitCount == 1)
        self.capacity = capacity
        data = .allocate(capacity: capacity)
        data.initialize(repeating: 0, count: capacity)
    }

    deinit { data.deallocate() }

    borrowing func writable() -> Int {
        let write = head.load(ordering: .relaxed)
        let read = tail.load(ordering: .acquiring)
        return capacity - Int(write &- read)
    }

    borrowing func readable() -> Int {
        let read = tail.load(ordering: .relaxed)
        let write = head.load(ordering: .acquiring)
        return Int(write &- read)
    }

    @discardableResult
    borrowing func push(_ source: UnsafePointer<Float>, count: Int, stride: Int = 1) -> Int {
        let write = head.load(ordering: .relaxed)
        let read = tail.load(ordering: .acquiring)
        let n = min(count, capacity - Int(write &- read))
        var i = 0
        while i < n {
            data[Int(truncatingIfNeeded: write &+ UInt64(i)) & (capacity - 1)] = source[i * stride]
            i += 1
        }
        head.store(write &+ UInt64(n), ordering: .releasing)
        return n
    }

    borrowing func read(_ output: UnsafeMutablePointer<Float>, count: Int) -> Int {
        let read = tail.load(ordering: .relaxed)
        let write = head.load(ordering: .acquiring)
        let n = min(count, Int(write &- read))
        var i = 0
        while i < n {
            output[i] = data[Int(truncatingIfNeeded: read &+ UInt64(i)) & (capacity - 1)]
            i += 1
        }
        tail.store(read &+ UInt64(n), ordering: .releasing)
        return n
    }

    borrowing func pop() -> Float? {
        let read = tail.load(ordering: .relaxed)
        guard head.load(ordering: .acquiring) != read else { return nil }
        let value = data[Int(truncatingIfNeeded: read) & (capacity - 1)]
        tail.store(read &+ 1, ordering: .releasing)
        return value
    }
}

struct BeatInputSelection {
    let id: String
    let channel: Int
    let records: Bool
    let monitors: Bool
}

struct BeatInputSlot: ~Copyable {
    let channel: Int
    let records: Bool
    let monitors: Bool
    let record: BeatInputRing
    let monitor: BeatInputRing
    let peak = Atomic<UInt32>(0)

    init(_ selection: BeatInputSelection, capacity: Int) {
        channel = selection.channel
        records = selection.records
        monitors = selection.monitors
        record = BeatInputRing(capacity: selection.records ? capacity : 1)
        monitor = BeatInputRing(capacity: selection.monitors ? 8192 : 1)
    }

    borrowing func feed(_ data: UnsafePointer<Float>, frames: Int, stride: Int, skip: Int, recordCount: Int) {
        var maxPeak: Float = 0
        var i = 0
        while i < frames {
            maxPeak = max(maxPeak, abs(beatClean(data[i * stride])))
            i += 1
        }
        peak.store(maxPeak.bitPattern, ordering: .relaxed)
        if monitors { monitor.push(data, count: frames, stride: stride) }
        if records && recordCount > 0 {
            record.push(data + skip * stride, count: recordCount, stride: stride)
        }
    }
}

/// Only the output callback touches these cursors and gains. It borrows the input ring independently.
struct BeatMonitorState: BitwiseCopyable {
    var row = -1
    private var phase = 0.0
    private var previous: Float = 0
    private var next: Float = 0
    private var last: Float = 0
    private var restartValue: Float = 0
    private var restartRamp = 0
    private var primed = false
    private var gainL: Float = 0
    private var gainR: Float = 0

    mutating func sample(_ ring: borrowing BeatInputRing, ratio: Double, left: Float, right: Float) -> (Float, Float) {
        let sample = read(ring, ratio: ratio) * 0.18
        gainL = beatFollow(gainL, left)
        gainR = beatFollow(gainR, right)
        return (sample * gainL, sample * gainR)
    }

    private mutating func read(_ ring: borrowing BeatInputRing, ratio: Double) -> Float {
        if !primed {
            guard ring.readable() >= 384 else { return decay() }
            previous = beatClean(ring.pop() ?? 0)
            next = beatClean(ring.pop() ?? 0)
            phase = 0
            restartValue = last
            restartRamp = 96
            primed = true
        }
        while phase >= 1 {
            guard let sample = ring.pop() else {
                primed = false
                return decay()
            }
            previous = next
            next = beatClean(sample)
            phase -= 1
        }
        let value = previous + (next - previous) * Float(phase)
        phase += ratio
        if restartRamp > 0 {
            last = value + (restartValue - value) * Float(restartRamp) / 96
            restartRamp -= 1
        } else {
            last = value
        }
        return last
    }

    private mutating func decay() -> Float {
        last = beatClean(last * 0.998)
        return last
    }
}

/// Raw memory shared by the engine callbacks. The player detaches it before releasing its owner.
struct BeatCaptureState: ~Copyable {
    let slots: UnsafeMutablePointer<BeatInputSlot>
    let count: Int
    let sampleRate: Double
    let hostTicksPerSecond: Double
    let maxInputFrames: Int
    let startHost = Atomic<UInt64>(0)
    let written = Atomic<Int>(0)
    let overrun = Atomic<Bool>(false)
    let writeFailed = Atomic<Bool>(false)

    init(slots: UnsafeMutablePointer<BeatInputSlot>, count: Int, sampleRate: Double, maxInputFrames: Int) {
        self.slots = slots
        self.count = count
        self.sampleRate = sampleRate
        self.maxInputFrames = maxInputFrames
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        hostTicksPerSecond = 1_000_000_000 * Double(scale.denom) / Double(scale.numer)
    }

    borrowing func start(_ host: UInt64, intoBuffer frames: Int) {
        if startHost.load(ordering: .relaxed) == 0 {
            let ticks = UInt64((Double(frames) / BeatMixer.sampleRate * hostTicksPerSecond).rounded())
            startHost.store(max(1, host &+ ticks), ordering: .releasing)
        }
    }

    borrowing func receive(_ time: UInt64, frames: Int, list: UnsafePointer<AudioBufferList>) {
        let start = startHost.load(ordering: .acquiring)
        var skip = 0
        if start > time {
            skip = Int(min(Double(frames), (Double(start - time) * sampleRate / hostTicksPerSecond).rounded(.up)))
        }
        let available = maxInputFrames - written.load(ordering: .relaxed)
        let stopped = start == 0 || overrun.load(ordering: .relaxed) || writeFailed.load(ordering: .acquiring)
        let requested = stopped ? 0 : min(frames - skip, max(0, available))
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        // Accept the same complete callback on every armed track. After a dropout the
        // producer never splices later samples onto the confirmed recording prefix.
        var n = requested
        var s = 0
        while s < count, n > 0 {
            let slot = slots + s
            if slot.pointee.records {
                if Self.channel(slot.pointee.channel, frames: frames, in: buffers) == nil ||
                    slot.pointee.record.writable() < requested { n = 0 }
            }
            s += 1
        }
        s = 0
        while s < count {
            let slot = slots + s
            if let (data, stride) = Self.channel(slot.pointee.channel, frames: frames, in: buffers) {
                slot.pointee.feed(data, frames: frames, stride: stride, skip: skip, recordCount: n)
            }
            s += 1
        }
        if n > 0 { written.wrappingAdd(n, ordering: .releasing) }
        if n < requested { overrun.store(true, ordering: .releasing) }
    }

    private static func channel(_ index: Int, frames: Int, in buffers: UnsafeMutableAudioBufferListPointer)
        -> (UnsafePointer<Float>, Int)? {
        guard index >= 0, buffers.count > 0 else { return nil }
        let interleaved = buffers.count == 1
        guard interleaved || index < buffers.count else { return nil }
        let buffer = buffers[interleaved ? 0 : index]
        let stride = interleaved ? Int(buffer.mNumberChannels) : 1
        guard stride > 0, !interleaved || index < stride,
              Int(buffer.mDataByteSize) / (stride * MemoryLayout<Float>.size) >= frames,
              let data = buffer.mData else { return nil }
        return (UnsafePointer(data.assumingMemoryBound(to: Float.self) + (interleaved ? index : 0)), stride)
    }
}

final class BeatCaptureInput: @unchecked Sendable {
    let state: UnsafeMutablePointer<BeatCaptureState>
    let selections: [BeatInputSelection]

    init(selections: [BeatInputSelection], rate: Double, maxInputFrames: Int, capacity: Int = 131_072) {
        self.selections = selections
        let slots = UnsafeMutablePointer<BeatInputSlot>.allocate(capacity: selections.count)
        for (index, selection) in selections.enumerated() {
            (slots + index).initialize(to: BeatInputSlot(selection, capacity: capacity))
        }
        state = .allocate(capacity: 1)
        state.initialize(to: BeatCaptureState(slots: slots, count: selections.count, sampleRate: rate,
                                             maxInputFrames: maxInputFrames))
    }

    deinit {
        let slots = state.pointee.slots
        slots.deinitialize(count: state.pointee.count)
        slots.deallocate()
        state.deinitialize(count: 1)
        state.deallocate()
    }

    var peaks: [String: Float] {
        Dictionary(uniqueKeysWithValues: selections.enumerated().map {
            ($1.id, Float(bitPattern: state.pointee.slots[$0].peak.load(ordering: .relaxed)))
        })
    }
}

/// Writes 48 kHz mono takes off the audio thread. The loop length is fixed in render frames for a
/// session. Positive compensation keeps the start of the next pass as an overlapping tail.
final class BeatRecorder: @unchecked Sendable {
    struct Result {
        var takes: [String: [AudioTake]]
        var longestPassFrames: Int
        var fault: Error? = nil
    }

    let input: BeatCaptureInput
    let passFrames: Int
    let passes: Int
    let latencyMS: Double
    private let queue = DispatchQueue(label: "aftertake.beat.recording", qos: .userInitiated)
    private let directory: Int32
    private let writers: [(slot: Int, id: String, writer: TrackWriter)]
    private var timer: DispatchSourceTimer?
    private var writeError: Error?
    private var failedSlots: Set<Int> = []
    private var drainBuffer = [Float](repeating: 0, count: 8192)
    private var finished: Swift.Result<Result, Error>?

    static func permission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    static func latencyMS(input: Double, output: Double, adjustment: Double = 0) -> Double {
        let limiter = Double(Limiter.lookahead) / BeatMixer.sampleRate
        return mixerClamp((max(0, input) + max(0, output) + limiter) * 1000 + adjustment, -500...500, 0)
    }

    init(root: URL, selections: [BeatInputSelection], rate: Double, passFrames: Int, passes: Int,
         latencyMS: Double, ringCapacity: Int = 131_072, automaticDrain: Bool = true) throws {
        guard rate.isFinite, (8_000...384_000).contains(rate), passFrames > 0,
              passFrames <= BeatAudioClipLoader.maxFrames, (1...BeatDocument.maxTakes).contains(passes),
              selections.contains(where: \.records) else { throw BeatAudioError.noInput }
        self.passFrames = passFrames
        self.passes = passes
        self.latencyMS = mixerClamp(latencyMS, -500...500, 0)
        let overlap = min(passFrames, max(0, BeatAudioClipLoader.frames(self.latencyMS / 1000)))
        let total = passFrames * passes + overlap
        let maxInput = Int((Double(total) * rate / BeatMixer.sampleRate).rounded(.up))
        directory = try BeatAudioFiles.recordings(in: root)
        input = BeatCaptureInput(selections: selections, rate: rate, maxInputFrames: maxInput, capacity: ringCapacity)
        let dir = directory
        let latency = self.latencyMS
        do {
            writers = try selections.enumerated().filter { $0.element.records }.map { index, selection in
                (index, selection.id, try TrackWriter(directory: dir, rate: rate, passFrames: passFrames,
                                                     maxPasses: passes, overlap: overlap, latencyMS: latency))
            }
        } catch {
            Darwin.close(dir)
            throw error
        }
        if automaticDrain {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(15), leeway: .milliseconds(3))
            timer.setEventHandler { [weak self] in self?.drain() }
            self.timer = timer
            timer.resume()
        }
    }

    var started: Bool { input.state.pointee.startHost.load(ordering: .acquiring) != 0 }
    var recordedFrames: Int {
        let n = input.state.pointee.written.load(ordering: .acquiring)
        return Int(Double(n) / input.state.pointee.sampleRate * BeatMixer.sampleRate)
    }
    var full: Bool {
        input.state.pointee.written.load(ordering: .acquiring) >= input.state.pointee.maxInputFrames
    }
    var overrun: Bool { input.state.pointee.overrun.load(ordering: .acquiring) }
    var hasFault: Bool { overrun || input.state.pointee.writeFailed.load(ordering: .acquiring) }

    /// Hardware-free input through the same ring, channel selection and writer as the sink callback.
    /// Calls are serial, with no hardware producer attached.
    func inject(interleaved samples: [Float], channels: Int = 1) {
        guard channels > 0, !samples.isEmpty, samples.count % channels == 0 else { return }
        input.state.pointee.start(1, intoBuffer: 0)
        samples.withUnsafeBufferPointer { buffer in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels), mDataByteSize: UInt32(samples.count * 4),
                mData: UnsafeMutableRawPointer(mutating: buffer.baseAddress!)))
            input.state.pointee.receive(1, frames: samples.count / channels, list: &list)
        }
        queue.sync { drain() }
    }

    func finish() throws -> Result { try queue.sync { finishOnQueue() }.get() }

    func finishAsync(_ completion: @escaping (Swift.Result<Result, Error>) -> Void) {
        queue.async { completion(self.finishOnQueue()) }
    }

    private func finishOnQueue() -> Swift.Result<Result, Error> {
        if let finished { return finished }
        timer?.cancel()
        timer = nil
        drain()
        var fault = writeError ?? (overrun ? BeatAudioError.overrun : nil)
        var takes: [String: [AudioTake]] = [:]
        var longest = 0
        for (slot, id, writer) in writers {
            if !failedSlots.contains(slot) {
                do { try writer.finish(truncated: fault != nil) }
                catch {
                    fault = fault ?? error
                    writer.recoverCompletedPass()
                }
            }
            takes[id] = writer.takes
            longest = max(longest, writer.longest)
        }
        let result: Swift.Result<Result, Error>
        if let fault, longest == 0 { result = .failure(fault) }
        else { result = .success(Result(takes: takes, longestPassFrames: longest, fault: fault)) }
        finished = result
        return result
    }

    private func drain() {
        guard finished == nil else { return }
        for (slot, _, writer) in writers where !failedSlots.contains(slot) {
            do {
                let ring = input.state.pointee.slots + slot
                while true {
                    let n = drainBuffer.withUnsafeMutableBufferPointer {
                        ring.pointee.record.read($0.baseAddress!, count: $0.count)
                    }
                    if n == 0 { break }
                    try writer.append(drainBuffer.prefix(n))
                }
                try writer.flush()
            } catch {
                writeError = writeError ?? error
                failedSlots.insert(slot)
                input.state.pointee.writeFailed.store(true, ordering: .releasing)
                writer.recoverCompletedPass()
            }
        }
    }

    deinit {
        timer?.cancel()
        if finished == nil { writers.forEach { $0.writer.discardUnfinished() } }
        Darwin.close(directory)
    }
}

private final class TrackWriter {
    let directory: Int32
    let passFrames: Int
    let maxPasses: Int
    let overlap: Int
    let latencyMS: Double
    var takes: [AudioTake] = []
    var longest = 0
    private var current: WaveTake?
    private var trailing: WaveTake?
    private var rendered = 0
    private let resampler: TrackResampler?

    init(directory: Int32, rate: Double, passFrames: Int, maxPasses: Int, overlap: Int, latencyMS: Double) throws {
        self.directory = directory; self.passFrames = passFrames; self.maxPasses = maxPasses
        self.overlap = overlap; self.latencyMS = latencyMS
        resampler = rate == BeatMixer.sampleRate ? nil : try TrackResampler(rate: rate)
    }

    func append(_ input: ArraySlice<Float>) throws {
        if let resampler {
            try resampler.convert(input, consume: appendSamples)
        } else {
            try appendSamples(input)
        }
    }

    private func appendSamples(_ samples: some Sequence<Float>) throws {
        for sample in samples {
            if rendered == passFrames * maxPasses + overlap { break }
            try appendFrame(beatClean(sample))
            rendered += 1
        }
    }

    private func appendFrame(_ sample: Float) throws {
        if let trailing {
            trailing.append(sample)
            if trailing.frames >= passFrames + overlap {
                try sealTrailing()
            }
        }
        guard rendered / passFrames < maxPasses else { return }
        if current == nil { current = try WaveTake(directory: directory) }
        if let current {
            current.append(sample)
            if current.frames == passFrames {
                if overlap == 0 { try seal(current) }
                else { trailing = current }
                self.current = nil
            }
        }
    }

    private func seal(_ wave: WaveTake) throws {
        try wave.finish()
        let frames = min(passFrames, wave.frames)
        longest = max(longest, frames)
        let path = "recordings/" + wave.file.name
        takes.append(AudioTake(id: BeatDocument.newID(), file: path, recorded_at: ISO.now(),
                               duration_s: Double(wave.frames) / BeatMixer.sampleRate, latency_comp_ms: latencyMS))
    }

    func flush() throws {
        if let trailing {
            do { try trailing.flush() }
            catch {
                self.trailing = nil
                throw error
            }
        }
        try current?.flush()
    }

    func finish(truncated: Bool) throws {
        try resampler?.convert([], endOfStream: true, consume: appendSamples)
        try sealTrailing()
        if let current {
            let isTrailingPass = !takes.isEmpty
            let minimumFrames = Int(BeatMixer.sampleRate / 4)
            if (!isTrailingPass && !truncated) || max(0, current.frames - overlap) >= minimumFrames {
                try seal(current)
            }
            self.current = nil
        }
    }

    private func sealTrailing() throws {
        guard let trailing else { return }
        self.trailing = nil
        try seal(trailing)
    }

    func recoverCompletedPass() {
        current = nil
        // The last whole pass may still be waiting for extra latency samples when the
        // next take's write fails. Publish its usable prefix if the disk still accepts it.
        try? sealTrailing()
    }

    func discardUnfinished() {
        current = nil
        trailing = nil
    }
}

/// One continuous converter per writer. Loop cuts and latency tails are counted after resampling.
private final class TrackResampler {
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let output: AVAudioPCMBuffer

    init(rate: Double) throws {
        guard let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: BeatMixer.sampleRate, channels: 1),
              let converter = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 8192),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8192) else {
            throw BeatAudioError.unreadable
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        self.converter = converter
        self.input = input
        self.output = output
    }

    func convert(_ samples: ArraySlice<Float>, endOfStream: Bool = false,
                 consume: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        var offset = samples.startIndex
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { requested, status in
                let count = min(Int(requested), Int(self.input.frameCapacity), samples.endIndex - offset)
                guard count > 0 else {
                    status.pointee = endOfStream ? .endOfStream : .noDataNow
                    return nil
                }
                let data = self.input.floatChannelData![0]
                for i in 0..<count { data[i] = beatClean(samples[offset + i]) }
                offset += count
                self.input.frameLength = AVAudioFrameCount(count)
                status.pointee = .haveData
                return self.input
            }
            if status == .error { throw (error as Error?) ?? BeatAudioError.unreadable }
            if output.frameLength > 0 {
                try consume(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
            }
            if status != .haveData { return }
        }
    }
}

private final class WaveTake {
    let file: BeatAudioFiles.PendingFile
    private var bytes = Data()
    private(set) var frames = 0

    init(directory: Int32) throws {
        file = try BeatAudioFiles.PendingFile(directory: directory, prefix: "rec", ext: "wav")
        bytes.reserveCapacity(8192 * 3)
        try file.file.write(contentsOf: WAV.header24(frames: 0, channels: 1, sampleRate: 48_000))
    }

    func append(_ sample: Float) {
        let value = Int32((min(1, max(-1, sample)) * 8_388_607).rounded())
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        frames += 1
    }

    func flush() throws {
        if !bytes.isEmpty {
            try file.file.write(contentsOf: bytes)
            bytes.removeAll(keepingCapacity: true)
        }
    }

    func finish() throws {
        try flush()
        if frames & 1 != 0 { try file.file.write(contentsOf: Data([0])) }
        try file.file.seek(toOffset: 0)
        try file.file.write(contentsOf: WAV.header24(frames: frames, channels: 1, sampleRate: 48_000))
        try file.publish()
    }
}
