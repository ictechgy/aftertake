import AVFoundation
import Foundation
import os

/// One AVAudioSourceNode reads every source at the same frame, so A/B switches are sample-locked.
/// Source switches use short linear crossfades on the render thread (the two sources are mostly the same audio).
/// Nothing starts or stops dead, since a jump mid-sound is a click: playback rises from silence, a pause fades
/// out, a jump while playing fades the old place out under the new one, loop seams cross over, and every source
/// fades out over its last few ms (a song or a fix that ends mid-sound).
/// What is heard is a "tap": a slot 0...14, or `removed(slot)` = 15...29, the slot's reference minus the slot at
/// its natural level: what a fix took out of the original, or what a codec changed in the 완성본.
public final class Player {
    /// 0 = original, 1...9 = fixes 1-9 of the marker last opened (the number keys; AppModel refills them),
    /// 10 = a fixed version without a key, loaded when its row is clicked, 11 = the 완성본 (the chosen fixes
    /// together, song pass and loudness),
    /// 12...14 = the 완성본 through streaming codecs (코덱 미리듣기).
    public static let slotCount = 15
    public static let spareSlot = 10
    public static let masterSlot = 11
    public static let codecSlots = 12...14
    public static func removed(_ slot: Int) -> Int { slot + slotCount }
    public static func isCodec(_ slot: Int) -> Bool { codecSlots.contains(slot) }
    /// What a slot is heard against (the other side of `, and what its difference is taken from): the 완성본
    /// for a codec version, the original for everything else.
    public static func reference(of slot: Int) -> Int { isCodec(slot) ? masterSlot : 0 }
    /// Whether a tap reads a slot (a difference tap reads its slot and that slot's reference).
    public static func uses(_ tap: Int, _ slot: Int) -> Bool {
        tap < slotCount ? tap == slot : (tap - slotCount == slot || reference(of: tap - slotCount) == slot)
    }

    /// Made on the first play: until then nothing holds the output device (opening a project, or a test that
    /// makes many models, never binds one; binding while earlier engines tear down can stall in coreaudiod).
    private var engine: AVAudioEngine?
    private var node: AVAudioSourceNode!
    private var observer: NSObjectProtocol?
    private let format: AVAudioFormat
    /// 이 대역만 듣기: two high-passes at the band's bottom and two low-passes at its top (24 dB/octave each
    /// side), bypassed unless a band is soloed.
    private let eq = AVAudioUnitEQ(numberOfBands: 4)
    /// 재생 속도: slower without lowering the pitch. Bypassed at 1×, so normal playback stays sample-exact.
    private let timePitch = AVAudioUnitTimePitch()
    let state = RenderState()
    public let sampleRate: Double
    public let channels: Int

