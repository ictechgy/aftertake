import Darwin
import Synchronization

@inline(__always)
func beatClean(_ x: Float) -> Float {
    x.isFinite && abs(x) >= 1e-30 ? x : 0
}

@inline(__always)
private func beatClean(_ x: Double) -> Double {
    x.isFinite && abs(x) >= 1e-30 ? x : 0
}

func beatLinearGain(_ db: Float) -> Float { powf(10, db / 20) }

@inline(__always)
func beatFollow(_ current: Float, _ target: Float) -> Float {
    let difference = target - current
    if abs(difference) < 1e-5 { return target }
    return current + difference * (1 / 96)
}

func beatPan(_ pan: Float) -> (Float, Float) {
    if pan == 0 { return (1, 1) }
    if pan <= -1 { return (1.41421356, 0) }
    if pan >= 1 { return (0, 1.41421356) }
    let angle = (pan + 1) * .pi / 4
    return (cosf(angle) * 1.41421356, sinf(angle) * 1.41421356)
}

struct BeatBiquad: BitwiseCopyable {
    var b0: Double = 1
    var b1: Double = 0
    var b2: Double = 0
    var a1: Double = 0
    var a2: Double = 0

    static let identity = Self()

    init() {}

    init(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) {
        self.b0 = b0 / a0
        self.b1 = b1 / a0
        self.b2 = b2 / a0
        self.a1 = a1 / a0
        self.a2 = a2 / a0
    }

    static func highPass(_ hz: Double) -> Self {
        guard hz > 0 else { return .identity }
        let w = 2 * Double.pi * hz / BeatVoices.sampleRate
        let c = cos(w)
        let alpha = sin(w) / sqrt(2)
        return Self((1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + alpha, -2 * c, 1 - alpha)
    }

    static func peak(_ db: Double, _ hz: Double, _ q: Double) -> Self {
        guard db != 0 else { return .identity }
        let w = 2 * Double.pi * hz / BeatVoices.sampleRate
        let a = pow(10, db / 40)
        let alpha = sin(w) / (2 * q)
        let middle = -2 * cos(w)
        return Self(1 + alpha * a, middle, 1 - alpha * a, 1 + alpha / a, middle, 1 - alpha / a)
    }

    static func shelf(_ db: Double, _ hz: Double, high: Bool) -> Self {
        guard db != 0 else { return .identity }
        let w = 2 * Double.pi * hz / BeatVoices.sampleRate
        let a = pow(10, db / 40)
        let c = (a + 1) * cos(w)
        let d = (a - 1) * cos(w)
        let k = sqrt(2 * a) * sin(w)
        let sum = a + 1, difference = a - 1
        if high {
            return Self(a * (sum + d + k), -2 * a * (difference + c), a * (sum + d - k),
                        sum - d + k, 2 * (difference - c), sum - d - k)
        }
        return Self(a * (sum - d + k), 2 * a * (difference - c), a * (sum - d - k),
                    sum + d + k, -2 * (difference + c), sum + d - k)
    }

    mutating func move(toward target: Self, fraction: Double) {
        b0 += (target.b0 - b0) * fraction
        b1 += (target.b1 - b1) * fraction
        b2 += (target.b2 - b2) * fraction
        a1 += (target.a1 - a1) * fraction
        a2 += (target.a2 - a2) * fraction
    }

    func matches(_ other: Self) -> Bool {
        b0 == other.b0 && b1 == other.b1 && b2 == other.b2 && a1 == other.a1 && a2 == other.a2
    }
}

private struct BeatFilterState: BitwiseCopyable {
    var z1: Double = 0
    var z2: Double = 0

    mutating func process(_ x: Double, _ c: BeatBiquad) -> Double {
        let y = beatClean(c.b0 * x + z1)
        z1 = beatClean(c.b1 * x - c.a1 * y + z2)
        z2 = beatClean(c.b2 * x - c.a2 * y)
        return y
    }
}

struct BeatStereoBiquad: BitwiseCopyable {
    private var l = BeatFilterState()
    private var r = BeatFilterState()
    private var coefficients = BeatBiquad.identity
    private var target = BeatBiquad.identity
    private var remaining = 0
    private var active = false

