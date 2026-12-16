import Foundation

extension AppModel {
    // MARK: 비슷한 곳 찾기

    /// Marks longer than this are not searched (the engine refuses them too).
    static let similarMaxLength = 1.0

    func search(for markID: String) -> SimilarSearch? { searches.first { $0.mark_id == markID } }

    /// A marker whose 고정음 제거 is on is searched as its tone (the same pitch standing out elsewhere).
    func toneSearch(_ m: Mark) -> Bool { cards(for: m).contains { $0.kind == CardKind.tonal.rawValue && $0.on } }

    /// What is left to look at for a mark's search, in time order.
    func suggestions(for markID: String) -> [Suggestion] {
        guard marks.contains(where: { $0.id == markID }), let s = search(for: markID) else { return [] }
        return Self.visible(s.suggestions, marks: marks, dismissed: dismissedSuggestions)
    }

    /// The engine keeps places already marked in the file (so deleting a mark brings its place back), and so
    /// stores more than it suggests: show the best `limit` of the rest.
    static let suggestionLimit = 12

    /// Not dismissed and not already a mark. Overlap is a display rule: a mark made later hides a suggestion,
    /// deleting that mark shows it again.
    static func visible(_ list: [Suggestion], marks: [Mark], dismissed: Set<String>, pad: Double = 0.05) -> [Suggestion] {
        Array(list.filter { s in
            !dismissed.contains(s.id) && !marks.contains { m in s.start < m.end + pad && s.end > m.start - pad }
        }.sorted { $0.score > $1.score }.prefix(suggestionLimit)).sorted { $0.start < $1.start }
    }

    /// Every visible suggestion with the mark it came from, for the timeline.
    /// A mark searched more than once (a tone, a spot and a description search) still gives its list once.
    var allSuggestions: [(markID: String, suggestion: Suggestion)] {
        var seen = Set<String>()
        return searches.filter { seen.insert($0.mark_id).inserted }
            .flatMap { s in suggestions(for: s.mark_id).map { (markID: s.mark_id, suggestion: $0) } }
    }

    /// On the timeline only the open mark's suggestions show, so the ruler isn't full of guesses.
    var shownSuggestions: [(markID: String, suggestion: Suggestion)] {
        guard let id = selectedMarkID else { return [] }
        return suggestions(for: id).map { (markID: id, suggestion: $0) }
    }

    func findSimilar(_ markID: String) {
        guard searchingMarkID == nil, let f = files, let m = marks.first(where: { $0.id == markID }) else { return }
        if m.end - m.start > Self.similarMaxLength, !toneSearch(m) {
            status = String(localized: "1초보다 긴 마커는 비슷한 곳 찾기를 할 수 없어요")
            return
        }
        // the engine reads marks.json: write the latest now rather than after the debounce
        guard marksWritten() else { return }
        searchingMarkID = markID
        status = String(localized: "비슷한 곳 찾는 중…")
        launchEngineJob(
            kind: .similar,
            title: String(localized: "비슷한 곳 찾는 중…"),
            args: ["similar", f.root.path, markID],
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.searchingMarkID = nil
            self.reloadSuggestions()
            if cancelled {
                self.status = String(localized: "비슷한 곳 찾기를 취소했어요")
            } else if ok {
                let n = self.suggestions(for: markID).count
                self.status = n > 0 ? String(localized: "비슷한 곳 \(n)개를 찾았어요. 들어 보고 같은 소리면 마커 추가를 누르세요") : String(localized: "비슷한 곳이 없어요")
            } else if !Self.isUVMissing(text) {
                let err = Self.lastError(text)
                let summary = err.isEmpty ? String(localized: "찾지 못했어요") : err
                self.presentError(title: String(localized: "비슷한 곳을 찾지 못했어요"), summary: summary, detail: text)
            }
        }
    }