    public init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = max(1, min(2, channels))
        format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(self.channels))!
        let st = state
        node = AVAudioSourceNode(format: format) { _, _, frameCount, abl -> OSStatus in
            st.render(Int(frameCount), UnsafeMutableAudioBufferListPointer(abl))
            return noErr
        }
        state.fadeFrames = max(1, Int(sampleRate * 0.005))
        state.with {
            $0.rampFrames = max(1, Int(sampleRate * 0.010))
            $0.seamFrames = max(1, Int(sampleRate * 0.010))
            $0.endFrames = max(1, Int(sampleRate * 0.010))
        }
        for (i, b) in eq.bands.enumerated() {
            b.filterType = i < 2 ? .highPass : .lowPass
            b.bypass = true
        }
        timePitch.bypass = true
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine?.stop()
    }

    private func makeEngine() -> AVAudioEngine {
        if let engine { return engine }
        let e = AVAudioEngine()
        e.attach(node)
        e.attach(eq)
        e.attach(timePitch)
        e.connect(node, to: timePitch, format: format)
        e.connect(timePitch, to: eq, format: format)
        e.connect(eq, to: e.mainMixerNode, format: format)
        // debug builds: a scripted run plays, meters and moves the playhead with nothing coming out of the speakers
        #if DEBUG || AFTERTAKE_TESTHOOKS
        if ProcessInfo.processInfo.environment["AFTERTAKE_SILENT"] == "1" { e.mainMixerNode.outputVolume = 0 }
        #endif
        e.prepare()
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e,
                                                          queue: .main) { [weak self] _ in
            guard let self else { return }
            // output device changed: the engine stopped itself, mid-sound and maybe mid-fade. Nothing from before
            // goes on (paused too: a fade left over would sound at the next play); playing restarts rising
            // from silence, since starting again at full level clicks
            let gone = self.state.with { $0.rearmAfterRestart() }
            withExtendedLifetime(gone) {}   // their audio is released here, after the lock
            if self.isPlaying { try? self.engine?.start() }
        }
        engine = e
        return e
    }

    /// Source frames between the render position and the speakers: the output latency, scaled by the speed
    /// (at half speed the output's latency covers half as much of the song).
    /// The time-stretch unit buffers audio of its own when it is on; that is counted too.
    var latencyFrames: Int {
        let out = (engine?.outputNode.presentationLatency ?? 0) + (timePitch.bypass ? 0 : timePitch.latency)
        return Int(out * sampleRate * Double(rate))
    }

    /// Playback speed (0.5, 0.75, 1). The pitch stays.
    public var rate: Float {
        get { timePitch.bypass ? 1 : timePitch.rate }
        set {
            let r = min(1, max(0.25, newValue))
            timePitch.rate = r
            timePitch.bypass = r == 1
        }
    }

    // MARK: control (main thread)

    public func setSource(_ slot: Int, _ pcm: PCM?) {
        var old: PCM? = pcm
        let done = state.with { s -> [RenderState.Tail] in
            s.replaceSource(slot, &old)
            return s.takeFinishedTails()
        }
        // the replaced mapping, and audio only finished tails held, are released here, outside the lock
        withExtendedLifetime((old, done)) {}
    }

    public func source(_ slot: Int) -> PCM? { state.with { $0.sources[slot] } }

    /// Hear only `band` (Hz), or everything with nil.
    public func setBand(_ band: ClosedRange<Double>?) {
        let nyquist = Float(sampleRate / 2 * 0.95)
        for (i, b) in eq.bands.enumerated() {
            guard let band else { b.bypass = true; continue }
            // at the engine's 1/6-octave edges, so the band itself is not turned down (each section is -3 dB
            // at its frequency, two together -6 dB)
            let edge = pow(2.0, 1.0 / 6)
            b.frequency = min(nyquist, max(20, Float(i < 2 ? band.lowerBound / edge : band.upperBound * edge)))
            b.bypass = false
        }
    }

    public var soloedBand: ClosedRange<Double>? {
        guard let lo = eq.bands.first, !lo.bypass, let hi = eq.bands.last else { return nil }
        let edge = pow(2.0, 1.0 / 6)
        return Double(lo.frequency) * edge...Double(hi.frequency) / edge
    }

    public var isPlaying: Bool { state.with { $0.playing } }

    public func play() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
        #endif
        let e = makeEngine()
        if !e.isRunning { try? e.start() }
        state.with { $0.start() }
    }

    /// Stops where the listener is (the render position minus output latency), so play resumes there.
    public func pause() {
        let lat = latencyFrames
        let done = state.with { s -> [RenderState.Tail] in
            let d = s.takeFinishedTails()
            s.pause(latency: lat)
            return d
        }
        withExtendedLifetime(done) {}   // released after the lock
    }

    /// A time in seconds as a frame: the nearest, so a frame shown as seconds comes back as itself (truncating, the
    /// end of a song came back one frame short and Play there played one silent frame, Codex).
    private func frame(_ seconds: Double) -> Int { max(0, Int((seconds * sampleRate).rounded())) }

    public func seek(_ seconds: Double) {
        let f = frame(seconds)
        let done = state.with { s -> [RenderState.Tail] in
            let d = s.takeFinishedTails()
            s.jump(to: f)
            return d
        }
        withExtendedLifetime(done) {}   // released after the lock
    }

    /// A move and the loop that goes with it (nil: none), in one step: a render between the two can neither wrap
    /// the place into the old loop nor stop at the old one's end.
    public func seek(_ seconds: Double, loop range: ClosedRange<Double>?) {
        seek(seconds, loop: range, tap: nil)
    }

    /// A switch, a move and its loop in one step (opening a marker while a fix of another plays, listening at a place
    /// from R): what was heard fades out at the old place only. A render between a separate switch and move played the
    /// tap switched to at the old place, or the tap left at the new place with its old level (Codex 10차, 11차).
    /// With `gains` (loudness match), the levels worked out for the new place go in once the old place's tail has
    /// taken its own: set after, the new place started at the old section's level (Codex 12차, 13차). `tap` nil: a
    /// move with no switch. Returns whether the switch was made (no audio for that tap: the move is made all the same).
    @discardableResult
    public func seek(_ seconds: Double, loop range: ClosedRange<Double>?, tap: Int?, gains: [Float]? = nil) -> Bool {
        let f = frame(seconds)
        let new = loopFrames(range)
        let lat = latencyFrames
        let (ok, done) = state.with { s -> (Bool, [RenderState.Tail]) in
            let d = s.takeFinishedTails()
            var ok = false
            if let tap, s.has(tap) { s.switchTo(tap); ok = true }
            let before = s.position
            s.move(to: f, loop: new, latency: lat)
            if let g = gains { s.installGains(g, atOnce: s.position != before) }
            return (ok, d)
        }
        withExtendedLifetime(done) {}   // released after the lock
        return ok
    }

    /// Back at a range (an open marker, from elsewhere) with its loop, and a switch (nil: none), in one step: playback
    /// outside the range moves to its start, judged where the player renders (the cursor shown lags it), and what was
    /// heard fades out at the old place only (Codex 12차). A range too short to loop still moves there (13차). `gains`
    /// as for `seek(_:loop:tap:gains:)`.
    @discardableResult
    public func returnTo(_ range: ClosedRange<Double>, tap: Int?, gains: [Float]? = nil) -> Bool {
        let lo = frame(range.lowerBound), hi = frame(range.upperBound)
        let new = loopFrames(range)
        let lat = latencyFrames
        let (ok, done) = state.with { s -> (Bool, [RenderState.Tail]) in
            let d = s.takeFinishedTails()
            var ok = false
            if let tap, s.has(tap) { s.switchTo(tap); ok = true }
            let before = s.position
            s.returnTo(lo, hi, loop: new, latency: lat)
            if let g = gains { s.installGains(g, atOnce: s.position != before) }
            return (ok, d)
        }
        withExtendedLifetime(done) {}   // released after the lock
        return ok
    }

    private func loopFrames(_ range: ClosedRange<Double>?) -> Range<Int>? {
        range.flatMap { r in r.upperBound - r.lowerBound > 0.02 ? frame(r.lowerBound)..<frame(r.upperBound) : nil }
    }

    /// Switch what is heard (a slot, or `removed(slot)`). Crossfades over 5 ms; false when there is no audio.
    @discardableResult
    public func setActive(_ tap: Int) -> Bool {
        let (ok, done) = state.with { s -> (Bool, [RenderState.Tail]) in
            let d = s.takeFinishedTails()
            guard s.has(tap) else { return (false, d) }
            s.switchTo(tap)
            return (true, d)
        }
        withExtendedLifetime(done) {}   // released after the lock
        return ok
    }

    public var active: Int { state.with { $0.active } }

    /// Whether a crossfade still reads this slot on its way out.
    public func fadesOut(_ slot: Int) -> Bool { state.with { $0.fadeLeft > 0 && Player.uses($0.previous, slot) } }

    /// What is heard was copied to another slot (the same audio): hear it from there. No crossfade, as nothing
    /// changes; a fade already running goes on.
    @discardableResult
    public func moveActive(to tap: Int) -> Bool {
        state.with { s in
            guard s.has(tap) else { return false }
            s.moveActive(to: tap)
            return true
        }
    }

    public func setLoop(_ range: ClosedRange<Double>?) {
        let new = loopFrames(range)
        let lat = latencyFrames
        let done = state.with { s -> [RenderState.Tail] in
            let d = s.takeFinishedTails()
            s.changeLoop(to: new, latency: lat)
            return d
        }
        withExtendedLifetime(done) {}   // released after the lock
    }

    /// A slot's level (loudness match). The slot playing glides to it over a few ms (a step would click); any
    /// other takes it at once.
    public func setGain(_ slot: Int, _ gain: Float) {
        state.with { s in
            guard s.gains[slot] != gain else { return }
            s.gains[slot] = gain
            if slot == s.active {
                s.levelFrom = s.gainNow[slot]   // over the switch fade's length, from the level heard now
                s.levelLeft = s.fadeFrames
            } else {
                s.gainNow[slot] = gain
            }
        }
    }

    // MARK: stems (악기별 듣기)
    /// Suno's twelve parts, the 2-track instrumental and a local split's "other" (engine stems.py PARTS)
    public static let stemCount = 14

    public func setStem(_ i: Int, _ pcm: PCM?) {
        var old: PCM? = pcm
        state.with { swap(&old, &$0.stems[i]) }
        old = nil
    }

    public func stem(_ i: Int) -> PCM? { state.with { $0.stems[i] } }

    /// What is heard becomes `base · tap + Σ coef[i] · stem[i]`. Normal: base 1, all 0. Hearing some parts
    /// (만 듣기, or every part but some for 빼기): base 0, those parts 1. Changes glide over 5 ms.
    /// A removed tap (what a fix took out) is never mixed with stems.
    public func setStemMix(base: Float, coefs: [Float]) {
        state.with { $0.setStemMix(base: base, coefs: coefs) }
    }

    /// Seconds of the audio now leaving the speakers (render position minus output latency).
    public var currentTime: Double {
        let lat = latencyFrames
        let pos = state.with { s in s.playing ? s.heard(latency: lat) : s.position }
        return Double(pos) / sampleRate
    }
}

