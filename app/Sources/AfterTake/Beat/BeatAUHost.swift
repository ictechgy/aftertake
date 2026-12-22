import AudioToolbox
import AVFoundation
import Foundation

enum BeatAUError: Error {
    case unavailable, timeout, unsupportedFormat, malformedState, render(OSStatus)
}

struct BeatAUExportError: LocalizedError {
    let plugins: [String]

    var errorDescription: String? {
        let names = plugins.joined(separator: ", ")
        return String(localized: "Audio Unit을 불러오거나 렌더링할 수 없어 내보내지 못했어요. \(names)")
    }
}

enum BeatAUHost {
    private static let loading = DispatchQueue(label: "aftertake.beat.au.load", qos: .userInitiated, attributes: .concurrent)

    private static func timeout(_ descriptor: AUPluginDescriptor) -> TimeInterval {
        descriptor.type == kAudioUnitType_MusicDevice ? 6 : 3
    }

    static func components(instrument: Bool) -> [AUPluginDescriptor] {
        let types = instrument ? [kAudioUnitType_MusicDevice] : [kAudioUnitType_Effect, kAudioUnitType_MusicEffect]
        let manager = AVAudioUnitComponentManager.shared()
        return types.flatMap { type -> [AUPluginDescriptor] in
            let query = AudioComponentDescription(componentType: type, componentSubType: 0, componentManufacturer: 0,
                                                  componentFlags: 0, componentFlagsMask: 0)
            return manager.components(matching: query).map { component in
                let code = component.audioComponentDescription
                return AUPluginDescriptor(type: code.componentType, subtype: code.componentSubType,
                                          manufacturer: code.componentManufacturer,
                                          name: component.name, manufacturer_name: component.manufacturerName)
            }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func encodeState(_ state: [String: Any]?) throws -> String? {
        guard let state else { return nil }
        guard PropertyListSerialization.propertyList(state, isValidFor: .binary) else { throw BeatAUError.malformedState }
        let bytes = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        guard bytes.count <= AUPluginDescriptor.maxStateBytes else { throw BeatAUError.malformedState }
        return bytes.base64EncodedString()
    }

    static func decodeState(_ text: String) throws -> [String: Any] {
        guard let bytes = AUPluginDescriptor.stateData(text),
              let state = (try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil)) as? [String: Any]
        else { throw BeatAUError.malformedState }
        return state
    }

    /// Whether two encoded states hold the same settings. Their text cannot say: a binary plist keeps a dictionary's
    /// keys in the order the dictionary hands them over, and two equal Swift dictionaries need not agree on it (each
    /// one hashes with its own seed). Different text is therefore read back and compared by what is in it.
    static func sameState(_ a: String?, _ b: String?) -> Bool {
        if a == b { return true }
        guard let a, let b, let left = try? decodeState(a), let right = try? decodeState(b) else { return false }
        return (left as NSDictionary).isEqual(to: right)
    }

    private final class Load: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<AVAudioUnit, Error>?
        private var consumer: ((Result<AVAudioUnit, Error>) -> Void)?

        var isPending: Bool {
            lock.lock()
            defer { lock.unlock() }
            return result == nil
        }

        func observe(_ consumer: @escaping (Result<AVAudioUnit, Error>) -> Void) {
            lock.lock()
            let result = self.result
            if result == nil { self.consumer = consumer }
            lock.unlock()
            if let result { consumer(result) }
        }

        func finish(_ result: Result<AVAudioUnit, Error>) {
            lock.lock()
            guard self.result == nil else { lock.unlock(); return }
            self.result = result
            let consumer = self.consumer
            self.consumer = nil
            lock.unlock()
            consumer?(result)
        }

        func value() throws -> AVAudioUnit {
            lock.lock()
            let result = self.result
            lock.unlock()
            return try (result ?? .failure(BeatAUError.timeout)).get()
        }
    }

