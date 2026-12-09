import AVFoundation
import CoreMIDI
import Foundation

struct BeatMIDIEvent: Equatable, Sendable {
    enum Message: Equatable, Sendable {
        case noteOn(UInt8, UInt8)
        case noteOff(UInt8)
        case control(UInt8, UInt8)
        case pitchBend(UInt16)
    }

    let channel: UInt8
    let message: Message

    static func decode(status: UInt8, data1: UInt8, data2: UInt8) -> Self? {
        guard data1 < 128, data2 < 128 else { return nil }
        let channel = status & 0x0F
        let message: Message
        switch status & 0xF0 {
        case 0x80: message = .noteOff(data1)
        case 0x90: message = data2 == 0 ? .noteOff(data1) : .noteOn(data1, data2)
        case 0xB0: message = .control(data1, data2)
        case 0xE0: message = .pitchBend(UInt16(data1) | (UInt16(data2) << 7))
        default: return nil
        }
        return Self(channel: channel, message: message)
    }
}

struct BeatMIDIClockPosition: Equatable {
    let id: Int
    let step: Double
    let hostTime: UInt64
    let tempo: Double

    func advanced(to now: UInt64) -> Self {
        guard now > hostTime else { return self }
        let seconds = AVAudioTime.seconds(forHostTime: now - hostTime)
        return Self(id: id, step: step + seconds * tempo * 4 / 60, hostTime: now, tempo: tempo)
    }
}

struct BeatMIDIClock {
    private let interval: UInt64
    private var nextPulse: UInt64
    let startMessages: [UInt32]

    init(position: BeatMIDIClockPosition) {
        let secondsPerPulse = 60 / position.tempo / 24
        interval = AVAudioTime.hostTime(forSeconds: secondsPerPulse)
        // A bar position is rounded to a sample before reaching the clock.
        let nearestStep = position.step.rounded()
        let step = abs(position.step - nearestStep) < 0.0005 ? nearestStep : position.step
        let spp = UInt32(min(16_383, max(0, step.rounded(.down))))
        if step == 0 {
            startMessages = [Self.message(0xFA)]
        } else {
            startMessages = [Self.message(0xF2, spp & 0x7F, spp >> 7), Self.message(0xFB)]
        }
        let phase = step * 6
        nextPulse = position.hostTime + AVAudioTime.hostTime(forSeconds: (ceil(phase) - phase) * secondsPerPulse)
    }

    mutating func sendPulses(now: UInt64, through deadline: UInt64, send: (UInt64) -> Void) {
        while nextPulse <= deadline {
            send(max(nextPulse, now))
            nextPulse += interval
        }
    }

    static func message(_ status: UInt32, _ a: UInt32 = 0, _ b: UInt32 = 0) -> UInt32 {
        0x1000_0000 | (status << 16) | (a << 8) | b
    }
}

/// The queue owns the timer, scheduling state and CoreMIDI sends. The main thread only hands over transport changes.
private final class BeatMIDIClockOutput: @unchecked Sendable {
    private let queue = DispatchQueue(label: "aftertake.beat.midi.clock", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var clock: BeatMIDIClock?
    private var port: MIDIPortRef = 0
    private var destination: MIDIEndpointRef = 0
    private var lastSent: UInt64 = 0

    func schedule(_ position: BeatMIDIClockPosition?, port: MIDIPortRef, destination: MIDIEndpointRef) {
        queue.async { [self] in
            self.stop()
            guard let position, port != 0, destination != 0 else { return }
            let clock = BeatMIDIClock(position: position)
            let afterPrevious = self.port == port && self.destination == destination ? self.lastSent + 1 : 0
            self.port = port
            self.destination = destination
            let stamp = max(mach_absolute_time(), position.hostTime, afterPrevious)
            self.send(clock.startMessages, at: stamp)
            self.clock = clock
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.sendPulses() }
            self.timer = timer
            timer.resume()
        }
    }

    private func sendPulses() {
        guard var clock else { return }
        let now = mach_absolute_time()
        clock.sendPulses(now: now, through: now + AVAudioTime.hostTime(forSeconds: 0.008)) { stamp in
            send([BeatMIDIClock.message(0xF8)], at: max(lastSent, stamp))
        }
        self.clock = clock
    }

