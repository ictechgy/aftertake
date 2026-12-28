import Foundation

extension AppModel {
    // MARK: transport

    func tick() {
        guard let p = player else { return }
        let playing = p.isPlaying
        if playing { cursor = p.currentTime }
        if playing != isPlaying {
            isPlaying = playing
            if !playing { cursor = p.currentTime; scheduleSession() }
        }
    }

    func togglePlay() {
        guard let p = player else { return }
        spareListen = nil
        if p.isPlaying {
            p.pause()
            cursor = p.currentTime
            isPlaying = false
            scheduleSession()
        } else {
            applyLoop()
            if !looping { p.seek(cursor) }
            p.play()
            isPlaying = true
            hasPlayedCurrentSong = true
        }
    }

    func stop() {
        spareListen = nil
        player?.pause()
        isPlaying = false
    }

    func seek(_ t: Double) {
        let heard = [activeSlot, Player.reference(of: activeSlot)].compactMap { player?.source($0)?.duration }.max() ?? 0
        let c = max(0, min(t, max(duration, player?.source(0)?.duration ?? 0, heard)))
        cursor = c
        // a move outside the loop ends it. The player gets the place and the loop in one step (applyLoop leaves
        // it alone meanwhile): a render between the two could wrap the place into the old loop, or stop at the end
        // of an old loop that ran to the song's end
        seekingWithLoop = true
        if looping, let r = loopRange, !r.contains(c) {
            looping = false
            adHocLoopRange = nil
        } else if let ad = adHocLoopRange, !ad.contains(c) {
            adHocLoopRange = nil
        }
        seekingWithLoop = false
        // the loudness-match levels for there go in with the move (after it, the new place started at the old level)
        let g = loudnessMatch ? computeGains() : nil
        player?.seek(c, loop: looping ? loopRange : nil, tap: nil, gains: g)
        if let g { applyGains(g) }
        scheduleSession()
    }

    func moving(_ move: PendingMove, _ body: () -> Void) {
        moveWithSwitch = move
        let held = seekingWithLoop
        seekingWithLoop = true
        body()
        seekingWithLoop = held
        if let m = moveWithSwitch {
            moveWithSwitch = nil
            let g = loudnessMatch ? computeGains() : nil
            switch m {
            case let .to(at, loop): player?.seek(at, loop: loop, tap: nil, gains: g)
            case let .back(range): player?.returnTo(range, tap: nil, gains: g)
            }
            if let g { applyGains(g) }   // the player has them: what is shown
        }
    }

    /// Play when the player is stopped (its own state: the one shown follows it a tick later, so a song that ended a
    /// moment ago still shows playing, 14차).
    func playIfStopped() {
        if !(player?.isPlaying ?? false) { togglePlay() }
    }

    /// Switch to a slot (0 = original). In removed mode a fixed version's slot plays what it took out;
    /// going back to the original ends removed mode.
    func setActive(_ slot: Int) {
        // a newer choice: a fix still loading (into the spare slot, or one waited for) does not take over when it is in
        spareListen = nil
        autoListen = nil
        guard let p = player else { return }
        if slot != 0 && !loadedSlots.contains(slot) {
            status = slot == Player.masterSlot ? String(localized: "완성본이 아직 없어요")
                : Player.isCodec(slot) ? String(localized: "코덱 미리듣기를 읽는 중이에요")
                : candidate(slot: slot).flatMap { number(of: $0) }.map { String(localized: "\($0)번 수정본을 읽는 중이에요") }
                    ?? String(localized: "수정본이 없어요")
            return
        }
        if Player.isCodec(slot), !codecReady(slot) { status = codecWait(slot); return }
        if slot == 0 || slot == Player.masterSlot { hearingRemoved = false }
        let tap = hearingRemoved ? Player.removed(slot) : slot
        let switched: Bool
        if let m = moveWithSwitch {
            moveWithSwitch = nil   // the move waiting for this switch goes with it, in one step
            let g = loudnessMatch ? computeGains() : nil
            switch m {
            case let .to(at, loop): switched = p.seek(at, loop: loop, tap: tap, gains: g)
            case let .back(range): switched = p.returnTo(range, tap: tap, gains: g)
            }
        } else {
            switched = p.setActive(tap)
        }
        if switched {
            activeSlot = slot
            // a codec version pairs with the 완성본 (` flips between them); it is not "the last fixed version"
            if Player.isCodec(slot) { codecPartner = slot } else if slot != Player.masterSlot { codecPartner = nil }
            if slot == Player.masterSlot { lastHeard = .master }
            else if slot != 0, !Player.isCodec(slot), let id = slotCandidate[slot] { lastHeard = .fix(id) }
            if slot != 0, !soloStems.isEmpty || !mutedStems.isEmpty {
                // a solo or mute plays the original's stems instead of what is heard, so no fixed version would
                // be heard at all: going to one means hearing it
                hearAllStems()
                status = String(localized: "수정본을 들으려고 솔로·뮤트를 풀었어요")
            }
            applyGains()
            scheduleSession()
        } else {
            // the player did not switch: say what it still plays (a difference tap or not)
            hearingRemoved = p.active >= Player.slotCount
        }
    }

