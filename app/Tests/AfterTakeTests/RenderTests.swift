import AVFoundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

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

    func testTheFourteenthStemOtherMixesLikeTheRest() {
        // engine stems.py has 14 parts: Suno's twelve, the 2-track instrumental and a local split's "other"
        XCTAssertEqual(Player.stemCount, 14)
        let st = RenderState()
        let n = 4800
        st.with { s in
            XCTAssertEqual(s.stems.count, 14)
            XCTAssertEqual(s.coef.count, 14)
            s.sources[0] = pcm(Array(repeating: 0.5, count: n))      // original
            s.stems[0] = pcm(Array(repeating: 0.3, count: n))        // vocals
            s.stems[13] = pcm(Array(repeating: 0.1, count: n))       // other, the 14th
            s.recomputeLength()
            var coefs = [Float](repeating: 0, count: Player.stemCount)
            coefs[13] = 1
            s.setStemMix(base: 0, coefs: coefs)                       // solo "other", set while stopped: at once
            XCTAssertEqual(s.coef[13], 1)
            s.playing = true
        }
        let solo = render(st, 960)
        XCTAssertEqual(solo.last ?? 0, 0.1, accuracy: 1e-4)          // only the 14th stem, not the song or the vocal
        st.with { s in
            var coefs = [Float](repeating: 0, count: Player.stemCount)
            coefs[0] = 1; coefs[13] = 1
            s.setStemMix(base: 0, coefs: coefs)                       // vocals + other: they add up, gliding there
        }
        let both = render(st, 2400)
        XCTAssertEqual(both.last ?? 0, 0.4, accuracy: 1e-4)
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
        var out = render(st, 4)
        XCTAssertEqual(out[0], 0.08, accuracy: 1e-5)
        st.with { s in                                            // AppModel.clearSlot: back to original, slot gone
            s.switchTo(0)
            var none: PCM? = nil
            s.replaceSource(3, &none)                             // as Player.setSource(3, nil) does
            XCTAssertTrue(s.tailing, "what was heard of it fades out")
        }
        out += render(st, 600)
        XCTAssertLessThan(out[4], 0.09, "it goes on from the removed sound, not the full original")
        XCTAssertLessThan(steps(out).max()!, 0.8 * 1.5 / 480 + 1e-3, "nor a cut to silence")
        XCTAssertEqual(out.last!, 0.8, accuracy: 1e-6)
    }

    // MARK: nothing starts or stops dead (a jump mid-sound is a click)

    private func steps(_ out: [Float]) -> [Float] { zip(out, out.dropFirst()).map { abs($1 - $0) } }

    func testPlayRisesFromSilenceInsteadOfStartingAtFullLevel() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 10000                                   // mid-sound, where a dead start clicks
            s.start()
        }
        let out = render(st, 600)
        XCTAssertLessThan(out[0], 0.01, "starts near silence, not with a jump to 0.5")
        XCTAssertEqual(out[480], 0.5, accuracy: 1e-6)
        XCTAssertTrue(zip(out, out.dropFirst()).allSatisfy { $1 >= $0 - 1e-7 }, "rises without a dip")
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 480 + 1e-4, "no step steeper than the rise")
        XCTAssertEqual(out[240], 0.25, accuracy: 1e-4, "smoothstep: halfway up the rise is half the level")
        st.with { $0.start() }                                   // play again while playing: no dip
        XCTAssertEqual(render(st, 4)[0], 0.5, accuracy: 1e-6)
    }

    func testPauseFadesOutFromWhereItWasAndKeepsTheListenersPlace() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        _ = render(st, 100)
        st.with { $0.pause(latency: 30) }
        XCTAssertFalse(st.with { $0.playing })
        XCTAssertEqual(st.with { $0.position }, 1070, "resumes where the listener was")
        let out = render(st, 600)
        XCTAssertEqual(out[0], 0.5, accuracy: 0.01, "goes on from the level it had")
        XCTAssertEqual(out[479], 0, accuracy: 1e-3)
        XCTAssertEqual(out[599], 0)
        XCTAssertTrue(zip(out, out.dropFirst()).allSatisfy { $1 <= $0 + 1e-7 }, "falls without a bump")
        XCTAssertEqual(st.with { $0.position }, 1070, "the fade does not move the paused place")
    }

    func testAJumpWhilePlayingCrossesOverWithoutAStep() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm((0..<48000).map { $0 < 20000 ? Float(0.2) : Float(0.8) })
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        _ = render(st, 100)
        st.with { $0.jump(to: 30000) }
        let out = render(st, 600)
        XCTAssertEqual(out[0], 0.2, accuracy: 0.01, "begins at the old place's level")
        XCTAssertEqual(out[480], 0.8, accuracy: 1e-6)
        XCTAssertTrue(zip(out, out.dropFirst()).allSatisfy { $1 >= $0 - 1e-7 })
        XCTAssertLessThan(steps(out).max()!, 0.6 * 1.5 / 480 + 1e-4)
        XCTAssertEqual(st.with { $0.position }, 30600)
    }

    func testAJumpWhilePausedPlaysNothing() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.position = 1000
            s.jump(to: 5000)
        }
        XCTAssertEqual(render(st, 100).max()!, 0)
        XCTAssertEqual(st.with { $0.position }, 5000)
    }

    func testEverySourceFadesOutOverItsLastFrames() {
        // a fix shorter than the song that stops mid-sound
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 2000))
            s.sources[1] = pcm(Array(repeating: 0.5, count: 1000))
            s.recomputeLength()
            s.endFrames = 100
            s.active = 1; s.previous = 1
            s.position = 800
            s.playing = true
        }
        let out = render(st, 400)
        XCTAssertEqual(out[99], 0.5, accuracy: 1e-6)            // frame 899: before the last 100
        XCTAssertLessThan(out[199], 0.01)                        // frame 999, its last: near silence
        XCTAssertEqual(out[250], 0)                              // past it
        XCTAssertTrue(zip(out[99...199], out[100...199]).allSatisfy { $1 <= $0 + 1e-7 })
        XCTAssertLessThan(steps(Array(out[99...200])).max()!, 0.5 * 1.5 / 100 + 1e-4)
        // and the song's own end: faded, then stopped
        let end = RenderState()
        end.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 1000))
            s.recomputeLength()
            s.endFrames = 100
            s.position = 850
            s.playing = true
        }
        let tail = render(end, 300)
        XCTAssertEqual(tail[49], 0.5, accuracy: 1e-6)
        XCTAssertLessThan(tail[149], 0.01)
        XCTAssertEqual(tail[200], 0)
        XCTAssertFalse(end.with { $0.playing })
    }

    func testLoopSeamCrossesOverItsOwnLength() {
        let st = RenderState()
        let sine = (0..<48000).map { Float(sin(Double($0) * 2 * .pi * 100 / 48000)) }
        st.with { s in
            s.sources[0] = pcm(sine)
            s.recomputeLength()
            s.fadeFrames = 240
            s.seamFrames = 480
            s.loop = 4800..<9637
            s.position = 4800
            s.playing = true
        }
        let out = render(st, 4837 + 10)
        XCTAssertEqual(out[4837], sine[4800 + 480], accuracy: 1e-6)   // resumed after the 480-frame head
        let maxSlope = Float(2 * Double.pi * 100 / 48000)
        XCTAssertLessThan(steps(out).max()!, maxSlope * 3, "the seam has no click")
    }

    func testJumpsFasterThanTheFadeStayContinuous() {
        // dragging the play position: a second jump while the first one's old place is still fading out
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm((0..<48000).map { $0 < 20000 ? Float(0.2) : ($0 < 40000 ? Float(0.8) : Float(0.5)) })
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { $0.jump(to: 30000) }
        out += render(st, 200)                                   // the first fade not halfway done
        st.with { $0.jump(to: 45000) }
        out += render(st, 700)
        XCTAssertLessThan(steps(out).max()!, 0.01, "no step at either jump: the earlier fade goes on")
        XCTAssertEqual(out.last!, 0.5, accuracy: 1e-6)
    }

    func testAPauseDuringTheRiseStaysContinuous() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.start()
        }
        var out = render(st, 200)                                // part way up
        st.with { $0.pause(latency: 0) }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 480 + 1e-4)
        XCTAssertEqual(out.last!, 0)
    }

    func testJumpsBeforeAnyAudioKeepTheFadeThatIsHeard() {
        // three jumps between two render calls: the first one's fade is what sounds, the later ones add nothing
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in s.jump(to: 5000); s.jump(to: 9000); s.jump(to: 13000) }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 480 + 1e-4, "never drops toward silence")
        XCTAssertEqual(out.min()!, 0.5, accuracy: 1e-4)
        XCTAssertEqual(st.with { $0.position }, 13600)
    }

    func testAPauseDuringASwitchFadesOutTheMixThatWasHeard() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.2, count: 48000))
            s.sources[1] = pcm(Array(repeating: 0.8, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in s.previous = 0; s.active = 1; s.fadeLeft = s.fadeFrames }   // A/B: from 0.2 to 0.8
        out += render(st, 60)                                                     // a quarter of the way
        st.with { $0.pause(latency: 0) }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.01, "the fade goes on from the blend, not from the new side alone")
        XCTAssertEqual(out.last!, 0)
    }

    func testAPauseAtTheLoopSeamFadesOutTheSeamThatWasHeard() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm((0..<20000).map { $0 < 5000 ? Float(0.2) : Float(0.8) })
            s.recomputeLength()
            s.seamFrames = 480
            s.rampFrames = 480
            s.loop = 1000..<9000                      // head at 0.2, end at 0.8
            s.position = 8800                         // inside the seam
            s.playing = true
        }
        var out = render(st, 100)
        st.with { $0.pause(latency: 0) }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.01, "the fade goes on across the seam and the wrap")
        XCTAssertEqual(out.last!, 0)
    }

    func testAShortLoopStillGetsASeam() {
        // 30 ms at 48 kHz: shorter than four 10 ms seams, so the seam is a quarter of it, not none
        let st = RenderState()
        let ramp = (0..<48000).map { Float($0) / 48000 }
        st.with { s in
            s.sources[0] = pcm(ramp)
            s.recomputeLength()
            s.seamFrames = 480
            s.loop = 10000..<11440
            s.position = 10000
            s.playing = true
        }
        let out = render(st, 1440 * 3)
        XCTAssertLessThan(steps(out).max()!, 0.001, "a 0.03 jump at every wrap without a seam")
    }

    func testALoopRunningToTheSourcesEndKeepsItsLevel() {
        // the seam fades the loop's end out; the end taper must not fade it a second time
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 9600))
            s.recomputeLength()
            s.seamFrames = 480
            s.endFrames = 480
            s.loop = 4800..<9600
            s.position = 9000
            s.playing = true
        }
        let out = render(st, 1200)
        XCTAssertEqual(out.min()!, 0.5, accuracy: 1e-5, "no dip at the seam")
    }

    func testADifferenceIsRawWhereBothSidesHaveAudio() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 2000))   // the original
            s.sources[1] = pcm(Array(repeating: 0.5, count: 1500))   // a fix that stops earlier, same samples
            s.recomputeLength()
            s.endFrames = 100
            s.active = Player.removed(1); s.previous = s.active
            s.position = 1300
            s.playing = true
        }
        let out = render(st, 400)
        XCTAssertEqual(out[0...199].map { abs($0) }.max()!, 0, "no difference where the samples are the same")
        XCTAssertLessThan(out[200], 0.01)                         // past the fix's end the rest rises in
        XCTAssertEqual(out[300], 0.5, accuracy: 1e-6)
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 100 + 1e-4)
    }

    func testThePlacePlayedIsTheJumpTargetUntilTheLatencyPasses() {
        // a jump to the start of a loop that starts at 0 (처음으로 while looping) must not read as a wrap
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.loop = 0..<4800
            s.position = 3000
            s.playing = true
            s.jump(to: 0)
            XCTAssertEqual(s.heard(latency: 600), 0)
        }
        _ = render(st, 100)
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, 0, "still what came before the jump: shown at the target")
        _ = render(st, 600)
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, 100)
    }

    func testARestartAfterADeviceChangeRisesAgainWithNothingLeftOver() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
            s.jump(to: 2000)                                      // a tail running
            s.rearmAfterRestart()
            XCTAssertFalse(s.tailing)
        }
        XCTAssertLessThan(render(st, 4)[0], 0.01, "rises from silence")
    }

    func testALoopSetBehindThePlayheadFadesOutWhatPlayed() {
        // as Player.setLoop does it: the jump into the loop first, then the loop
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm((0..<20000).map { $0 < 5000 ? Float(0.2) : Float(0.8) })
            s.recomputeLength()
            s.rampFrames = 480
            s.seamFrames = 480
            s.position = 9000                                      // in the 0.8 part, past the loop to come
            s.playing = true
        }
        var out = render(st, 100)
        st.with { $0.changeLoop(to: 1000..<4000, latency: 0) }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.01, "the old place fades out as it played, not round the new loop")
        XCTAssertEqual(out.last!, 0.2, accuracy: 1e-6)
    }

    func testADifferenceThatIsNotSilentFadesOutWhereTheShorterSideEnds() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 2000))    // the original
            s.sources[1] = pcm(Array(repeating: 0, count: 1500))      // a fix that took it all out, and stops earlier
            s.recomputeLength()
            s.endFrames = 100
            s.active = Player.removed(1); s.previous = s.active
            s.position = 1300
            s.playing = true
        }
        let out = render(st, 400)
        XCTAssertEqual(out[0], 0.5, accuracy: 1e-6)
        XCTAssertLessThan(out[199], 0.01, "down to silence at the fix's last frame")
        XCTAssertEqual(out[300], 0.5, accuracy: 1e-6)             // the original alone, risen in again
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 100 + 1e-4)
        // both ending together: the difference fades out with them
        let both = RenderState()
        both.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 1500))
            s.sources[1] = pcm(Array(repeating: 0, count: 1500))
            s.recomputeLength()
            s.endFrames = 100
            s.active = Player.removed(1); s.previous = s.active
            s.position = 1300
            s.playing = true
        }
        let tail = render(both, 300)
        XCTAssertLessThan(steps(tail).max()!, 0.5 * 1.5 / 100 + 1e-4)
        XCTAssertFalse(both.with { $0.playing })
    }

    func testFourJumpsWithinTheFadeKeepEveryOldPlaceFading() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        for target in [8000, 16000, 24000, 32000] {
            st.with { $0.jump(to: target) }
            out += render(st, 120)
        }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 480 + 1e-3, "no tail still heard is dropped")
        XCTAssertEqual(out.last!, 0.5, accuracy: 1e-6)
    }

    func testThePlaceHeardOnALoopsFirstPassCountsFromWherePlayStarted() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.seamFrames = 480
            s.loop = 0..<1440                                        // a 360-frame seam
            s.position = 0
            s.start()
        }
        _ = render(st, 1600)
        XCTAssertEqual(st.with { $0.heard(latency: 1600) }, 0, "the start is what is due at the output")
        XCTAssertEqual(st.with { $0.heard(latency: 100) }, 420, "60 frames into the second pass, after the seam's head")
    }

    func testADeviceChangeWhilePausedLeavesNoFadeForTheNextPlay() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        _ = render(st, 100)
        st.with { s in
            s.pause(latency: 0)                                      // a fade starts, and the device changes now
            s.rearmAfterRestart()
            XCTAssertFalse(s.tailing)
        }
        XCTAssertEqual(render(st, 100).max()!, 0)
    }

    func testASeekToWhereItIsKeepsASwitchFading() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.2, count: 48000))
            s.sources[1] = pcm(Array(repeating: 0.8, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in s.previous = 0; s.active = 1; s.fadeLeft = s.fadeFrames }
        out += render(st, 60)
        st.with { s in s.jump(to: s.position) }
        out += render(st, 400)
        XCTAssertLessThan(steps(out).max()!, 0.01, "the switch goes on fading")
        XCTAssertEqual(out.last!, 0.8, accuracy: 1e-6)
    }

    func testClearingALoopDuringItsSeamCrossesOver() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm((0..<20000).map { $0 < 5000 ? Float(0.2) : Float(0.8) })
            s.recomputeLength()
            s.rampFrames = 480
            s.seamFrames = 480
            s.loop = 1000..<9000                      // head at 0.2, end at 0.8
            s.position = 8700                         // inside the seam
            s.playing = true
        }
        var out = render(st, 100)
        st.with { $0.changeLoop(to: nil, latency: 0) }  // as Player.setLoop(nil) does it
        out += render(st, 800)
        XCTAssertLessThan(steps(out).max()!, 0.01, "no jump from the blended seam to the plain end")
        XCTAssertEqual(out.last!, 0.8, accuracy: 1e-6)
    }

    func testClearingALoopThatRunsToTheEndDoesNotDropIntoTheEndTaper() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.8, count: 9600))
            s.recomputeLength()
            s.rampFrames = 480
            s.seamFrames = 480
            s.endFrames = 480
            s.loop = 4800..<9600
            s.position = 8900
            s.playing = true
        }
        var out = render(st, 580)                                 // 120 frames before the end, outside the seam's start
        st.with { $0.changeLoop(to: nil, latency: 0) }
        out += render(st, 200)
        XCTAssertLessThan(steps(out).max()!, 0.8 * 1.5 / 480 * 2 + 1e-3, "it fades out, it does not drop")
    }

    func testATailKeepsItsSoundWhenItsSlotIsEmptied() {
        // a fix fading out after a jump while its key is refilled (another marker opened)
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.2, count: 48000))
            s.sources[1] = pcm(Array(repeating: 0.8, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.active = 1; s.previous = 1
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            s.jump(to: 5000)
            s.previous = 1; s.active = 0                           // back to the original
            var none: PCM? = nil
            s.replaceSource(1, &none)                              // the slot emptied
            s.gains[1] = 3                                         // and its gain changed
        }
        out += render(st, 600)
        XCTAssertEqual(out[100], 0.8, accuracy: 0.01, "the fade starts from what played")
        XCTAssertLessThan(steps(out).max()!, 0.6 * 1.5 / 480 + 1e-3)
        XCTAssertEqual(out.last!, 0.2, accuracy: 1e-6)
    }

    func testAJumpToTheLoopsEndStartsAfterItsHeadAndIsCountedFromThere() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.seamFrames = 480
            s.loop = 1000..<9000
            s.position = 3000
            s.playing = true
            s.jump(to: 9000)                                       // exactly the loop's end
        }
        _ = render(st, 1000)
        XCTAssertEqual(st.with { $0.position }, 1480 + 1000, "it played on after the loop's head")
        XCTAssertEqual(st.with { $0.heard(latency: 300) }, 1480 + 700)
    }

    func testSixJumpsWithinTheFadeKeepEveryOldPlaceFading() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        for target in [6000, 12000, 18000, 24000, 30000] {
            st.with { $0.jump(to: target) }
            out += render(st, 96)
        }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 480 + 1e-3, "no tail still heard is cut off")
        XCTAssertEqual(out.last!, 0.5, accuracy: 1e-6)
    }

    func testSwitchingToALaterLoopStartsThere() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.seamFrames = 480
            s.loop = 10000..<20000
            s.position = 15000
            s.playing = true
            s.changeLoop(to: 40000..<50000, latency: 0)
            XCTAssertEqual(s.position, 40000, "the new loop's start, not mapped into the old loop")
        }
    }

    func testAClickPastTheLoopThenClearingItKeepsTheClickedPlace() {
        // as AppModel does it: the seek first, the loop cleared just after
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.seamFrames = 480
            s.loop = 10000..<20000
            s.position = 15000
            s.playing = true
            s.jump(to: 30000)
        }
        _ = render(st, 256)                                        // a render between the seek and the loop clear
        st.with { $0.changeLoop(to: nil, latency: 240) }
        _ = render(st, 244)
        XCTAssertEqual(st.with { $0.position }, 30500, "not wrapped into the old loop")
        XCTAssertEqual(st.with { $0.heard(latency: 240) }, 30260)
    }

    func testALoopChangedWherePlaybackIsKeepsCountingFromTheListener() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.position = 20000
            s.start()
        }
        _ = render(st, 3000)
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, 22400)
        st.with { $0.changeLoop(to: 15000..<30000, latency: 600) }
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, 22400, "no jump ahead of the audio still queued")
        _ = render(st, 100)
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, 22500)
    }

    func testATailKeepsTheStemMixItHad() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.6, count: 48000))
            s.stems[0] = pcm(Array(repeating: 0.3, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.base = 0; s.baseTarget = 0; s.coef[0] = 1; s.coefTarget[0] = 1   // that stem soloed
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            s.pause(latency: 0)
            s.stems[0] = nil                                       // the stem reloads meanwhile
            s.coef[0] = 0; s.coefTarget[0] = 0; s.base = 1; s.baseTarget = 1
        }
        out += render(st, 600)
        XCTAssertEqual(out[100], 0.3, accuracy: 0.01, "the fade goes on from the stem that was heard")
        XCTAssertLessThan(steps(out).max()!, 0.3 * 1.5 / 480 + 1e-3)
    }

    func testATailFinishesWhenTheLastSourceIsCleared() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            s.pause(latency: 0)
            var none: PCM? = nil
            s.replaceSource(0, &none)                              // nothing live left
        }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 480 + 1e-3, "it fades out instead of stopping dead")
        XCTAssertFalse(st.with { $0.tailing })
    }

    func testSevenJumpsWithinTheFadeLeaveNoAudibleStep() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        for target in stride(from: 5000, through: 35000, by: 5000) {
            st.with { $0.jump(to: target) }
            out += render(st, 64)
        }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 480 + 1e-3, "every old place still heard fades out")
        XCTAssertEqual(out.last!, 0.5, accuracy: 1e-6)
    }

    func testClearingALoopRightAfterAWrapKeepsThePlayheadOnWhatIsHeard() {
        // the audio still queued went round the old loop: until it has played, the place heard is found the old way
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.seamFrames = 480
            s.loop = 10000..<20000
            s.position = 19000
            s.start()
        }
        _ = render(st, 1600)                                       // wrapped at 20000, on to 10480 + 600
        let wrappedTo = st.with { $0.position }
        XCTAssertEqual(wrappedTo, 11080)
        st.with { $0.changeLoop(to: nil, latency: 600) }
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, 10480, "still the old loop's head, as it was queued")
        _ = render(st, 600)
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, wrappedTo, "then the frame where the loop was cleared")
        _ = render(st, 100)
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, wrappedTo + 100)
    }

    func testATailsStemLevelsAreItsOwnCopy() {
        // shared storage would make the render thread's next stem glide copy the live levels (an allocation there)
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.6, count: 48000))
            s.stems[0] = pcm(Array(repeating: 0.3, count: 48000))
            s.recomputeLength()
            s.base = 0.5; s.baseTarget = 0; s.coef[0] = 0.5; s.coefTarget[0] = 1   // a solo gliding in
            s.position = 1000
            s.playing = true
            s.pause(latency: 0)
            let live = s.coef.withUnsafeBufferPointer { $0.baseAddress }
            let kept = s.tails.first { $0.left > 0 }!.stemCoef.withUnsafeBufferPointer { $0.baseAddress }
            XCTAssertNotEqual(live, kept)
        }
    }

    func testClearingALoopRightAfterASeekToItsEndCountsFromWhatWasRendered() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.seamFrames = 480
            s.loop = 10000..<20000
            s.position = 15000
            s.playing = true
            s.jump(to: 20000)                                      // the loop's end: playback goes on after its head
        }
        _ = render(st, 256)
        st.with { $0.changeLoop(to: nil, latency: 600) }
        _ = render(st, 600)
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, 10736, "the frame rendered when the loop was cleared")
    }

    func testALevelChangeOnTheSlotPlayingGlides() {
        // loudness match setting a new level while the fix plays: a step would click
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.25, count: 48000))
            s.sources[1] = pcm(Array(repeating: 0.25, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.active = 1; s.previous = 1
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in s.levelFrom = s.gainNow[1]; s.levelLeft = s.fadeFrames; s.gains[1] = 2 }   // as Player.setGain does it for the slot playing
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.25 / 240 + 1e-4, "it glides")
        XCTAssertEqual(out.last!, 0.5, accuracy: 1e-6)
    }

    func testASwitchKeepsTheLevelTheOutgoingSideWasHeardAt() {
        // ` from a loudness-matched fix: a new level set for it as it goes out must not step it
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.25, count: 48000))
            s.sources[1] = pcm(Array(repeating: 0.25, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.gains[1] = 2; s.gainNow[1] = 2
            s.active = 1; s.previous = 1
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            s.prevGain = s.gainNow[1]; s.previous = 1; s.active = 0; s.fadeLeft = s.fadeFrames   // as Player.setActive does
            s.gains[1] = 0.5                                                                      // its level recomputed now
        }
        out += render(st, 400)
        XCTAssertLessThan(steps(out).max()!, 0.25 / 240 * 1.5 + 1e-3, "the outgoing side keeps its level through the fade")
        XCTAssertEqual(out.last!, 0.25, accuracy: 1e-6)
    }

    func testAPauseDuringALevelGlideFadesFromTheLevelHeard() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.25, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in s.levelFrom = 1; s.levelLeft = s.fadeFrames; s.gains[0] = 4 }   // as Player.setGain does
        out += render(st, 60)                                                          // part way up
        st.with { $0.pause(latency: 0) }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.02, "the fade starts from the level that was heard")
        XCTAssertEqual(out.last!, 0)
    }

    func testRFromASoloedStemCrossesFromWhatWasHeard() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))   // original
            s.sources[1] = pcm(Array(repeating: 0.4, count: 48000))   // a fix: difference 0.1
            s.stems[0] = pcm(Array(repeating: 0.1, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.base = 0; s.baseTarget = 0; s.coef[0] = 1; s.coefTarget[0] = 1   // the stem soloed on the original
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        XCTAssertEqual(out.last!, 0.1, accuracy: 1e-6)
        st.with { $0.switchTo(Player.removed(1)) }   // R
        out += render(st, 400)
        XCTAssertLessThan(steps(out).max()!, 0.01, "no burst of the whole original")
    }

    func testNewAudioForTheFixPlayingComesInUnderTheOld() {
        // a card fix made again while it loops
        let st = RenderState()
        st.with { s in
            s.sources[1] = pcm(Array(repeating: 0.2, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.active = 1; s.previous = 1
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            var fresh: PCM? = pcm(Array(repeating: 0.8, count: 48000))
            s.replaceSource(1, &fresh)
        }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.6 * 1.5 / 480 + 1e-3, "no cut to the new audio")
        XCTAssertEqual(out.last!, 0.8, accuracy: 1e-6)
    }

    func testQuickLoopEditsKeepThePlayheadOnWhatIsHeard() {
        // a marker's edge dragged while it loops: several loop changes within the output latency
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.seamFrames = 480
            s.loop = 10000..<20000
            s.position = 19000
            s.start()
        }
        _ = render(st, 700)                                        // 19000..19699
        st.with { $0.changeLoop(to: 10000..<19800, latency: 600) }
        _ = render(st, 50)
        st.with { $0.changeLoop(to: 10000..<19750, latency: 600) }
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, 19150, "the audio still queued, found the old way")
        _ = render(st, 10)
        XCTAssertEqual(st.with { $0.heard(latency: 600) }, 19160)
    }

    func testPlayPressedBeforeAnyAudioWaitsForIt() {
        let st = RenderState()
        st.with { $0.start() }
        _ = render(st, 100)
        XCTAssertTrue(st.with { $0.playing }, "the press is kept")
        st.with { s in
            var a: PCM? = pcm(Array(repeating: 0.5, count: 48000))
            s.replaceSource(0, &a)
        }
        XCTAssertGreaterThan(render(st, 600).last!, 0.49)
    }

    func testAFixMovingToItsNumberKeyKeepsItsLevelAndGlides() {
        // a fix playing from the spare slot moves to its key as its marker opens; its level there is worked out again
        let st = RenderState()
        st.with { s in
            s.sources[Player.spareSlot] = pcm(Array(repeating: 0.25, count: 48000))
            s.sources[3] = s.sources[Player.spareSlot]
            s.recomputeLength()
            s.fadeFrames = 240
            s.gains[Player.spareSlot] = 2; s.gainNow[Player.spareSlot] = 2
            s.gains[3] = 0.5
            s.active = Player.spareSlot; s.previous = s.active
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { $0.moveActive(to: 3) }
        out += render(st, 400)
        XCTAssertLessThan(steps(out).max()!, 0.25 * 1.5 / 240 * 1.5 + 1e-3, "from the level heard, gliding")
        XCTAssertEqual(out.last!, 0.125, accuracy: 1e-6)
    }

    func testTwoSwitchesBeforeAnyIsHeardAreOne() {
        // opening a marker can switch from the old fix to the original and on to the chosen fix in one action
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.2, count: 48000))
            s.sources[1] = pcm(Array(repeating: 0.8, count: 48000))
            s.sources[2] = pcm(Array(repeating: 0.5, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.active = 1; s.previous = 1
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in s.switchTo(0); s.switchTo(2) }
        out += render(st, 400)
        XCTAssertGreaterThanOrEqual(out.min()!, 0.5 - 1e-6, "no dip toward the original in between")
        XCTAssertEqual(out.last!, 0.5, accuracy: 1e-6)
    }

    func testRFromASoloKeepsTheStemMixGoingOutWhileTheSoloIsReleased() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))   // original
            s.sources[1] = pcm(Array(repeating: 0.4, count: 48000))   // the fix: difference 0.1
            s.stems[0] = pcm(Array(repeating: 0.1, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.base = 0; s.baseTarget = 0; s.coef[0] = 1; s.coefTarget[0] = 1
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            s.switchTo(Player.removed(1))                          // R
            s.baseTarget = 1; s.coefTarget[0] = 0                  // and the app releases the solo (hearAllStems)
        }
        out += render(st, 400)
        XCTAssertLessThan(out.max()!, 0.1 + 1e-3, "no bump while the live mix glides back")
        XCTAssertEqual(out.last!, 0.1, accuracy: 1e-6)
    }

    func testALoopEditAwayFromThePlayPositionChangesNothingHeard() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.seamFrames = 480
            s.endFrames = 480
            s.loop = 10000..<40000
            s.position = 15000
            s.start()
        }
        var out = render(st, 600)
        st.with { s in
            s.changeLoop(to: 10000..<39000, latency: 300)          // the end dragged, far from the play position
            XCTAssertFalse(s.tailing, "no cross-over on the same audio")
        }
        out += render(st, 300)
        XCTAssertEqual(out[480...].min()!, 0.5, accuracy: 1e-6, "no dip")
    }

    func testLoopEditsAtOneRenderFrameAreOneStretchAndHeardOnesGo() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.loop = 10000..<40000
            s.position = 15000
            s.start()
        }
        _ = render(st, 100)
        st.with { s in
            for end in stride(from: 39000, to: 38000, by: -100) { s.changeLoop(to: 10000..<end, latency: 300) }
            XCTAssertEqual(s.segments.count, 2, "the first way and one stretch for the edits made at once")
        }
        _ = render(st, 1000)
        st.with { s in
            s.changeLoop(to: 10000..<37000, latency: 300)
            // the first way's audio has all been heard: it goes; the stretch still heard and the new one stay
            XCTAssertEqual(s.segments.map(\.at), [100, 1100])
        }
    }

    func testPlayWaitsForTheTapItPlaysEvenWhenAnotherFileIsIn() {
        let st = RenderState()
        st.with { s in
            s.sources[Player.masterSlot] = pcm(Array(repeating: 0.3, count: 48000))   // the 완성본 read first
            s.recomputeLength()
            s.position = 2000
            s.start()
        }
        _ = render(st, 500)
        XCTAssertEqual(st.with { $0.position }, 2000, "the clock does not run through silence")
        XCTAssertTrue(st.with { $0.playing })
        st.with { s in
            var a: PCM? = pcm(Array(repeating: 0.5, count: 48000))
            s.replaceSource(0, &a)
        }
        XCTAssertGreaterThan(render(st, 600).last!, 0.49)
    }

    func testLeavingRForAnotherSpotPlaysNoBurstOfTheOldPlace() {
        // listenAt from R: the switch to the original and the seek in one action, before any render
        let st = RenderState()
        let song = (0..<48000).map { $0 < 20000 ? Float(0.8) : Float(0) }
        st.with { s in
            s.sources[0] = pcm(song)
            s.sources[1] = pcm(song)                       // a fix that changed nothing: R is silent
            s.recomputeLength()
            s.fadeFrames = 240
            s.rampFrames = 480
            s.active = Player.removed(1); s.previous = s.active
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            s.switchTo(0)
            s.changeLoop(to: 30000..<40000, latency: 0)    // as Player.seek(_:loop:) does
            if s.position == 30000 { s.anchor(30000) } else { s.jump(to: 30000) }
        }
        out += render(st, 1000)
        XCTAssertLessThan(out.map(abs).max()!, 1e-4, "the original at the old place never comes up")
    }

    func testClearingALoopWhenAWrapIsDueCrossesOver() {
        // a render ended on the loop's last seam frame: the next frame is the loop's head, not what follows the loop
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm((0..<48000).map { $0 < 15000 ? Float(0.2) : Float(0.8) })
            s.recomputeLength()
            s.rampFrames = 480
            s.seamFrames = 480
            s.loop = 10000..<20000
            s.position = 19000
            s.playing = true
        }
        var out = render(st, 1000)
        XCTAssertEqual(st.with { $0.position }, 20000)
        st.with { s in
            s.changeLoop(to: nil, latency: 0)
            XCTAssertTrue(s.tailing, "the head that was due fades out")
        }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.6 * 1.5 / 480 + 1e-3)
        XCTAssertEqual(out.last!, 0.8, accuracy: 1e-6)
    }

    func testPlayPressedWhileLoadingKeepsThePlaceWhenAShorterFileComesFirst() {
        let st = RenderState()
        st.with { s in
            s.sources[Player.masterSlot] = pcm(Array(repeating: 0.3, count: 10000))   // a shorter 완성본 read first
            s.recomputeLength()
            s.position = 20000
            s.start()
            XCTAssertEqual(s.position, 20000, "the place asked for stays")
        }
        _ = render(st, 300)
        st.with { s in
            var a: PCM? = pcm((0..<48000).map { Float($0) / 48000 })
            s.replaceSource(0, &a)
        }
        _ = render(st, 100)
        XCTAssertEqual(st.with { $0.position }, 20100)
    }

    func testRChosenWhilePausedResumesIntoItAlone() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.8, count: 48000))
            s.sources[1] = pcm(Array(repeating: 0.8, count: 48000))   // R is silent
            s.recomputeLength()
            s.fadeFrames = 240
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        _ = render(st, 100)
        st.with { $0.pause(latency: 0) }
        _ = render(st, 600)                                            // the pause has faded out
        st.with { s in
            s.switchTo(Player.removed(1))
            XCTAssertEqual(s.fadeLeft, 0, "nothing heard: at once")
            s.start()
        }
        XCTAssertLessThan(render(st, 600).map(abs).max()!, 1e-6, "no trace of the original")
    }

    func testAWaitingRKeepsTheStemMixGoingOutWhileTheLiveMixReturns() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))   // original
            s.sources[1] = pcm(Array(repeating: 0.4, count: 48000))   // the fix: R is 0.1
            s.stems[0] = pcm(Array(repeating: 0.1, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.coef[0] = -1; s.coefTarget[0] = -1                       // the only stem muted: 0.4 heard
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        XCTAssertEqual(out.last!, 0.4, accuracy: 1e-6)
        st.with { s in
            s.switchTo(Player.removed(1))                             // the fix loaded: R fires
            s.coef[0] = 0; s.coefTarget[0] = 0                        // and the live mix is back to normal
        }
        out += render(st, 400)
        XCTAssertLessThanOrEqual(out.max()!, 0.4 + 1e-6, "the muted stem does not come back on the way out")
        XCTAssertEqual(out.last!, 0.1, accuracy: 1e-6)
    }

    func testTwoLoopEditsOneCallbackApartKeepTheLevel() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))   // a held note: every place sounds the same
            s.recomputeLength()
            s.rampFrames = 480
            s.seamFrames = 480
            s.loop = 10000..<20000
            s.position = 15000
            s.start()
        }
        _ = render(st, 600)
        st.with { $0.changeLoop(to: 30000..<40000, latency: 0) }
        var out = render(st, 256)
        st.with { $0.changeLoop(to: 45000..<55000, latency: 0) }
        out += render(st, 1000)
        XCTAssertEqual(out.min()!, 0.5, accuracy: 1e-5, "no dip where the fades overlap")
        XCTAssertEqual(out.max()!, 0.5, accuracy: 1e-5)
    }

    func testAJumpDuringThePlayRiseDoesNotStepUp() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.start()
        }
        var out = render(st, 120)
        st.with { $0.jump(to: 30000) }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.5 * 1.5 / 480 + 1e-3, "it keeps rising as it was")
        XCTAssertLessThanOrEqual(out.max()!, 0.5 + 1e-6)
    }

    func testAPauseDuringAJumpFadesEverythingOutAndPlayRisesUnderIt() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 60000))
            s.recomputeLength()
            s.rampFrames = 480
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { $0.jump(to: 30000) }
        out += render(st, 200)
        st.with { $0.pause(latency: 0) }
        out += render(st, 100)
        st.with { $0.start() }
        out += render(st, 700)
        XCTAssertLessThan(steps(out).max()!, 0.5 * 2 / 480 + 1e-3)
        XCTAssertLessThanOrEqual(out.max()!, 0.5 + 1e-6)
        XCTAssertEqual(out.last!, 0.5, accuracy: 1e-6)
    }

    func testTheSlotPlayingEmptiedFadesOut() {
        let st = RenderState()
        st.with { s in
            s.sources[1] = pcm(Array(repeating: 0.6, count: 48000))
            s.recomputeLength()
            s.rampFrames = 480
            s.active = 1; s.previous = 1
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            var none: PCM? = nil
            s.replaceSource(1, &none)
        }
        out += render(st, 600)
        XCTAssertLessThan(steps(out).max()!, 0.6 * 1.5 / 480 + 1e-3, "no cut")
        XCTAssertEqual(out.last!, 0)
    }

    func testLeavingRWithARenderBetweenTheMoveAndTheSwitchPlaysNoBurst() {
        // as listenAt and selectMark do it now: the move first, then the switch, with a render in between
        let st = RenderState()
        let song = (0..<48000).map { $0 < 20000 ? Float(0.8) : Float(0) }
        st.with { s in
            s.sources[0] = pcm(song)
            s.sources[1] = pcm(song)                       // R is silent
            s.recomputeLength()
            s.fadeFrames = 240
            s.rampFrames = 480
            s.active = Player.removed(1); s.previous = s.active
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            s.changeLoop(to: 30000..<40000, latency: 0)
            if s.position == 30000 { s.anchor(30000) } else { s.jump(to: 30000) }
        }
        out += render(st, 256)
        st.with { $0.switchTo(0) }
        out += render(st, 1000)
        XCTAssertLessThan(out.map(abs).max()!, 1e-4, "the original at the old place never comes up")
    }

    func testPlayAtTheEndWhileLoadingStartsFromTheTopWhenTheAudioComes() {
        let st = RenderState()
        st.with { s in
            s.position = 48000                             // the cursor at the end of a song still loading
            s.start()
        }
        _ = render(st, 100)
        st.with { s in
            var a: PCM? = pcm(Array(repeating: 0.5, count: 48000))
            s.replaceSource(0, &a)
            XCTAssertEqual(s.position, 0, "from the top, as a press with the song in would")
        }
        let out = render(st, 600)
        XCTAssertTrue(st.with { $0.playing }, "one press is enough")
        XCTAssertGreaterThan(out.last!, 0.49)
    }

    func testTheStemMixGlidesBackWhileRIsHeard() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.sources[1] = pcm(Array(repeating: 0.4, count: 48000))
            s.stems[0] = pcm(Array(repeating: 0.1, count: 48000))
            s.recomputeLength()
            s.fadeFrames = 240
            s.base = 0; s.coef[0] = 1                       // an old solo, released: its targets are back to normal
            s.active = Player.removed(1); s.previous = s.active
            s.position = 1000
            s.playing = true
        }
        _ = render(st, 300)
        st.with { s in
            XCTAssertEqual(s.base, 1, "the live mix reached its targets while R played")
            XCTAssertEqual(s.coef[0], 0)
        }
        var out = render(st, 10)
        st.with { $0.switchTo(0) }                        // R off: the original, with no trace of the old solo
        out += render(st, 400)
        XCTAssertLessThanOrEqual(out.max()!, 0.5 + 1e-6)
        XCTAssertEqual(out.last!, 0.5, accuracy: 1e-6)
        XCTAssertLessThan(steps(out).max()!, 0.4 * 1.5 / 240 + 1e-3)
    }

    func testAStemMixChangedWhileStoppedIsAtOnce() {
        let st = RenderState()
        st.with { s in
            s.setStemMix(base: 0, coefs: [1])
            XCTAssertEqual(s.base, 0)
            XCTAssertEqual(s.coef[0], 1)
            s.playing = true
            s.setStemMix(base: 1, coefs: [])
            XCTAssertEqual(s.base, 0, "playing, it glides")
            XCTAssertEqual(s.baseTarget, 1)
        }
    }

    func testOpeningALouderMarkerFromALoudnessMatchedFixHasNoSpike() {
        // as Player.seek(_:loop:tap:) does it: the switch, the loop and the move under one lock. The fix left keeps its
        // level at the old place only: at the new place its +12 dB would pass full scale
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm((0..<48000).map { $0 < 20000 ? Float(0.1) : Float(0.5) })
            s.sources[1] = pcm((0..<48000).map { $0 < 20000 ? Float(0.025) : Float(0.5) })   // a quiet fix
            s.recomputeLength()
            s.fadeFrames = 240
            s.rampFrames = 480
            s.gains[1] = 4; s.gainNow[1] = 4                                                // matched: 0.1 heard
            s.active = 1; s.previous = 1
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        XCTAssertEqual(out.last!, 0.1, accuracy: 1e-6)
        st.with { s in
            s.switchTo(0)
            s.changeLoop(to: 30000..<40000, latency: 0)
            if s.position == 30000 { s.anchor(30000) } else { s.jump(to: 30000) }
        }
        out += render(st, 1000)
        XCTAssertLessThanOrEqual(out.max()!, 0.5 + 1e-6, "no burst of the fix at its old level")
        XCTAssertEqual(out.last!, 0.5, accuracy: 1e-6)
    }

    func testPlayAtTheEndOfTheTapHeardStartsFromTheTopEvenWithALongerFileIn() {
        let st = RenderState()
        st.with { s in
            s.sources[0] = pcm(Array(repeating: 0.5, count: 48000))
            s.sources[1] = pcm(Array(repeating: 0.5, count: 60000))   // a longer fix loaded too
            s.recomputeLength()
            s.position = 48000                                         // the original's end
            s.start()
            XCTAssertEqual(s.position, 0, "not silence until the longer fix ends")
        }
    }

    func testAStemSoloWhilePlayWaitsIsInPlaceForTheFirstFrame() {
        let st = RenderState()
        st.with { s in
            s.stems[0] = pcm(Array(repeating: 0.1, count: 48000))
            s.start()                                                  // the original still loading
            s.setStemMix(base: 0, coefs: [1])
            XCTAssertEqual(s.base, 0, "nothing heard yet: at once")
            XCTAssertEqual(s.coef[0], 1)
            var a: PCM? = pcm(Array(repeating: 0.5, count: 48000))
            s.replaceSource(0, &a)
        }
        let out = render(st, 600)
        XCTAssertLessThanOrEqual(out.max()!, 0.1 + 1e-6, "only the stem, never the full mix")
    }

    func testATimeShownAsSecondsComesBackAsTheSameFrame() {
        // the cursor holds seconds: the end of a 6,144,064-frame song must come back as that frame
        let p = Player(sampleRate: 48000, channels: 2)
        for n in [6_144_064, 48000, 1, 9_999_999] {
            let t = Double(n) / 48000
            p.seek(t)
            XCTAssertEqual(p.currentTime, t, "frame \(n)")
        }
    }

    func testAMoveJustBeforeTheNewLoopsSeamLeavesTheTailOnTheOldLoop() {
        // as Player.seek(_:loop:) does it: a preview loop clicked while playback is just before that loop's seam. The
        // tail of what played must not run into the new loop's seam: it would play its head again, a doubled transient
        let st = RenderState()
        var song = [Float](repeating: 0, count: 60000)
        song[10300] = 1                                        // a transient in the new loop's head
        st.with { s in
            s.sources[0] = pcm(song)
            s.recomputeLength()
            s.rampFrames = 480
            s.seamFrames = 480
            s.position = 20000 - 480 - 50                      // 50 frames before the new loop's seam
            s.playing = true
        }
        _ = render(st, 10)
        st.with { $0.move(to: 10000, loop: 10000..<20000, latency: 0) }
        let out = render(st, 1000)
        XCTAssertEqual(out.filter { abs($0) > 0.05 }.count, 1, "the transient once, from the new place only")
    }

    func testAMoveAndSwitchTakeTheLevelsWorkedOutForTheNewPlace() {
        // a codec spot clicked with loudness match on, in a louder section: as Player.seek(_:loop:tap:gains:) does it
        let st = RenderState()
        let song = (0..<60000).map { $0 < 20000 ? Float(0.1) : Float(0.5) }
        st.with { s in
            s.sources[Player.masterSlot] = pcm(song)
            s.sources[13] = pcm(song)
            s.recomputeLength()
            s.fadeFrames = 240
            s.rampFrames = 480
            s.gains[Player.masterSlot] = 2; s.gainNow[Player.masterSlot] = 2   // matched for the quiet section
            s.gains[13] = 2; s.gainNow[13] = 2
            s.active = Player.masterSlot; s.previous = s.active
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        XCTAssertEqual(out.last!, 0.2, accuracy: 1e-6)
        st.with { s in
            s.switchTo(13)
            let before = s.position
            s.move(to: 30000, loop: 30000..<40000, latency: 0)
            var g = [Float](repeating: 1, count: Player.slotCount)
            g[Player.masterSlot] = 0.5; g[13] = 0.5                          // matched for the loud section
            s.installGains(g, atOnce: s.position != before)
        }
        out += render(st, 1000)
        XCTAssertLessThanOrEqual(out.max()!, 0.25 + 1e-6, "no surge at the quiet section's level")
        XCTAssertEqual(out.last!, 0.25, accuracy: 1e-6)
    }

    func testBackAtAnOpenMarkerTheMoveIsJudgedWhereThePlayerRenders() {
        // as Player.setActive(_:loop:) does it: the render head has just passed the marker (the cursor shown lags it)
        let st = RenderState()
        let song = (0..<48000).map { $0 >= 20000 ? Float(0.8) : Float(0) }
        st.with { s in
            s.sources[0] = pcm(song)
            s.sources[1] = pcm(song)                       // R is silent
            s.recomputeLength()
            s.fadeFrames = 240
            s.rampFrames = 480
            s.active = Player.removed(1); s.previous = s.active
            s.position = 19900
            s.playing = true
        }
        var out = render(st, 200)                          // now at 20100, past the marker's end
        st.with { s in
            s.switchTo(0)
            s.changeLoop(to: 10000..<20000, latency: 0)
            XCTAssertEqual(s.position, 10000, "back at the marker's start")
        }
        out += render(st, 1000)
        XCTAssertLessThan(out.map(abs).max()!, 1e-4, "the original past the marker never comes up")
    }

    func testBackAtAMarkerTooShortToLoopStillMovesThere() {
        // as Player.returnTo does it: a 10 ms marker (no loop for it), the playhead elsewhere, the original row clicked
        let st = RenderState()
        let song = (0..<48000).map { $0 >= 20000 ? Float(0.8) : Float(0) }
        st.with { s in
            s.sources[0] = pcm(song)
            s.sources[1] = pcm(song)                       // R is silent
            s.recomputeLength()
            s.fadeFrames = 240
            s.rampFrames = 480
            s.active = Player.removed(1); s.previous = s.active
            s.position = 30000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            s.switchTo(0)
            s.returnTo(10000, 10480, loop: nil, latency: 0)
            XCTAssertEqual(s.position, 10000, "at the marker, not the place clicked")
        }
        out += render(st, 1000)
        XCTAssertLessThan(out.map(abs).max()!, 1e-4, "the original at the place left never comes up")
    }

    func testAMoveWithNoSwitchTakesTheLevelsForTheNewPlace() {
        // opening a marker while a loudness-matched 완성본 stays on: the move and the levels in one step
        let st = RenderState()
        let song = (0..<60000).map { $0 < 20000 ? Float(0.1) : Float(0.5) }
        st.with { s in
            s.sources[Player.masterSlot] = pcm(song)
            s.recomputeLength()
            s.rampFrames = 480
            s.gains[Player.masterSlot] = 2; s.gainNow[Player.masterSlot] = 2
            s.active = Player.masterSlot; s.previous = s.active
            s.position = 1000
            s.playing = true
        }
        var out = render(st, 100)
        st.with { s in
            let before = s.position
            s.move(to: 30000, loop: 30000..<40000, latency: 0)
            var g = [Float](repeating: 1, count: Player.slotCount)
            g[Player.masterSlot] = 0.5
            s.installGains(g, atOnce: s.position != before)
        }
        out += render(st, 1000)
        XCTAssertLessThanOrEqual(out.max()!, 0.25 + 1e-6, "no surge at the old section's level")
        XCTAssertEqual(out.last!, 0.25, accuracy: 1e-6)
    }
}
