import Foundation

extension AppModel {
    // MARK: AI marks

    /// ai_marks.json (the engine's add_marks): each entry not handled yet becomes a mark with the same id (so fixes
    /// the AI already made on it join it), or gets a receipt saying why not: the id of the mark already on that
    /// spot, or "" when it is not a valid mark. Marks and receipts are written together at once. Nothing else
    /// moves: the open marker, the loop, the cursor, the sound and the focus stay. One ⌘Z takes the batch back.
    func reloadAIMarks() {
        guard let f = files else { return }
        _ = f.changed("ai_marks.json")
        // receipts could not be saved (marks.json does not read, or just broke): the entries wait for it to read again
        guard !marksUnreadable, !marksBrokeUnseen(), let entries = f.read(AIMarksFile.self, "ai_marks.json")?.marks else { return }
        let now = ISO.now()
        var made: [Mark] = []
        var receipts = 0
        for e in entries where !e.id.isEmpty && takenAIMarks[e.id] == nil && !marks.contains(where: { $0.id == e.id }) {
            receipts += 1
            guard let m = aiMark(e, now: now) else { takenAIMarks[e.id] = ""; continue }
            if let same = duplicateOf(m) { takenAIMarks[e.id] = same.id; continue }
            let i = marks.firstIndex { $0.start > m.start } ?? marks.count   // in time order, the rest left as they are
            marks.insert(m, at: i)
            takenAIMarks[e.id] = m.id
            made.append(m)
        }
        guard receipts > 0 else { return }
        marksDirty = true
        writeMarks()
        guard !made.isEmpty else { return }
        let ids = Set(made.map(\.id))
        if let u = undoManager {
            u.registerUndo(withTarget: self) { $0.removeAIMarks(ids) }
            u.setActionName(String(localized: "AI 마커 추가"))
            // ⌘Z now takes this batch back first: the delete panel stops saying ⌘Z brings its marker back
            deletedMark?.commandZ = false
            syncCanUndo()
        }
        let text = String(localized: "AI가 마커 \(made.count)개를 추가했어요")
        status = text
        Announce.say(text)
    }

    /// An entry as a mark, checked as the engine checks it (add_marks): times within the song, a band (both edges,
    /// whole Hz, 20 Hz to Nyquist) only on a range, a stem only one a fix can be made on, a known kind, no picked
    /// note. Otherwise the defaults of M: 보통, keep melody and timing, open.
    private func aiMark(_ e: AIMark, now: String) -> Mark? {
        guard let kind = MarkKind(rawValue: e.kind ?? MarkKind.other.rawValue), e.pitch == nil, e.pitch_part == nil else { return nil }
        let end = e.end ?? e.start
        guard e.start.isFinite, end.isFinite, 0 <= e.start, e.start <= end, end <= duration else { return nil }
        var m = Mark(id: e.id, start: e.start, end: end, kind: kind, note: e.note ?? "", amount: .normal,
                     keep: ["melody", "timing"], anchor: anchor(for: e.start), status: "open", chosen_candidate_id: nil,
                     created: e.created.flatMap { ISO.parse($0) != nil ? $0 : nil } ?? now, updated: now)
        switch (e.fmin, e.fmax) {
        case (nil, nil): break
        case let (lo?, hi?):
            let a = lo.rounded(), b = hi.rounded(), nyquist = Double(meta?.sample_rate ?? 0) / 2
            guard !m.isPoint, 20 <= a, a < b, b <= nyquist else { return nil }
            m.fmin = a; m.fmax = b
        default: return nil
        }
        if let s = e.stem {
            guard fixableStems.contains(where: { $0.part == s }) else { return nil }
            m.stem = s
        }
        m.source = "ai"
        return m
    }

    /// A mark already on the spot (M's rule): start and end each within 10 ms, the same band and stem, no note.
    private func sameSpot(as m: Mark) -> Mark? {
        func band(_ x: Mark) -> [Double]? { x.fmin.flatMap { lo in x.fmax.map { [lo.rounded(), $0.rounded()] } } }
        return marks.first { abs($0.start - m.start) < 0.01 && abs($0.end - m.end) < 0.01 && $0.pitch == nil
            && $0.pitch_part == nil && band($0) == band(m) && $0.stem == m.stem }
    }

    /// The mark an AI mark joins as a duplicate (its receipt names it): the one already on its spot, unless fixes were
    /// made on the AI mark itself (on its id while it was pending). Those would show under no marker and never reach
    /// the other one, so it stays a marker of its own.
    private func duplicateOf(_ m: Mark) -> Mark? {
        candidates.contains { $0.mark_id == m.id } ? nil : sameSpot(as: m)
    }

    /// ⌘Z after AI marks came in: they go (their receipts stay, so ai_marks.json never brings them back).
    private func removeAIMarks(_ ids: Set<String>) {
        let gone = marks.filter { ids.contains($0.id) }
        guard !gone.isEmpty else { return }
        marks.removeAll { ids.contains($0.id) }
        if let s = selectedMarkID, ids.contains(s) {
            selectedMarkID = nil; markFocused = false
            if looping, selection == nil { looping = false }   // it was looping that marker's range
        }
        saveMarks()
        undoManager?.registerUndo(withTarget: self) { $0.putBackAIMarks(gone) }
        undoManager?.setActionName(String(localized: "AI 마커 추가"))
        syncCanUndo()
    }

    /// Its redo: the same marks back, as they were when undone. One whose spot was marked meanwhile joins that mark
    /// instead (receipt: its id), as when the batch came in: one marker per spot.
    private func putBackAIMarks(_ back: [Mark]) {
        for m in back where !marks.contains(where: { $0.id == m.id }) {
            if let same = duplicateOf(m) { takenAIMarks[m.id] = same.id; continue }
            marks.insert(m, at: marks.firstIndex { $0.start > m.start } ?? marks.count)
        }
        saveMarks()
        undoManager?.registerUndo(withTarget: self) { $0.removeAIMarks(Set(back.map(\.id))) }
        undoManager?.setActionName(String(localized: "AI 마커 추가"))
        syncCanUndo()
    }
}