    mutating func set(_ value: BeatBiquad, instant: Bool) {
        if instant {
            coefficients = value
            target = value
            remaining = 0
            active = !value.matches(.identity)
        } else if !target.matches(value) {
            target = value
            remaining = BeatMixer.soloRampFrames
            active = true
        }
    }

    mutating func process(_ left: inout Double, _ right: inout Double) {
        guard active else { return }
        if remaining > 0 {
            // The normalized second-order stability region is convex, so this path keeps both poles stable.
            coefficients.move(toward: target, fraction: 1 / Double(remaining))
            remaining -= 1
            if remaining == 0, target.matches(.identity) {
                l = BeatFilterState()
                r = BeatFilterState()
                active = false
                return
            }
        }
        left = l.process(left, coefficients)
        right = r.process(right, coefficients)
    }
}

struct BeatEQPlan: BitwiseCopyable {
    var hp: Double
    var low: Double
    var mid: Double
    var high: Double
    var lowHz: Double
    var midHz: Double
    var midQ: Double
    var highHz: Double
    var bypass: Bool
    var hpFilter: BeatBiquad
    var lowFilter: BeatBiquad
    var midFilter: BeatBiquad
    var highFilter: BeatBiquad

    init(_ eq: ChannelEQ? = nil) {
        hp = eq?.hp_hz ?? 0
        low = eq?.low_db ?? 0
        mid = eq?.mid_db ?? 0
        high = eq?.high_db ?? 0
        lowHz = eq?.low_hz ?? 100
        midHz = eq?.mid_hz ?? 1000
        midQ = eq?.mid_q ?? 1
        highHz = eq?.high_hz ?? 6000
        bypass = eq?.bypass == true
        hpFilter = bypass ? .identity : .highPass(hp)
        lowFilter = bypass ? .identity : .shelf(low, lowHz, high: false)
        midFilter = bypass ? .identity : .peak(mid, midHz, midQ)
        highFilter = bypass ? .identity : .shelf(high, highHz, high: true)
    }
}

struct BeatCompressorPlan: BitwiseCopyable {
    var enabled = false
    var threshold: Float = 0
    var slope: Float = 0
    var attack: Float = 0
    var release: Float = 0
    var makeup: Float = 1
    var sidechainRow = -1

    init(_ comp: ChannelComp? = nil, sidechainRow: Int = -1) {
        guard let comp, comp.bypass != true else { return }
        enabled = true
        threshold = Float(comp.threshold_db)
        slope = Float(1 - 1 / comp.ratio)
        attack = Float(exp(-1 / (comp.attack_ms * 0.001 * BeatVoices.sampleRate)))
        release = Float(exp(-1 / (comp.release_ms * 0.001 * BeatVoices.sampleRate)))
        makeup = beatLinearGain(Float(comp.makeup_db ?? 0))
        self.sidechainRow = sidechainRow
    }
}

struct BeatCompressor: BitwiseCopyable {
    private(set) var reduction: Float = 0
    private var makeup: Float?

    @discardableResult
    mutating func process(_ left: inout Float, _ right: inout Float, key: Float, plan: BeatCompressorPlan) -> Float {
        let nextMakeup = beatFollow(makeup ?? plan.makeup, plan.makeup)
        makeup = nextMakeup
        if plan.enabled {
            let over = 20 * log10f(max(1e-12, beatClean(key))) - plan.threshold
            let knee: Float = 6
            let kneePosition = over + knee / 2
            let compressed: Float
            if kneePosition <= 0 { compressed = 0 }
            else if over >= knee / 2 { compressed = over }
            else { compressed = kneePosition * kneePosition / (2 * knee) }
            let target = compressed * plan.slope
            let smoothing = target > reduction ? plan.attack : plan.release
            reduction = beatClean(target + (reduction - target) * smoothing)
        } else {
            // The same 2 ms time constant as the faders settles most of a bypass change in 8 ms.
            reduction = beatFollow(reduction, 0)
            if reduction == 0, nextMakeup == 1 { return 1 }
        }
        let gain = beatLinearGain(-reduction) * nextMakeup
        left = beatClean(left * gain)
        right = beatClean(right * gain)
        return gain
    }
}

struct BeatAutomationSample: BitwiseCopyable {
    var step: Double
    var value: Float
    var curve: AutomationCurve

