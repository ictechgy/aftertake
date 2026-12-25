import Foundation

extension AppModel {
    // MARK: 처리 카드

    /// The cards a mark starts with (the engine's default_chain): its kind, length and band decide which are
    /// on, its 고칠 세기 how strong.
    static func defaultChain(for m: Mark) -> [ChainCard] {
        let amt: Double = m.amount == .soft ? 0.3 : m.amount == .hard ? 0.8 : 0.5
        // the broad cards start gentler (the engine's START)
        let start: [CardKind: Double] = [.declick: 1.0, .tonal: 0.5, .attenuate: 1.0, .denoise: 0.6, .deess: 1.0,
                                         .deshimmer: 0.6, .eq: 0.6, .dyneq: 0.6, .warmth: 0.5, .pitch: 0.75]
        var on: Set<CardKind> = []
        if m.kind == .noise {
            if m.isPoint || m.end - m.start < 0.3 { on = [.declick] }   // a short sound, inside the band if any
            else if m.band != nil { on = [.deshimmer, .eq] }
            else { on = [.denoise] }
        }
        return CardKind.allCases.map {
            var c = ChainCard(kind: $0.rawValue, on: on.contains($0), amount: (amt * (start[$0] ?? 1) * 100).rounded() / 100)
            if $0 == .pitch { c.cents = 0; c.shift_ms = 0 }     // off, and moving nothing until the user sets it
            return c
        }
    }

    /// A card a stored chain does not have (an older file, or a card added since): off, at its usual strength.
    static func missingCard(_ k: CardKind) -> ChainCard {
        k == .pitch ? ChainCard(kind: k.rawValue, on: false, amount: 0.75, cents: 0, shift_ms: 0)
                    : ChainCard(kind: k.rawValue, on: false, amount: 0.5)
    }

    /// Every card, in the engine's order (음정/박자 last).
    func cards(for m: Mark) -> [ChainCard] {
        let mine = m.chain ?? Self.defaultChain(for: m)
        return CardKind.allCases.map { k in mine.first { $0.kind == k.rawValue } ?? Self.missingCard(k) }
    }

    /// The user's own card render for a mark, if made.
    func cardCandidate(for markID: String) -> Candidate? { candidates.first { $0.id == "cards-\(markID)" } }

