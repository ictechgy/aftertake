import Foundation

extension AppModel {
    /// Fixed versions made for a mark; `nil` gives the ones not tied to any mark.
    func candidates(for markID: String?) -> [Candidate] {
        candidates.filter { c in
            if let id = markID { return c.mark_id == id }
            return c.mark_id == nil || !marks.contains { $0.id == c.mark_id }
        }
    }

    /// Candidates created without a marker (`mark_id == nil`), excluding deleted-marker orphans.
    var unassignedCandidates: [Candidate] {
        candidates.filter { $0.mark_id == nil }
    }

    /// Candidates pointing at a marker ID not currently in `marks` (e.g. after deleting a marker).
    var orphanedCandidates: [Candidate] {
        candidates.filter { c in
            guard let id = c.mark_id else { return false }
            return !marks.contains { $0.id == id }
        }
    }

    /// Active unassigned comparison versions shown in the collapsed resting row and TopBar A/B switch.
    var visibleComparisonFixes: [Candidate] {
        unassignedCandidates.filter { !archived.contains($0.id) }
    }

    /// Archived unassigned comparison versions.
    var archivedComparisonFixes: [Candidate] {
        unassignedCandidates.filter { archived.contains($0.id) }
    }

    /// The fixed versions listed for a mark (`nil`: those tied to none), without the ones put away.
    func shownCandidates(for markID: String?) -> [Candidate] { candidates(for: markID).filter { !archived.contains($0.id) } }
    /// The ones put away (보관), folded under the list.
    func archivedCandidates(for markID: String?) -> [Candidate] { candidates(for: markID).filter { archived.contains($0.id) } }

    /// 보관: put tried fixes away. They fold under the list, keep their numbers (and number keys) and still play
    /// from their rows. A chosen one is never put away.
    func archive(_ cs: [Candidate]) {
        let ids = cs.map(\.id).filter { id in !marks.contains { $0.chosen_candidate_id == id } }
        guard !ids.isEmpty else { return }
        archived.formUnion(ids)
        writeSettings()
        status = String(localized: "보관함으로 옮겼어요")
    }

    func unarchive(_ cs: [Candidate]) {
        guard !archived.isDisjoint(with: cs.map(\.id)) else { return }
        archived.subtract(cs.map(\.id))
        writeSettings()
        status = String(localized: "보관함에서 꺼냈어요")
    }

    /// Listen to a fixed version at its mark: select the mark, switch the sound, loop the spot, play.
    /// removed: true plays what it took out, false the fixed version itself, nil keeps the current mode
    /// (switching strengths while listening to what was removed).
    /// focus: false for ` and R (listening, not working on the marker: ← → keep moving the playhead).
    func listen(to c: Candidate?, at markID: String?, removed: Bool? = false, focus: Bool = true) {
        // at its marker first: opening a marker gives its fixes the number keys
        if let id = markID, selectedMarkID != id { selectMark(id, hearChoice: c == nil, autoLoop: true) }
        let toSpare = c.map { c in playSlot(of: c).map { $0 == Player.spareSlot && !loadedSlots.contains($0) } ?? true } ?? false
        if toSpare, files == nil { return }
        if let c, toSpare, activeSlot != Player.spareSlot {
            // no number key here: read into the spare slot first; where and how it plays is settled once it is in (this
            // runs again then). Meanwhile what plays goes on as it was, and a read that fails changes nothing (Codex 13차)
            let mode = removed ?? (hearingRemoved && activeSlot != 0)
            autoListen = nil   // a newer choice
            loadSpare(c)
            spareListen = (markID, mode, focus)
            return
        }
        if markID != nil, focus, !toSpare { markFocused = true }
        // at a marker, listening means its loop (a preview of a suggestion elsewhere may still be the loop). The loop
        // goes to the player with the switch made here, in one step: playback outside it (a click elsewhere ended it)
        // moves to its start then, judged where the player renders, and what was heard fades out at the place left
        // (Codex 11차, 12차)
        if markID != nil, selection != nil { selection = nil }
        func act() {
            if let c, toSpare {
                // replacing the spare slot that plays: it is cleared for the new read, and leaves for the original
                // meanwhile, at the marker (not the place left); the new fix plays from there once it is in
                let mode = removed ?? (hearingRemoved && activeSlot != 0)   // clearing the slot below ends the difference
                autoListen = nil   // a newer choice
                loadSpare(c)
                spareListen = (markID, mode, focus)
            } else if let c, let s = playSlot(of: c), !loadedSlots.contains(s) {
                // its number key is still loading (the marker was just opened), or reads again: it plays once it is in
                readAgain(c)
                status = String(localized: "\(number(of: c) ?? s)번 수정본을 읽는 중이에요")
                autoListen = (s, markID, c.id, removed ?? (hearingRemoved && activeSlot != 0), false)
            } else {
                if let removed { hearingRemoved = removed && c != nil }
                setActive(c.flatMap { playSlot(of: $0) } ?? 0)
            }
        }
        if markID != nil, let loop = loopRange {
            if !userDisabledLoop || looping {
                moving(.back(loop), act)
            } else if !loop.contains(cursor) {
                cursor = loop.lowerBound
                moving(.to(loop.lowerBound, loop: nil), act)
            } else {
                act()
            }
        } else {
            act()
        }
        if markID != nil {
            if !userDisabledLoop, !looping { looping = true }   // the loop is in the player already: applyLoop changes nothing there
            selectionChanged()
        }
        if !toSpare { playIfStopped() }
    }