    /// A suggestion as a mark like the one it was found from: problem, strength, note, band and the same fix
    /// (cards, 배음 제한), rebound to the new place: a 다른 반복 pick points at the source's repetition, so it is
    /// dropped (the engine picks one for the new place), and 배음만 only where the pitch is known there. A tone
    /// search's place gets a narrow band around the tone when the source had none. The source's 수정 대상 (a stem)
    /// comes along, so the same cards run on the same instrument; 배음 제한 only when it followed the vocal (the
    /// new mark has no picked note, so its pitch is the vocal's).
    private func mark(from s: Suggestion, like src: Mark, search: SimilarSearch?, now: String) -> Mark {
        var m = Mark(id: "m" + String(UUID().uuidString.prefix(6)).lowercased(),
                     start: s.start.rounded(toPlaces: 4), end: s.end.rounded(toPlaces: 4), kind: src.kind, note: src.note,
                     amount: src.amount, keep: src.keep, anchor: anchor(for: s.start), status: "open",
                     chosen_candidate_id: nil, created: now, updated: now, fmin: src.fmin, fmax: src.fmax)
        if m.band == nil, let search, search.isTone, let hz = search.tone_hz {
            // around the tone: ±20 Hz up high (the notch is ~±18 Hz; ±50 Hz also took a sung partial 23 Hz away,
            // Grok), narrower for a low hum, never under the engine's 20 Hz
            let half = max(10, min(20, hz * 0.03))
            let nyquist = Double(meta?.sample_rate ?? 48000) / 2
            m.fmin = max(20, (hz - half).rounded())
            m.fmax = min(nyquist, max(m.fmin! + 10, (hz + half).rounded()))
        }
        // the source's own fix: its cards when the user set them or a fix was made from the defaults
        if src.chain != nil || cardCandidate(for: src.id) != nil {
            m.chain = cards(for: src).map { c in
                var c = c
                c.offset = nil                       // that repetition belongs to the source's place
                if c.kind == CardKind.attenuate.rawValue, c.ref == "repeat", m.band != nil { c.ref = "near" }
                // one note's move is not another's: the new place starts moving nothing
                if c.kind == CardKind.pitch.rawValue { c.cents = 0; c.shift_ms = 0 }
                return c
            }
        }
        if let p = src.stem, fixableStems.contains(where: { $0.part == p }) { m.stem = p }
        let vocalPitch = src.pitch_part == nil || src.pitch_part == "vocals"
        if vocalPitch, src.harmonics == "gaps" || (src.harmonics == "partials" && partialsAvailable(m)) {
            m.harmonics = src.harmonics
        }
        return m
    }

    /// 짚기: the suggestion becomes a mark like the one it was found from (problem, strength, note; not asked yet).
    func acceptSuggestion(_ s: Suggestion, from markID: String) {
        guard let src = marks.first(where: { $0.id == markID }) else { return }
        let m = mark(from: s, like: src, search: search(for: markID), now: ISO.now())
        marks.append(m)
        marks.sort { $0.start < $1.start }
        lastAcceptedAll = []
        saveMarks()
        status = String(localized: "마커 추가됨: \(describe(m))")
        // the same fix, made right away at the new place (모두 마커 추가 leaves them to be made when opened)
        if m.chain?.contains(where: \.isActive) == true { scheduleRender(m.id) }
    }

    func acceptAllSuggestions(from markID: String) {
        guard let src = marks.first(where: { $0.id == markID }) else { return }
        let now = ISO.now()
        let made = suggestions(for: markID).map { mark(from: $0, like: src, search: search(for: markID), now: now) }
        guard !made.isEmpty else { return }
        marks.append(contentsOf: made)
        marks.sort { $0.start < $1.start }
        lastAcceptedAll = made.map(\.id)
        saveMarks()
        status = String(localized: "마커 \(made.count)개 추가됨")
    }

    func undoAcceptAll() {
        let ids = Set(lastAcceptedAll)
        guard !ids.isEmpty else { return }
        marks.removeAll { ids.contains($0.id) }
        if let s = selectedMarkID, ids.contains(s) { selectedMarkID = nil }
        lastAcceptedAll = []
        saveMarks()
        status = String(localized: "모두 마커 추가를 되돌렸어요")
    }

    /// 아니에요: not the same sound. Remembered in app.json, so searching again does not bring it back.
    func dismissSuggestion(_ s: Suggestion) {
        dismissedSuggestions.insert(s.id)
        writeSettings()
        if isHearing(s.start, s.end) { selection = nil; selectionChanged() }
        status = String(localized: "목록에서 제외함")
    }

    // MARK: 유사 구간 후보 비교

    var comparisonJob: AppJob? { activeJobs.first { $0.kind == .compare } }

    func compareSimilarity(projects: [URL], audio: [URL], completion: @escaping (SimilarityResult?, String?) -> Void) {
        guard let f = files, comparisonJob == nil, !projects.isEmpty || !audio.isEmpty else { return }
        var args = ["compare-similar", f.root.path, "--json"]
        for url in projects { args += ["--target-project", url.path] }
        for url in audio { args += ["--ref-audio", url.path] }
        launchEngineJob(kind: .compare, title: String(localized: "유사 구간 비교 중…"), args: args, in: f) {
            ok, cancelled, text in
            if cancelled { completion(nil, nil); return }
            if ok, let result = Self.engineResult(SimilarityResult.self, text) {
                completion(result, nil)
            } else {
                completion(nil, String(localized: "비교하지 못했어요. 같은 폴더의 다른 노래 프로젝트나 지원하는 오디오 파일을 골라 주세요."))
            }
        }
    }

    func listenToComparison(_ match: SimilarityResult.Match) {
        if bandSolo { bandSolo = false; applyBand() }
        if !soloStems.isEmpty || !mutedStems.isEmpty { hearAllStems() }
        listenAt(match.self_start, match.self_end, padding: 0)
    }
}
