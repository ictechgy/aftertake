import Foundation

extension AppModel {
    // MARK: marks

    var selectedMark: Mark? { marks.first { $0.id == selectedMarkID } }

    func anchor(for t: Double) -> AfterTakeCore.Anchor? {
        guard !words.isEmpty else { return nil }
        let w: FlatWord
        if let inside = word(at: t) {
            w = inside
        } else if let next = words.first(where: { $0.s >= t && $0.s - t <= 1.5 }) {
            w = next
        } else if let prev = words.last(where: { $0.e <= t }) {
            w = prev
        } else {
            w = words[0]
        }
        return AfterTakeCore.Anchor(line: w.line, word: w.index, text: w.text, word_start: w.s.rounded(toPlaces: 3),
                      offset: (t - w.s).rounded(toPlaces: 3), est: w.est)
    }

    /// M's rule for one spot marked twice: start and end each within 10 ms, the same band and the same note.
    static func isSameSpot(_ a: Mark, _ b: Mark) -> Bool {
        abs(a.start - b.start) < 0.01 && abs(a.end - b.end) < 0.01 && a.fmin == b.fmin && a.fmax == b.fmax
            && a.pitch == b.pitch && a.pitch_part == b.pitch_part
    }

    /// M: a range mark from the selection, else a point mark at the cursor.
    func addMark() {
        let (a, b): (Double, Double)
        if let s = selection, s.upperBound - s.lowerBound > 0.005 { (a, b) = (s.lowerBound, s.upperBound) }
        else { (a, b) = (cursor, cursor) }
        let now = ISO.now()
        var m = Mark(id: "m" + String(UUID().uuidString.prefix(6)).lowercased(),
                     start: a.rounded(toPlaces: 4), end: b.rounded(toPlaces: 4), kind: lastKind, note: "",
                     amount: .normal, keep: ["melody", "timing"], anchor: anchor(for: a), status: "open",
                     chosen_candidate_id: nil, created: now, updated: now)
        if let band = selectionBand, b > a {
            m.fmin = band.lowerBound.rounded(); m.fmax = band.upperBound.rounded()
        }
        if let n = activePickedNote {
            // one note of one instrument: fix it on that instrument when its sound lines up with the song
            m.pitch = n.pitch
            m.pitch_part = n.part
            if fixableStems.contains(where: { $0.part == n.part }) { m.stem = n.part }
        }
        pickedNote = nil
        // the same spot marked again (same range, band and note) opens the marker already there: the list had
        // eight 「방은」 중간 rows, five of them on one range (2026-11-22)
        if let same = marks.first(where: { Self.isSameSpot($0, m) }) {
            selection = nil
            selectionBand = nil
            selectMark(same.id, seek: false)
            applyBand()
            selectionChanged()
            status = String(localized: "같은 곳에 이미 마커가 있어서 열었어요")
            return
        }
        marks.append(m)
        marks.sort { $0.start < $1.start }
        selectMark(m.id, reveal: false, seek: false)   // another marker's fix stops, the loop moves here (Grok)
        selection = nil
        selectionBand = nil
        applyBand()
        saveMarks()
        selectionChanged()
        status = String(localized: "마커 추가됨: \(describe(m))")
    }

    func addMarkFromMobile(_ incoming: Mark) -> Mark {
        if let same = marks.first(where: { Self.isSameSpot($0, incoming) }) {
            return same
        }
        marks.append(incoming)
        marks.sort { $0.start < $1.start }
        saveMarks()
        status = String(localized: "iPhone에서 마커 추가됨: \(describe(incoming))")
        return incoming
    }

    func restoreMarksSnapshotFromMobile(_ snapshot: [Mark], selected: String?, stale: Set<String>) {
        marks = snapshot
        selectedMarkID = selected
        staleChosenMarks = stale
    }