    static func interpolate(_ a: Float, _ b: Float, fraction t: Float, curve: AutomationCurve) -> Float {
        if t <= 0 { return a }
        if t >= 1 { return b }
        switch curve {
        case .step:
            return a
        case .exp:
            if a != 0, b != 0, (a > 0) == (b > 0) {
                return copysignf(expf(logf(abs(a)) * (1 - t) + logf(abs(b)) * t), a)
            }
            return a + (b - a) * t * t
        case .linear:
            return a + (b - a) * t
        }
    }
}

struct BeatAutomationSpan: BitwiseCopyable {
    var start = 0
    var count = 0
    var isEmpty: Bool { count == 0 }

    func value(at step: Double, in points: UnsafePointer<BeatAutomationSample>?, fallback: Float) -> Float {
        guard let points, count > 0 else { return fallback }
        return interpolate(at: step, in: points, next: firstPoint(after: step, in: points))
    }

    fileprivate func firstPoint(after step: Double, in points: UnsafePointer<BeatAutomationSample>) -> Int {
        var low = start, high = start + count
        while low < high {
            let middle = (low + high) / 2
            if points[middle].step <= step { low = middle + 1 } else { high = middle }
        }
        return low
    }

    fileprivate func interpolate(at step: Double, in points: UnsafePointer<BeatAutomationSample>, next: Int) -> Float {
        if next == start { return points[start].value }
        let a = points[next - 1]
        if next == start + count { return a.value }
        if case .step = a.curve { return a.value }
        let b = points[next]
        let t = Float((step - a.step) / (b.step - a.step))
        return BeatAutomationSample.interpolate(a.value, b.value, fraction: t, curve: a.curve)
    }
}

private struct BeatAutomationCursor: BitwiseCopyable {
    let span: BeatAutomationSpan
    let points: UnsafePointer<BeatAutomationSample>?
    private var next: Int

    init(_ span: BeatAutomationSpan, at step: Double, points: UnsafePointer<BeatAutomationSample>?) {
        self.span = span
        self.points = span.count > 0 ? points : nil
        if let points = self.points { next = span.firstPoint(after: step, in: points) }
        else { next = 0 }
    }

    mutating func value(at step: Double) -> Float? {
        guard let points else { return nil }
        let end = span.start + span.count
        while next < end && points[next].step <= step { next += 1 }
        return span.interpolate(at: step, in: points, next: next)
    }
}

struct BeatAutomationRoutes: BitwiseCopyable {
    var gain = BeatAutomationSpan()
    var pan = BeatAutomationSpan()
    var room = BeatAutomationSpan()
    var delay = BeatAutomationSpan()
    var hp = BeatAutomationSpan()
    var low = BeatAutomationSpan()
    var mid = BeatAutomationSpan()
    var high = BeatAutomationSpan()

    mutating func set(_ parameter: AutomationParameter, span: BeatAutomationSpan) {
        switch parameter {
        case .gain_db: gain = span
        case .pan: pan = span
        case .room_send: room = span
        case .delay_send: delay = span
        case .hp_hz: hp = span
        case .eq_low_db: low = span
        case .eq_mid_db: mid = span
        case .eq_high_db: high = span
        }
    }

    var hasEQ: Bool { !hp.isEmpty || !low.isEmpty || !mid.isEmpty || !high.isEmpty }
}

struct BeatStripPlan: BitwiseCopyable {
    var eq = BeatEQPlan()
    var comp = BeatCompressorPlan()
    var automation = BeatAutomationRoutes()
    var mute = false
    var gain: Float = 1
    var panL: Float = 1
    var panR: Float = 1
    var room: Float = 0
    var delay: Float = 0