    private static func load(_ descriptor: AUPluginDescriptor, _ request: Load) {
        loading.async {
            guard request.isPending else { return }
            var code = descriptor.componentDescription
            guard AudioComponentFindNext(nil, &code) != nil else {
                request.finish(.failure(BeatAUError.unavailable))
                return
            }
            guard request.isPending else { return }
            AVAudioUnit.instantiate(with: code, options: []) { unit, error in
                if let unit {
                    request.finish(.success(unit))
                } else {
                    request.finish(.failure(error ?? BeatAUError.unavailable))
                }
            }
        }
    }

    /// Used by the snapshot build and export queues. A late component completion owns its result on the loading side.
    static func instantiateForRender(_ descriptor: AUPluginDescriptor) throws -> BeatAUInstance {
        let request = Load()
        let ready = DispatchSemaphore(value: 0)
        request.observe { _ in ready.signal() }
        load(descriptor, request)
        if ready.wait(timeout: .now() + timeout(descriptor)) == .timedOut { request.finish(.failure(BeatAUError.timeout)) }
        return BeatAUInstance(try request.value(), descriptor: descriptor)
    }

    static func instantiate(_ descriptor: AUPluginDescriptor) async throws -> BeatAUInstance {
        let request = Load()
        let unit = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                request.observe { continuation.resume(with: $0) }
                load(descriptor, request)
                loading.asyncAfter(deadline: .now() + timeout(descriptor)) { [weak request] in
                    request?.finish(.failure(BeatAUError.timeout))
                }
            }
        } onCancel: {
            request.finish(.failure(CancellationError()))
        }
        try Task.checkCancellation()
        return BeatAUInstance(unit, descriptor: descriptor)
    }

    static func pluginName(_ descriptor: AUPluginDescriptor) -> String {
        descriptor.name.isEmpty ? String(descriptor.subtype, radix: 16) : descriptor.name
    }

    static func warning(_ descriptor: AUPluginDescriptor, instrument: Bool) -> String {
        let name = pluginName(descriptor)
        return instrument ? String(localized: "AU 악기 \(name)을(를) 사용할 수 없어 기본 소리로 재생해요.")
                          : String(localized: "AU 이펙트 \(name)을(를) 사용할 수 없어 건너뛰어요.")
    }
}

/// One plugin shared by its editor and prepared renderer. The render gate protects host state reads and writes after installation.
final class BeatAUInstance: @unchecked Sendable {
    let unit: AVAudioUnit
    private let defaultState: [String: Any]?
    private let defaultPreset: AUAudioUnitPreset?
    private var applied: AUPluginDescriptor

    init(_ unit: AVAudioUnit, descriptor: AUPluginDescriptor) {
        self.unit = unit
        let au = unit.auAudioUnit
        defaultState = au.fullState
        defaultPreset = au.currentPreset
        applied = descriptor
        if descriptor.state_b64 != nil || descriptor.preset_name != nil { restore(descriptor) }
    }

    func matches(_ descriptor: AUPluginDescriptor) -> Bool { applied.matches(descriptor) }

    func synchronize(_ descriptor: AUPluginDescriptor) {
        guard matches(descriptor), !applied.hasSameSettings(as: descriptor) else { return }
        restore(descriptor)
        applied = descriptor
    }

    func didEdit(_ descriptor: AUPluginDescriptor) { applied = descriptor }

    private func restore(_ descriptor: AUPluginDescriptor) {
        let au = unit.auAudioUnit
        if let text = descriptor.state_b64, let state = try? BeatAUHost.decodeState(text) {
            au.fullState = state
        } else if let name = descriptor.preset_name, let preset = au.factoryPresets?.first(where: { $0.name == name }) {
            au.currentPreset = preset
        } else if let defaultState {
            au.fullState = defaultState
        } else {
            au.currentPreset = defaultPreset
        }
    }
}