/// Everything the render thread touches. Guarded by an unfair lock held only for short updates.
final class RenderState {
    /// Audio still sounding from before a pause, a jump, a loop change or new audio in its slot. It goes on as it was
    /// playing, with the audio, levels and stem mix it had (a slot emptied or refilled, a loudness or stem change
    /// meanwhile does not reach it), the blend of the switch it was in the middle of (kept as it was heard: a switch
    /// none of which was heard is its side going out alone) and its loop and seam, while it fades out over the ramp.
    /// A tail of a jump, a loop change, a refill or a switch is part of playback: its weight and the live one's add
    /// up to one (`gain` is its share), so fades that overlap keep the level, and playback's rise after play applies
    /// to it too. A pause's tail is outside playback (`gain` is the level it was heard at): play rises under it.
    struct Tail {
        var pos = 0
        var left = 0
        var gain: Float = 0
        var inPlayback = false
        var cur: (PCM?, Float, PCM?) = (nil, 1, nil)
        var prev: (PCM?, Float, PCM?) = (nil, 1, nil)
        var fadeLeft = 0
        var loop: Range<Int>?
        var seam = 0
        var curStems = false
        var prevStems = false
        var stemPCM: [PCM?] = []
        var stemCoef: [Float] = []
        var stemBase: Float = 1
        var prevStemCoef: [Float] = []
        var prevStemBase: Float = 1
        var holdsAudio: Bool { cur.0 != nil || cur.2 != nil || prev.0 != nil || prev.2 != nil || !stemPCM.isEmpty }
    }

    /// How many tails can sound at once (jumps faster than the ramp, as when dragging the play position).
    static let tailCount = 8

    /// A stretch of the way playback went: from the render frame counted `at`, the frame `anchor` and on round
    /// `loop`. The heard position walks back along these by the output latency.
    struct Segment {
        var loop: Range<Int>?
        var anchor: Int
        var at: Int
    }

    struct S {
        var sources = [PCM?](repeating: nil, count: Player.slotCount)
        var gains = [Float](repeating: 1, count: Player.slotCount)
        /// The level each slot is at: the slot playing glides from `levelFrom` to `gains` over `levelLeft` frames
        /// (a loudness change mid-play must not step); the side going out of a switch keeps `prevGain`.
        var gainNow = [Float](repeating: 1, count: Player.slotCount)
        var levelFrom: Float = 1
        var levelLeft = 0
        var prevGain: Float = 1
        /// The stem mix the side going out of a switch had (an R from a solo lets the live mix glide back meanwhile).
        var prevStemCoef: [Float] = []
        var prevStemBase: Float = 1
        var prevStemsOn = false
        var active = 0
        var previous = 0
        var fadeLeft = 0
        var fadeFrames = 240
        var playing = false
        var position = 0
        var length = 0
        var loop: Range<Int>?
        var stems = [PCM?](repeating: nil, count: Player.stemCount)
        var base: Float = 1, baseTarget: Float = 1
        var coef = [Float](repeating: 0, count: Player.stemCount)
        var coefTarget = [Float](repeating: 0, count: Player.stemCount)
        var stemsActive: Bool { base != 1 || baseTarget != 1 || coef.contains { $0 != 0 } || coefTarget.contains { $0 != 0 } }
        /// How far playback has risen since play (0 to 1 over `rampFrames`). Full by default, so a state set up with
        /// `playing` directly (the tests) plays at once.
        var env: Float = 1
        var rampFrames = 480
        /// Loop seams cross over `seamFrames` (at most a quarter of the loop); a source that ends where it is heard
        /// fades out over its last `endFrames` (0: no fade).
        var seamFrames = 240
        var endFrames = 0
        /// The tails (a fixed array: the render thread only changes its elements in place, never its size).
        var tails = [Tail](repeating: Tail(), count: RenderState.tailCount)
        var tailing: Bool { tails.contains { $0.left > 0 } }
        /// A tail pushed out by a newer one (all slots heard): kept here until the main thread takes it, so its audio
        /// is never released under the lock.
        var evicted: Tail?
        /// Frames playback has rendered (the clock the segments are counted on), and the way it went: a jump or
        /// play starts a new way; a loop changed where playback is adds a stretch, so the audio still queued is
        /// found by the old one (several quick edits keep several).
        var rendered = 0
        var segments: [Segment] = []
        /// Whether the loop wrapped (used only with no segment, e.g. a state set up directly).
        var wrapped = true
        /// Play was pressed before the tap played had audio: where it starts is settled when the audio comes.
        var startPending = false