    func updateMark(_ id: String, _ body: (inout Mark) -> Void) {
        guard let i = marks.firstIndex(where: { $0.id == id }) else { return }
        let oldMark = marks[i]
        let oldStart = oldMark.start
        var m = oldMark
        body(&m)
        if m.end < m.start { swap(&m.start, &m.end) }
        m.start = max(0, m.start); m.end = max(m.start, m.end)
        m.anchor = anchor(for: m.start)
        m.updated = ISO.now()
        marks[i] = m
        let spotChanged = abs(m.start - oldMark.start) > 1e-6 || abs(m.end - oldMark.end) > 1e-6
            || m.fmin != oldMark.fmin || m.fmax != oldMark.fmax
        if spotChanged || m.chain != oldMark.chain || m.harmonics != oldMark.harmonics || m.stem != oldMark.stem {
            renderGeneration[m.id, default: 0] &+= 1
        }
        if spotChanged, m.chosen_candidate_id == "cards-\(m.id)" {
            staleChosenMarks.insert(m.id)
        }
        if m.start != oldStart, !zip(marks, marks.dropFirst()).allSatisfy({ $0.start <= $1.start }) {
            marks = marks.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        }
        saveMarks()
        if looping { applyLoop() }
        if m.id == selectedMarkID { applyBand() }
    }

    func moveMark(_ id: String, to rawStart: Double) {
        updateMark(id) { m in
            let len = max(0, m.end - m.start)
            let maxStart = duration > 0 ? max(0, duration - len) : max(0, rawStart)
            let s = min(maxStart, max(0, rawStart))
            m.start = s
            m.end = s + len
        }
    }

    func beginMarkDrag(_ id: String) {
        guard markDragStart[id] == nil, let m = marks.first(where: { $0.id == id }) else { return }
        markDragStart[id] = (m.start, m.end)
    }

    func endMarkDrag(_ id: String) {
        guard let initial = markDragStart.removeValue(forKey: id),
              let cur = marks.first(where: { $0.id == id }) else { return }
        guard abs(cur.start - initial.start) > 1e-6 || abs(cur.end - initial.end) > 1e-6 else { return }
        let name = String(localized: "마커 이동")
        registerFieldUndo(named: name) { model in
            model.setMarkTiming(id, start: initial.start, end: initial.end, actionName: name)
        }
    }

    private func setMarkTiming(_ id: String, start: Double, end: Double, actionName: String) {
        guard let cur = marks.first(where: { $0.id == id }) else { return }
        let oldStart = cur.start, oldEnd = cur.end
        updateMark(id) {
            $0.start = start
            $0.end = end
        }
        guard let updated = marks.first(where: { $0.id == id }),
              abs(updated.start - oldStart) > 1e-6 || abs(updated.end - oldEnd) > 1e-6 else { return }
        registerFieldUndo(named: actionName) { model in
            model.setMarkTiming(id, start: oldStart, end: oldEnd, actionName: actionName)
        }
    }

    func setKind(_ id: String, _ k: MarkKind) {
        lastKind = k
        restoreKind(id, to: k, actionName: String(localized: "마커 유형 변경"))
    }

    private func restoreKind(_ id: String, to kind: MarkKind, actionName: String) {
        guard let cur = marks.first(where: { $0.id == id }), cur.kind != kind else { return }
        let prev = cur.kind
        lastKind = kind
        updateMark(id) { $0.kind = kind }
        registerFieldUndo(named: actionName) { model in
            model.restoreKind(id, to: prev, actionName: actionName)
        }
    }

    // MARK: marker list selection & deletion confirmation

    func enterMarkSelectionMode(preselecting id: String? = nil) {
        guard !marks.isEmpty else { return }
        isSelectingMarks = true
        if let id, marks.contains(where: { $0.id == id }) {
            selectedMarkIDsForDeletion = [id]
            lastToggledDeletionMarkID = id
        } else {
            selectedMarkIDsForDeletion = []
            lastToggledDeletionMarkID = nil
        }
    }

    func exitMarkSelectionMode() {
        isSelectingMarks = false
        selectedMarkIDsForDeletion = []
        lastToggledDeletionMarkID = nil
    }

    func toggleMarkForDeletion(_ id: String, extendRange: Bool = false) {
        guard marks.contains(where: { $0.id == id }) else { return }
        if extendRange,
           let anchorID = lastToggledDeletionMarkID,
           let a = marks.firstIndex(where: { $0.id == anchorID }),
           let b = marks.firstIndex(where: { $0.id == id }) {
            for idx in min(a, b)...max(a, b) {
                selectedMarkIDsForDeletion.insert(marks[idx].id)
            }
            lastToggledDeletionMarkID = id
            return
        }
        if selectedMarkIDsForDeletion.contains(id) {
            selectedMarkIDsForDeletion.remove(id)
        } else {
            selectedMarkIDsForDeletion.insert(id)
        }
        lastToggledDeletionMarkID = id
    }