struct BeatAUTransport {
    var frame = 0
    var stepFrames = BeatScheduler.stepFrames(tempo: 90)
    var playing = false
    var recording = false
    var loop: Range<Int>?
}

/// One prepared bus, used by one renderer at a time. All callback storage and blocks are acquired here.
final class BeatAURenderUnit {
    // Keep the pull in its ObjC representation across renders. The imported Swift AURenderBlock
    // signature would re-bridge the pull (and copy a new block) on every AUv3 callback.
    private typealias Pull = @convention(block) (UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        UnsafePointer<AudioTimeStamp>, AUAudioFrameCount, Int, UnsafeMutablePointer<AudioBufferList>) -> AUAudioUnitStatus
    private typealias Render = @convention(block) (UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        UnsafePointer<AudioTimeStamp>, AUAudioFrameCount, Int, UnsafeMutablePointer<AudioBufferList>, Pull?) -> AUAudioUnitStatus

    private final class HostContext {
        var transport: BeatAUTransport
        var nextFrame: Int?
        var changed = false

        init(stepFrames: Double) { transport = BeatAUTransport(stepFrames: stepFrames) }

        func update(_ next: BeatAUTransport, frames: Int) {
            changed = transport.playing != next.playing || transport.recording != next.recording || transport.loop != next.loop
                || next.frame != nextFrame
            nextFrame = next.frame + (next.playing ? frames : 0)
            transport = next
        }
    }

    private struct Input {
        var timestamp: Double = 0
        var frames = 0
        var channels = 2
        let left: UnsafeMutablePointer<Float>
        let right: UnsafeMutablePointer<Float>

        static func supply(_ source: Self, time: UnsafePointer<AudioTimeStamp>, count: AUAudioFrameCount,
                           list: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
            let delta = time.pointee.mFlags.contains(.sampleTimeValid) ? time.pointee.mSampleTime - source.timestamp : 0
            let frames = Int(count)
            guard delta.isFinite, delta >= 0, delta <= Double(source.frames - frames),
                  list.pointee.mNumberBuffers == UInt32(source.channels) else { return kAudioUnitErr_CannotDoInCurrentContext }
            let offset = Int(delta)
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            let bytes = UInt32(frames * MemoryLayout<Float>.stride)
            var channel = 0
            while channel < source.channels {
                let samples = (channel == 0 ? source.left : source.right) + offset
                var buffer = buffers[channel]
                if let destination = buffer.mData {
                    guard buffer.mDataByteSize >= bytes else { return kAudioUnitErr_InvalidPropertyValue }
                    if destination != UnsafeMutableRawPointer(samples) {
                        destination.copyMemory(from: samples, byteCount: Int(bytes))
                    }
                } else {
                    buffer.mData = UnsafeMutableRawPointer(samples)
                }
                buffer.mDataByteSize = bytes
                buffers[channel] = buffer
                channel += 1
            }
            return noErr
        }
    }

    let instance: BeatAUInstance
    private let legacyEffect: AudioUnit?
    private let renderBlock: Render?
    private let midiBlock: AUScheduleMIDIEventBlock?
    private let pull: Pull?
    private let input: UnsafeMutablePointer<Input>?
    private let host: HostContext
    private let output: AVAudioPCMBuffer
    private let outputList: UnsafeMutablePointer<AudioBufferList>
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let channels: Int
    private var sampleTime: Double = 0
    private var silence = false
    let tailFrames: Int
    let latencyFrames: Int