        /// Play: from silence, rising, when it was stopped (starting mid-sound at full level clicks). Pressed before
        /// any audio is in, it waits for it.
        mutating func start() {
            guard !playing else { return }
            releaseTails()
            env = 0
            cancelFade()   // it rises into the tap chosen alone
            playing = true
            startPending = true
            anchor(position)
            settleStart()
        }

        /// Play pressed: once the tap played has audio, a place past the end means from the start, and the way is
        /// counted from where it starts (a shorter file read first must not move the place asked for, nor a song read
        /// late stop at its end in silence).
        mutating func settleStart() {
            guard playing, startPending, has(active) else { return }
            startPending = false
            // at or past the end of what is heard (not of a longer file loaded too, which would run on in silence)
            if position >= frames(of: active), loop == nil { position = 0 }
            anchor(position)
            snapStemMix()   // nothing heard yet: the mix asked for while it waited, not a glide from the old one
        }

        /// How long a tap runs: its slot, or for a difference the longer of its two sides.
        func frames(of tap: Int) -> Int {
            if tap < Player.slotCount { return sources[tap]?.frames ?? 0 }
            let slot = tap - Player.slotCount
            return max(sources[slot]?.frames ?? 0, sources[Player.reference(of: slot)]?.frames ?? 0)
        }

        mutating func snapStemMix() {
            base = baseTarget
            for i in 0..<Player.stemCount { coef[i] = coefTarget[i] }
        }

        /// The stem mix to glide to. Stopped, or play waiting for its audio, it is at once: nothing is heard, and a
        /// glide left for the first frames would let the old mix through as playback rises.
        mutating func setStemMix(base: Float, coefs: [Float]) {
            baseTarget = base
            for i in 0..<Player.stemCount { coefTarget[i] = i < coefs.count ? coefs[i] : 0 }
            if !playing || startPending { snapStemMix() }
        }

        /// Pause where the listener is; what was playing, tails of playback included, fades out from the render
        /// position meanwhile.
        mutating func pause(latency: Int) {
            guard playing else { return }
            let heardNow = heard(latency: latency)
            startTail(pausing: true)
            releaseTails()
            playing = false
            cancelFade()
            position = heardNow
        }

        /// Tails of playback go on alone, at the level they are heard at (playback stops or rises again from silence).
        mutating func releaseTails() {
            let e = RenderState.shape(env)
            for i in tails.indices where tails[i].inPlayback {
                tails[i].gain *= e
                tails[i].inPlayback = false
            }
        }

        /// Move the play position. While playing, the old place fades out under the new one rising. A move to
        /// where it already is changes nothing (a switch fading in goes on). A move outside the loop ends the loop
        /// here and now, as the app's seek does (the loop's end itself counts as inside, as in the app's closed
        /// range: playback wraps to its head).
        mutating func jump(to frame: Int) {
            guard frame != position else { return }
            if playing { startTail() }
            if let l = loop, frame < l.lowerBound || frame > l.upperBound { loop = nil }
            position = frame
            cancelFade()
            anchor(frame)
        }

        /// A new loop (or none). Playing, what plays now fades out as it played, with the old loop (its seam, its
        /// end), while the new way rises: from the new loop's start when the play position is outside it, else from
        /// the same place. The same loop again changes nothing.
        mutating func changeLoop(to new: Range<Int>?, latency: Int) {
            guard new != loop else { return }
            let target: Int? = new.flatMap { l in position < l.lowerBound || position >= l.upperBound ? l.lowerBound : nil }
            guard playing else {
                loop = new
                if let t = target { position = t; cancelFade(); anchor(t) }
                return
            }
            // a cross-over only when what sounds now changes: a move, or the play position in a seam or near a
            // source's end (where the loop decides the taper). Dragging a looping marker's edge away from the play
            // position changes nothing heard yet, and fades on the same audio would dip
            if target != nil || touchesNow(old: loop, new: new) { startTail() }
            loop = new
            if let t = target {
                position = t
                cancelFade()
            }
            // the audio already queued plays out the old way, then what is rendered from here is heard (from the new
            // loop's start, or the same place): a stretch is added so both are found. A loop edit is not a seek, so
            // the place shown stays on what is heard. Edits at the same render frame are one; stretches whose
            // audio has all been heard go
            if let last = segments.last, last.at == rendered { segments.removeLast() }
            segments.append(Segment(loop: new, anchor: position, at: rendered))
            while segments.count > 1, segments[1].at <= rendered - latency { segments.removeFirst() }
            if segments.count > 64 { segments.removeFirst() }
        }

