import Foundation

extension AppModel {
    // MARK: 곡 전체 점검

    /// Findings still to look at: not dismissed, and (for short places) not already marked.
    var shownFindings: [Finding] {
        (checkup?.findings ?? []).filter { f in
            guard !dismissedFindings.contains(f.id) else { return false }
            guard f.isPlace, let s = f.start, let e = f.end, e - s < 5 else { return true }
            return !marks.contains { $0.start - 0.05 <= e && s <= $0.end + 0.05 }
        }
    }

    func runCheckup(userStarted: Bool = true) {
        guard !checkingUp, let f = files else { return }
        checkingUp = true
        checkupNotice = userStarted ? .running : nil
        if userStarted {
            Announce.say(String(localized: "곡 전체를 점검하고 있어요"))
        }
        launchEngineJob(
            kind: .checkup,
            title: String(localized: "곡 전체 점검 중…"),
            args: ["checkup", f.root.path],
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.checkingUp = false
            self.checkupNotice = nil
            self.reloadCheckup()
            if cancelled {
                self.status = String(localized: "곡 점검을 취소했어요")
            } else if ok {
                self.showCheckupResult(self.shownFindings.count)
            } else if !Self.isUVMissing(text) {
                let err = Self.lastError(text)
                let summary = err.isEmpty ? String(localized: "점검 실패") : err
                self.presentError(
                    title: String(localized: "곡 점검을 마치지 못했어요"),
                    summary: summary,
                    detail: text,
                    actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryCheckup)]
                )
            }
        }
    }

    func showCheckupResult(_ n: Int) {
        Announce.say(n > 0 ? String(localized: "확인할 곳 \(n)개를 찾았어요") : String(localized: "찾은 문제가 없어요"))
        guard !anyModalOrAlertOpen, !keyCapturingOverlayOpen else {
            checkupNotice = nil
            return
        }
        checkupNotice = n > 0 ? .found(n) : .clean
    }

    /// Accept a finding: it becomes an ordinary mark with the finding's band and cards, opened, and its cards are
    /// rendered so it can be heard against the original right away. A finding that proposes no cards starts with
    /// all of them off (the usual defaults would put EQ on its band: a high cut on 8-16 kHz).
    @discardableResult
    func acceptFinding(_ f: Finding, note: String? = nil) -> String? {
        guard f.isPlace, let s = f.start, let e = f.end else { return nil }
        let now = ISO.now()
        // what the finding says to keep (a pitch finding on a local stem: only the timing, its note may move)
        let keep = f.keep.flatMap { $0.isEmpty ? nil : $0 } ?? ["melody", "timing"]
        var m = Mark(id: "m" + String(UUID().uuidString.prefix(6)).lowercased(),
                     start: s.rounded(toPlaces: 4), end: max(s, e).rounded(toPlaces: 4), kind: f.kind, note: note ?? f.shownTitle,
                     amount: .normal, keep: keep, anchor: anchor(for: s), status: "open",
                     chosen_candidate_id: nil, created: now, updated: now)
        if let lo = f.fmin, let hi = f.fmax, hi > lo { m.fmin = lo; m.fmax = hi }
        if let p = f.pitch, let part = f.pitch_part {
            m.pitch = p; m.pitch_part = part
            // a guess from the mix has no stem to fix on (and no card): it stays a whole-song mark
            if f.from_mix != true, fixableStems.contains(where: { $0.part == part }) { m.stem = part }
        }
        let proposed = f.chain ?? []
        let chain = CardKind.allCases.map { k in proposed.first { $0.kind == k.rawValue } ?? Self.missingCard(k) }
        m.chain = chain
        if Self.isSingleNonPitchChain(chain) {
            strengthBaselines[m.id] = StrengthBaseline(baseAmount: .normal, chain: chain, harmonics: m.harmonics, stem: m.stem)
        }
        marks.append(m)
        marks.sort { $0.start < $1.start }
        saveMarks()
        selectMark(m.id)
        if m.chain?.contains(where: \.isActive) == true { scheduleRender(m.id) }
        status = String(localized: "마커 추가됨: \(describe(m))")
        return m.id
    }

    func dismissFinding(_ f: Finding) {
        setFindingDismissed(f.id, dismissed: true, finding: f, actionName: String(localized: "점검 항목 제외"))
    }

    func resetDismissedFindings() {
        guard !dismissedFindings.isEmpty else { return }
        restoreDismissedFindings(to: [], actionName: String(localized: "제외한 항목 다시 보기"))
    }

    private func setFindingDismissed(_ id: String, dismissed: Bool, finding: Finding?, actionName: String) {
        if dismissed {
            guard dismissedFindings.insert(id).inserted else { return }
            writeSettings()
            if let f = finding, let s = f.start, let e = f.end, isHearing(s, min(e, s + 6)) {
                selection = nil; selectionChanged()
            }
            status = String(localized: "목록에서 제외함")
        } else {
            guard dismissedFindings.remove(id) != nil else { return }
            writeSettings()
            status = String(localized: "점검 항목을 다시 표시해요")
        }
        registerFieldUndo(named: actionName) { model in
            model.setFindingDismissed(id, dismissed: !dismissed, finding: finding, actionName: actionName)
        }
    }

    private func restoreDismissedFindings(to target: Set<String>, actionName: String) {
        let prev = dismissedFindings
        guard prev != target else { return }
        dismissedFindings = target
        writeSettings()
        if target.isEmpty { status = String(localized: "제외했던 점검 항목을 다시 보여줘요") }
        registerFieldUndo(named: actionName) { model in
            model.restoreDismissedFindings(to: prev, actionName: actionName)
        }
    }

    /// Hear a finding on the original (at most its first 6 s).
    func listenFinding(_ f: Finding) {
        guard let s = f.start, let e = f.end else { return }
        focusedFindingID = f.id
        // 음정: show that part's notes, so the sung line is seen against its note
        if let part = f.pitch_part, melody?.track(part) != nil { notePart = part }
        listenAt(s, min(e, s + 6))
    }

    /// Repeat the original around a place (a suggestion, or the sound a search used); the open mark stays open.
    func listenAt(_ start: Double, _ end: Double, padding: Double = 0.2) {
        let r = max(0, start - padding)...(end + padding)
        selection = r
        selectionBand = nil
        markFocused = false   // the open mark is elsewhere: Delete and the arrow keys must not act on it
        cursor = r.lowerBound
        let wantLoop = !userDisabledLoop || looping
        moving(.to(r.lowerBound, loop: wantLoop ? r : nil)) { setActive(0) }   // the move, its loop and the switch in one step
        reveal(start)
        if !userDisabledLoop, !looping { looping = true }
        playIfStopped()
        selectionChanged()
    }

    func isHearing(_ start: Double, _ end: Double) -> Bool {
        guard activeSlot == 0, let s = selection else { return false }
        return abs(s.lowerBound - max(0, start - 0.2)) < 0.001 && abs(s.upperBound - (end + 0.2)) < 0.001
    }

    /// Where a time or range is, in words, as for a mark.
    func describe(_ start: Double, _ end: Double) -> String {
        describe(Mark(id: "", start: start, end: end, kind: .other, note: "", amount: .normal, keep: [],
                      anchor: anchor(for: start), status: "open", chosen_candidate_id: nil, created: "", updated: ""))
    }
}
