import Foundation

extension AppModel {
    // MARK: polling and reloads

    func poll() {
        refreshEnvironmentStatus(force: false)
        guard let f = files else { return }
        let stopped = marksUnreadable
        if f.changed("project.json") {
            reloadProjectMeta()
            if files !== f { return }
        }
        if f.changed("lyrics.json") { reloadLyrics() }
        if f.changed("candidates.json") { reloadCandidates() }
        if f.changed("marks.json") { reloadMarks() }
        if f.changed("app.json") { reloadSettings() }
        if f.changed("suggestions.json") { reloadSuggestions() }
        if f.changed("donors.json") { reloadDonors() }
        if f.changed("checkup.json") { reloadCheckup() }
        if f.changed("stems.json") { reloadStems() }
        if f.changed("melody.json") { reloadMelody() }
        if f.changed("tempo.json") { reloadTempo() }
        if f.changed("master.json") { reloadMaster() }
        if f.changed("codec.json") { reloadCodec() }
        // last, as in open(): the marks, lyrics, stems and fixes of this check are in (a stem that just became fixable
        // was refused for good when entries came in mid-check). Entries that waited while saving was stopped come in
        // once marks.json reads again.
        if f.changed("ai_marks.json") || (stopped && !marksUnreadable) { reloadAIMarks() }
    }

    func reloadCheckup() {
        guard let f = files else { return }
        _ = f.changed("checkup.json")
        checkup = f.read(CheckupFile.self, "checkup.json")
    }

    func reloadSuggestions() {
        guard let f = files else { return }
        _ = f.changed("suggestions.json")
        searches = f.read(SuggestionsFile.self, "suggestions.json")?.searches ?? []
    }

    func reloadDonors() {
        guard let f = files else { return }
        _ = f.changed("donors.json")
        donorSearches = f.read(DonorsFile.self, "donors.json")?.searches ?? []
    }

    func reloadLyrics() {
        guard let f = files else { return }
        _ = f.changed("lyrics.json")
        lines = f.read(LyricsFile.self, "lyrics.json")?.lines ?? []
        rebuildWords()
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
    }

    func reloadSettings() {
        guard let f = files else { return }
        _ = f.changed("app.json")
        let settings = f.read(AppSettingsFile.self, "app.json")
        sentBeat = settings?.linked_beat
        refreshLinkedBeat()
        lyricsOffset = settings?.lyrics_offset ?? 0
        dismissedSuggestions = Set(settings?.dismissed_suggestions ?? [])
        dismissedFindings = Set(settings?.dismissed_findings ?? [])
        archived = Set(settings?.archived_candidates ?? [])
        masterSettings = settings?.master ?? MasterSettings()
        rebuildWords()
    }

    func rebuildWords() {
        var out: [FlatWord] = []
        var spans: [LineSpan] = []
        for (li, line) in lines.enumerated() {
            let first = out.count
            for (wi, w) in line.words.enumerated() {
                out.append(FlatWord(id: out.count, line: li + 1, index: wi, text: w.w,
                                    s: w.s + lyricsOffset, e: w.e + lyricsOffset, est: w.est))
            }
            let ws = out[first..<out.count]
            spans.append(LineSpan(index: li, text: line.text, section: line.section.map(Names.section),
                                  s: ws.first?.s ?? line.start + lyricsOffset,
                                  e: max(ws.map(\.e).max() ?? line.end + lyricsOffset, ws.first?.s ?? line.start + lyricsOffset),
                                  words: first..<out.count))
        }
        words = out
        lineSpans = spans
        refreshAnchors()
    }

    /// Marks describe their place by the nearest word. When the word times change (Suno timings replace
    /// Whisper's, or the lyrics offset moves) the mark stays where it is and only that description follows.
    private func refreshAnchors() {
        guard !words.isEmpty, !marks.isEmpty else { return }
        var changed = false
        for i in marks.indices {
            let a = anchor(for: marks[i].start)
            if a != marks[i].anchor { marks[i].anchor = a; changed = true }
        }
        if changed { saveMarks() }
    }