        /// Whether a loop change alters what is heard next (not only later at the loop's end): the frame read next
        /// differs (a wrap due right now, at the old loop's end), or it is in either loop's seam or near a source's
        /// end, where the loop decides the taper.
        func touchesNow(old: Range<Int>?, new: Range<Int>?) -> Bool {
            func next(_ l: Range<Int>?) -> Int {
                if let l, position >= l.upperBound { return l.lowerBound + seamSpan(l) }
                return position
            }
            let a = next(old)
            if a != next(new) { return true }
            for l in [old, new] {
                if let l, a >= l.upperBound - seamSpan(l), a < l.upperBound { return true }
            }
            guard endFrames > 0 else { return false }
            for src in sources {
                if let f = src?.frames, a >= f - endFrames, a < f { return true }
            }
            return false
        }

        /// A move and its loop in one step: what plays now fades out first, as it was (its loop and seam, its blend);
        /// then the loop and the place change with nothing more to fade. With the new loop put in first, the tail
        /// played the new loop's seam from the old place, an offset copy of its head (Codex 12차). The place asked for
        /// is where the heard position counts from, even when the new loop put playback there.
        mutating func move(to f: Int, loop new: Range<Int>?, latency: Int) {
            let target: Int? = new.flatMap { l in position < l.lowerBound || position >= l.upperBound ? l.lowerBound : nil }
            if playing, f != position || target != nil { startTail() }
            changeLoop(to: new, latency: latency)
            if position == f { anchor(f) } else { jump(to: f) }
        }

        /// Back at the frames lo...hi with their loop: playback outside them moves to their start (the tail of what
        /// plays taken with the old loop first); inside, the loop changes in place. Too short to loop (`new` nil), it
        /// still moves there.
        mutating func returnTo(_ lo: Int, _ hi: Int, loop new: Range<Int>?, latency: Int) {
            if new == nil, position < lo || position > hi {
                move(to: lo, loop: nil, latency: latency)
            } else {
                changeLoop(to: new, latency: latency)
            }
        }

        /// Levels worked out for a new place. After a move (`atOnce`) they are set at once: what played has faded out
        /// as a tail with its own levels, and nothing of the new place is heard yet. So is the side coming in of a
        /// switch none of which was heard (the crossfade is the change). Otherwise the slot playing glides.
        mutating func installGains(_ g: [Float], atOnce: Bool) {
            for i in 0..<min(g.count, Player.slotCount) where gains[i] != g[i] || gainNow[i] != g[i] {
                gains[i] = g[i]
                if atOnce || i != active || (fadeLeft > 0 && fadeLeft == fadeFrames) {
                    gainNow[i] = g[i]
                    if i == active { levelLeft = 0 }
                } else {
                    levelFrom = gainNow[i]
                    levelLeft = fadeFrames
                }
            }
        }

        mutating func anchor(_ frame: Int) {
            segments = [Segment(loop: loop, anchor: frame, at: rendered)]
            wrapped = false
        }

        func seamOfLoop() -> Int {
            if let l = loop { return seamSpan(l) }
            return 0
        }

        /// Switch what is heard. Playing, it crossfades: the side going out keeps the level and stem mix it is heard
        /// at (a loudness or stem change for it now must not step it), the side coming in starts at its own level. A
        /// switch before any of the previous one was rendered replaces it (its side going out stays); one in the
        /// middle of a fade lets the blend heard fade out as a tail while the tap chosen rises. Stopped, it is at
        /// once: nothing is heard, and play rises into the tap chosen alone (a fade left armed would leak the old one).
        mutating func switchTo(_ tap: Int) {
            guard tap != active else { return }
            if playing && fadeLeft > 0 && fadeLeft == fadeFrames {
                active = tap
            } else if playing && fadeLeft == 0 {
                prevGain = active < Player.slotCount ? gainNow[active] : 1
                prevStemCoef = coef.map { $0 }
                prevStemBase = base
                prevStemsOn = stemsActive
                previous = active
                active = tap
                fadeLeft = fadeFrames
            } else {
                if playing { startTail() }
                previous = tap
                active = tap
                fadeLeft = 0
            }
            if tap < Player.slotCount { gainNow[tap] = gains[tap] }
            levelLeft = 0
            settleStart()
        }

        /// What is heard was copied to another slot (the same audio, e.g. a fix moving from the spare slot to its
        /// number key): hear it from there, at the level it is heard at, gliding to the new slot's own.
        mutating func moveActive(to tap: Int) {
            guard tap != active else { return }
            if active < Player.slotCount, tap < Player.slotCount {
                let now = gainNow[active]
                gainNow[tap] = now
                if gains[tap] != now { levelFrom = now; levelLeft = fadeFrames }
            }
            active = tap
            settleStart()
        }

        /// Fade out what plays now from the level it is heard at, as it plays. Its share of playback (what the other
        /// tails of playback leave) goes to the tail, and the live way rises as the tails fade; a pause's tail takes
        /// the level heard instead. With every slot still heard, whichever is fainter makes room: the least heard
        /// tail, or this one (not taken at all).
        mutating func startTail(pausing: Bool = false) {
            let share = max(0, 1 - playbackTailWeight())
            let heard = RenderState.shape(env) * share
            guard heard > 0.001 else { return }     // none of it heard yet: a jump right after another one
            var at = 0, least = Float.infinity
            for i in tails.indices {
                let w = heardNow(tails[i])
                if w < least { least = w; at = i }
            }
            guard least < heard else { return }
            let curStems = stemsActive && active < Player.slotCount
            let goingOut = fadeLeft > 0 && prevStemsOn && previous < Player.slotCount
            let c = parts(active), p = parts(previous)
            let t = Tail(pos: position, left: rampFrames, gain: pausing ? heard : share, inPlayback: !pausing,
                         cur: (c.0, active < Player.slotCount ? gainNow[active] : c.1, c.2),
                         prev: (p.0, previous < Player.slotCount ? prevGain : p.1, p.2),
                         fadeLeft: fadeLeft, loop: loop, seam: seamOfLoop(), curStems: curStems, prevStems: goingOut,
                         // its own copies, made here: storage shared with the live mix would make the render
                         // thread's next stem glide copy it, an allocation there
                         stemPCM: curStems || goingOut ? stems.map { $0 } : [],
                         stemCoef: curStems || goingOut ? coef.map { $0 } : [], stemBase: base,
                         prevStemCoef: goingOut ? prevStemCoef.map { $0 } : [], prevStemBase: prevStemBase)
            if tails[at].left > 0 || tails[at].holdsAudio { evicted = tails[at] }
            tails[at] = t
        }