    private func stop() {
        guard let timer else { return }
        timer.cancel()
        self.timer = nil
        clock = nil
        send([BeatMIDIClock.message(0xFC)], at: max(mach_absolute_time(), lastSent + 1))
    }

    func stopBeforeDisposingPort() { queue.sync { stop() } }

    private func send(_ messages: [UInt32], at stamp: UInt64) {
        var list = MIDIEventList()
        withUnsafeMutablePointer(to: &list) { list in
            let packet = MIDIEventListInit(list, ._1_0)
            messages.withUnsafeBufferPointer { words in
                _ = MIDIEventListAdd(list, MemoryLayout<MIDIEventList>.size, packet, stamp, words.count, words.baseAddress!)
            }
            MIDISendEventList(port, destination, list)
        }
        lastSent = stamp
    }
}

@MainActor
final class BeatMIDIController: ObservableObject {
    struct Endpoint: Identifiable, Equatable {
        let id: MIDIUniqueID
        let name: String
        fileprivate let ref: MIDIEndpointRef
    }

    enum Input: Hashable { case off, all, endpoint(MIDIUniqueID) }
    typealias Receive = (BeatMIDIEvent, MIDITimeStamp, MIDIEndpointRef) -> Void
    @Published private(set) var inputs: [Endpoint] = []
    @Published private(set) var outputs: [Endpoint] = []
    @Published var input: Input = .all { didSet { connectInputs() } }
    @Published var output: MIDIUniqueID? { didSet { selectDestination() } }
    private var client: MIDIClientRef = 0
    private var inputPort: MIDIPortRef = 0
    private var outputPort: MIDIPortRef = 0
    private var connected: Set<MIDIEndpointRef> = []
    private var destination: MIDIEndpointRef = 0
    private let clock = BeatMIDIClockOutput()
    private var clockPosition: BeatMIDIClockPosition?
    private var receive: Receive?
    private var disconnect: ((Set<MIDIEndpointRef>) -> Void)?

    @discardableResult
    func start(receive: @escaping Receive, disconnect: @escaping (Set<MIDIEndpointRef>) -> Void) -> Bool {
        self.receive = receive
        self.disconnect = disconnect
        guard client == 0 else { return true }
        let label = "AfterTake" as CFString
        let status = MIDIClientCreateWithBlock(label, &client) { [weak self] notification in
            let kind = notification.pointee.messageID
            guard kind == .msgSetupChanged || kind == .msgObjectAdded || kind == .msgObjectRemoved
                    || kind == .msgPropertyChanged else { return }
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
        guard status == noErr else { return false }
        let inputStatus = MIDIInputPortCreateWithProtocol(client, label, ._1_0, &inputPort) { [weak self] list, source in
            let endpoint = MIDIEndpointRef(truncatingIfNeeded: UInt(bitPattern: source))
            let dispatch: Receive = { event, stamp, endpoint in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.connected.contains(endpoint) else { return }
                    self.receive?(event, stamp, endpoint)
                }
            }
            Self.receiveEvents(in: list, from: endpoint, dispatch: dispatch)
        }
        guard inputStatus == noErr, MIDIOutputPortCreate(client, label, &outputPort) == noErr else {
            shutDown()
            return false
        }
        refresh()
        return true
    }

    private struct Visitor {
        let endpoint: MIDIEndpointRef
        let dispatch: Receive
    }

    nonisolated static func receiveEvents(in list: UnsafePointer<MIDIEventList>, from endpoint: MIDIEndpointRef,
                                         dispatch: @escaping Receive) {
        var visitor = Visitor(endpoint: endpoint, dispatch: dispatch)
        withUnsafeMutablePointer(to: &visitor) { pointer in
            MIDIEventListForEachEvent(list, { context, stamp, message in BeatMIDIController.visit(context, stamp, message) }, pointer)
        }
    }