    /// A fix without a number key here goes into the spare slot (one at a time: the one there before goes).
    func loadSpare(_ c: Candidate) {
        guard let f = files, spareCandidateID != c.id else { return }
        clearSlot(Player.spareSlot)
        slotCandidate[Player.spareSlot] = c.id
        spareLoadingID = c.id
        loadSource(slot: Player.spareSlot, file: f.url(c.file))
    }

    /// The fixed side of the 원본 | 고친 소리 switch: the one playing, else the last one heard, else the first.
    /// The fixed version the top bar's switch plays: the one playing, else the last heard, else the first.
    var fixedSlot: Int {
        if activeSlot != 0 { return activeSlot }
        if lastHeard == .master, loadedSlots.contains(Player.masterSlot) { return Player.masterSlot }
        if let m = selectedMark { return readySlot(of: abCandidate(at: m)) }
        // no marker open: the fix heard last, as ` and R play it (0 while it is not read; it may be in no key now)
        if let c = lastFix { return readySlot(of: c) }
        return lastSlot ?? otherSlot ?? 0
    }

    /// Where a fix plays when its audio is in, else 0.
    private func readySlot(of c: Candidate?) -> Int {
        c.flatMap { playSlot(of: $0) }.flatMap { loadedSlots.contains($0) ? $0 : nil } ?? 0
    }

    /// The fix the switch's fixed side stands for: the one in that slot, else (hearing the original) the one `
    /// plays: the open marker's, or with none open the fix heard last.
    private var fixedCandidate: Candidate? {
        if let c = candidate(slot: fixedSlot) { return c }
        guard activeSlot == 0 else { return nil }
        if let m = selectedMark { return abCandidate(at: m) }
        return lastFix
    }

    /// The slot of what was heard last: the 완성본, or the fix while a slot holds it.
    var lastSlot: Int? {
        switch lastHeard {
        case .master: return Player.masterSlot
        case .fix(let id): return candidates.first { $0.id == id }.flatMap { playSlot(of: $0) }
        case nil: return nil
        }
    }

    /// What ` goes to before anything was heard: the first fixed version, or the 완성본 when there is none.
    var otherSlot: Int? {
        firstSlot ?? (loadedSlots.contains(Player.masterSlot) ? Player.masterSlot : nil)
    }

    /// The first number key holding a fixed version not put away (any, if all are): the last open marker's.
    var firstSlot: Int? {
        let held = (1...9).filter { slotCandidate[$0] != nil }
        return held.first { !archived.contains(slotCandidate[$0] ?? "") } ?? held.first
    }

    /// The key cap on the switch's fixed side: the digit of the fix it plays, when one plays it (the open
    /// marker's fixes 1-9).
    var fixedKey: Int? {
        guard fixedSlot != Player.masterSlot, !Player.isCodec(fixedSlot) else { return nil }
        return fixedCandidate.flatMap { key(of: $0) }
    }

    var fixedLabel: String {
        if fixedSlot == Player.masterSlot { return String(localized: "완성본") }
        if let v = codecVersion(slot: fixedSlot) {
            return activeSlot != 0 && hearingRemoved ? String(localized: "차이: \(Self.codecName(v))") : Self.codecName(v)
        }
        // at an open marker its fix, with none open the fix heard last: named even before it is loaded
        guard let c = fixedCandidate else { return String(localized: "수정본") }
        let name = title(of: c)
        return activeSlot != 0 && hearingRemoved ? String(localized: "차이: \(name)") : name
    }

    /// A fixed version's name with its strength: "칙 소리 줄임 · 세게".
    func title(of c: Candidate) -> String {
        guard let s = c.strengthLevel, c.group != nil, !c.label.hasSuffix(s.label) else { return c.shownLabel }
        return "\(c.shownLabel) · \(s.label)"
    }

    /// The listen list: fixed versions in order, one recipe at several strengths folded into one row.
    enum ListenItem: Identifiable, Equatable {
        case single(Candidate)
        case strengths([Candidate])   // soft, normal, hard order; one per strength

        var id: String {
            switch self {
            case .single(let c): return c.id
            case .strengths(let cs): return "g:" + cs.map(\.id).joined(separator: ",")
            }
        }
        var members: [Candidate] {
            switch self {
            case .single(let c): return [c]
            case .strengths(let cs): return cs
            }
        }
    }

    /// Groups by (mark, group). Within a group the newest candidate of each strength wins; an older one of
    /// the same strength stays as its own row, and a group left with one strength is a plain row.
    static func listenItems(_ cs: [Candidate]) -> [ListenItem] {
        var newest: [String: Candidate] = [:]      // "mark|group|strength" -> candidate
        func key(_ c: Candidate) -> String? {
            guard let g = c.group, let s = c.strengthLevel else { return nil }
            return "\(c.mark_id ?? "")|\(g)|\(s.rawValue)"
        }
        for c in cs { if let k = key(c) { newest[k] = c } }
        var groups: [String: [Candidate]] = [:]
        for c in cs where key(c).map({ newest[$0]?.id == c.id }) ?? false {
            groups["\(c.mark_id ?? "")|\(c.group!)", default: []].append(c)
        }
        let order = MarkAmount.allCases
        var out: [ListenItem] = []
        var placed = Set<String>()
        for c in cs {
            if let g = c.group, c.strengthLevel != nil, let members = groups["\(c.mark_id ?? "")|\(g)"],
               members.contains(where: { $0.id == c.id }), members.count > 1 {
                let gk = "\(c.mark_id ?? "")|\(g)"
                if placed.insert(gk).inserted {
                    out.append(.strengths(members.sorted {
                        order.firstIndex(of: $0.strengthLevel!)! < order.firstIndex(of: $1.strengthLevel!)!
                    }))
                }
            } else {
                out.append(.single(c))
            }
        }
        return out
    }
}