        /// A tail's weight now: its gain along its fade.
        func weight(_ t: Tail) -> Float {
            t.left > 0 ? t.gain * RenderState.shape(Float(t.left) / Float(max(1, rampFrames))) : 0
        }

        /// How loud a tail is heard now (a tail of playback rises with playback).
        func heardNow(_ t: Tail) -> Float { weight(t) * (t.inPlayback ? RenderState.shape(env) : 1) }

        /// What the tails of playback hold of it now; the live way is heard at the rest.
        func playbackTailWeight() -> Float {
            var sum: Float = 0
            for t in tails where t.inPlayback { sum += weight(t) }
            return sum
        }

        /// The tails that finished (and one pushed out), taken out so their audio is released by the caller outside
        /// the lock: the render thread never releases a mapping.
        mutating func takeFinishedTails() -> [Tail] {
            var done: [Tail] = []
            if let e = evicted { done.append(e); evicted = nil }
            for i in tails.indices where tails[i].left == 0 && tails[i].holdsAudio {
                done.append(tails[i])
                tails[i] = Tail()
            }
            return done
        }

        /// The output device changed and the engine restarts: nothing from before goes on, and it rises again.
        /// Returns the tails for the caller to release outside the lock.
        mutating func rearmAfterRestart() -> [Tail] {
            var gone = tails
            if let e = evicted { gone.append(e); evicted = nil }
            tails = [Tail](repeating: Tail(), count: RenderState.tailCount)
            env = 0
            anchor(position)
            return gone
        }

        /// The seam this loop gets: `seamFrames`, or a quarter of a short loop.
        func seamSpan(_ l: Range<Int>) -> Int { max(0, min(seamFrames, l.count / 4)) }

        mutating func recomputeLength() {
            var m = 0
            for src in sources { if let f = src?.frames, f > m { m = f } }
            length = m
        }
        mutating func cancelFade() { fadeLeft = 0 }

        /// A slot's audio replaced or emptied. Playing, what is heard of it (a card fix made again while it loops, a
        /// fix cleared as its marker closes) fades out as a tail at the same place, under the new audio or the tap
        /// switched to, never as a cut. Stopped, a fade still reading the slot on its way out would mix the old pair's
        /// other half with the new audio (a paused difference resumed into +0.6, Codex), so that fade ends.
        mutating func replaceSource(_ slot: Int, _ pcm: inout PCM?) {
            let replacing = pcm != nil
            if playing, Player.uses(active, slot) || (fadeLeft > 0 && Player.uses(previous, slot)) {
                startTail()
                fadeLeft = 0
            }
            swap(&pcm, &sources[slot])
            if replacing, fadeLeft > 0, Player.uses(previous, slot) { fadeLeft = 0 }
            recomputeLength()
            settleStart()
        }

        func has(_ tap: Int) -> Bool {
            if tap < Player.slotCount { return sources[tap] != nil }
            let slot = tap - Player.slotCount
            return slot > 0 && slot < Player.slotCount && sources[Player.reference(of: slot)] != nil && sources[slot] != nil
        }

        /// The tap as `a * gain - b`: a slot is (source, its gain, nil); removed is (its reference, 1, the slot):
        /// the original minus a candidate, or the 완성본 minus a codec version.
        func parts(_ tap: Int) -> (PCM?, Float, PCM?) {
            if tap < Player.slotCount { return (sources[tap], gains[tap], nil) }
            // a removed tap whose candidate was just cleared is silence, so the switch away fades in
            // instead of jumping from the quiet removed sound to the full original
            // and one whose reference is gone (a 완성본 being replaced) is silence too, not the slot upside down
            let slot = tap - Player.slotCount
            guard let cand = sources[slot], let ref = sources[Player.reference(of: slot)] else { return (nil, 1, nil) }
            return (ref, 1, cand)
        }

        /// The frame now audible: `latency` frames back along the way playback went. Before the first stretch's
        /// start is heard it is that stretch's place (what sounds is still from before a jump).
        func heard(latency: Int) -> Int {
            guard let first = segments.first else { return heardWithoutAnchor(latency) }
            let due = rendered - latency
            guard due >= first.at else { return RenderState.S.along(first.anchor, -1, first.loop, seamFrames) }
            let seg = segments.last { $0.at <= due } ?? first
            return RenderState.S.along(seg.anchor, due - seg.at, seg.loop, seamFrames)
        }

        /// The frame `done` frames along from the anchor `a0` (the anchor itself while `done` is below zero). An
        /// anchor at or past the loop's end means the loop's head, as the render wraps it; from there on to the
        /// loop's end, then round it from its start plus the head the seam played.
        static func along(_ a0: Int, _ done: Int, _ loop: Range<Int>?, _ seamFrames: Int) -> Int {
            var skip = 0
            if let l = loop { skip = max(0, min(seamFrames, l.count / 4)) }
            var a = a0
            if let l = loop, a >= l.upperBound { a = l.lowerBound + skip }
            guard done >= 0 else { return a }
            guard let l = loop, a < l.upperBound else { return max(0, a + done) }
            let first = l.upperBound - a
            if done < first { return a + done }
            let base = l.lowerBound + skip, cycle = l.count - skip
            return cycle > 0 ? base + (done - first) % cycle : l.lowerBound
        }