    func toggleSelectAllMarksForDeletion() {
        if !marks.isEmpty, selectedMarkIDsForDeletion.count == marks.count {
            selectedMarkIDsForDeletion = []
            lastToggledDeletionMarkID = nil
        } else {
            selectedMarkIDsForDeletion = Set(marks.map(\.id))
        }
    }

    func reconcileMarkListSelection() {
        let valid = Set(marks.map(\.id))
        if !selectedMarkIDsForDeletion.isSubset(of: valid) {
            selectedMarkIDsForDeletion.formIntersection(valid)
        }
        if let last = lastToggledDeletionMarkID, !valid.contains(last) {
            lastToggledDeletionMarkID = nil
        }
        if marks.isEmpty && isSelectingMarks {
            exitMarkSelectionMode()
        }
        if let prompt = pendingDeleteMarksPrompt {
            if !Set(prompt.ids).isSubset(of: valid) || makeDeleteMarksPrompt(for: prompt.ids) != prompt {
                pendingDeleteMarksPrompt = nil
            }
        }
    }

    private func makeDeleteMarksPrompt(for ids: some Collection<String>) -> DeleteMarksPrompt? {
        let idSet = Set(ids)
        let matched = marks.enumerated().filter { idSet.contains($0.element.id) }
        guard !matched.isEmpty else { return nil }
        if matched.count == 1 {
            let (idx, m) = matched[0]
            return DeleteMarksPrompt(ids: [m.id], singleNumber: idx + 1, singleTitle: markName(m))
        }
        return DeleteMarksPrompt(ids: matched.map(\.element.id), singleNumber: nil, singleTitle: nil)
    }

    func requestDeleteMarks(_ ids: some Collection<String>) {
        guard let prompt = makeDeleteMarksPrompt(for: ids) else { return }
        pendingDeleteMarksPrompt = prompt
    }

    func confirmPendingDeleteMarks() {
        guard let prompt = pendingDeleteMarksPrompt else { return }
        pendingDeleteMarksPrompt = nil
        exitMarkSelectionMode()
        deleteMarks(prompt.ids)
    }

    func cancelPendingDeleteMarks() {
        pendingDeleteMarksPrompt = nil
    }

    /// Delete one or more markers together as one undoable step. They can come back (⌘Z, or 되돌리기 on the panel)
    /// with everything they had: memos, bands, effect cards, requests and choices. Fixes remain in candidates.json
    /// and rejoin them by marker id.
    func deleteMarks(_ ids: some Collection<String>) {
        let idSet = Set(ids)
        let matched = marks.enumerated().filter { idSet.contains($0.element.id) }
        guard !matched.isEmpty else { return }
        let entries = matched.map { idx, m in
            DeletedMark.Entry(
                mark: m,
                number: idx + 1,
                title: markName(m),
                wasOpen: selectedMarkID == m.id,
                hadPendingRender: isRenderPending(for: m.id)
            )
        }
        let removedIDs = Set(entries.map(\.mark.id))
        marks.removeAll { removedIDs.contains($0.id) }
        for id in removedIDs {
            renderGeneration[id, default: 0] &+= 1
            cancelPendingRender(id)
            renderFailed.removeValue(forKey: id)
        }
        if let r = renderingMarkID, removedIDs.contains(r) {
            if let activeJob = renderingJobID, let p = runningProcesses[activeJob] {
                cancelledJobIDs.insert(activeJob)
                if p.isRunning { p.terminate() }
            } else {
                renderingJobID = nil
                renderingMarkID = nil
                drainNextRender()
            }
        }
        if let sub = markDirectSubpageID, removedIDs.contains(sub) { markDirectSubpageID = nil }
        if let openID = selectedMarkID, removedIDs.contains(openID) {
            selectedMarkID = nil; markFocused = false
            markDirectSubpageID = nil
            if looping, selection == nil { looping = false }   // it was looping this marker's range
        }
        if let closed = lastClosedMarkID, removedIDs.contains(closed) { lastClosedMarkID = nil }
        if activeSlot != 0, let mid = candidate(slot: activeSlot)?.mark_id, removedIDs.contains(mid) {
            setActive(0)
        }
        saveMarks()
        let d = DeletedMark(entries: entries)
        deletedMark = d
        undoManager?.registerUndo(withTarget: self) { $0.restoreMarks(d) }
        undoManager?.setActionName(String(localized: "마커 삭제"))
        syncCanUndo()
    }