    init(_ instance: BeatAUInstance, instrument: Bool, offline: Bool = false,
         stepFrames: Double = BeatScheduler.stepFrames(tempo: 90)) throws {
        let unit = instance.unit
        let au = unit.auAudioUnit
        guard au.outputBusses.count > 0, instrument || au.inputBusses.count > 0 else { throw BeatAUError.unsupportedFormat }
        let frames = AUAudioFrameCount(BeatMixer.capacity)
        au.maximumFramesToRender = frames
        au.isRenderingOffline = offline
        var code = au.componentDescription
        AudioComponentGetDescription(AudioComponentInstanceGetComponent(unit.audioUnit), &code)
        let isV3 = AudioComponentFlags(rawValue: code.componentFlags).contains(.isV3AudioUnit)
        let legacyEffect = !instrument && !isV3 ? unit.audioUnit : nil
        let host = HostContext(stepFrames: stepFrames)
        au.musicalContextBlock = { tempo, numerator, denominator, position, offset, downbeat in
            let quarter = host.transport.stepFrames * 4
            let beat = Double(host.transport.frame) / quarter
            tempo?.pointee = BeatMixer.sampleRate * 60 / quarter
            numerator?.pointee = 4
            denominator?.pointee = 4
            position?.pointee = beat
            offset?.pointee = Int(((ceil(beat) - beat) * quarter).rounded())
            downbeat?.pointee = floor(beat / 4) * 4
            return true
        }
        au.transportStateBlock = { flags, sample, cycleStart, cycleEnd in
            let position = host.transport
            var state: AUHostTransportStateFlags = []
            if host.changed { state.insert(.changed) }
            if position.playing { state.insert(.moving) }
            if position.recording { state.insert(.recording) }
            if let loop = position.loop {
                state.insert(.cycling)
                cycleStart?.pointee = Double(loop.lowerBound) / (position.stepFrames * 4)
                cycleEnd?.pointee = Double(loop.upperBound) / (position.stepFrames * 4)
            }
            flags?.pointee = state
            sample?.pointee = Double(position.frame)
            return true
        }
        let context: UnsafeMutablePointer<Input>?
        if instrument {
            context = nil
        } else {
            let pointer = UnsafeMutablePointer<Input>.allocate(capacity: 1)
            pointer.initialize(to: Input(left: .allocate(capacity: BeatMixer.capacity),
                                         right: .allocate(capacity: BeatMixer.capacity)))
            context = pointer
        }
        var ownsInput = false
        defer {
            if !ownsInput {
                au.musicalContextBlock = nil
                au.transportStateBlock = nil
                Self.destroyInput(context, legacyEffect: legacyEffect)
            }
        }
        var prepared: AVAudioPCMBuffer?
        for channelCount: AVAudioChannelCount in [2, 1] {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: BeatMixer.sampleRate, channels: channelCount),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { continue }
            do {
                try au.outputBusses[0].setFormat(format)
                if !instrument { try au.inputBusses[0].setFormat(format) }
                context?.pointee.channels = Int(channelCount)
                if let legacyEffect, let context {
                    // AUv2 pulls from its input element's C callback. AUv3 receives its pull block with each render.
                    var callback = AURenderCallbackStruct(inputProc: { input, _, time, bus, count, list in
                        guard bus == 0, let list else { return kAudioUnitErr_InvalidElement }
                        return Input.supply(input.assumingMemoryBound(to: Input.self).pointee, time: time, count: count, list: list)
                    }, inputProcRefCon: context)
                    let status = AudioUnitSetProperty(legacyEffect, kAudioUnitProperty_SetRenderCallback,
                                                      kAudioUnitScope_Input, 0, &callback,
                                                      UInt32(MemoryLayout<AURenderCallbackStruct>.size))
                    guard status == noErr else { throw BeatAUError.render(status) }
                }
                try au.allocateRenderResources()
                prepared = buffer
                break
            } catch {
                if au.renderResourcesAllocated { au.deallocateRenderResources() }
            }
        }
        guard let prepared, let buffers = prepared.floatChannelData else { throw BeatAUError.unsupportedFormat }
        let midi = instrument ? au.scheduleMIDIEventBlock : nil
        if instrument && midi == nil {
            au.deallocateRenderResources()
            throw BeatAUError.unsupportedFormat
        }
        au.reset()
        if legacyEffect == nil {
            guard let block = au.value(forKey: "renderBlock") else {
                au.deallocateRenderResources()
                throw BeatAUError.unsupportedFormat
            }
            renderBlock = unsafeBitCast(block as AnyObject, to: Render.self)
        } else {
            renderBlock = nil
        }
        self.instance = instance
        self.legacyEffect = legacyEffect
        self.host = host
        midiBlock = midi
        output = prepared
        outputList = prepared.mutableAudioBufferList
        channels = Int(prepared.format.channelCount)
        left = buffers[0]
        right = buffers[channels - 1]
        let latency = au.latency
        latencyFrames = latency.isFinite ? BeatVoices.frames(min(6, max(0, latency))) : 0
        let tail = au.tailTime + latency
        tailFrames = tail.isFinite ? Int(min(6, max(0, tail)) * BeatMixer.sampleRate) : 0