        /// The same without a stretch to count from: back from the render position, round the loop once it wrapped.
        private func heardWithoutAnchor(_ latency: Int) -> Int {
            let p = position - latency
            if let l = loop, wrapped {
                let skip = seamSpan(l)
                let base = l.lowerBound + skip, cycle = l.count - skip
                if p < base, cycle > 0 {
                    let k = (p - base) % cycle
                    return base + (k < 0 ? k + cycle : k)
                }
            }
            return max(0, p)
        }
    }

    private var lock = os_unfair_lock()
    private var s = S()

    var fadeFrames: Int {
        get { with { $0.fadeFrames } }
        set { with { $0.fadeFrames = newValue } }
    }

    @discardableResult
    func with<T>(_ body: (inout S) -> T) -> T {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return body(&s)
    }

    /// 0 to 1 with no corner at either end (smoothstep). A fade by it and its mirror add up to 1.
    @inline(__always)
    static func shape(_ t: Float) -> Float {
        let x = max(0, min(1, t))
        return x * x * (3 - 2 * x)
    }

    @inline(__always)
    private static func raw(_ src: PCM?, _ frame: Int, _ ch: Int) -> Float {
        guard let p = src, frame >= 0, frame < p.frames else { return 0 }
        return p.sample(frame, ch)
    }

    /// How much of a source is heard near its end: it fades to silence over its last `end` frames, unless it runs
    /// to the loop's end or past it (`loopEnd`), where the seam already crosses into the loop's start.
    @inline(__always)
    private static func taper(_ frames: Int, _ frame: Int, _ end: Int, _ loopEnd: Int) -> Float {
        let left = frames - frame
        return end > 0 && left < end && frames < loopEnd ? shape(Float(left) / Float(end)) : 1
    }

    @inline(__always)
    private static func value(_ src: PCM?, _ frame: Int, _ ch: Int, _ end: Int, _ loopEnd: Int) -> Float {
        guard let p = src, frame >= 0, frame < p.frames else { return 0 }
        return p.sample(frame, ch) * taper(p.frames, frame, end, loopEnd)
    }

    /// A tap's sample. A difference is the two sides subtracted first and faded after (where they match it stays
    /// silent): it fades out where the shorter side ends, then the rest of the longer one rises in from silence
    /// and fades out at its own end.
    @inline(__always)
    private static func tapValue(_ t: (PCM?, Float, PCM?), _ frame: Int, _ ch: Int, _ end: Int, _ loopEnd: Int) -> Float {
        guard let b = t.2 else { return value(t.0, frame, ch, end, loopEnd) * t.1 }
        let fa = t.0?.frames ?? 0, shared = min(fa, b.frames)
        let d = raw(t.0, frame, ch) * t.1 - raw(b, frame, ch)
        guard end > 0 else { return d }
        if frame < shared { return d * taper(shared, frame, end, loopEnd) }
        return d * shape(Float(frame - shared + 1) / Float(end)) * taper(max(fa, b.frames), frame, end, loopEnd)
    }