    /// R: between a fixed version and what it took out. From the original, opens the last fixed version's.
    func toggleRemoved() {
        // from the original at an open marker: what this marker's fix took out, never another marker's (Grok)
        if codecPair == nil, activeSlot == 0, lastHeard != .master, let m = selectedMark {
            guard let c = abCandidate(at: m) else { status = String(localized: "이 마커에는 아직 수정본이 없어요"); return }
            if hear(c, at: m.id, removed: true) {
                status = String(localized: "차이 듣기: 목소리나 악기가 들리면 너무 강하게 수정한 거예요")
            }
            return
        }
        // from the original with no marker open: what the fix heard last took out, wherever it is now (the fix `
        // plays; its slot may hold another marker's fix since the keys were refilled)
        if codecPair == nil, activeSlot == 0, selectedMark == nil, let c = lastFix {
            if hear(c, at: nil, removed: true) {
                status = String(localized: "차이 듣기: 목소리나 악기가 들리면 너무 강하게 수정한 거예요")
            }
            return
        }
        // the 완성본 heard against a codec version: R hears what that codec changed
        let slot = codecPair ?? (activeSlot != 0 ? activeSlot : (lastSlot ?? firstSlot))
        if slot == Player.masterSlot {
            status = String(localized: "완성본은 음량과 곡 전체 처리가 달라 차이 듣기를 하지 않아요")
            return
        }
        guard let slot, loadedSlots.contains(slot) else { status = String(localized: "수정본이 없어요"); return }
        if Player.isCodec(slot), !codecReady(slot) { status = codecWait(slot); return }
        hearingRemoved.toggle()
        setActive(slot)
        guard hearingRemoved else { return }
        status = Player.isCodec(slot)
            // a codec keeps how each band sounds, not the waveform: the whole song is always faintly there
            ? String(localized: "차이 듣기: 완성본과 압축본의 차이예요. 곡 전체가 희미하게 들리는 건 정상이고, 음악과 함께 들으면 작게 느껴질 수 있어요")
            : String(localized: "차이 듣기: 목소리나 악기가 들리면 너무 강하게 수정한 거예요")
    }

    /// `: original <-> the last candidate heard; a codec version <-> the 완성본 while one is paired.
    func toggleAB() {
        if let c = codecPair {
            if activeSlot == c { setActive(Player.masterSlot) }
            else if codecReady(c) { setActive(c) }
            else { status = codecWait(c) }
            return
        }
        if activeSlot != 0 { setActive(0); return }
        if lastHeard == .master, loadedSlots.contains(Player.masterSlot) { setActive(Player.masterSlot); return }   // the 완성본 pair
        if let m = selectedMark {
            // another marker's fix sounds like the original here: with none of its own, stay (Grok)
            guard let c = abCandidate(at: m) else { status = String(localized: "이 마커에는 아직 수정본이 없어요"); return }
            hear(c, at: m.id, removed: false)
            return
        }
        // no marker open: the fix heard last, wherever it is now
        if let c = lastFix { hear(c, at: nil, removed: false); return }
        if let s = otherSlot { setActive(s) }
        else if !candidates.isEmpty { status = String(localized: "마커를 열면 그 마커의 수정본과 비교해요") }   // fixes count per marker
    }