    /// Delete a marker. It can come back (⌘Z, or 되돌리기 on the panel) with everything it had: the memo, band,
    /// effect cards, request and choice. Its fixes never left candidates.json, so they rejoin it by its id.
    func deleteMark(_ id: String) {
        deleteMarks([id])
    }

    /// Put deleted marker(s) back where they were (in time order), and reopen one if it was open.
    func restoreMarks(_ d: DeletedMark) {
        let ordered = d.entries.sorted { $0.number < $1.number }
        var inserted: [DeletedMark.Entry] = []
        for entry in ordered where !marks.contains(where: { $0.id == entry.mark.id }) {
            marks.insert(entry.mark, at: min(max(0, entry.number - 1), marks.count))
            inserted.append(entry)
        }
        guard !inserted.isEmpty else { return }
        if !zip(marks, marks.dropFirst()).allSatisfy({ $0.start <= $1.start }) {
            marks = marks.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        }
        saveMarks()
        if deletedMark?.token == d.token || deletedMark?.entries.map(\.mark.id) == d.entries.map(\.mark.id) {
            deletedMark = nil
        }
        // only as ⌘Z's step: its redo deletes again. Put back from the panel, nothing is left to undo.
        if let u = undoManager, u.isUndoing || u.isRedoing {
            let insertedIDs = inserted.map(\.mark.id)
            u.registerUndo(withTarget: self) { $0.deleteMarks(insertedIDs) }
            u.setActionName(String(localized: "마커 삭제"))
        }
        syncCanUndo()
        for entry in inserted where entry.hadPendingRender {
            guard let live = marks.first(where: { $0.id == entry.mark.id }), needsCardRender(live) else { continue }
            if marksUnreadable {
                renderAfterStop.insert(live.id)
            } else {
                scheduleRender(live.id)
            }
        }
        if let reopened = inserted.first(where: \.wasOpen) { selectMark(reopened.mark.id) }
        status = inserted.count > 1 ? String(localized: "마커 \(inserted.count)개를 되돌렸어요") : String(localized: "마커를 되돌렸어요")
    }

    func restoreMark(_ d: DeletedMark) {
        restoreMarks(d)
    }

    /// 되돌리기 on the panel: ⌘Z when this delete is the last thing done, else put the marker(s) back directly and
    /// drop older marker steps if needed (preserving newer undoable edits recorded after the delete).
    func undoDelete() {
        guard let d = deletedMark else { return }
        if let u = undoManager, u.canUndo, u.undoActionName == String(localized: "마커 삭제") {
            u.undo()
            syncCanUndo()
            if d.entries.allSatisfy({ e in marks.contains(where: { $0.id == e.mark.id }) }) { return }
        }
        if !d.commandZ || (undoManager?.canUndo == true && undoManager?.undoActionName == String(localized: "AI 마커 추가")) {
            restoreMarks(d)
            return
        }
        undoManager?.removeAllActions(withTarget: self)
        restoreMarks(d)
    }

    /// Open the reversible "이펙트로 직접 고치기" subpage for a marker.
    func openDirectEditSubpage(for id: String) {
        guard marks.contains(where: { $0.id == id }) else { return }
        if selectedMarkID != id { selectMark(id) }
        markDirectSubpageID = id
    }

    /// Leave the "이펙트로 직접 고치기" subpage back to the marker's main screen.
    func closeDirectEditSubpage() {
        markDirectSubpageID = nil
    }

    func isDirectEditSubpageOpen(for mark: Mark) -> Bool {
        markDirectSubpageID == mark.id
    }

    /// ‹ 마커 목록 and Esc: back to the list; the selection and the loop that went with the marker end too.
    func closeMark() {
        lastClosedMarkID = selectedMarkID
        markDirectSubpageID = nil
        selectMark(nil)
        selection = nil
        selectionBand = nil
        applyBand()
        looping = false
    }