    func reloadMarks() {
        guard let f = files else { return }
        _ = f.changed("marks.json")
        guard let file = readMarks(f) else {
            if f.exists("marks.json") {
                // there but unreadable (or a newer app's): keep the marks shown, and write nothing over the file
                // until it reads again
                marksUnreadable = true
                status = String(localized: "marks.json을 읽지 못해 저장을 멈췄어요")
                return
            }
            guard marksUnreadable else {
                marks = []
                marksOnDisk = []
                applyBand()
                return
            }
            // the file that did not read was moved away: the marks kept meanwhile are the only copy, so they are
            // saved now (they used to be dropped, and the next save wrote an empty list over them). AI marks that
            // waited come in at the end of this check (poll).
            marksUnreadable = false
            guard writeMarks() else { return }   // one that does not read is back already: stopped again
            status = String(localized: "marks.json 저장을 다시 시작했어요")
            renderWaiting()
            return
        }
        let recovered = marksUnreadable
        // read again after saving stopped: what the app changed meanwhile (memo, 선택, request, cards, a delete, a new
        // mark) is kept, as is what the file changed; a mark both changed is taken as the file has it. The same when
        // the file changed under an edit made here that is not saved yet (within the 0.25 s before its write).
        let unsaved = marksDirty && !recovered
        let merged = recovered || unsaved ? Self.mergeAfterStop(base: marksOnDisk, mine: marks, file: file.marks) : file.marks
        marksUnreadable = false
        marks = merged
        marksOnDisk = file.marks
        // a receipt is never taken back: one this app wrote stays even if the file lost it
        takenAIMarks.merge(file.taken_ai_marks ?? [:]) { mine, _ in mine }
        if recovered, merged != file.marks || takenAIMarks != (file.taken_ai_marks ?? [:]) { writeMarks() }
        if unsaved {
            if merged == file.marks { marksDirty = false; marksWork?.cancel() } else { saveMarks() }
        }
        applyBand()   // the open mark's band may have changed or gone
        // saving again (unless that write found it broken again): the card renders that waited are made now, the AI
        // marks that waited come in at the end of this check (poll)
        if recovered, !marksUnreadable {
            status = String(localized: "marks.json 저장을 다시 시작했어요")
            renderWaiting()
        }
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
    }

    /// Saving resumed: the card renders asked for while it was stopped, for marks still there with cards to make
    /// (or a card fix to take away when all are off now).
    private func renderWaiting() {
        let ids = renderAfterStop
        renderAfterStop = []
        for m in marks where ids.contains(m.id) && (cards(for: m).contains(where: \.isActive) || cardCandidate(for: m.id) != nil) {
            scheduleRender(m.id)
        }
    }

    /// The marks after marks.json reads again, worked out three ways from `base`, the marks it held when it last read
    /// or was written. A mark the file changed since (or added) is taken as the file has it, also when the app changed
    /// it too; one the file left as it was is the app's (its edit, or gone when the app deleted it); marks the app
    /// added keep their place in time unless the file has one with that id or on that spot. A file put back as it was
    /// gives the app's own list; with no base (the file did not read at open) every mark on screen is new.
    static func mergeAfterStop(base: [Mark], mine: [Mark], file: [Mark]) -> [Mark] {
        let before = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Dictionary(mine.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Mark] = []
        for f in file {
            guard let b = before[f.id], f == b else { out.append(f); continue }   // new or changed in the file
            if let m = now[f.id] { out.append(m) }                                  // left as it was there: the app's
        }
        for m in mine where before[m.id] == nil && !out.contains(where: { $0.id == m.id || isSameSpot($0, m) }) {
            out.insert(m, at: out.firstIndex { $0.start > m.start } ?? out.count)
        }
        return out
    }

    func reloadCandidates() {
        guard let f = files else { return }
        _ = f.changed("candidates.json")
        let file = f.read(CandidatesFile.self, "candidates.json")
        // numbered over the whole list as written: a fix whose audio is missing still holds its number
        numbers = file?.numbers ?? [:]
        // only candidates whose audio is already on disk (the engine writes the WAV before the JSON)
        candidates = (file?.candidates ?? []).filter { FileManager.default.fileExists(atPath: f.url($0.file).path) }
        cleanCandidateCache(in: f)
        fillSlots(for: slotOwner)
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
    }

    /// Removes orphaned `.f32` candidate caches left behind by replaced or removed renders.
    private func cleanCandidateCache(in f: ProjectFiles) {
        let cache = f.root.appendingPathComponent(".cache")
        var keepPrefixes: [String] = []
        if let audio = meta?.audio {
            keepPrefixes.append(((audio as NSString).lastPathComponent as NSString).deletingPathExtension + "-")
        }
        if let m = master {
            keepPrefixes.append(((m.file as NSString).lastPathComponent as NSString).deletingPathExtension + "-")
        }
        for c in candidates {
            keepPrefixes.append(((c.file as NSString).lastPathComponent as NSString).deletingPathExtension + "-")
        }
        for p in loadingSlots.values {
            keepPrefixes.append(((p as NSString).lastPathComponent as NSString).deletingPathExtension + "-")
        }
        for p in reads.keys {
            keepPrefixes.append(((p as NSString).lastPathComponent as NSString).deletingPathExtension + "-")
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
        where !name.hasPrefix("master-") && name.hasSuffix(".f32")
            && !keepPrefixes.contains(where: { name.hasPrefix($0) }) {
            try? FileManager.default.removeItem(at: cache.appendingPathComponent(name))
        }
    }
}