    /// Change one card. `render` false while a slider is being dragged; true on release or a switch. 음정/박자's
    /// move is kept in the engine's range: `cents` ±200, `shiftMs` ±120 (to 0.1).
    func setCard(_ markID: String, _ kind: CardKind, on: Bool? = nil, amount: Double? = nil,
                 cents: Double? = nil, shiftMs: Double? = nil, formant: Bool? = nil, render: Bool = true) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        var chain = cards(for: m)
        guard let i = chain.firstIndex(where: { $0.kind == kind.rawValue }) else { return }
        if let on { chain[i].on = on }
        if let amount, amount.isFinite { chain[i].amount = (min(1, max(0, amount)) * 100).rounded() / 100 }
        if let cents, cents.isFinite { chain[i].cents = (min(200, max(-200, cents)) * 10).rounded() / 10 }
        if let shiftMs, shiftMs.isFinite { chain[i].shift_ms = (min(120, max(-120, shiftMs)) * 10).rounded() / 10 }
        if let formant { chain[i].formant = formant }
        if m.chosen_candidate_id == "cards-\(markID)" { staleChosenMarks.insert(markID) }
        strengthBaselines.removeValue(forKey: markID)
        renderFailed.removeValue(forKey: markID)
        updateMark(markID) { $0.chain = chain }
        if markID == selectedMarkID { scheduleSession() }
        if render { scheduleRender(markID) }
    }

    struct EasyMarkSnapshot: Equatable {
        let kind: MarkKind
        let amount: MarkAmount
        let chain: [ChainCard]?
        let note: String
        let baseline: StrengthBaseline?
    }

    /// Listening intent on a mark (opening from list/waveform to hear & loop it).
    func openMarkToListen(_ id: String) {
        selectMark(id, autoLoop: true)
        guard selectedMarkID == id else { return }
        if !userDisabledLoop, !looping { looping = true }
        playIfStopped()
    }

    /// Compatibility wrapper: opening a marker from its list to listen now works identically in all modes.
    func easyOpen(_ id: String) { openMarkToListen(id) }

    func applyEasy(_ markID: String, _ body: (inout Mark) -> Void) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        if m.chosen_candidate_id == "cards-\(markID)" { staleChosenMarks.insert(markID) }
        updateMark(markID, body)
        if markID == selectedMarkID { scheduleSession() }
        scheduleRender(markID)
    }

    func applyEasySnapshot(_ markID: String, to next: EasyMarkSnapshot, render: Bool, actionName: String) {
        guard let cur = marks.first(where: { $0.id == markID }) else { return }
        let prev = EasyMarkSnapshot(
            kind: cur.kind,
            amount: cur.amount,
            chain: cur.chain,
            note: cur.note,
            baseline: strengthBaselines[markID]
        )
        guard prev != next else { return }
        if cur.chosen_candidate_id == "cards-\(markID)" { staleChosenMarks.insert(markID) }
        strengthBaselines[markID] = next.baseline
        renderFailed.removeValue(forKey: markID)
        updateMark(markID) {
            $0.kind = next.kind
            $0.amount = next.amount
            $0.chain = next.chain
            $0.note = next.note
        }
        if markID == selectedMarkID { scheduleSession() }
        if render {
            scheduleRender(markID)
        } else {
            // ⌘Z back to no effects (chain nil, nothing made yet): a render still waiting from the step undone
            // must not run late and make the default cards' fix
            cancelPendingRender(markID)
        }
        registerFieldUndo(named: actionName) { model in
            let shouldRender = prev.chain?.contains(where: \.isActive) == true
                || (model.cardCandidate(for: markID) != nil && prev.chain != next.chain)
            model.applyEasySnapshot(markID, to: prev, render: shouldRender, actionName: actionName)
        }
    }

    /// 처음대로: back to the defaults for this spot.
    func resetCards(_ markID: String) {
        setMarkChain(markID, chain: nil, actionName: String(localized: "이펙트 초기화"))
    }

    private func setMarkChain(_ markID: String, chain: [ChainCard]?, actionName: String) {
        guard let cur = marks.first(where: { $0.id == markID }) else { return }
        let oldChain = cur.chain
        guard oldChain != chain else { return }
        if cur.chosen_candidate_id == "cards-\(markID)" { staleChosenMarks.insert(markID) }
        strengthBaselines.removeValue(forKey: markID)
        renderFailed.removeValue(forKey: markID)
        updateMark(markID) { $0.chain = chain }
        if markID == selectedMarkID { scheduleSession() }
        scheduleRender(markID)
        registerFieldUndo(named: actionName) { model in
            model.setMarkChain(markID, chain: oldChain, actionName: actionName)
        }
    }

    /// 기준만큼 줄이기의 기준: "near" (the stretches around the mark; needs a band) or "repeat" (another repetition
    /// of the line). 다른 반복 starts without a pick (the engine takes the best one) and looks the repetitions up.
    func setCardReference(_ markID: String, _ ref: String) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        var chain = cards(for: m)
        guard let i = chain.firstIndex(where: { $0.kind == CardKind.attenuate.rawValue }), chain[i].ref ?? "near" != ref else { return }
        chain[i].ref = ref
        chain[i].offset = nil
        if m.chosen_candidate_id == "cards-\(markID)" { staleChosenMarks.insert(markID) }
        strengthBaselines.removeValue(forKey: markID)
        renderFailed.removeValue(forKey: markID)
        updateMark(markID) { $0.chain = chain }
        if markID == selectedMarkID { scheduleSession() }
        if ref == "repeat", donorSearch(for: m) == nil { findDonors(markID) }
        if chain[i].on { scheduleRender(markID) }
    }

    /// 기준으로: compare the mark with this repetition from now on.
    func useDonor(_ markID: String, _ d: Donor) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        var chain = cards(for: m)
        guard let i = chain.firstIndex(where: { $0.kind == CardKind.attenuate.rawValue }) else { return }
        chain[i].ref = "repeat"
        chain[i].offset = d.offset
        chain[i].on = true
        if m.chosen_candidate_id == "cards-\(markID)" { staleChosenMarks.insert(markID) }
        strengthBaselines.removeValue(forKey: markID)
        renderFailed.removeValue(forKey: markID)
        updateMark(markID) { $0.chain = chain }
        if markID == selectedMarkID { scheduleSession() }
        scheduleRender(markID)
        status = String(localized: "기준을 바꿨어요: \(donorLabel(d))")
    }

    /// The repetition the mark is compared with now: the card's own pick, else what the last render used.
    func donorOffset(for m: Mark) -> Double? {
        let att = cards(for: m).first { $0.kind == CardKind.attenuate.rawValue }
        if let o = att?.offset { return o }
        guard att?.ref == "repeat" else { return nil }
        return cardCandidate(for: m.id)?.donor?.offset
    }

    /// "후렴 · 1:48.54": a repetition in words.
    func donorLabel(_ d: Donor) -> String {
        let sec = d.section.map { Names.section($0) } ?? String(localized: "같은 가사")
        return "\(sec) · \(Fmt.clock(d.start))"
    }

    /// The last donor search for a mark, if it still fits the mark (same place, band and lyric offset).
    func donorSearch(for m: Mark) -> DonorSearch? {
        guard let d = donorSearches.first(where: { $0.mark_id == m.id }) else { return nil }
        if let span = d.mark, span.count == 2, abs(span[0] - m.start) > 0.04 || abs(span[1] - m.end) > 0.04 { return nil }
        let band = m.band.map { [$0.lowerBound, $0.upperBound] }
        if let b = d.band, band == nil || abs(b[0] - band![0]) > 1 || abs(b[1] - band![1]) > 1 { return nil }
        if d.band == nil, band != nil { return nil }
        if let off = d.lyrics_offset, abs(off - lyricsOffset) > 0.005 { return nil }
        return d
    }

    /// Runs the engine's donor search (one at a time), like 비슷한 곳 찾기.
    func findDonors(_ markID: String) {
        guard searchingDonorsMarkID == nil, let f = files, marks.contains(where: { $0.id == markID }) else { return }
        guard marksWritten() else { return }   // the engine reads the mark from marks.json
        searchingDonorsMarkID = markID
        launchEngineJob(
            kind: .donors,
            title: String(localized: "다른 반복 찾는 중…"),
            args: ["donors", f.root.path, markID],
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.searchingDonorsMarkID = nil
            self.reloadDonors()
            if cancelled {
                self.status = String(localized: "다른 반복 찾기를 취소했어요")
            } else if !ok, !Self.isUVMissing(text) {
                let err = Self.lastError(text)
                let summary = err.isEmpty ? String(localized: "찾지 못했어요") : err
                self.presentError(title: String(localized: "다른 반복을 찾지 못했어요"), summary: summary, detail: text)
            }
        }
    }

    /// 배음 제한: keep every effect on the note's partials ("partials"), between them ("gaps"), or nil.
    func setHarmonics(_ markID: String, _ mode: String?) {
        guard let m = marks.first(where: { $0.id == markID }), m.harmonics != mode else { return }
        if m.chosen_candidate_id == "cards-\(markID)" { staleChosenMarks.insert(markID) }
        strengthBaselines.removeValue(forKey: markID)
        renderFailed.removeValue(forKey: markID)
        updateMark(markID) { $0.harmonics = mode }
        if cards(for: m).contains(where: \.isActive) { scheduleRender(markID) }
    }

    /// 배음만 needs the note's pitch: a picked note, or the vocal's measured pitch over a third of the mark.
    func partialsAvailable(_ m: Mark) -> Bool {
        if m.pitch != nil, m.pitch_part != nil { return true }
        guard let mel = melody, let c = mel.track("vocals")?.contour, !c.isEmpty, mel.hop > 0 else { return false }
        let a = max(0, Int((m.start / mel.hop).rounded())), b = min(c.count - 1, Int((m.end / mel.hop).rounded()))
        guard b >= a else { return false }
        let voiced = c[a...b].filter { $0 != nil }.count
        return Double(voiced) >= 0.3 * Double(b - a + 1)
    }

    /// 카드로 열기: take an AI draft's cards as this spot's own, to adjust. Nothing is rendered until a change.
    func openCards(from c: Candidate) {
        guard let id = c.mark_id, let chain = c.chain else { return }
        strengthBaselines.removeValue(forKey: id)
        updateMark(id) { m in
            m.chain = chain
            m.harmonics = c.harmonics                         // the draft's 배음 제한 too (none when it had none)
        }
        cardsOpened += 1   // the open marker turns to 직접 수정 even when the chain was already this one
        status = String(localized: "\(c.shownLabel)의 이펙트 설정을 불러왔어요. 강도를 바꾸면 다시 만들어요")
    }

    /// True while a card render for `markID` is running, debounced, queued, or waiting for saving to resume.
    func isRenderPending(for markID: String) -> Bool {
        renderingMarkID == markID || renderWork[markID] != nil || renderAgain.contains(markID) || renderAfterStop.contains(markID)
    }

    /// True when the mark's current card settings still require rendering (or removing a stale/all-off card fix).
    func needsCardRender(_ m: Mark) -> Bool {
        let active = cards(for: m).contains(where: \.isActive)
        if let c = cardCandidate(for: m.id) {
            return !active || !Self.staleReasons(m, c).isEmpty
        }
        return active
    }

    func drainNextRender() {
        while renderingMarkID == nil, let next = renderAgain.first {
            renderAgain.remove(next)
            startRender(next)
        }
    }

    /// Debounced and coalesced: one render at a time; a change during a render renders once more after it.
    /// The render belongs to the marker as it is now (its render generation): if the marker changes again
    /// before it starts without asking for a new render (an undo, a move), it does not start.
    func scheduleRender(_ markID: String) {
        renderWork[markID]?.cancel()
        let expectedGen = renderGeneration[markID] ?? 0
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard (self.renderGeneration[markID] ?? 0) == expectedGen else {
                self.renderWork[markID] = nil
                return
            }
            self.startRender(markID)
        }
        renderWork[markID] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    /// Drop a card render that has not started yet (debounced, queued behind another or waiting for saving).
    func cancelPendingRender(_ markID: String) {
        renderWork.removeValue(forKey: markID)?.cancel()
        renderAgain.remove(markID)
        renderAfterStop.remove(markID)
    }

    private func startRender(_ markID: String) {
        renderWork[markID] = nil
        guard let f = files, let m = marks.first(where: { $0.id == markID }) else { return }
        if renderingMarkID != nil { renderAgain.insert(markID); return }
        // with every card off the engine removes the card sound (nothing to make)
        if !cards(for: m).contains(where: \.isActive), cardCandidate(for: markID) == nil {
            status = String(localized: "켜진 이펙트가 없어요")
            return
        }
        // the engine reads the cards from marks.json: with saving stopped, made once it saves again (renderWaiting)
        guard marksWritten() else { renderAfterStop.insert(markID); return }
        refreshEnvironmentStatus(force: false)
        guard let command = engineCommand else { presentUVMissingError(); return }
        guard command.isBundled || engineDirPresent else { presentEngineMissingError(); return }
        let jobID = UUID()
        renderingMarkID = markID
        renderingJobID = jobID
        renderFailed.removeValue(forKey: markID)
        let gen = renderGeneration[markID] ?? 0
        if archived.remove("cards-\(markID)") != nil { writeSettings() }   // changed cards are a live try again
        status = String(localized: "이펙트 수정본 만드는 중…")
        let root = f.root.path
        // tracked like an engine job of this project: closing or switching the project stops it at once
        // (cancelProjectJobs), so no render writes into a project that is no longer open
        let p = Process()
        p.executableURL = command.executableURL
        p.arguments = command.arguments(["render", root, markID])
        p.environment = Paths.engineEnvironment
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        runningProcesses[jobID] = p
        projectJobIDs.insert(jobID)
        work.async { [weak self] in
            var ok = false
            var text = ""
            do {
                try p.run()
                DispatchQueue.main.async { [weak self] in
                    // closed or switched while it was starting
                    if let self, self.cancelledJobIDs.contains(jobID), p.isRunning { p.terminate() }
                }
                text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {
                text = String(localized: "✗ 실행 실패: \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.runningProcesses.removeValue(forKey: jobID)
                self.projectJobIDs.remove(jobID)
                let cancelled = self.cancelledJobIDs.remove(jobID) != nil
                guard self.files === f else { return }
                if cancelled {
                    if self.renderingJobID == jobID {
                        self.renderingJobID = nil
                        self.renderingMarkID = nil
                        self.drainNextRender()
                    }
                    return
                }
                self.renderFinished(markID, jobID: jobID, generation: gen, ok: ok, text: text)
            }
        }
    }

    /// A card render is over: what came of it (a fix number is its marker's), the new sound when the original is heard
    /// at that marker, then the next render waiting.
    func renderFinished(_ markID: String, jobID: UUID? = nil, generation: UInt64? = nil, ok: Bool, text: String) {
        if let jobID {
            guard renderingJobID == jobID else { return }
        } else {
            guard renderingMarkID == nil || renderingMarkID == markID else { return }
        }
        renderingJobID = nil
        renderingMarkID = nil
        if let generation, generation != (renderGeneration[markID] ?? 0) {
            drainNextRender()
            return
        }
        if ok, text.contains("모두 꺼서") {
            staleChosenMarks.remove(markID)
            renderFailed.removeValue(forKey: markID)
            reloadCandidates()
            status = String(localized: "이펙트를 모두 꺼서 이펙트 수정본을 지웠어요")
        } else if ok {
            staleChosenMarks.remove(markID)
            renderFailed.removeValue(forKey: markID)
            reloadCandidates()
            if let c = cardCandidate(for: markID) {
                if selectedMark?.id != markID, let m = marks.first(where: { $0.id == markID }), let n = number(of: c) {
                    // another marker's (made after 짚기, or the user moved on): its number is that marker's
                    status = String(localized: "마커 \(number(of: m))의 이펙트 수정본 완성 (\(n)번)")
                } else if let k = key(of: c) {
                    status = String(localized: "이펙트 수정본 완성 (\(k)번)")
                    // hearing the original at this spot: switch to the new sound (not if another fix is playing)
                    if activeSlot == 0, let s = playSlot(of: c) {
                        if loadedSlots.contains(s) { setActive(s) } else { autoListen = (s, markID, c.id, false, false) }
                    }
                } else if selectedMark?.id == markID, let n = number(of: c) {
                    // numbered past 9: no digit plays it, but its number is still the one the user and the AI go by
                    status = String(localized: "이펙트 수정본 완성 (\(n)번, 숫자 키 없음: 줄을 눌러 들어요)")
                } else {
                    // its marker went meanwhile (or the fix has no number to give)
                    status = String(localized: "이펙트 수정본 완성 (숫자 키 없음: 줄을 눌러 들어요)")
                }
            }
        } else {
            // the previous render stays as it was
            let err = Self.lastError(text)
            let summary = String(localized: "만들지 못했어요: ") + err
            renderFailed[markID] = summary
            presentError(title: String(localized: "수정본을 만들지 못했어요"), summary: summary, detail: text)
        }
        // the next one waiting; one that cannot start (nothing on, saving stopped) does not hold up the rest
        drainNextRender()
    }
}