    func dismissDeleted(_ token: UUID) {
        if deletedMark?.token == token { deletedMark = nil }
    }

    /// Open a marker (nil: none). `seek: false` keeps the playhead where it is. `hearChoice: false` for a caller
    /// that switches the sound itself next (listening to one of its fixes): one switch, not two.
    func selectMark(_ id: String?, reveal shouldReveal: Bool = true, seek: Bool = true, hearChoice: Bool = true, autoLoop: Bool = false) {
        let changed = id != selectedMarkID
        if changed || id == nil { markDirectSubpageID = nil }
        selectedMarkID = id
        markFocused = id != nil
        if id != nil {
            activePanePage = nil
            focusedFindingID = nil
            adHocLoopRange = nil
        }
        guard let m = selectedMark else {
            if looping { applyLoop() }
            scheduleSession()
            return
        }
        selection = nil
        if autoLoop, !userDisabledLoop, !looping { looping = true }
        if seek {
            let t = (looping || autoLoop) ? (loopRange?.lowerBound ?? m.start) : (m.isPoint ? max(0, m.start - 0.2) : m.start)
            cursor = t
            // place, loop (an old loop must not wrap it) and the switch opening the marker may make (leaving another
            // marker's fix or its R) in one step
            let loop = (looping || (autoLoop && !userDisabledLoop)) ? loopRange : nil
            moving(.to(t, loop: loop)) { if changed { followMark(m, hearChoice: hearChoice) } }
        } else if changed {
            followMark(m, hearChoice: hearChoice)
        }
        if shouldReveal { reveal(m.start) }
        if looping { applyLoop() }
        scheduleSession()
    }

    /// Opening a marker: its fixes take the number keys (player slots 1-9). A fix made for another marker that is
    /// heard is left first, for this marker's chosen fix (now, or as soon as its audio is in) or the original. ` and R
    /// then compare at this marker through abCandidate (its fix heard last, its choice, else its first).
    /// A marker whose fix is chosen opens on that fix from the original too (2026-12-13, the user's call: it opened
    /// on the original, with 원본 유지, which takes the choice back, as its one button). A marker with nothing
    /// chosen still opens on what was playing. The 완성본, the codec previews, fixes without a marker and stems
    /// that are soloed or muted are left as they are.
    private func followMark(_ m: Mark, hearChoice: Bool = true) {
        let chosen = candidates.first { $0.id == m.chosen_candidate_id && $0.mark_id == m.id }
        var left = false
        if activeSlot != 0, let c = candidate(slot: activeSlot), let other = c.mark_id, other != m.id,
           marks.contains(where: { $0.id == other }) {
            hearingRemoved = false   // A's difference must not become B's (Codex)
            setActive(0)
            left = true
        }
        fillSlots(for: m.id)   // after leaving: the slot of the fix left is free to reuse
        let fromOriginal = hearChoice && activeSlot == 0 && soloStems.isEmpty && mutedStems.isEmpty
        if let chosen, left || (fromOriginal && !archived.contains(chosen.id)) { hearSoon(chosen, at: m.id) }
    }

    /// A marker's fix with the lowest number, not put away.
    private func firstFix(of markID: String) -> Candidate? {
        shownCandidates(for: markID).min { (number(of: $0) ?? .max) < (number(of: $1) ?? .max) }
    }

    /// A marker's chosen fix after leaving another's: now when its audio is in, else once it has loaded (a fix
    /// without a number key loads into the spare slot), if the user is still here and chose nothing else.
    func hearSoon(_ c: Candidate, at markID: String, autoplay: Bool = false) {
        if let s = playSlot(of: c), loadedSlots.contains(s) {
            setActive(s)
            if autoplay { playIfStopped() }
            return
        }
        if playSlot(of: c) == nil { loadSpare(c) }
        readAgain(c)
        if let s = playSlot(of: c) { autoListen = (s, markID, c.id, false, autoplay) }
    }

    /// What ` compares the original with at an open marker: the fix of it heard last, its choice, else its first
    /// (by number; one without a number key loads first).
    func abCandidate(at m: Mark) -> Candidate? {
        if let c = lastFix, c.mark_id == m.id { return c }
        return shownCandidates(for: m.id).first { $0.id == m.chosen_candidate_id } ?? firstFix(of: m.id)
    }