        input = context
        ownsInput = true
        if let context, legacyEffect == nil {
            pull = { _, time, count, bus, list in
                guard bus == 0 else { return kAudioUnitErr_InvalidElement }
                return Input.supply(context.pointee, time: time, count: count, list: list)
            }
        } else {
            pull = nil
        }
    }

    deinit {
        let au = instance.unit.auAudioUnit
        au.deallocateRenderResources()
        au.musicalContextBlock = nil
        au.transportStateBlock = nil
        Self.destroyInput(input, legacyEffect: legacyEffect)
    }

    private static func destroyInput(_ input: UnsafeMutablePointer<Input>?, legacyEffect: AudioUnit?) {
        if let legacyEffect {
            var callback = AURenderCallbackStruct(inputProc: nil, inputProcRefCon: nil)
            AudioUnitSetProperty(legacyEffect, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                 &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        }
        if let input {
            input.pointee.left.deallocate()
            input.pointee.right.deallocate()
            input.deinitialize(count: 1)
            input.deallocate()
        }
    }

    func reset(transport: BeatAUTransport) {
        sampleTime = 0
        host.transport = transport
        host.nextFrame = nil
        host.changed = true
        instance.unit.auAudioUnit.reset()
    }

    func midi(_ status: UInt8, _ data1: UInt8, _ data2: UInt8) {
        var bytes = (status, data1, data2)
        withUnsafeBytes(of: &bytes) { bytes in
            if let address = bytes.bindMemory(to: UInt8.self).baseAddress {
                midiBlock?(AUEventSampleTimeImmediate, 0, 3, address)
            }
        }
    }

    private func render(_ frames: Int, transport: BeatAUTransport) -> OSStatus {
        host.update(transport, frames: frames)
        let bytes = UInt32(frames * MemoryLayout<Float>.stride)
        outputList.pointee.mNumberBuffers = UInt32(channels)
        let buffers = UnsafeMutableAudioBufferListPointer(outputList)
        buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: left)
        if channels == 2 { buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: right) }
        var time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        time.mSampleTime = sampleTime
        sampleTime += Double(frames)
        var flags = AudioUnitRenderActionFlags()
        let status: OSStatus
        if let legacyEffect {
            status = AudioUnitRender(legacyEffect, &flags, &time, 0, AUAudioFrameCount(frames), outputList)
        } else if let renderBlock {
            status = renderBlock(&flags, &time, AUAudioFrameCount(frames), 0, outputList, pull)
        } else {
            status = kAudioUnitErr_Uninitialized
        }
        silence = flags.contains(.unitRenderAction_OutputIsSilence)
        return status
    }

    private func samples(_ channel: Int, frames: Int) -> UnsafePointer<Float>? {
        guard outputList.pointee.mNumberBuffers == UInt32(channels) else { return nil }
        let buffer = UnsafeMutableAudioBufferListPointer(outputList)[channel]
        guard buffer.mDataByteSize >= frames * MemoryLayout<Float>.stride else { return nil }
        return buffer.mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }
    }

    @discardableResult
    func effect(_ frames: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>,
                transport: BeatAUTransport = BeatAUTransport()) -> OSStatus {
        guard let input else { return kAudioUnitErr_InvalidElement }
        input.pointee.timestamp = sampleTime
        input.pointee.frames = frames
        let context = input.pointee
        if channels == 1 {
            var i = 0
            while i < frames {
                context.left[i] = (l[i] + r[i]) * 0.5
                i += 1
            }
        } else {
            context.left.update(from: l, count: frames)
            context.right.update(from: r, count: frames)
        }
        let status = render(frames, transport: transport)
        guard status == noErr else { return status }
        if silence {
            l.update(repeating: 0, count: frames)
            r.update(repeating: 0, count: frames)
            return noErr
        }
        guard let a = samples(0, frames: frames), let b = samples(channels - 1, frames: frames) else {
            return kAudioUnitErr_FormatNotSupported
        }
        l.update(from: a, count: frames)
        r.update(from: b, count: frames)
        return noErr
    }

    func instrument(_ frames: Int, transport: BeatAUTransport, _ destination: (Int, Float, Float) -> Void) -> OSStatus {
        let status = render(frames, transport: transport)
        guard status == noErr else { return status }
        if silence { return noErr }
        guard let l = samples(0, frames: frames), let r = samples(channels - 1, frames: frames) else {
            return kAudioUnitErr_FormatNotSupported
        }
        var i = 0
        while i < frames {
            destination(i, beatClean(l[i]), beatClean(r[i]))
            i += 1
        }
        return noErr
    }

    func mixLive(_ frames: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>,
                 gain: Float, panL: Float = 1, panR: Float = 1, transport: BeatAUTransport) {
        let gainL = gain * panL, gainR = gain * panR
        _ = instrument(frames, transport: transport) { i, left, right in
            l[i] += left * gainL
            r[i] += right * gainR
        }
    }
}