    /// ` and R on a fix: switch to it, wait for one whose number key is still loading, or load one without a key
    /// into the spare slot (it plays once it is in). True when it switched now.
    @discardableResult private func hear(_ c: Candidate, at markID: String?, removed: Bool) -> Bool {
        if let s = playSlot(of: c), loadedSlots.contains(s) {
            hearingRemoved = removed
            setActive(s)
            return true
        }
        if let s = playSlot(of: c), s != Player.spareSlot {
            readAgain(c)
            spareListen = nil   // a newer choice: a keyless row still loading into the spare slot does not take over
            status = String(localized: "\(number(of: c) ?? s)번 수정본을 읽는 중이에요")
            autoListen = (s, markID, c.id, removed, false)
        } else {
            listen(to: c, at: markID, removed: removed, focus: false)
        }
        return false
    }

    /// The fixed version a player slot holds (or is loading): a number key's, or the spare slot's.
    func candidate(slot: Int) -> Candidate? {
        slotCandidate[slot].flatMap { id in candidates.first { $0.id == id } }
    }

    /// Where a fixed version plays: the number key's slot holding it, or the spare slot while it is there.
    func playSlot(of c: Candidate) -> Int? {
        slotCandidate.filter { $0.key <= Player.spareSlot && $0.value == c.id }.map(\.key).min()
    }

    /// A fix's number: counted from 1 within its marker (fixes without a marker on their own), never changed.
    /// The stored one, else the number the engine's backfill gives it (CandidatesFile.numbers).
    func number(of c: Candidate) -> Int? { c.storedNumber ?? numbers[c.id] }

    /// The digit that plays a fix: its number, when it belongs to the open marker and is 1-9.
    func key(of c: Candidate) -> Int? {
        guard let open = selectedMark?.id, c.mark_id == open, let n = number(of: c), (1...9).contains(n) else { return nil }
        return n
    }

    /// The key cap of a listen row: 0 for the original, a fix's key on its marker's page; the list of fixes
    /// without a marker (`markID` nil) shows none.
    func rowKey(_ c: Candidate?, at markID: String?) -> Int? {
        guard markID != nil else { return nil }
        guard let c else { return 0 }
        return key(of: c)
    }

    /// The open marker's fix with this number.
    func fix(number n: Int, at markID: String) -> Candidate? {
        candidates.first { $0.mark_id == markID && number(of: $0) == n }
    }

    /// 0-9 on the timeline. 0: the original. 1-9: the open marker's fix with that number, now when it is loaded,
    /// else as soon as it is (fix numbers count per marker, so with no marker open they play nothing).
    func pressDigit(_ d: Int) {
        guard d != 0 else { setActive(0); return }
        guard let m = selectedMark else {
            let hint = String(localized: "마커를 열면 숫자 키로 그 마커의 수정본을 들어요")
            if status != hint { status = hint }
            return
        }
        guard let c = fix(number: d, at: m.id) else { status = String(localized: "\(d)번 수정본이 없어요"); return }
        if let s = playSlot(of: c), loadedSlots.contains(s) { setActive(s); return }
        if slotOwner != m.id { fillSlots(for: m.id) }   // not filled for this marker yet (opened another way)
        readAgain(c)                                    // its read failed: not a wait for nothing
        guard let s = playSlot(of: c) else { return }
        spareListen = nil   // a newer choice
        status = String(localized: "\(d)번 수정본을 읽는 중이에요")
        autoListen = (s, m.id, c.id, hearingRemoved && activeSlot != 0, false)
    }

    var activeLabel: String {
        guard activeSlot != 0 else { return String(localized: "원본") }
        if activeSlot == Player.masterSlot { return String(localized: "완성본") }
        if let v = codecVersion(slot: activeSlot) {
            return hearingRemoved ? String(localized: "차이: \(Self.codecName(v))") : Self.codecName(v)
        }
        // no number: fix numbers count per marker (session.json's active_source says which one)
        let name = candidate(slot: activeSlot).map(title(of:)) ?? ""
        return hearingRemoved ? String(localized: "차이: \(name)") : name
    }