    /// The level of what is heard at a time, per channel, as 0…1 over −48…0 dBFS: the peak of the next 40 ms of
    /// the sound playing (the difference while 차이 is heard, the instruments heard while some are soloed or muted).
    func levels(at t: Double) -> [Double] {
        guard let p = player else { return [0, 0] }
        let slot = loadedSlots.contains(activeSlot) ? activeSlot : 0
        var sounds: [PCM] = []
        var minus: PCM?
        if slot == 0, !soloStems.isEmpty || !mutedStems.isEmpty {
            sounds = (stems?.present ?? []).filter { stemHeard($0.part) && loadedStems.contains($0.part) }
                .compactMap { stemIndex($0.part).flatMap { p.stem($0) } }
        } else if let pcm = p.source(slot) {
            sounds = [pcm]
            if hearingRemoved, slot != 0 { minus = p.source(0) }
        }
        guard let first = sounds.first else { return [0, 0] }
        let gain = Double(appliedGains.indices.contains(slot) ? appliedGains[slot] : 1)
        let f0 = max(0, Int(t * first.sampleRate)), n = Int(first.sampleRate * 0.04)
        return (0..<2).map { c in
            var top: Float = 0
            for k in 0..<n {
                let f = f0 + k
                var v: Float = 0
                for pcm in sounds where f < pcm.frames { v += pcm.sample(f, min(c, pcm.channels - 1)) }
                if let o = minus, f < o.frames { v = o.sample(f, min(c, o.channels - 1)) - v }
                top = max(top, abs(v))
            }
            let db = 20 * log10(max(Double(top) * gain, 1e-6))
            return min(1, max(0, (db + 48) / 48))
        }
    }

    /// The open marker's fixed version that the 원본 | 수정본 switch, ` and R stand for, and that the timeline
    /// compares with the original (차이, the second spectrogram): the one heard, else abCandidate's.
    var compareFix: Candidate? {
        guard let m = selectedMark else { return nil }
        if activeSlot != 0, let c = candidate(slot: activeSlot), c.mark_id == m.id { return c }
        return abCandidate(at: m)
    }

    /// The fix heard last, while it is still there and not orphaned by a deleted marker: ` and R go back to it with no marker open.
    var lastFix: Candidate? {
        lastCandidateID.flatMap { id in
            candidates.first { c in
                guard c.id == id else { return false }
                guard let mid = c.mark_id else { return true }
                return marks.contains { $0.id == mid }
            }
        }
    }

    /// ↑ / ↓: the previous or next marker in the list (the order of the numbers). With none open, ↓ opens the
    /// nearest one at or after the playhead and ↑ the nearest one before it.
    func openAdjacentMark(_ dir: Int) {
        guard !marks.isEmpty else { return }
        let target: Mark?
        if let id = selectedMarkID, let i = marks.firstIndex(where: { $0.id == id }) {
            target = marks.indices.contains(i + dir) ? marks[i + dir] : nil
        } else {
            let t = cursor - 0.001
            target = dir > 0 ? marks.filter { $0.start >= t }.min { $0.start < $1.start }
                             : marks.filter { $0.start < t }.max { $0.start < $1.start }
        }
        if let target { selectMark(target.id) }
    }

    /// The next marker after `id` (wrapping around) whose fixes wait for a choice.
    func nextToChoose(after id: String?) -> Mark? {
        let start = id.flatMap { i in marks.firstIndex { $0.id == i } }.map { $0 + 1 } ?? 0
        let order = Array(marks[min(start, marks.count)...]) + Array(marks[..<min(start, marks.count)])
        return order.first { m in
            guard m.id != id else { return false }
            switch state(of: m) {
            case .fixes, .chosenMissing: return true
            default: return false
            }
        }
    }

    /// 고를 것 (the list heading) and 다음 고를 곳 (the marker page).
    func openNextToChoose() {
        if let m = nextToChoose(after: selectedMarkID) { selectMark(m.id) }
    }

    /// Finished: a fix chosen (and still there) or the original kept. A choice whose fix was removed waits again.
    func isFinished(_ m: Mark) -> Bool {
        switch state(of: m) {
        case .chosen, .keptOriginal: return true
        default: return false
        }
    }