    init(gainDB: Double = 0, pan: Double = 0, room: Float = 0, strip: ChannelStrip? = nil, sidechainRow: Int = -1) {
        eq = BeatEQPlan(strip?.eq)
        comp = BeatCompressorPlan(strip?.comp, sidechainRow: sidechainRow)
        mute = strip?.mute == true
        gain = beatLinearGain(Float(gainDB))
        (panL, panR) = beatPan(Float(pan))
        self.room = room
        delay = Float(strip?.delay_send ?? 0)
    }
}

struct BeatFaderTargets: BitwiseCopyable {
    var left: Float
    var right: Float
    var room: Float
    var delay: Float
}

/// A block starts with a binary search per active lane. Within it, the cursors only advance forward,
/// so a step change keeps its exact sample and a ramp works identically across callback sizes.
struct BeatFaderAutomation: BitwiseCopyable {
    private var gain: BeatAutomationCursor
    private var pan: BeatAutomationCursor
    private var room: BeatAutomationCursor
    private var delay: BeatAutomationCursor
    private let baseGain: Float
    private let basePanL: Float
    private let basePanR: Float
    private let baseRoom: Float
    private let baseDelay: Float
    private let muted: Bool

    init(_ p: BeatStripPlan, at step: Double, points: UnsafePointer<BeatAutomationSample>?) {
        gain = BeatAutomationCursor(p.automation.gain, at: step, points: points)
        pan = BeatAutomationCursor(p.automation.pan, at: step, points: points)
        room = BeatAutomationCursor(p.automation.room, at: step, points: points)
        delay = BeatAutomationCursor(p.automation.delay, at: step, points: points)
        baseGain = p.gain
        basePanL = p.panL
        basePanR = p.panR
        baseRoom = p.room
        baseDelay = p.delay
        muted = p.mute
    }

    mutating func targets(at step: Double) -> BeatFaderTargets {
        let g: Float
        if muted { g = 0 }
        else if let db = gain.value(at: step) { g = beatLinearGain(db) }
        else { g = baseGain }
        let l: Float, r: Float
        if let position = pan.value(at: step) { (l, r) = beatPan(position) }
        else { (l, r) = (basePanL, basePanR) }
        return BeatFaderTargets(left: g * l, right: g * r,
                                room: room.value(at: step) ?? baseRoom, delay: delay.value(at: step) ?? baseDelay)
    }
}

struct BeatStripDSP: BitwiseCopyable {
    private var hp = BeatStereoBiquad()
    private var low = BeatStereoBiquad()
    private var mid = BeatStereoBiquad()
    private var high = BeatStereoBiquad()
    private var eqFrame = Int.min
    private var initialized = false
    private var compressor = BeatCompressor()
    var reduction: Float { compressor.reduction }
    private(set) var gainL: Float = 1
    private(set) var gainR: Float = 1
    private(set) var room: Float = 0
    private(set) var delay: Float = 0

    mutating func invalidateEQ() { eqFrame = Int.min }

    mutating func setEQ(_ plan: BeatStripPlan, frame: Int, step: Double, points: UnsafePointer<BeatAutomationSample>?) {
        guard frame != eqFrame else { return }
        let e = plan.eq, a = plan.automation
        if !initialized || eqFrame == Int.min || a.hasEQ {
            let hpFilter = e.bypass || a.hp.isEmpty ? e.hpFilter : .highPass(Double(a.hp.value(at: step, in: points, fallback: Float(e.hp))))
            let lowFilter = e.bypass || a.low.isEmpty ? e.lowFilter : .shelf(Double(a.low.value(at: step, in: points, fallback: Float(e.low))), e.lowHz, high: false)
            let midFilter = e.bypass || a.mid.isEmpty ? e.midFilter : .peak(Double(a.mid.value(at: step, in: points, fallback: Float(e.mid))), e.midHz, e.midQ)
            let highFilter = e.bypass || a.high.isEmpty ? e.highFilter : .shelf(Double(a.high.value(at: step, in: points, fallback: Float(e.high))), e.highHz, high: true)
            hp.set(hpFilter, instant: !initialized)
            low.set(lowFilter, instant: !initialized)
            mid.set(midFilter, instant: !initialized)
            high.set(highFilter, instant: !initialized)
        }
        eqFrame = frame
    }

    mutating func configureFader(_ target: BeatFaderTargets) {
        if initialized {
            gainL = beatFollow(gainL, target.left)
            gainR = beatFollow(gainR, target.right)
            room = beatFollow(room, target.room)
            delay = beatFollow(delay, target.delay)
        } else {
            gainL = target.left
            gainR = target.right
            room = target.room
            delay = target.delay
            initialized = true
        }
    }