    /// The range the top bar spells out: the selection (also while dragging), else the open marker.
    var shownRange: (marker: Int?, range: ClosedRange<Double>)? {
        if let s = selection, s.upperBound - s.lowerBound > 0.005 { return (nil, s) }
        if let m = selectedMark { return (number(of: m), m.start...m.end) }
        return nil
    }

    /// What the top bar shows: while looping, the range that really repeats (as the ruler's tag does), else shownRange.
    var readoutRange: (marker: Int?, range: ClosedRange<Double>)? {
        guard looping, let r = loopRange else { return shownRange }
        let fromSelection = selection.map { $0.upperBound - $0.lowerBound > 0.02 } ?? false
        return (fromSelection ? nil : selectedMark.map { number(of: $0) }, r)
    }

    /// Default centered temporary loop window (seconds) created when `구간 반복` / `L` is pressed with no selection or mark.
    static let adHocLoopSeconds: Double = 4.0

    /// The range to repeat: explicit selection, else the open marker (clamped to song bounds), else temporary `adHocLoopRange`.
    var loopRange: ClosedRange<Double>? {
        if let s = selection, s.upperBound - s.lowerBound > 0.02 { return s }
        if let m = selectedMark {
            if m.isPoint {
                let lo = max(0, m.start - 0.2)
                let hi = duration > 0 ? min(duration, m.start + 0.2) : (m.start + 0.2)
                return hi > lo ? lo...hi : nil
            }
            // Only what is heard widens when padShortLoop is on: the marker and its fix keep their span
            if padShortLoop, m.end - m.start < Self.easyLoop {
                let pad = (Self.easyLoop - (m.end - m.start)) / 2
                let lo = max(0, m.start - pad)
                return lo...(duration > 0 ? min(duration, m.end + pad) : m.end + pad)
            }
            return m.start...m.end
        }
        if let ad = adHocLoopRange {
            let lo = max(0, ad.lowerBound)
            let hi = duration > 0 ? min(duration, ad.upperBound) : ad.upperBound
            if hi - lo > 0.02 { return lo...hi }
        }
        return nil
    }

    var canToggleLoopPadding: Bool {
        guard !(selection.map { $0.upperBound - $0.lowerBound > 0.02 } ?? false),
              let m = selectedMark, !m.isPoint else { return false }
        return m.end - m.start < Self.easyLoop
    }

    func toggleLoopPadding() {
        padShortLoop.toggle()
    }

    func setLoopingByUser(_ on: Bool) {
        if on {
            let hasExplicitRange = (selection.map { $0.upperBound - $0.lowerBound > 0.02 } ?? false) || selectedMark != nil
            if !hasExplicitRange {
                let songDur = max(duration, player?.source(0)?.duration ?? 0)
                if songDur > 0.02 {
                    let d = min(Self.adHocLoopSeconds, songDur)
                    let a = min(max(0, cursor - d / 2), max(0, songDur - d))
                    adHocLoopRange = a...(a + d)
                    status = String(localized: "지금 위치 앞뒤 2초를 반복해요 · 눈금 줄을 끌면 구간을 바꿔요")
                } else {
                    status = String(localized: "반복할 구간이 너무 짧아요")
                    return
                }
            }
            guard let r = loopRange, r.upperBound - r.lowerBound > 0.02 else {
                status = String(localized: "반복할 구간이 너무 짧아요")
                return
            }
            userDisabledLoop = false
            looping = true
        } else {
            adHocLoopRange = nil
            userDisabledLoop = true
            looping = false
        }
    }

    func toggleLoopingByUser() {
        setLoopingByUser(!looping)
    }

    func applyLoop() {
        guard !seekingWithLoop else { return }
        if looping, loopRange == nil {
            looping = false
            return
        }
        guard let p = player else { return }
        if looping, let r = loopRange {
            p.setLoop(r)
            if !p.isPlaying, !r.contains(cursor) { p.seek(r.lowerBound); cursor = r.lowerBound }
        } else {
            p.setLoop(nil)
        }
        applyGains()
    }