    func render(_ n: Int, _ out: UnsafeMutableAudioBufferListPointer) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let chans = out.count
        // a tail owns its audio: it finishes even when every live source is gone. Play pressed before any audio is
        // in waits (silent) for it.
        guard (s.playing && s.length > 0 && s.has(s.active)) || s.tailing else {
            for b in out { memset(b.mData, 0, Int(b.mDataByteSize)) }
            return
        }
        // no allocation on the render thread: at most two output channels
        let p0 = out[0].mData!.assumingMemoryBound(to: Float.self)
        let p1 = chans > 1 ? out[1].mData!.assumingMemoryBound(to: Float.self) : p0
        let F = max(1, s.fadeFrames), E = s.endFrames, R = max(1, s.rampFrames)
        let loop = s.loop
        let seam = s.seamOfLoop()
        // stems mix into each side of a switch that is a slot (a removed tap is heard as it is); the side going out
        // keeps the mix it had through the fade, decided at the switch
        let curStems = s.stemsActive && s.active < Player.slotCount
        let prevStems = s.prevStemsOn && s.previous < Player.slotCount
        // the live mix moves to its targets whatever is heard (during R too): a slot heard again then has the mix asked
        // for, not an old solo
        let stemsGliding = s.stemsActive
        // the slot playing at its gliding level; the side going out at the level it had
        let slotTap = s.active < Player.slotCount ? s.active : -1
        let target: Float = slotTap >= 0 ? s.gains[slotTap] : 1
        var level: Float = slotTap >= 0 ? s.gainNow[slotTap] : 1
        var cur = s.parts(s.active)
        var prev = s.parts(s.previous)
        if s.previous < Player.slotCount { prev.1 = s.prevGain }
        let step = 1 / Float(F)
        let rise = 1 / Float(R)
        @inline(__always) func glide(_ v: inout Float, _ t: Float) {
            if v < t { v = min(t, v + step) } else if v > t { v = max(t, v - step) }
        }
        func glideStems() {
            glide(&s.base, s.baseTarget)
            for k in 0..<Player.stemCount where s.coef[k] != s.coefTarget[k] { glide(&s.coef[k], s.coefTarget[k]) }
        }
        /// What a voice gives at `pos` on channel `c`: each side of its switch (blended by `fade`), crossing into its
        /// loop's head over the seam, with its stem mix added to the side that is a slot.
        @inline(__always) func mixed(_ cur: (PCM?, Float, PCM?), _ prev: (PCM?, Float, PCM?),
                                   _ curStems: Bool, _ prevStems: Bool, _ loop: Range<Int>?, _ seam: Int,
                                   _ stemPCM: borrowing [PCM?], _ stemCoef: borrowing [Float], _ stemBase: Float,
                                   _ prevStemCoef: borrowing [Float], _ prevStemBase: Float,
                                   _ pos: Int, _ c: Int, _ fade: Float) -> Float {
            let loopEnd = loop?.upperBound ?? Int.max
            var sm: Float = 0, sf = 0
            if let l = loop, seam > 0, pos >= l.upperBound - seam, pos < l.upperBound {
                let k = pos - (l.upperBound - seam)
                sm = Self.shape(Float(k + 1) / Float(seam + 1))
                sf = l.lowerBound + k
            }
            @inline(__always) func tap(_ t: (PCM?, Float, PCM?)) -> Float {
                let x = Self.tapValue(t, pos, c, E, loopEnd)
                return sm > 0 ? x * (1 - sm) + Self.tapValue(t, sf, c, E, loopEnd) * sm : x
            }
            let usePrev = fade > 0 && prevStems
            let useStems = curStems || usePrev
            @inline(__always) func stemSum(_ coefs: borrowing [Float]) -> Float {
                var sum: Float = 0
                for k in 0..<min(stemPCM.count, coefs.count) where coefs[k] != 0 {
                    var st = Self.value(stemPCM[k], pos, c, E, loopEnd)
                    if sm > 0 { st = st * (1 - sm) + Self.value(stemPCM[k], sf, c, E, loopEnd) * sm }
                    sum += coefs[k] * st
                }
                return sum
            }
            var x = tap(cur)
            if curStems { x = stemBase * x + stemSum(stemCoef) }
            if fade > 0 {
                var px = tap(prev)
                // the side going out with the stem mix it had (empty: the live one)
                if prevStems {
                    px = prevStemCoef.isEmpty ? stemBase * px + stemSum(stemCoef) : prevStemBase * px + stemSum(prevStemCoef)
                }
                x = x * (1 - fade) + px * fade
            }
            return useStems ? max(-1, min(1, x)) : x   // level-matched stems added up can pass full scale
        }
        /// One frame of a tail added into (o0, o1): it goes on round its loop with the blend it had, fading; a tail of
        /// playback rises with it (`e`). Returns what it holds of playback.
        @inline(__always) func tailFrame(_ t: inout Tail, _ e: Float, _ o0: inout Float, _ o1: inout Float) -> Float {
            if let l = t.loop, t.pos >= l.upperBound { t.pos = l.lowerBound + t.seam }
            let w = t.gain * Self.shape(Float(t.left) / Float(R))
            let heard = t.inPlayback ? w * e : w
            let fade: Float = t.fadeLeft > 0 ? Float(t.fadeLeft) / Float(F) : 0
            o0 += mixed(t.cur, t.prev, t.curStems, t.prevStems, t.loop, t.seam, t.stemPCM, t.stemCoef, t.stemBase,
                        t.prevStemCoef, t.prevStemBase, t.pos, 0, fade) * heard
            if chans > 1 {
                o1 += mixed(t.cur, t.prev, t.curStems, t.prevStems, t.loop, t.seam, t.stemPCM, t.stemCoef, t.stemBase,
                            t.prevStemCoef, t.prevStemBase, t.pos, 1, fade) * heard
            }
            t.left -= 1
            t.pos += 1
            return t.inPlayback ? w : 0
        }
        let tailing = s.tailing
        let canPlay = s.has(s.active)
        let liveStems = s.stems
        let livePrevStemCoef = s.prevStemCoef
        for i in 0..<n {
            var o0: Float = 0, o1: Float = 0
            let e: Float = s.env < 1 ? Self.shape(s.env) : 1
            var held: Float = 0
            if tailing {
                for k in 0..<RenderState.tailCount where s.tails[k].left > 0 {
                    held += tailFrame(&s.tails[k], e, &o0, &o1)
                }
            }
            if s.playing && s.length > 0 && canPlay {
                if let l = loop, s.position >= l.upperBound {
                    s.position = l.lowerBound + seam   // the seam below already played the loop's head under the tail
                    s.wrapped = true
                }
                if loop == nil, s.position >= s.length {
                    s.playing = false   // every source has faded out over its last frames
                } else {
                    if slotTap >= 0 {
                        if s.levelLeft > 0 {
                            level = target + (s.levelFrom - target) * Float(s.levelLeft) / Float(F)
                            s.levelLeft -= 1
                        } else {
                            level = target
                        }
                        cur.1 = level
                    }
                    let fade: Float = s.fadeLeft > 0 ? Float(s.fadeLeft) / Float(F) : 0
                    let g: Float = e * max(0, 1 - held)
                    o0 += mixed(cur, prev, curStems, prevStems, loop, seam, liveStems, s.coef, s.base,
                                livePrevStemCoef, s.prevStemBase, s.position, 0, fade) * g
                    if chans > 1 {
                        o1 += mixed(cur, prev, curStems, prevStems, loop, seam, liveStems, s.coef, s.base,
                                    livePrevStemCoef, s.prevStemBase, s.position, 1, fade) * g
                    }
                    if stemsGliding { glideStems() }
                    if s.fadeLeft > 0 { s.fadeLeft -= 1 }
                    if s.env < 1 { s.env = min(1, s.env + rise) }
                    s.rendered += 1
                    s.position += 1
                }
            }
            p0[i] = o0
            if chans > 1 { p1[i] = o1 }
        }
        if slotTap >= 0 { s.gainNow[slotTap] = level }
    }
}