    mutating func process(_ l: inout Float, _ r: inout Float, comp: BeatCompressorPlan, externalKey: Float?) {
        processEQ(&l, &r)
        processCompressor(&l, &r, plan: comp, externalKey: externalKey)
    }

    mutating func processEQ(_ l: inout Float, _ r: inout Float) {
        var left = Double(l), right = Double(r)
        hp.process(&left, &right)
        low.process(&left, &right)
        mid.process(&left, &right)
        high.process(&left, &right)
        l = beatClean(Float(left))
        r = beatClean(Float(right))
    }

    @discardableResult
    mutating func processCompressor(_ l: inout Float, _ r: inout Float, plan: BeatCompressorPlan, externalKey: Float?) -> Float {
        compressor.process(&l, &r, key: externalKey ?? max(abs(l), abs(r)), plan: plan)
    }
}

struct BeatDelayPlan: Equatable, BitwiseCopyable {
    var frames = 0
    var feedback: Float = 0
    var mix: Float = 0
    var highPassPole: Float = 0
    var lowPassPole: Float = 0
    var pingPong = false

    init(_ fx: DelayFX? = nil, stepFrames: Double = 0) {
        guard let fx, fx.enabled == true else { return }
        let steps: Double
        switch fx.division {
        case "1/4": steps = 4
        case "1/8d": steps = 3
        case "1/16": steps = 1
        case "1/4t": steps = 8 / 3
        default: steps = 2
        }
        frames = Int(min(Double(BeatDelayLine.capacity), max(1, (stepFrames * steps).rounded())))
        feedback = Float(fx.feedback ?? 0.35)
        mix = Float(fx.mix ?? 0.25)
        highPassPole = Float(exp(-2 * .pi * (fx.hp_hz ?? 120) / BeatVoices.sampleRate))
        lowPassPole = Float(exp(-2 * .pi * (fx.lp_hz ?? 6000) / BeatVoices.sampleRate))
        pingPong = fx.ping_pong == true
    }

    var tailFrames: Int {
        let threshold = 0.001  // −60 dB relative to the send
        guard frames > 0, Double(mix) >= threshold else { return 0 }
        let hp = Double(highPassPole), lp = Double(lowPassPole)
        // Peak response of the cascaded one-pole high-pass and low-pass in the feedback loop.
        let hpTerm = (1 - hp) * (1 - hp), lpTerm = (1 - lp) * (1 - lp)
        let x = min(4, sqrt(hpTerm * lpTerm / (hp * lp)))  // 2(1 − cos ω)
        let damping = hp * sqrt(x * lpTerm / ((hpTerm + hp * x) * (lpTerm + lp * x)))
        let repeatGain = Double(feedback) * damping
        let repeats = repeatGain > 0 ? 1 + Int(log(threshold / Double(mix)) / log(repeatGain)) : 1
        return frames * repeats
    }
}

struct BeatDelayLine: ~Copyable {
    static let capacity = 96_000
    private let ringL = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let ringR = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private var index = 0
    private var written = 0
    private var inputLP_L: Float = 0
    private var inputLP_R: Float = 0
    private var feedbackLP_L: Float = 0
    private var feedbackLP_R: Float = 0
    private(set) var returnMix: Float?

    init() {
        ringL.initialize(repeating: 0, count: Self.capacity)
        ringR.initialize(repeating: 0, count: Self.capacity)
    }
    deinit { ringL.deallocate(); ringR.deallocate() }

    mutating func reset() {
        index = 0
        written = 0
        inputLP_L = 0
        inputLP_R = 0
        feedbackLP_L = 0
        feedbackLP_R = 0
        returnMix = nil
    }