final class BeatAUEffectChain {
    private struct Stage {
        let renderer: BeatAURenderUnit
        let name: String
    }

    let identity: [AUPluginDescriptor.RenderIdentity]
    let failures: [AUPluginDescriptor]
    let tailFrames: Int
    private let renderers: [BeatAURenderUnit?]
    private let stages: [Stage]
    private let offline: Bool
    private(set) var renderFailure: String?
    var isEmpty: Bool { stages.isEmpty }

    init(_ descriptors: [AUPluginDescriptor], offline: Bool, stepFrames: Double, reusing previous: BeatAUEffectChain? = nil) {
        let descriptors = descriptors.prefix(AUPluginDescriptor.insertLimit)
        identity = descriptors.map(\.renderIdentity)
        self.offline = offline
        var renderers: [BeatAURenderUnit?] = []
        var stages: [Stage] = []
        var failures: [AUPluginDescriptor] = []
        for (slot, descriptor) in descriptors.enumerated() {
            var renderer = previous?.renderer(at: slot, matching: descriptor)
            if descriptor.bypass != true {
                do {
                    if renderer == nil {
                        let instance = try BeatAUHost.instantiateForRender(descriptor)
                        renderer = try BeatAURenderUnit(instance, instrument: false, offline: offline, stepFrames: stepFrames)
                    }
                    if let renderer { stages.append(Stage(renderer: renderer, name: BeatAUHost.pluginName(descriptor))) }
                } catch {
                    failures.append(descriptor)
                }
            }
            renderers.append(renderer)
        }
        self.renderers = renderers
        self.stages = stages
        self.failures = failures
        tailFrames = stages.reduce(0) { $0 + $1.renderer.tailFrames }
    }

    private func renderer(at slot: Int, matching descriptor: AUPluginDescriptor) -> BeatAURenderUnit? {
        guard renderers.indices.contains(slot) else { return nil }
        let code = identity[slot]
        guard code.type == descriptor.type, code.subtype == descriptor.subtype,
              code.manufacturer == descriptor.manufacturer else { return nil }
        return renderers[slot]
    }