    /// A row of 비교 듣기: whether it holds the marker's choice (its tint, no 보관) and whether the sound it shows
    /// is the choice (✓ 선택됨, no 이걸로 선택). `shown` is the member shown, nil for the original row. With 보통
    /// chosen, a group row showing 세게 holds the choice but offers 이걸로 선택 for 세게.
    static func rowChoice(members: [String], shown: String?, chosenID: String?) -> (holds: Bool, isChoice: Bool) {
        guard let shown else { let kept = chosenID == "original"; return (kept, kept) }
        return (chosenID.map { members.contains($0) } ?? false, shown == chosenID)
    }

    /// The list heading's counts: markers whose fixes wait for a choice, requests not answered yet, finished ones.
    struct MarkCounts: Equatable { var toChoose = 0, waiting = 0, done = 0 }
    var markCounts: MarkCounts {
        var n = MarkCounts()
        for m in marks {
            switch state(of: m) {
            case .fixes, .chosenMissing: n.toChoose += 1
            case .requested: n.waiting += 1
            case .chosen, .keptOriginal: n.done += 1
            case .fresh: break
            }
        }
        return n
    }

    /// The user's own words for a marker: the first line of its memo, if there is one.
    static func memoTitle(_ m: Mark) -> String? {
        let first = m.note.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return first.isEmpty ? nil : first
    }

    /// What a marker is called in the list and on its page: its memo, else where it is.
    func markName(_ m: Mark) -> String { Self.memoTitle(m) ?? describe(m) }

    /// Arrow keys: move the selected mark by `delta` seconds (both edges).
    func nudgeSelectedMark(_ delta: Double) {
        guard let id = selectedMarkID, let m = selectedMark else { return }
        let len = max(0, m.end - m.start)
        let maxStart = duration > 0 ? max(0, duration - len) : max(0, m.start + delta)
        let s = min(maxStart, max(0, m.start + delta))
        setMarkTiming(id, start: s, end: s + len, actionName: String(localized: "마커 이동"))
        if let updated = selectedMark { status = "\(describe(updated))" }
    }

    /// Record the choice for a mark: a fixed version, or `nil` to keep the original there.
    func choose(_ c: Candidate?, for markID: String?) {
        guard let id = markID ?? c?.mark_id ?? selectedMarkID else {
            status = String(localized: "마커를 먼저 선택하세요")
            return
        }
        let targetID = c?.id ?? "original"
        let actionName = c == nil ? String(localized: "원본 유지") : String(localized: "수정본 선택")
        let toast = c.map { String(localized: "선택됨: \($0.shownLabel)") } ?? String(localized: "원본 유지로 선택함")
        setMarkChoice(id, status: "resolved", chosenCandidateID: targetID, actionName: actionName, toast: toast)
        status = toast
    }

    func reopen(_ id: String) {
        setMarkChoice(id, status: "open", chosenCandidateID: nil, actionName: String(localized: "선택 취소"), toast: String(localized: "선택 취소됨"))
        status = String(localized: "선택 취소됨")
    }

    private func setMarkChoice(_ id: String, status newStatus: String, chosenCandidateID newChosen: String?, actionName: String, toast: String? = nil) {
        guard let cur = marks.first(where: { $0.id == id }) else { return }
        let oldStatus = cur.status
        let oldChosen = cur.chosen_candidate_id
        // choosing the marker's own card fix (again) does not make it match the marker: only another choice,
        // keeping the original or making the fix again (renderFinished) clears the warning
        let keepsStale = newChosen == "cards-\(id)"
        guard oldStatus != newStatus || oldChosen != newChosen else {
            if !keepsStale { staleChosenMarks.remove(id) }
            return
        }
        if !keepsStale { staleChosenMarks.remove(id) }
        updateMark(id) {
            $0.status = newStatus
            $0.chosen_candidate_id = newChosen
        }
        if let toast { self.status = toast }
        registerFieldUndo(named: actionName) { model in
            let revertToast = oldStatus == "open" ? String(localized: "선택 취소됨") : nil
            model.setMarkChoice(id, status: oldStatus, chosenCandidateID: oldChosen, actionName: actionName, toast: revertToast)
        }
    }
}
