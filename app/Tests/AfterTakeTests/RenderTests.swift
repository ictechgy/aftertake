import AVFoundation
import XCTest
@testable import AfterTake

/// Offline checks of the render loop: sample-locked sources, click-free switches, seamless loops.
final class RenderTests: XCTestCase {
    private func pcm(_ values: [Float]) -> PCM {
        // mono-to-stereo interleaved
        var inter = [Float]()
        for v in values { inter.append(v); inter.append(v) }
        let data = inter.withUnsafeBufferPointer { Data(buffer: $0) }
        return PCM(frames: values.count, channels: 2, sampleRate: 48000, data: data)
    }

    private func render(_ st: RenderState, _ n: Int) -> [Float] {
        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        defer { abl.unsafeMutablePointer.deallocate() }
        let l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { l.deallocate(); r.deallocate() }
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: l)
        abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: r)
        st.render(n, abl)
        return Array(UnsafeBufferPointer(start: l, count: n))
    }

    func testStemsMixAgainOnceTheFadeFromTheDifferenceIsOver() {
        let st = RenderState()
        let n = 4800
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: n))      // original
            s.sources[1] = pcm(Array(repeating: 0.2, count: n))      // a fix
            s.stems[0] = pcm(Array(repeating: 0.1, count: n))        // one stem
            s.recomputeLength()
            s.fadeFrames = 240
            s.playing = true
            s.active = Player.removed(1)                              // hearing what the fix took out
        }
        _ = render(st, 480)
        // a solo from there: back to the original, which then plays only that stem
        st.with { s in
            s.previous = s.active; s.active = 0; s.fadeLeft = s.fadeFrames
            s.baseTarget = 0; s.coefTarget[0] = 1
        }
        _ = render(st, 480)                                           // the crossfade itself stays plain
        let out = render(st, 960)
        XCTAssertEqual(out.last ?? 0, 0.1, accuracy: 1e-4)            // then only the stem, not the whole original
    }

    func testSwitchIsSampleLockedAndCrossfaded() {
        let st = RenderState()
        let ramp = (0..<48000).map { Float($0) / 48000 }          // original: rising ramp
        st.with { s in
            s.sources[0] = pcm(ramp)
            s.sources[1] = pcm(ramp.map { $0 + 0.5 })                // candidate: same ramp, +0.5
            s.recomputeLength()
            s.fadeFrames = 240
            s.playing = true
            s.position = 1000
        }
        let a = render(st, 100)
        XCTAssertEqual(a[0], ramp[1000], accuracy: 1e-6)
        st.with { s in s.previous = 0; s.active = 1; s.fadeLeft = s.fadeFrames }
        let b = render(st, 400)
        // position kept running: frame 1100 onwards, blending from original to candidate over 240 frames
        XCTAssertEqual(b[0], ramp[1100], accuracy: 0.01)
        XCTAssertEqual(b[399], ramp[1499] + 0.5, accuracy: 1e-6)
        let jumps = zip(b, b.dropFirst()).map { abs($1 - $0) }
        XCTAssertLessThan(jumps.max()!, 0.5 / 240 + 1e-3, "no step larger than the crossfade slope")
    }

    func testLoopWrapsAndSeamIsSmooth() {
        let st = RenderState()
        let sine = (0..<48000).map { Float(sin(Double($0) * 2 * .pi * 100 / 48000)) }
        st.with { s in
            s.sources[0] = pcm(sine)
            s.recomputeLength()
            s.fadeFrames = 240
            s.loop = 4800..<9600 + 37                              // not a whole number of periods
            s.position = 4800
            s.playing = true
        }
        let out = render(st, 4837 * 2 + 100)
        XCTAssertTrue(st.with { $0.playing })
        let jumps = zip(out, out.dropFirst()).map { abs($1 - $0) }
        let maxSlope = Float(2 * Double.pi * 100 / 48000)          // largest natural step of the sine
        XCTAssertLessThan(jumps.max()!, maxSlope * 3, "loop seam has no click")
        XCTAssertEqual(out[4837], sine[4800 + 240], accuracy: 1e-6)  // resumed after the crossfaded loop head
    }

    func testStopsAtEndAndShorterSourceIsSilentPastItsEnd() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm([Float](repeating: 0.25, count: 100))
            s.sources[2] = pcm([Float](repeating: 0.5, count: 150))   // a longer ending
            s.recomputeLength()
            s.active = 0; s.previous = 0
            s.playing = true
        }
        let out = render(st, 160)
        XCTAssertEqual(out[99], 0.25)
        XCTAssertEqual(out[120], 0)            // original ended, still playing to the longest source
        XCTAssertEqual(out[155], 0)            // past every source: stopped
        XCTAssertFalse(st.with { $0.playing })
    }

    func testHeardWrapsShortLoopsAndLoopAtZeroDoesNotFadeToSilence() {
        var s = RenderState.S()
        s.loop = 1000..<1100                     // 100-frame loop, far shorter than the latency
        s.position = 1010
        XCTAssertEqual(s.heard(latency: 250), 1060) // 1010 - 250 = 760 -> wraps to 1060
        s.loop = nil
        s.position = 100
        XCTAssertEqual(s.heard(latency: 250), 0)

        let st = RenderState()
        st.with { x in
            x.sources[0] = self.pcm([Float](repeating: 0.5, count: 48000))
            x.recomputeLength()
            x.fadeFrames = 240
            x.loop = 0..<4800                      // loop from the very start: no audio before it to blend
            x.position = 4800 - 300
            x.playing = true
        }
        let out = render(st, 600)
        XCTAssertEqual(out.min()!, 0.5, accuracy: 1e-6, "no dip toward silence at the seam")
    }

    func testTheFinishedSongSlotIsNotADifferenceTap() {
        XCTAssertEqual(Player.masterSlot, 11)
        XCTAssertLessThan(Player.masterSlot, Player.slotCount)
        XCTAssertEqual(Player.removed(0), Player.slotCount, "difference taps start after every slot")
        XCTAssertNotEqual(Player.removed(1), Player.masterSlot)
    }

    func testRemovedTapPlaysOriginalMinusCandidateUngained() {
        let st = RenderState()
        let ramp = (0..<4800).map { Float($0) / 4800 }
        st.with { s in
            s.sources[0] = pcm(ramp)
            s.sources[2] = pcm(ramp.map { $0 * 0.75 })          // the fix kept 3/4 of the signal
            s.gains[2] = 4                                       // loudness match must not touch what was removed
            s.recomputeLength()
            s.playing = true
            s.position = 1000
            XCTAssertFalse(s.has(Player.removed(0)), "the original has nothing removed")
            XCTAssertFalse(s.has(Player.removed(3)), "an empty slot has nothing removed")
            XCTAssertTrue(s.has(Player.removed(2)))
            s.active = Player.removed(2); s.previous = s.active
        }
        let out = render(st, 10)
        XCTAssertEqual(out[0], ramp[1000] * 0.25, accuracy: 1e-6)
        XCTAssertEqual(out[9], ramp[1009] * 0.25, accuracy: 1e-6)
    }

    func testACodecVersionsDifferenceIsTakenFromTheFinishedSong() {
        XCTAssertEqual(Player.codecSlots, 12...14)
        XCTAssertEqual(Player.reference(of: 13), Player.masterSlot)
        XCTAssertEqual(Player.reference(of: 2), 0)
        let st = RenderState()
        let n = 4800
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.9, count: n))           // original
            s.sources[Player.masterSlot] = pcm(Array(repeating: 0.5, count: n))
            s.sources[13] = pcm(Array(repeating: 0.3, count: n))          // a codec version of the 완성본
            s.gains[13] = 2; s.gains[Player.masterSlot] = 2               // natural level, as for any difference
            s.recomputeLength()
            s.playing = true
            XCTAssertTrue(s.has(Player.removed(13)))
            s.active = Player.removed(13); s.previous = s.active
        }
        XCTAssertEqual(render(st, 4)[0], 0.2, accuracy: 1e-6, "완성본 − codec, not original − codec")
        st.with { s in
            s.sources[Player.masterSlot] = nil
            XCTAssertFalse(s.has(Player.removed(13)), "no 완성본, nothing to take it from")
        }
        // the 완성본 gone while its difference plays (being replaced): silence, not the codec version upside down
        XCTAssertEqual(render(st, 4)[0], 0, accuracy: 1e-6)
    }

    func testReplacingAudioUnderAnOutgoingFadeEndsTheFade() {
        let st = RenderState()
        let n = 4800
        st.with { s in
            s.sources[Player.masterSlot] = pcm(Array(repeating: 0.5, count: n))
            s.sources[13] = pcm(Array(repeating: 0.49, count: n))         // the difference: +0.01
            s.recomputeLength()
            s.fadeFrames = 240
            s.previous = Player.removed(13); s.active = Player.masterSlot; s.fadeLeft = s.fadeFrames   // paused mid-switch
            XCTAssertTrue(Player.uses(s.previous, 13) && Player.uses(s.previous, Player.masterSlot))
            var new: PCM? = pcm(Array(repeating: -0.1, count: n))            // a new preview's audio comes in
            s.replaceSource(13, &new)
            XCTAssertEqual(s.fadeLeft, 0, "the old pair's difference is not read against the new audio")
            s.playing = true
        }
        XCTAssertEqual(render(st, 4)[0], 0.5, accuracy: 1e-6)                  // straight to the 완성본, no +0.6
    }

    func testARawFloatFileIsMappedWithItsOversIntact() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("codec-\(UUID().uuidString).f32")
        defer { try? FileManager.default.removeItem(at: url) }
        let samples: [Float] = [0.25, -0.25, 1.5, -1.25, 0, 0]
        try samples.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: url)
        let p = try PCM.map(url, channels: 2, sampleRate: 48000)
        XCTAssertEqual(p.frames, 3)
        XCTAssertEqual(p.sample(1, 0), 1.5)                                  // past full scale, as decoded
        XCTAssertEqual(p.sample(1, 1), -1.25)
        try Data(count: 12).write(to: url)                                   // a frame and half of the next: cut short
        XCTAssertThrowsError(try PCM.map(url, channels: 2, sampleRate: 48000))
        try Data().write(to: url)
        XCTAssertThrowsError(try PCM.map(url, channels: 2, sampleRate: 48000))
    }

    func testClearingTheCandidateUnderARemovedTapFadesInInsteadOfJumping() {
        let st = RenderState()
        let one = [Float](repeating: 0.8, count: 4800)
        st.with { s in
            s.sources[0] = pcm(one)
            s.sources[3] = pcm(one.map { $0 * 0.9 })            // removed sound: 0.08
            s.recomputeLength()
            s.fadeFrames = 240
            s.playing = true
            s.position = 100
            s.active = Player.removed(3); s.previous = s.active
        }
        XCTAssertEqual(render(st, 4)[0], 0.08, accuracy: 1e-5)
        st.with { s in                                            // AppModel.clearSlot: back to original, slot gone
            s.previous = s.active; s.active = 0; s.fadeLeft = s.fadeFrames
            var none: PCM? = nil
            s.replaceSource(3, &none)                             // as Player.setSource(3, nil) does
            XCTAssertEqual(s.fadeLeft, s.fadeFrames, "emptied, not replaced: the fade stays")
        }
        let out = render(st, 240)
        XCTAssertLessThan(out[0], 0.02, "starts from silence, not the full original")
        XCTAssertEqual(out[239], 0.8, accuracy: 0.01)
    }
}