    mutating func process(_ l: Float, _ r: Float, _ p: BeatDelayPlan) -> (Float, Float) {
        guard p.frames > 0 else { return (0, 0) }
        let tap = (index + Self.capacity - p.frames) % Self.capacity
        let left = written >= p.frames ? ringL[tap] : 0
        let right = written >= p.frames ? ringR[tap] : 0
        inputLP_L = beatClean(left + p.highPassPole * (inputLP_L - left))
        inputLP_R = beatClean(right + p.highPassPole * (inputLP_R - right))
        let hpL = left - inputLP_L, hpR = right - inputLP_R
        feedbackLP_L = beatClean(hpL + p.lowPassPole * (feedbackLP_L - hpL))
        feedbackLP_R = beatClean(hpR + p.lowPassPole * (feedbackLP_R - hpR))
        if p.pingPong {
            ringL[index] = beatClean(0.5 * (l + r) + p.feedback * feedbackLP_R)
            ringR[index] = beatClean(p.feedback * feedbackLP_L)
        } else {
            ringL[index] = beatClean(l + p.feedback * feedbackLP_L)
            ringR[index] = beatClean(r + p.feedback * feedbackLP_R)
        }
        index += 1
        if index == Self.capacity { index = 0 }
        if written < Self.capacity { written += 1 }
        let mix = beatFollow(returnMix ?? p.mix, p.mix)
        returnMix = mix
        return (left * mix, right * mix)
    }
}

/// Ungated 400 ms and 3 s windows of stereo BS.1770-4 K-weighted energy at 48 kHz.
struct BeatLoudness: ~Copyable {
    static let momentaryFrames = 19_200
    static let shortFrames = 144_000
    private static let head = BeatBiquad(1.53512485958697, -2.69169618940638, 1.19839281085285,
                                         1, -1.69065929318241, 0.73248077421585)
    private static let rlb = BeatBiquad(1, -2, 1, 1, -1.99004745483398, 0.99007225036621)
    private var headL = BeatFilterState(), headR = BeatFilterState()
    private var rlbL = BeatFilterState(), rlbR = BeatFilterState()
    private let energy = UnsafeMutablePointer<Double>.allocate(capacity: shortFrames)
    private var index = 0
    private var count = 0
    private var momentarySum: Double = 0
    private var shortSum: Double = 0

    init() {
        energy.initialize(repeating: 0, count: Self.shortFrames)
        // Initialize the fixed K-weighting coefficients before audio starts.
        _ = Self.head
        _ = Self.rlb
    }
    deinit { energy.deallocate() }

    mutating func reset() {
        headL = BeatFilterState()
        headR = BeatFilterState()
        rlbL = BeatFilterState()
        rlbR = BeatFilterState()
        index = 0
        count = 0
        momentarySum = 0
        shortSum = 0
    }

    mutating func accumulate(_ l: Float, _ r: Float) {
        let left = rlbL.process(headL.process(Double(l), Self.head), Self.rlb)
        let right = rlbR.process(headR.process(Double(r), Self.head), Self.rlb)
        let sample = left * left + right * right
        if count >= Self.momentaryFrames {
            let leaving = (index + Self.shortFrames - Self.momentaryFrames) % Self.shortFrames
            momentarySum -= energy[leaving]
        }
        if count == Self.shortFrames { shortSum -= energy[index] } else { count += 1 }
        momentarySum += sample
        shortSum += sample
        energy[index] = sample
        index += 1
        if index == Self.shortFrames { index = 0 }
    }

    private static func lufs(_ mean: Double) -> Float {
        mean > 1e-12 && mean.isFinite ? Float(-0.691 + 10 * log10(mean)) : -.infinity
    }

    var momentary: Float { Self.lufs(momentarySum / Double(Self.momentaryFrames)) }
    var shortTerm: Float { Self.lufs(shortSum / Double(Self.shortFrames)) }
}

struct BeatRowMeter: Equatable, BitwiseCopyable {
    var peakL: Float = 0
    var peakR: Float = 0
    var reductionDB: Float = 0

