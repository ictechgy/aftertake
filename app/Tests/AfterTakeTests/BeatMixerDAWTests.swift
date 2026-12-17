import Darwin
import Foundation
import Synchronization
import XCTest
@testable import AfterTake

final class BeatMixerDAWTests: XCTestCase {
    private let rate = 48_000.0

    private func document() -> BeatDocument {
        var doc = BeatDocument.template(.empty, seed: 7)
        doc.tempo = 120
        doc.room = nil
        doc.tracks = [BeatTrack(id: "kick", name: "Kick", sound: "kick")]
        return doc
    }

    private func snapshot(_ document: BeatDocument, voices: [VoiceBuffer], events: [BeatEvent],
                          length: Int, sends: [Float] = []) -> BeatSnapshot {
        var doc = document
        doc.sanitizeMixer()
        return BeatSnapshot(id: 1, events: events, voices: voices, lengthFrames: length,
                            stepFrames: BeatScheduler.stepFrames(tempo: doc.tempo), sectionStarts: [0, length],
                            rowCount: doc.mixerRowIDs.count, rowIDs: doc.mixerRowIDs,
                            roomAmount: Float(doc.effectiveRoom), rowRoomSend: sends, mixDocument: doc)
    }

    private func event(_ frame: Int, voice: Int32, row: Int16, gain: Float = 1) -> BeatEvent {
        BeatEvent(frame: frame, voice: voice, gainL: gain, gainR: gain, row: row, step: 0)
    }

    private func live(_ snap: BeatSnapshot, block: Int, solo: Int? = nil) -> [Float] {
        let mixer = BeatMixer()
        mixer.install(snap)
        if let solo { mixer.setImmediateHeardRows([solo]) }
        mixer.play()
        let left = UnsafeMutablePointer<Float>.allocate(capacity: block)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { left.deallocate(); right.deallocate() }
        let total = snap.totalFrames + Limiter.lookahead
        var output: [Float] = []
        output.reserveCapacity(snap.totalFrames * 2)
        var frame = 0
        while frame < total {
            let count = min(block, total - frame)
            mixer.render(count, left, right)
            for i in 0..<count where frame + i >= Limiter.lookahead {
                output.append(left[i])
                output.append(right[i])
            }
            frame += count
        }
        return output
    }