    private nonisolated static func visit(_ pointer: UnsafeMutableRawPointer?, _ stamp: MIDITimeStamp,
                                          _ message: MIDIUniversalMessage) {
        guard message.type.rawValue == 2, let visitor = pointer?.assumingMemoryBound(to: Visitor.self).pointee else { return }
        let voice = message.channelVoice1
        let status = UInt8(voice.status.rawValue) << 4 | voice.channel
        let a: UInt8, b: UInt8
        switch status & 0xF0 {
        case 0x80, 0x90: (a, b) = (voice.note.number, voice.note.velocity)
        case 0xB0: (a, b) = (voice.controlChange.index, voice.controlChange.data)
        case 0xE0: (a, b) = (UInt8(voice.pitchBend & 0x7F), UInt8((voice.pitchBend >> 7) & 0x7F))
        default: return
        }
        if let event = BeatMIDIEvent.decode(status: status, data1: a, data2: b) { visitor.dispatch(event, stamp, visitor.endpoint) }
    }

    func injectMIDIEvent(_ status: UInt8, _ data1: UInt8, _ data2: UInt8, timestamp: MIDITimeStamp = 0) {
        if let event = BeatMIDIEvent.decode(status: status, data1: data1, data2: data2) {
            receive?(event, timestamp, 0)
        }
    }

    private func refresh() {
        guard client != 0 else { return }
        func endpoints(_ count: Int, _ fetch: (Int) -> MIDIEndpointRef) -> [Endpoint] {
            (0..<count).compactMap { index in
                let ref = fetch(index)
                var id: Int32 = 0
                var offline: Int32 = 0
                guard ref != 0, MIDIObjectGetIntegerProperty(ref, kMIDIPropertyUniqueID, &id) == noErr else { return nil }
                if MIDIObjectGetIntegerProperty(ref, kMIDIPropertyOffline, &offline) == noErr, offline != 0 { return nil }
                var display: Unmanaged<CFString>?
                MIDIObjectGetStringProperty(ref, kMIDIPropertyDisplayName, &display)
                let name = display.map { $0.takeRetainedValue() as String } ?? String(localized: "MIDI 기기 \(index + 1)")
                return Endpoint(id: id, name: name, ref: ref)
            }
        }
        let newInputs = endpoints(MIDIGetNumberOfSources(), MIDIGetSource)
        let newOutputs = endpoints(MIDIGetNumberOfDestinations(), MIDIGetDestination)
        if inputs != newInputs { inputs = newInputs }
        if outputs != newOutputs { outputs = newOutputs }
        connectInputs()
        selectDestination()
    }

    private func connectInputs() {
        guard inputPort != 0 else { return }
        let desired: Set<MIDIEndpointRef>
        switch input {
        case .off: desired = []
        case .all: desired = Set(inputs.map(\.ref))
        case .endpoint(let id): desired = Set(inputs.filter { $0.id == id }.map(\.ref))
        }
        let removed = connected.subtracting(desired)
        for ref in removed { MIDIPortDisconnectSource(inputPort, ref) }
        connected.subtract(removed)
        if !removed.isEmpty { disconnect?(removed) }
        for ref in desired.subtracting(connected) {
            if MIDIPortConnectSource(inputPort, ref, UnsafeMutableRawPointer(bitPattern: UInt(ref))) == noErr {
                connected.insert(ref)
            }
        }
    }

    private func selectDestination() {
        let next = outputs.first { $0.id == output }?.ref ?? 0
        guard destination != next else { return }
        destination = next
        clock.schedule(clockPosition?.advanced(to: mach_absolute_time()), port: outputPort, destination: destination)
    }

    func syncClock(_ position: BeatMIDIClockPosition?) {
        guard position?.id != clockPosition?.id else { return }
        clockPosition = position
        if destination != 0 { clock.schedule(position, port: outputPort, destination: destination) }
    }

    func shutDown() {
        clock.stopBeforeDisposingPort()
        clockPosition = nil
        destination = 0
        if inputPort != 0 { MIDIPortDispose(inputPort) }
        if outputPort != 0 { MIDIPortDispose(outputPort) }
        if client != 0 { MIDIClientDispose(client) }
        client = 0
        inputPort = 0
        outputPort = 0
        connected.removeAll()
        inputs = []
        outputs = []
        receive = nil
        disconnect = nil
    }

    deinit {
        clock.stopBeforeDisposingPort()
        if inputPort != 0 { MIDIPortDispose(inputPort) }
        if outputPort != 0 { MIDIPortDispose(outputPort) }
        if client != 0 { MIDIClientDispose(client) }
    }
}