    mutating func measure(_ l: Float, _ r: Float, reduction: Float = 0) {
        peakL = max(peakL, abs(l))
        peakR = max(peakR, abs(r))
        reductionDB = max(reductionDB, reduction)
    }
}

struct BeatMeterSnapshot: Equatable {
    var snapshotID: Int = 0
    var rows: [BeatRowMeter] = []
    var master = BeatRowMeter()
    var momentary: Float = -.infinity
    var shortTerm: Float = -.infinity
    var clipHold = false
}

/// Single-writer seqlock. Atomic payload words keep concurrent reads defined, including a discarded read.
struct BeatMeterExchange: ~Copyable {
    private let sequence = UnsafeMutablePointer<Atomic<UInt64>>.allocate(capacity: 1)
    private let metadata = UnsafeMutablePointer<Atomic<Int>>.allocate(capacity: 2)
    private let clip = UnsafeMutablePointer<Atomic<Bool>>.allocate(capacity: 1)
    private let values = UnsafeMutablePointer<Atomic<UInt32>>.allocate(capacity: (BeatMixer.maxRows + 1) * 3 + 2)
    private static let masterIndex = BeatMixer.maxRows * 3
    private static let valueCount = masterIndex + 5

    init() {
        sequence.initialize(to: Atomic(0))
        metadata.initialize(to: Atomic(0))
        (metadata + 1).initialize(to: Atomic(0))
        clip.initialize(to: Atomic(false))
        for i in 0..<Self.valueCount { (values + i).initialize(to: Atomic(0)) }
        write(-.infinity, at: Self.masterIndex + 3)
        write(-.infinity, at: Self.masterIndex + 4)
    }

    deinit {
        sequence.deinitialize(count: 1)
        metadata.deinitialize(count: 2)
        clip.deinitialize(count: 1)
        values.deinitialize(count: Self.valueCount)
        sequence.deallocate()
        metadata.deallocate()
        clip.deallocate()
        values.deallocate()
    }

    func latchClip() { clip.pointee.store(true, ordering: .relaxed) }
    func clearClip() { clip.pointee.store(false, ordering: .relaxed) }

    private func write(_ value: Float, at index: Int) {
        (values + index).pointee.store(value.bitPattern, ordering: .sequentiallyConsistent)
    }

    private func read(_ index: Int) -> Float {
        Float(bitPattern: (values + index).pointee.load(ordering: .sequentiallyConsistent))
    }

    func publish(id: Int, rows: UnsafePointer<BeatRowMeter>, count: Int, master: BeatRowMeter,
                 momentary: Float, shortTerm: Float) {
        sequence.pointee.wrappingAdd(1, ordering: .sequentiallyConsistent)
        metadata.pointee.store(id, ordering: .sequentiallyConsistent)
        (metadata + 1).pointee.store(count, ordering: .sequentiallyConsistent)
        var i = 0
        while i < count {
            write(rows[i].peakL, at: i * 3)
            write(rows[i].peakR, at: i * 3 + 1)
            write(rows[i].reductionDB, at: i * 3 + 2)
            i += 1
        }
        write(master.peakL, at: Self.masterIndex)
        write(master.peakR, at: Self.masterIndex + 1)
        write(master.reductionDB, at: Self.masterIndex + 2)
        write(momentary, at: Self.masterIndex + 3)
        write(shortTerm, at: Self.masterIndex + 4)
        sequence.pointee.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }

    /// UI reader retries only on its own thread and can keep the previous meter reading when busy.
    func snapshot() -> BeatMeterSnapshot? {
        for _ in 0..<3 {
            let version = sequence.pointee.load(ordering: .sequentiallyConsistent)
            if version & 1 != 0 { continue }
            let id = metadata.pointee.load(ordering: .sequentiallyConsistent)
            let count = (metadata + 1).pointee.load(ordering: .sequentiallyConsistent)
            var rows: [BeatRowMeter] = []
            rows.reserveCapacity(count)
            for r in 0..<count {
                rows.append(BeatRowMeter(peakL: read(r * 3), peakR: read(r * 3 + 1), reductionDB: read(r * 3 + 2)))
            }
            let i = Self.masterIndex
            let result = BeatMeterSnapshot(snapshotID: id, rows: rows,
                                           master: BeatRowMeter(peakL: read(i), peakR: read(i + 1), reductionDB: read(i + 2)),
                                           momentary: read(i + 3), shortTerm: read(i + 4),
                                           clipHold: clip.pointee.load(ordering: .relaxed))
            if version == sequence.pointee.load(ordering: .sequentiallyConsistent) { return result }
        }
        return nil
    }
}