    private func assertAudio(_ a: [Float], equals b: [Float], tolerance: Float,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, file: file, line: line)
        let error = zip(a, b).reduce(Float(0)) { max($0, abs($1.0 - $1.1)) }
        XCTAssertLessThanOrEqual(error, tolerance, file: file, line: line)
    }

    func testChannelEQShapesEachBand() {
        func response(_ eq: ChannelEQ, hz: Double) -> Double {
            let plan = BeatStripPlan(strip: ChannelStrip(eq: eq))
            var dsp = BeatStripDSP()
            dsp.setEQ(plan, frame: 0, step: 0, points: nil)
            var original: Double = 0, filtered: Double = 0
            for i in 0..<48_000 {
                let sample = Float(0.1 * sin(2 * .pi * hz * Double(i) / rate))
                var l = sample, r = -sample
                dsp.process(&l, &r, comp: plan.comp, externalKey: nil)
                if i >= 24_000 {
                    original += 2 * Double(sample * sample)
                    filtered += Double(l * l + r * r)
                }
            }
            return 10 * log10(filtered / original)
        }
        XCTAssertLessThan(response(ChannelEQ(hp_hz: 180), hz: 45), -23)
        XCTAssertEqual(response(ChannelEQ(hp_hz: 180), hz: 1000), 0, accuracy: 0.02)
        XCTAssertEqual(response(ChannelEQ(low_db: 8, low_hz: 240), hz: 30), 8, accuracy: 0.02)
        XCTAssertEqual(response(ChannelEQ(low_db: 8, low_hz: 240), hz: 3000), 0, accuracy: 0.02)
        XCTAssertEqual(response(ChannelEQ(mid_db: -9, mid_hz: 1200, mid_q: 3), hz: 1200), -9, accuracy: 0.02)
        XCTAssertEqual(response(ChannelEQ(mid_db: -9, mid_hz: 1200, mid_q: 3), hz: 100), 0, accuracy: 0.03)
        XCTAssertEqual(response(ChannelEQ(high_db: 6, high_hz: 3000), hz: 12_000), 6, accuracy: 0.02)
        XCTAssertEqual(response(ChannelEQ(high_db: 6, high_hz: 3000), hz: 150), 0, accuracy: 0.02)
        XCTAssertEqual(response(ChannelEQ(hp_hz: 500, low_db: -12, bypass: true), hz: 50), 0, accuracy: 0.001)
    }

    func testCompressorKneeAndGainReduction() {
        let config = BeatCompressorPlan(ChannelComp(threshold_db: -24, ratio: 4, attack_ms: 1, release_ms: 100))
        var comp = BeatCompressor()
        var l: Float = 0, r: Float = 0
        for _ in 0..<10_000 {
            l = 0.5
            r = 0.25
            comp.process(&l, &r, key: 0.5, plan: config)
        }
        let expected = (20 * log10f(0.5) + 24) * 0.75
        XCTAssertEqual(comp.reduction, expected, accuracy: 0.001)
        XCTAssertEqual(20 * log10f(l / 0.5), -expected, accuracy: 0.001)
        XCTAssertEqual(l, 2 * r, accuracy: 1e-6)
        for _ in 0..<4800 { comp.process(&l, &r, key: 0, plan: config) }
        XCTAssertEqual(comp.reduction, expected / expf(1), accuracy: 0.003)
        var knee = BeatCompressor()
        for _ in 0..<10_000 { knee.process(&l, &r, key: beatLinearGain(-24), plan: config) }
        XCTAssertEqual(knee.reduction, 0.5625, accuracy: 0.001)
    }

    func testExtremeRatioIsContinuousAtKneeBoundaries() {
        let plan = BeatCompressorPlan(ChannelComp(threshold_db: -20, ratio: 20, attack_ms: 0.5))
        for over: Float in [-3.01, -3, -2.99, 2.99, 3, 3.01] {
            let key = beatLinearGain(-20 + over)
            var comp = BeatCompressor()
            for _ in 0..<2048 {
                var l = key, r = key
                comp.process(&l, &r, key: key, plan: plan)
                XCTAssertTrue(l.isFinite && r.isFinite)
            }
            let expected = over >= 3 ? over * 0.95 : powf(max(0, over + 3), 2) * 0.95 / 12
            XCTAssertEqual(comp.reduction, expected, accuracy: 1e-5)
        }
    }

    func testAddingARowPreservesChannelAndMasterCompression() throws {
        var doc = document()
        doc.mixer = ["kick": ChannelStrip(comp: ChannelComp(threshold_db: -32, ratio: 20, attack_ms: 0.5))]
        doc.master = MasterBus(comp: ChannelComp(threshold_db: -48, ratio: 8, attack_ms: 0.5, release_ms: 20))
        let voice = VoiceBuffer(mono: Array(repeating: 0.4, count: 30_000))
        let original = snapshot(doc, voices: [voice], events: [event(0, voice: 0, row: 0)], length: 32_000)
        doc.tracks.insert(BeatTrack(id: "hat", name: "Hat", sound: "hat"), at: 0)
        let edited = snapshot(doc, voices: [voice], events: [event(0, voice: 0, row: 1)], length: 32_000)
        let block = 4096
        let l = UnsafeMutablePointer<Float>.allocate(capacity: block)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { l.deallocate(); r.deallocate() }
        for crossfade in [false, true] {
            let mixer = BeatMixer()
            mixer.install(original)
            mixer.play()
            for _ in 0..<5 { mixer.render(block, l, r) }
            let meter = try XCTUnwrap(mixer.meterSnapshot())
            XCTAssertGreaterThan(meter.rows[0].reductionDB, 15)
            XCTAssertGreaterThan(meter.master.reductionDB, 5)
            let steady = l[block - 1]
            mixer.install(edited, crossfade: crossfade)
            mixer.render(block, l, r)
            let peak = UnsafeBufferPointer(start: l, count: block).map(abs).max() ?? 0
            XCTAssertLessThanOrEqual(20 * log10f(peak / steady), 1, "crossfade=\(crossfade)")
            XCTAssertEqual(l[block - 1], steady, accuracy: 1e-6)
        }
    }

    func testCompressorMakeupAndBypassSlewDuringPlayback() {
        var doc = document()
        doc.mixer = ["kick": ChannelStrip(comp: ChannelComp(threshold_db: -32, ratio: 4, attack_ms: 1, makeup_db: 9))]
        let voice = VoiceBuffer(mono: Array(repeating: 0.2, count: 19_000))
        let hits = [event(0, voice: 0, row: 0)]
        let mixer = BeatMixer()
        let block = 4096
        let l = UnsafeMutablePointer<Float>.allocate(capacity: block)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { l.deallocate(); r.deallocate() }
        func install() { mixer.install(snapshot(doc, voices: [voice], events: hits, length: 20_000)) }
        func largestStepDB() -> Float {
            (1..<block).map { abs(20 * log10f(l[$0] / l[$0 - 1])) }.max() ?? 0
        }
        install()
        mixer.play()
        mixer.render(block, l, r)
        let initial = l[block - 1]

        doc.mixer?["kick"]?.comp?.makeup_db = 3
        install()
        mixer.render(block, l, r)
        let lowered = l[block - 1]
        XCTAssertEqual(20 * log10f(lowered / initial), -6, accuracy: 0.002)
        XCTAssertLessThan(largestStepDB(), 0.1)

        doc.mixer?["kick"]?.comp?.bypass = true
        install()
        mixer.render(block, l, r)
        XCTAssertLessThan(largestStepDB(), 0.2)
        XCTAssertEqual(l[block - 1], 0.2 * BeatScheduler.masterGain, accuracy: 1e-6)

        doc.mixer?["kick"]?.comp?.bypass = false
        install()
        mixer.render(block, l, r)
        XCTAssertLessThan(largestStepDB(), 0.35)
        XCTAssertEqual(l[block - 1], lowered, accuracy: 1e-6)
    }

    func testKickDucksBassStemWithAnIndependentPreFXKey() {
        var doc = document()
        doc.mixer = [
            "kick": ChannelStrip(eq: ChannelEQ(hp_hz: 500), mute: true),
            "bass": ChannelStrip(comp: ChannelComp(threshold_db: -24, ratio: 10, attack_ms: 0.5,
                                                   release_ms: 20, sidechain_source: "kick")),
        ]
        let voices = [VoiceBuffer(mono: Array(repeating: 0.8, count: 2400)),
                      VoiceBuffer(mono: Array(repeating: 0.15, count: 9600))]
        let events = [event(0, voice: 0, row: 0), event(0, voice: 1, row: 2)]
        let snap = snapshot(doc, voices: voices, events: events, length: 10_000)
        let stem = BeatMixer.renderStem(snap, row: 2)
        let dry: Float = 0.15 * BeatScheduler.masterGain
        XCTAssertLessThan(stem[2 * 2000], dry * 0.12)
        XCTAssertGreaterThan(stem[2 * 8500], dry * 0.98)
        assertAudio(stem, equals: live(snap, block: 137, solo: 2), tolerance: 1e-6)

        doc.mixer?["bass"]?.comp?.sidechain_source = "bass"
        let selfKey = snapshot(doc, voices: voices, events: events, length: 10_000)
        XCTAssertEqual(selfKey.renderPlan.rows[2].comp.sidechainRow, -1)
        let selfStem = BeatMixer.renderStem(selfKey, row: 2)
        XCTAssertGreaterThan(selfStem[2 * 2000], stem[2 * 2000] * 3)
    }

    func testCircularSidechainsUseBothRawKeys() {
        var doc = document()
        doc.mixer = [
            "kick": ChannelStrip(comp: ChannelComp(threshold_db: -30, ratio: 4, attack_ms: 0.5, sidechain_source: "bass")),
            "bass": ChannelStrip(comp: ChannelComp(threshold_db: -30, ratio: 4, attack_ms: 0.5, sidechain_source: "kick")),
        ]
        let kick: Float = 0.4, bass: Float = 0.15
        let voices = [kick, bass].map { VoiceBuffer(mono: Array(repeating: $0, count: 4800)) }
        let events = [event(0, voice: 0, row: 0), event(0, voice: 1, row: 2)]
        let snap = snapshot(doc, voices: voices, events: events, length: 5000)
        for (row, sample, key) in [(0, kick, bass), (2, bass, kick)] {
            let stem = BeatMixer.renderStem(snap, row: row)
            let reduction = (20 * log10f(key) + 30) * 0.75
            XCTAssertEqual(stem[8000], sample * beatLinearGain(-reduction) * BeatScheduler.masterGain, accuracy: 1e-6)
        }
    }

    func testTempoSyncedPingPongAndFeedbackBounds() {
        let step = BeatScheduler.stepFrames(tempo: 120)
        let divisions = ["1/4": 24_000, "1/8": 12_000, "1/8d": 18_000, "1/16": 6000, "1/4t": 16_000]
        for (division, frames) in divisions {
            XCTAssertEqual(BeatDelayPlan(DelayFX(enabled: true, division: division), stepFrames: step).frames, frames)
        }
        let fx = DelayFX(enabled: true, division: "1/16", feedback: 50, mix: 1, hp_hz: 40, lp_hz: 16000, ping_pong: true)
        let p = BeatDelayPlan(fx.sanitized(), stepFrames: step)
        XCTAssertEqual(p.feedback, 0.85)
        var ring = BeatDelayLine()
        var first: (Float, Float) = (0, 0), second = first, third = first
        for frame in 0...3 * p.frames {
            let input: Float = frame == 0 ? 1 : 0
            let echo = ring.process(input, input, p)
            if frame < p.frames { XCTAssertEqual(echo.0 + echo.1, 0) }
            if frame == p.frames { first = echo }
            if frame == 2 * p.frames { second = echo }
            if frame == 3 * p.frames { third = echo }
        }
        XCTAssertEqual(first.0, 1)
        XCTAssertEqual(first.1, 0)
        XCTAssertEqual(second.0, 0)
        XCTAssertGreaterThan(second.1, 0.5)
        XCTAssertLessThanOrEqual(second.1, p.feedback)
        XCTAssertGreaterThan(third.0, 0.25)
        XCTAssertEqual(third.1, 0, accuracy: 1e-6)
        ring.reset()
        for _ in 0...2 * p.frames {
            let echo = ring.process(0, 0, p)
            XCTAssertEqual(echo.0 + echo.1, 0)
        }
        var stereo = p
        stereo.pingPong = false
        ring.reset()
        _ = ring.process(1, 0.25, stereo)
        for _ in 1..<stereo.frames { _ = ring.process(0, 0, stereo) }
        let echo = ring.process(0, 0, stereo)
        XCTAssertEqual(echo.0, 1)
        XCTAssertEqual(echo.1, 0.25)
    }

    func testDelayReturnSlewAndTailCap() {
        var plan = BeatDelayPlan(DelayFX(enabled: true, division: "1/16", feedback: 0, mix: 1), stepFrames: 1)
        var ring = BeatDelayLine()
        _ = ring.process(1, 1, plan)
        XCTAssertEqual(ring.process(1, 1, plan).0, 1)
        plan.mix = 0
        XCTAssertGreaterThan(ring.process(1, 1, plan).0, 0.98)
        for _ in 0..<1500 { _ = ring.process(1, 1, plan) }
        XCTAssertEqual(ring.process(1, 1, plan).0, 0)

        var doc = document()
        doc.tempo = 50
        doc.delay = DelayFX(enabled: true, division: "1/4", feedback: 0.85, mix: 1, hp_hz: 40, lp_hz: 16_000)
        doc.mixer = ["kick": ChannelStrip(delay_send: 1)]
        let length = 230_400
        let hit = [event(length - 1, voice: 0, row: 0)]
        let voice = [VoiceBuffer(mono: [1])]
        XCTAssertEqual(snapshot(doc, voices: voice, events: hit, length: length).totalFrames, length + 288_000)
        doc.delay?.mix = 0.0001
        XCTAssertEqual(snapshot(doc, voices: voice, events: hit, length: length).totalFrames, length)
        let weak = BeatDelayPlan(DelayFX(enabled: true, feedback: 0.85, mix: 0.04, hp_hz: 1000, lp_hz: 1000), stepFrames: 6000)
        let bright = BeatDelayPlan(DelayFX(enabled: true, feedback: 0.85, mix: 0.04, hp_hz: 40, lp_hz: 16_000), stepFrames: 6000)
        XCTAssertLessThan(weak.tailFrames, bright.tailFrames)
    }

    func testAutomationInterpolationAndLiveOfflineParity() {
        for (curve, halfway): (AutomationCurve, Float) in [(.linear, 5), (.step, 1), (.exp, 3)] {
            let points = [BeatAutomationSample(step: 2, value: 1, curve: curve),
                          BeatAutomationSample(step: 6, value: 9, curve: .linear)]
            points.withUnsafeBufferPointer { buffer in
                let span = BeatAutomationSpan(start: 0, count: buffer.count)
                XCTAssertEqual(span.value(at: 0, in: buffer.baseAddress, fallback: 0), 1)
                XCTAssertEqual(span.value(at: 4, in: buffer.baseAddress, fallback: 0), halfway, accuracy: 1e-6)
                XCTAssertEqual(span.value(at: 6, in: buffer.baseAddress, fallback: 0), 9)
                XCTAssertEqual(span.value(at: 10, in: buffer.baseAddress, fallback: 0), 9)
            }
        }
        var doc = document()
        doc.room = 0.2
        doc.delay = DelayFX(enabled: true, division: "1/16", feedback: 0.05, mix: 0.35, ping_pong: true)
        doc.mixer = ["kick": ChannelStrip(eq: ChannelEQ(hp_hz: 30), delay_send: 0.5)]
        doc.master = MasterBus(gain_db: -1, comp: ChannelComp(threshold_db: -24, ratio: 2),
                               limiter_ceiling_db: -2, limiter_drive_db: 1)
        doc.automation = [
            AutomationLane(id: "row-gain", target: "kick", param: "gain_db", points: [
                AutomationPoint(id: "g1", step: 0, value: -20),
                AutomationPoint(id: "g2", step: 2, value: 0),
            ]),
            AutomationLane(id: "row-eq", target: "kick", param: "eq_mid_db", points: [
                AutomationPoint(id: "e1", step: 0, value: 3, curve: "exp"),
                AutomationPoint(id: "e2", step: 2, value: 12),
            ]),
            AutomationLane(id: "master-room", target: "master", param: "room_send", points: [
                AutomationPoint(id: "r1", step: 0, value: 0.1, curve: "step"),
                AutomationPoint(id: "r2", step: 1, value: 0.4),
            ]),
        ]
        let signal = (0..<18_000).map { Float(0.16 * sin(2 * .pi * 1000 * Double($0) / rate)) }
        let snap = snapshot(doc, voices: [VoiceBuffer(mono: signal)], events: [event(0, voice: 0, row: 0)],
                            length: 22_000, sends: [0.5, 0, 0])
        let offline = BeatMixer.renderAll(snap)
        assertAudio(offline, equals: live(snap, block: 317), tolerance: 2e-6)
        assertAudio(offline, equals: BeatMixer.renderStem(snap, row: 0), tolerance: 0)
        let early = offline[1000..<2000].map(abs).max() ?? 0
        let later = offline[24_000..<25_000].map(abs).max() ?? 0
        XCTAssertGreaterThan(later, early * 7)
    }

    func testAutomationFollowsSeekAndLoopWrapInsideOneRender() {
        var doc = document()
        doc.automation = [AutomationLane(id: "gain", target: "kick", param: "gain_db", points: [
            AutomationPoint(id: "quiet", step: 0, value: -12, curve: "step"),
            AutomationPoint(id: "loud", step: 1, value: 0),
        ])]
        let snap = snapshot(doc, voices: [VoiceBuffer(mono: Array(repeating: 0.2, count: 7200))],
                            events: [event(0, voice: 0, row: 0)], length: 9000)
        let mixer = BeatMixer()
        mixer.install(snap)
        mixer.setLoop(0..<7200)
        mixer.seek(6400)
        mixer.play()
        let count = 2673
        let l = UnsafeMutablePointer<Float>.allocate(capacity: count)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: count)
        defer { l.deallocate(); r.deallocate() }
        mixer.render(count, l, r)
        let loud: Float = 0.2 * BeatScheduler.masterGain
        let quiet = loud * beatLinearGain(-12)
        XCTAssertEqual(l[Limiter.lookahead + 740], loud, accuracy: 1e-6)
        XCTAssertEqual(l[Limiter.lookahead + 799], loud, accuracy: 1e-6)
        XCTAssertLessThan(l[Limiter.lookahead + 800], loud)
        XCTAssertEqual(l[Limiter.lookahead + 2100], quiet, accuracy: 2e-6)
        XCTAssertTrue(mixer.playbackState().wrapped)
    }

    func testBatchedStemsSumWithMasterCompressionDriveAndLimiter() {
        var doc = document()
        doc.room = 0.3
        doc.tracks[0].pan = -0.4
        doc.bass.pan = 0.3
        doc.mixer = ["kick": ChannelStrip(delay_send: 0.6), "bass": ChannelStrip(delay_send: 0.2)]
        doc.delay = DelayFX(enabled: true, division: "1/16", feedback: 0.1, mix: 0.4, ping_pong: true)
        doc.master = MasterBus(gain_db: 3, eq: ChannelEQ(hp_hz: 35, mid_db: 2),
                               comp: ChannelComp(threshold_db: -18, ratio: 2, attack_ms: 2, makeup_db: 3),
                               limiter_ceiling_db: -2, limiter_drive_db: 12)
        let kick = (0..<10_100).map { Float(0.54 * sin(2 * .pi * 430 * Double($0) / rate)) }
        let bass = (0..<8100).map { Float(0.41 * cos(2 * .pi * 97 * Double($0) / rate)) }
        let snap = snapshot(doc, voices: [VoiceBuffer(mono: kick), VoiceBuffer(mono: bass)],
                            events: [event(0, voice: 0, row: 0), event(213, voice: 1, row: 2)],
                            length: 14_700, sends: [0.3, 0, 0.4])
        let mix = BeatMixer.renderAll(snap)
        XCTAssertEqual(mix.map(abs).max() ?? 0, beatLinearGain(-2), accuracy: 0.0001)
        let stems = BeatMixer.renderStems(snap, rows: [2, 0])
        XCTAssertEqual(stems.map(\.count), [mix.count, mix.count])
        XCTAssertLessThan(stems[0].prefix(213 * 2).map(abs).max() ?? .infinity, 1e-7)
        assertAudio(zip(stems[0], stems[1]).map(+), equals: mix, tolerance: 3e-6)
    }

    func testLimiterControlsSlewAndDriveAloneDoesNotLatchClip() throws {
        var doc = document()
        doc.master = MasterBus(limiter_ceiling_db: -1, limiter_drive_db: 0)
        let voice = VoiceBuffer(mono: Array(repeating: 0.8, count: 20_000))
        let hits = [event(0, voice: 0, row: 0)]
        let mixer = BeatMixer()
        let block = 4096
        let l = UnsafeMutablePointer<Float>.allocate(capacity: block)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { l.deallocate(); r.deallocate() }
        func install() { mixer.install(snapshot(doc, voices: [voice], events: hits, length: 21_000)) }
        install()
        mixer.play()
        mixer.render(block, l, r)
        let dry = l[block - 1]

        doc.master?.limiter_drive_db = 3
        install()
        mixer.render(block, l, r)
        XCTAssertLessThan(l[Limiter.lookahead] - dry, 0.004)
        XCTAssertEqual(l[block - 1], dry * beatLinearGain(3), accuracy: 1e-5)

        doc.master?.limiter_drive_db = 12
        install()
        mixer.render(block, l, r)
        XCTAssertFalse(try XCTUnwrap(mixer.meterSnapshot()).clipHold)
        let limited = l[block - 1]
        XCTAssertEqual(limited, beatLinearGain(-1), accuracy: 1e-5)

        doc.master?.limiter_ceiling_db = -3
        install()
        mixer.render(block, l, r)
        XCTAssertLessThan(limited - l[0], 0.004)
        XCTAssertEqual(l[block - 1], beatLinearGain(-3), accuracy: 1e-5)
        XCTAssertFalse(try XCTUnwrap(mixer.meterSnapshot()).clipHold)
    }

    func testCalibratedStereoKWeightedLoudness() {
        var meter = BeatLoudness()
        let amplitude = Double(beatLinearGain(-14))
        for i in 0..<144_000 {
            let sample = Float(amplitude * sin(2 * .pi * 1000 * Double(i) / rate))
            meter.accumulate(sample, sample)
            if i == 19_199 {
                XCTAssertEqual(meter.momentary, -14, accuracy: 0.08)
                XCTAssertEqual(meter.shortTerm, -14 + 10 * log10(Float(0.4 / 3)), accuracy: 0.08)
            }
        }
        XCTAssertEqual(meter.shortTerm, -14, accuracy: 0.08)
        for _ in 0..<48_000 { meter.accumulate(0, 0) }
        XCTAssertLessThan(meter.momentary, -100)
        XCTAssertEqual(meter.shortTerm, -14 + 10 * log10(Float(2.0 / 3)), accuracy: 0.08)
    }

    func testLegacyHashAndBitExactDryMix() throws {
        let json = """
        {"schema_version":1,"tempo":120,"swing":0.5,"key":{"root":0,"mode":"major"},
        "tracks":[{"id":"kick","name":"Kick","sound":"kick","gain_db":0,"pan":0}],
        "sections":[{"id":"a","name":"One","bars":1,"pattern":{"bars":1,"hits":{}},"chords":[null],"mute":[]}],
        "keys":{"sound":"ep","rhythm":"comp","gain_db":0},"bass":{"sound":"808","rhythm":"kick","gain_db":0},
        "humanize":false,"seed":7,"updated":"old"}
        """
        var doc = try JSONDecoder().decode(BeatDocument.self, from: Data(json.utf8))
        XCTAssertEqual(BeatModel.hash(doc), "159074523662")
        doc.mixer = ["kick": ChannelStrip()]
        doc.delay = DelayFX()
        doc.master = MasterBus()
        doc.automation = []
        XCTAssertEqual(BeatModel.hash(doc), "159074523662")
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(doc)) as? [String: Any])
        for field in ["mixer", "delay", "master", "automation"] { XCTAssertNil(encoded[field]) }
        doc.master = MasterBus(gain_db: -1)
        XCTAssertNotEqual(BeatModel.hash(doc), "159074523662")

        let hit: [Float] = [0.12, -0.15, 0.1, -0.07, 0]
        let snap = snapshot(document(), voices: [VoiceBuffer(mono: hit)],
                            events: [event(1, voice: 0, row: 0, gain: 0.7), event(2, voice: 0, row: 2, gain: 0.5)],
                            length: 256)
        let offline = BeatMixer.renderAll(snap)
        for f in 0..<256 {
            let kick: Float = (1..<6).contains(f) ? hit[f - 1] * 0.7 : 0
            let bass: Float = (2..<7).contains(f) ? hit[f - 2] * 0.5 : 0
            let expected = (kick + bass) * BeatScheduler.masterGain
            XCTAssertEqual(offline[f * 2], expected)
            XCTAssertEqual(offline[f * 2 + 1], expected)
        }
        assertAudio(offline, equals: live(snap, block: 29), tolerance: 0)
        assertAudio(BeatMixer.renderStem(snap, row: 2), equals: live(snap, block: 29, solo: 2), tolerance: 0)
    }

    func testFaderEditChangesAStillRingingLegacyVoice() {
        var doc = document()
        var hit = event(0, voice: 0, row: 0)
        hit.dryGain = 1
        let voice = VoiceBuffer(mono: Array(repeating: 0.25, count: 4096))
        let original = snapshot(doc, voices: [voice], events: [hit], length: 8192)
        let mixer = BeatMixer()
        mixer.install(original)
        mixer.play()
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
        defer { l.deallocate(); r.deallocate() }
        mixer.render(1024, l, r)
        XCTAssertEqual(l[1023], 0.25 * BeatScheduler.masterGain)
        doc.tracks[0].gain_db = -12
        doc.tracks[0].pan = 1
        mixer.install(snapshot(doc, voices: [voice], events: [hit], length: 8192))
        mixer.render(1024, l, r)
        XCTAssertEqual(l[0], 0.25 * BeatScheduler.masterGain)
        XCTAssertEqual(l[1023], 0, accuracy: 1e-7)
        XCTAssertEqual(r[1023], 0.25 * BeatScheduler.masterGain * beatLinearGain(-12) * sqrtf(2), accuracy: 1e-7)
    }

    func testTransportClearsQueuedEchoes() {
        var doc = document()
        doc.delay = DelayFX(enabled: true, division: "1/16", feedback: 0.5, mix: 1)
        doc.mixer = ["kick": ChannelStrip(delay_send: 1)]
        let snap = snapshot(doc, voices: [VoiceBuffer(mono: [0.5])],
                            events: [event(0, voice: 0, row: 0)], length: 20_000)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 7000)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 7000)
        defer { l.deallocate(); r.deallocate() }
        for action in ["seek", "pause", "device"] {
            let mixer = BeatMixer()
            mixer.install(snap)
            mixer.play()
            mixer.render(100, l, r)
            switch action {
            case "seek": mixer.seek(1000)
            case "pause": mixer.pause()
            default:
                XCTAssertTrue(mixer.restartAfterDeviceChange())
                mixer.play()
            }
            mixer.render(7000, l, r)
            XCTAssertEqual(UnsafeBufferPointer(start: l + 720, count: 6280).map(abs).max(), 0, action)
            XCTAssertEqual(UnsafeBufferPointer(start: r + 720, count: 6280).map(abs).max(), 0, action)
        }
    }

    @MainActor
    func testExportStemsSkipsChannelMutedRows() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("mixer-stems-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        var doc = document()
        doc.tracks.append(BeatTrack(id: "snare", name: "Snare", sound: "snare"))
        doc.sections[0].bars = 1
        doc.sections[0].chords = [nil]
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.7)], "snare": [StepHit(step: 4, vel: 0.7)]]
        doc.mixer = ["snare": ChannelStrip(mute: true)]
        try JSONEncoder().encode(doc).write(to: root.appendingPathComponent("beat.json"))
        let model = BeatModel(root: root, title: "Stem export test", soundBank: BeatSoundBank(directory: root))
        let snap = BeatScheduler(soundBank: model.soundBank, projectRoot: root).build(model.doc)
        XCTAssertTrue(snap.events.contains { $0.row == 1 })
        model.exportStems()
        model.close() // Finish the synthetic export without asking Finder to reveal it.
        model.buildQueue.sync {}
        let bases = root.appendingPathComponent("bases")
        let folder = try XCTUnwrap(fm.contentsOfDirectory(at: bases, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["01-Kick.wav"])
        XCTAssertGreaterThan(try Data(contentsOf: folder.appendingPathComponent("01-Kick.wav")).count, 44)
    }

    @MainActor
    func testFaderAndAutomationDragsUndoInOneStep() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mixer-undo-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var doc = document()
        doc.automation = [AutomationLane(id: "a", target: "kick", param: "pan",
                                         points: [AutomationPoint(id: "p", step: 0, value: 0)])]
        try JSONEncoder().encode(doc).write(to: root.appendingPathComponent("beat.json"))
        let model = BeatModel(root: root, title: "Mixer gesture test")
        defer { model.close() }
        let undo = UndoManager()
        model.undoManager = undo
        let fader = model.beginGesture()
        for db in [-2.0, -4, -6] {
            model.setMixerGain("kick", value: db, gesture: fader)
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
        }
        model.endGesture()
        XCTAssertEqual(model.mixerGain("kick"), -6)
        undo.undo()
        XCTAssertEqual(model.mixerGain("kick"), 0)
        XCTAssertFalse(undo.canUndo)

        let point = model.beginGesture()
        for step in [1.0, 2, 3] {
            model.editAutomationLane("a", gesture: point) { $0.points[0].step = step }
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
        }
        model.endGesture()
        XCTAssertEqual(model.doc.automation?.first?.points.first?.step, 3)
        undo.undo()
        XCTAssertEqual(model.doc.automation?.first?.points.first?.step, 0)
        XCTAssertFalse(undo.canUndo)
    }

    @MainActor
    func testAutomationRoutesKeepTheLastLaneAndPreventAnotherDuplicate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mixer-lanes-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var doc = document()
        doc.automation = [
            AutomationLane(id: "old", target: "kick", param: "pan", points: [AutomationPoint(id: "p1", step: 0, value: -1)]),
            AutomationLane(id: "send", target: "kick", param: "room_send", points: []),
            AutomationLane(id: "new", target: "kick", param: "pan", points: [AutomationPoint(id: "p2", step: 0, value: 0.5)]),
        ]
        try JSONEncoder().encode(doc).write(to: root.appendingPathComponent("beat.json"))
        let model = BeatModel(root: root, title: "Automation test", soundBank: BeatSoundBank(directory: root))
        defer { model.close() }
        let before = model.doc
        XCTAssertEqual(before.automation?.map(\.id), ["send", "new"])
        XCTAssertTrue(model.hasMixerAutomation("kick", .pan))
        XCTAssertFalse(model.hasMixerAutomation("kick", .room_send))
        XCTAssertEqual(model.addAutomationLane(target: "kick", parameter: .pan), "new")
        XCTAssertEqual(model.doc, before)
        model.editAutomationLane("new") { $0.muted = true }
        XCTAssertFalse(model.hasMixerAutomation("kick", .pan))
    }

    func testSanitizeKeepsRowIDsUniqueAndRepairsHitsAndClipTargets() throws {
        var doc = document()
        doc.tracks.append(BeatTrack(id: "keys", name: "Other drum", sound: "snare"))
        doc.tracks.append(doc.tracks[0])
        doc.sections[0].pattern.hits["keys"] = [StepHit(step: 0, vel: 0.5)]
        doc.sections[0].fills = [DrumFill(id: "fill", name: "Fill", start_bar: 0, bars: 1,
                                        hits: ["keys": [StepHit(step: 3, vel: 0.5)]], replace: false)]
        doc.instruments = ["kick", "kick", "inst-kick", "bass", "master"].map {
            InstrumentTrack(id: $0, name: $0, sound: "lead", gain_db: 0, pan: 0, room_send: 0)
        }
        doc.clips = [MidiClip(id: "clip", track_id: "kick", start_bar: 0, bars: 1, notes: [])]
        let cleaned = doc.sanitized()
        XCTAssertEqual(Set(cleaned.mixerRowIDs).count, cleaned.mixerRowIDs.count)
        XCTAssertEqual(cleaned.mixerRowIDs, doc.sanitized().mixerRowIDs)
        XCTAssertFalse(cleaned.mixerRowIDs.contains("master"))
        XCTAssertEqual(cleaned.tracks.map(\.id), ["kick", "drum-keys"])
        XCTAssertEqual(cleaned.sections[0].pattern.hits["drum-keys"]?.first?.step, 0)
        XCTAssertEqual(cleaned.sections[0].fills?.first?.hits["drum-keys"]?.first?.step, 3)
        let instrument = try XCTUnwrap(cleaned.effectiveInstruments.first)
        XCTAssertNotEqual(instrument.id, "kick")
        XCTAssertEqual(cleaned.effectiveClips.first?.track_id, instrument.id)
        XCTAssertEqual(cleaned.sanitized(), cleaned)
    }

    func testPartialEQAndCompressorJSONUseDefaults() throws {
        let decoder = JSONDecoder()
        let eq = try decoder.decode(ChannelEQ.self, from: Data(#"{"hp_hz": 80}"#.utf8))
        XCTAssertEqual(eq, ChannelEQ(hp_hz: 80))
        let comp = try decoder.decode(ChannelComp.self, from: Data(#"{"threshold_db": -18}"#.utf8))
        XCTAssertEqual(comp, ChannelComp())
    }

    @MainActor
    func testNewDrumAvoidsAnInstrumentWithTheSameID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mixer-row-ids-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var doc = document()
        doc.instruments = [InstrumentTrack(id: "perc", name: "Lead", sound: "lead", gain_db: 0, pan: 0, room_send: 0)]
        try JSONEncoder().encode(doc).write(to: root.appendingPathComponent("beat.json"))
        let model = BeatModel(root: root, title: "Row IDs test", soundBank: BeatSoundBank(directory: root))
        model.player.headless = true
        defer { model.close() }
        let drum = try XCTUnwrap(model.addDrumTrack(sound: "perc"))
        XCTAssertNotEqual(drum, "perc")
        XCTAssertEqual(model.doc.track(drum)?.sound, "perc")
        XCTAssertEqual(model.doc.instrument("perc")?.name, "Lead")
        XCTAssertEqual(Set(model.doc.mixerRowIDs).count, model.doc.mixerRowIDs.count)
    }

    func testDecodesPythonProposalWithMixerAndAutomation() throws {
        let fixture = """
        {"schema_version":1,"proposals":[{"id":"p051a2c3d","label":"Mix revision","note":"",
        "created":"2026-12-09T00:00:00Z","base_updated":"2026-12-08T00:00:00Z","beat":{
        "schema_version":1,"tempo":120.0,"swing":0.5,"key":{"root":0,"mode":"major"},
        "tracks":[{"id":"kick","name":"Kick","sound":"kick","gain_db":0.0,"pan":0.0}],
        "sections":[{"id":"one","name":"One","bars":1,"pattern":{"bars":1,"hits":{}},"chords":[null],"mute":[]}],
        "keys":{"sound":"ep","rhythm":"hold","gain_db":0.0,"pan":-0.25,"room_send":0.35},
        "bass":{"sound":"808","rhythm":"kick","gain_db":0.0,"pan":0.25,"room_send":0.12},
        "humanize":false,"room":0.22,"seed":7,"updated":"2026-12-09T00:00:00Z",
        "mixer":{"kick":{"eq":{"hp_hz":80.0,"low_db":0.0,"mid_db":0.0,"high_db":0.0},"delay_send":0.3},
        "bass":{"comp":{"sidechain_source":"kick","threshold_db":-18.0,"ratio":3.0,"attack_ms":10.0,"release_ms":100.0}}},
        "delay":{"enabled":true,"division":"1/8d","ping_pong":true},"master":{"limiter_drive_db":3.0},
        "automation":[{"id":"bass-pan","target":"bass","param":"pan",
        "points":[{"id":"pt","step":0.0,"value":-0.3,"curve":"step"}]}]}}]}
        """
        let file = try JSONDecoder().decode(BeatProposalsFile.self, from: Data(fixture.utf8))
        let doc = try XCTUnwrap(file.proposals.first?.beat).sanitized()
        XCTAssertEqual(doc.keys.pan, -0.25)
        XCTAssertEqual(doc.bass.room_send, 0.12)
        XCTAssertEqual(doc.mixer?["kick"]?.eq, ChannelEQ(hp_hz: 80))
        XCTAssertEqual(doc.mixer?["bass"]?.comp?.sidechain_source, "kick")
        XCTAssertEqual(doc.delay?.division, "1/8d")
        XCTAssertEqual(doc.master?.limiter_drive_db, 3)
        XCTAssertEqual(doc.automation?.first?.points, [AutomationPoint(id: "pt", step: 0, value: -0.3, curve: "step")])
    }

    func testMixerRuntimeMeterAndSanitizedValues() throws {
        var doc = document()
        doc.mixer = ["kick": ChannelStrip(eq: ChannelEQ(hp_hz: .infinity, low_db: -90, mid_q: 18),
                                         comp: ChannelComp(threshold_db: -90, ratio: .nan, attack_ms: -1,
                                                           release_ms: 5000, sidechain_source: "missing"), delay_send: 2)]
        doc.delay = DelayFX(enabled: true, division: "bogus", feedback: 2, mix: -1)
        doc.master = MasterBus(gain_db: 300, limiter_ceiling_db: -9, limiter_drive_db: 300)
        doc.automation = [AutomationLane(id: "a", target: "master", param: "gain_db", points: [
            AutomationPoint(id: "p2", step: 12, value: 12, curve: "?"),
            AutomationPoint(id: "p1", step: -1, value: -90),
            AutomationPoint(id: "p3", step: .infinity, value: 1),
        ])]
        doc = doc.sanitized()
        XCTAssertEqual(doc.mixer?["kick"]?.eq?.hp_hz, 20)
        XCTAssertEqual(doc.mixer?["kick"]?.eq?.low_db, -12)
        XCTAssertEqual(doc.mixer?["kick"]?.eq?.mid_q, 8)
        XCTAssertEqual(doc.mixer?["kick"]?.comp?.threshold_db, -48)
        XCTAssertEqual(doc.mixer?["kick"]?.comp?.ratio, 3)
        XCTAssertEqual(doc.mixer?["kick"]?.comp?.attack_ms, 0.5)
        XCTAssertEqual(doc.mixer?["kick"]?.comp?.release_ms, 1000)
        XCTAssertNil(doc.mixer?["kick"]?.comp?.sidechain_source)
        XCTAssertEqual(doc.mixer?["kick"]?.delay_send, 1)
        XCTAssertNil(doc.delay?.division)
        XCTAssertEqual(doc.delay?.feedback, 0.85)
        XCTAssertEqual(doc.delay?.mix, 0)
        XCTAssertEqual(doc.master?.limiter_ceiling_db, -3)
        XCTAssertEqual(doc.automation?.first?.points.map(\.step), [0, 12])
        XCTAssertEqual(doc.automation?.first?.points.map(\.value), [-12, 6])

        doc.mixer = nil
        doc.automation = nil
        let snap = snapshot(doc, voices: [VoiceBuffer(mono: Array(repeating: 1, count: 2048))],
                            events: [event(0, voice: 0, row: 0)], length: 4096)
        let mixer = BeatMixer()
        mixer.install(snap)
        mixer.play()
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
        defer { l.deallocate(); r.deallocate() }
        mixer.render(2048, l, r)
        let reading = try XCTUnwrap(mixer.meterSnapshot())
        XCTAssertEqual(reading.rows[0].peakL, 1)
        XCTAssertTrue(reading.clipHold)
        XCTAssertEqual(reading.master.peakL, beatLinearGain(-3), accuracy: 0.001)
        mixer.clearClipHold()
        XCTAssertEqual(mixer.meterSnapshot()?.clipHold, false)
    }

    func testRenderPerformsNoHeapOperationsWithDSPAndMetering() throws {
        var doc = document()
        doc.room = 0.1
        doc.delay = DelayFX(enabled: true, division: "1/16", mix: 0.35, ping_pong: true)
        doc.mixer = [
            "kick": ChannelStrip(eq: ChannelEQ(hp_hz: 60), delay_send: 0.5),
            "bass": ChannelStrip(comp: ChannelComp(sidechain_source: "kick")),
        ]
        doc.master = MasterBus(limiter_drive_db: 6)
        doc.automation = [AutomationLane(id: "a", target: "kick", param: "eq_mid_db", points: [
            AutomationPoint(id: "p1", step: 0, value: -2),
            AutomationPoint(id: "p2", step: 2, value: 2),
        ])]
        let impulse = VoiceBuffer(mono: [0.8] + Array(repeating: 0.2, count: 8191))
        let events = [event(0, voice: 0, row: 0), event(19, voice: 0, row: 2)]
        let snap = snapshot(doc, voices: [impulse], events: events, length: 9000, sends: [0.3, 0, 0.1])
        let mixer = BeatMixer()
        mixer.install(snap)
        mixer.setLoop(0..<9000)
        mixer.play()
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 317)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 317)
        defer { l.deallocate(); r.deallocate() }

        let calibration = try mallocCalls {
            let sample = UnsafeMutablePointer<Int>.allocate(capacity: 197)
            sample.initialize(repeating: 3, count: 197)
            sample.deallocate()
        }
        XCTAssertGreaterThanOrEqual(calibration, 2)
        let calls = try mallocCalls {
            var callsRemaining = 60
            while callsRemaining > 0 {
                mixer.render(317, l, r)
                callsRemaining -= 1
            }
        }
        XCTAssertEqual(calls, 0, "The realtime path must neither allocate nor free memory")
    }

    func testRenderDoesNotBlockWhenRenderGateIsHeldAndCountsLockMiss() {
        let mixer = BeatMixer()
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = DispatchQueue(label: "test.render.gate.holder")
        holder.async {
            mixer.accessAU {
                held.signal()
                _ = release.wait(timeout: .now() + 2)
            }
        }
        XCTAssertEqual(held.wait(timeout: .now() + 2), .success)
        let n = 64
        let left = UnsafeMutablePointer<Float>.allocate(capacity: n)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { left.deallocate(); right.deallocate() }
        left.initialize(repeating: 0.75, count: n)
        right.initialize(repeating: -0.75, count: n)

        let before = mixer.renderLockMissCount
        mixer.render(n, left, right)
        release.signal()

        XCTAssertEqual(mixer.renderLockMissCount, before + 1)
        XCTAssertTrue((0..<n).allSatisfy { left[$0] == 0 && right[$0] == 0 })
    }
}

private typealias TestMallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
private let allocationProbeThread = Atomic<UInt32>(0)
private let allocationProbeCalls = Atomic<Int>(0)
/// Use Darwin's allocator event hook in this test process, counting only the synthetic render thread.
func mallocCalls(during body: () -> Void) throws -> Int {
    let defaultSymbols = UnsafeMutableRawPointer(bitPattern: -2)
    let slot = try XCTUnwrap(dlsym(defaultSymbols, "malloc_logger")?.assumingMemoryBound(to: TestMallocLogger?.self))
    try XCTSkipIf(slot.pointee != nil, "A heap profiler already owns malloc_logger")
    allocationProbeThread.store(pthread_mach_thread_np(pthread_self()), ordering: .relaxed)
    allocationProbeCalls.store(0, ordering: .relaxed)
    slot.pointee = { type, _, _, _, _, _ in
        if type & 6 != 0,
           allocationProbeThread.load(ordering: .relaxed) == pthread_mach_thread_np(pthread_self()) {
            allocationProbeCalls.wrappingAdd(1, ordering: .relaxed)
        }
    }
    defer { slot.pointee = nil }
    body()
    return allocationProbeCalls.load(ordering: .relaxed)
}