    /// With loudness match on, every candidate is scaled so its RMS over the loop (or around the cursor)
    /// equals the original's, so a quieter fix does not lose the comparison for being quieter.
    func applyGains(_ worked: [Float]? = nil) {
        guard let p = player else { return }
        let gains = worked ?? computeGains()
        for s in 0..<Player.slotCount { p.setGain(s, gains[s]) }
        if gains != appliedGains { appliedGains = gains }
    }

    /// Comparison loudness window: short loops (< `easyLoop` = 3.0 s) expand centered to 3.0 s clamped to song bounds
    /// so a 180 ms edit does not skew the loudness-match gain; longer loops and the no-loop ±2 s fallback stay as before.
    static func loudnessReferenceRange(loopRange: ClosedRange<Double>?, cursor: Double, duration: Double) -> ClosedRange<Double> {
        let win = Self.easyLoop
        let dur = duration.isFinite && duration > 0 ? duration : 0
        let safeCursor: Double = {
            guard cursor.isFinite else { return 0 }
            let c = max(0, cursor)
            return dur > 0 ? min(dur, c) : c
        }()
        let validLoop = loopRange.flatMap { r -> ClosedRange<Double>? in
            guard r.lowerBound.isFinite, r.upperBound.isFinite else { return nil }
            let lo = max(0, r.lowerBound), hi = max(lo, r.upperBound)
            if dur > 0 {
                let cLo = min(dur, lo), cHi = min(dur, max(cLo, hi))
                return cLo...cHi
            }
            return lo...hi
        }
        guard let r = validLoop else {
            let lo = max(0, safeCursor - 2)
            let hi = dur > 0 ? min(dur, safeCursor + 2) : (safeCursor + 2)
            return lo...max(lo, hi)
        }
        if r.upperBound - r.lowerBound >= win { return r }
        let mid = (r.lowerBound + r.upperBound) / 2
        if dur > 0 {
            if dur <= win { return 0...dur }
            var a = mid - win / 2
            var b = mid + win / 2
            if a < 0 {
                b = min(dur, b - a)
                a = 0
            }
            if b > dur {
                a = max(0, a - (b - dur))
                b = dur
            }
            return a...b
        }
        let a = max(0, mid - win / 2)
        return a...(a + win)
    }

    /// The loudness-match levels for where it is now (the loop, else around the cursor); all 1 when it is off.
    private func computeGains() -> [Float] {
        var gains = [Float](repeating: 1, count: Player.slotCount)
        guard loudnessMatch, let p = player, let orig = p.source(0) else { return gains }
        let songDur = max(duration, orig.duration)
        let r = Self.loudnessReferenceRange(loopRange: loopRange, cursor: cursor, duration: songDur)
        guard r.lowerBound.isFinite, r.upperBound.isFinite, orig.sampleRate.isFinite, orig.sampleRate > 0 else { return gains }
        let maxFrames = Double(max(0, orig.frames))
        let a = Int(min(maxFrames, max(0, r.lowerBound * orig.sampleRate)))
        let b = Int(min(maxFrames, max(Double(a), r.upperBound * orig.sampleRate)))
        let ro = orig.rms(a, b)
        for s in 1..<Player.slotCount where !Player.isCodec(s) {
            guard let c = p.source(s) else { continue }
            let rc = c.rms(a, b)
            guard rc > 1e-6, ro > 1e-6 else { continue }
            gains[s] = Float(min(4, max(0.25, ro / rc)))   // ±12 dB
        }
        // a codec version plays at the 완성본's gain, so a level the codec itself moved is still heard
        for s in Player.codecSlots { gains[s] = gains[Player.masterSlot] }
        return gains
    }

    var gainNote: String? {
        guard loudnessMatch, activeSlot != 0, !hearingRemoved else { return nil }
        return String(format: "%+.1f dB", 20 * log10(Double(appliedGains[activeSlot])))
    }

    /// A plain click on the timeline: move there. The selected mark stays open on the right
    /// (only a new drag or Esc closes it), so moving the playhead does not lose the work in progress.
    func clickTo(_ t: Double) {
        selection = nil
        markFocused = false
        seek(t)
        selectionChanged()
    }

    func selectionChanged() {
        if looping { applyLoop() } else if loudnessMatch { applyGains() }
        scheduleSession()
    }
}