    func instance(at slot: Int, matching descriptor: AUPluginDescriptor) -> BeatAUInstance? {
        renderer(at: slot, matching: descriptor)?.instance
    }

    func synchronize(_ descriptors: [AUPluginDescriptor]) {
        for (slot, descriptor) in descriptors.enumerated() { instance(at: slot, matching: descriptor)?.synchronize(descriptor) }
    }

    func reset(transport: BeatAUTransport) {
        renderFailure = nil
        for stage in stages { stage.renderer.reset(transport: transport) }
    }

    static func process(_ pointer: UnsafeRawPointer?, frames: Int,
                        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, transport: BeatAUTransport) {
        guard let pointer else { return }
        let chain = Unmanaged<BeatAUEffectChain>.fromOpaque(pointer).takeUnretainedValue()
        var index = 0
        while index < chain.stages.count {
            let status = chain.stages[index].renderer.effect(frames, left, right, transport: transport)
            if status != noErr, chain.offline, chain.renderFailure == nil {
                chain.renderFailure = chain.stages[index].name
            }
            index += 1
        }
    }
}

struct BeatAUClipEvent: Hashable {
    let frame: Int
    let status: UInt8
    let note: UInt8
    let velocity: UInt8
}

extension BeatAUHost {
    /// MIDI boundaries split blocks so AUv2 adapters and AUv3 receive the same sample-aligned events.
    static func renderClip(_ events: [BeatAUClipEvent], startFrame: Int = 0, stepFrames: Double,
                           maxFrames: Int, to renderer: BeatAURenderUnit,
                           gain: Float = 1) throws -> VoiceBuffer {
        renderer.reset(transport: BeatAUTransport(frame: startFrame, stepFrames: stepFrames, playing: true))
        let release = events.last?.frame ?? 0
        let cap = release + BeatVoices.frames(6)
        let frames = min(maxFrames, cap)
        guard frames > release else { throw BeatAudioError.tooLarge }
        let voice = VoiceBuffer(frames: frames, channels: 2)
        let quietFrames = BeatVoices.frames(0.05)
        let threshold: Float = 0.0000316227766 // -90 dBFS
        let tailStart = release + renderer.latencyFrames
        var quiet = 0
        var frame = 0
        var event = 0
        while frame < frames {
            while event < events.count && events[event].frame <= frame {
                let next = events[event]
                renderer.midi(next.status, next.note, next.velocity)
                event += 1
            }
            let end = min(frames, frame + BeatMixer.capacity, event < events.count ? events[event].frame : frames)
            let transport = BeatAUTransport(frame: startFrame + frame, stepFrames: stepFrames, playing: true)
            let status = renderer.instrument(end - frame, transport: transport) { i, left, right in
                voice.data[(frame + i) * 2] = left
                voice.data[(frame + i) * 2 + 1] = right
            }
            guard status == noErr else { throw BeatAUError.render(status) }
            frame = max(frame, min(end, tailStart))
            while frame < end, quiet < quietFrames {
                let i = frame * 2
                quiet = max(abs(voice.data[i]), abs(voice.data[i + 1])) < threshold ? quiet + 1 : 0
                frame += 1
            }
            if quiet == quietFrames { break }
        }
        guard frame == cap || quiet == quietFrames else { throw BeatAudioError.tooLarge }
        let result = frame == frames ? voice : VoiceBuffer(stereoFrames: frame) { $0.update(from: voice.data, count: frame * 2) }
        if gain != 1 { for i in 0..<(frame * 2) { result.data[i] *= gain } }
        let fade = min(frame, BeatVoices.frames(0.005))
        for i in 0..<fade {
            let index = (frame - fade + i) * 2
            let gain = Float(fade - i - 1) / Float(max(1, fade - 1))
            result.data[index] *= gain
            result.data[index + 1] *= gain
        }
        return result
    }
}
