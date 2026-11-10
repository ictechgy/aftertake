import AppKit
import Foundation
import SwiftUI

struct FlatWord: Identifiable, Equatable {
    var id: Int          // index in the flattened list
    var line: Int        // 1-based
    var index: Int       // 0-based within the line
    var text: String
    var s: Double
    var e: Double
    var est: Bool
}

/// The playhead, kept apart from AppModel so only the views that show time redraw at 60 Hz.
@MainActor
final class PlayClock: ObservableObject {
    @Published var time: Double = 0
}

@MainActor
final class AppModel: ObservableObject {
    let clock = PlayClock()
    // project
    @Published private(set) var root: URL?
    @Published private(set) var meta: ProjectMeta?
    @Published private(set) var lines: [LyricLine] = []
    @Published private(set) var words: [FlatWord] = []
    @Published private(set) var marks: [Mark] = []
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var lyricsOffset: Double = 0
    @Published var status: String = ""
    @Published private(set) var projectList: [URL] = []

    // audio + analysis
    private(set) var player: Player?
    @Published private(set) var loadedSlots: Set<Int> = []
    private(set) var peaks: [Int: Peaks] = [:]
    private(set) var spectrograms: [Int: Spectrogram] = [:]
    @Published private(set) var analysisVersion = 0

    // interaction
    var cursor: Double {
        get { clock.time }
        set { clock.time = newValue }
    }
    @Published var selection: ClosedRange<Double>?
    @Published var selectedMarkID: String?
    @Published private(set) var activeSlot = 0
    @Published private(set) var lastCandidateSlot: Int?
    @Published var looping = false { didSet { applyLoop(); scheduleSession() } }
    @Published var loudnessMatch = false { didSet { applyGains() } }
    @Published private(set) var appliedGains = [Float](repeating: 1, count: Player.slotCount)
    @Published private(set) var isPlaying = false
    @Published var lastKind: MarkKind = .noise
    /// Bumped to ask the timeline to scroll a time into view.
    @Published var revealRequest: (time: Double, serial: Int) = (0, 0)
    /// Debug (SONGSTUDIO_VIEW=a,b): viewport to show.
    @Published var debugView: (Double, Double)?

    private var files: ProjectFiles?
    private var pollTimer: Timer?
    private var tickTimer: Timer?
    private var sessionWork: DispatchWorkItem?
    private var marksWork: DispatchWorkItem?
    private var loadingSlots: [Int: String] = [:]   // slot -> file path being decoded or loaded
    private var slotCandidate: [Int: String] = [:]  // slot -> candidate id whose audio the slot holds
    private let work = DispatchQueue(label: "songstudio.decode", qos: .userInitiated, attributes: .concurrent)

    var duration: Double { meta?.duration ?? 0 }
    var title: String { meta?.title ?? "SongStudio" }

    // MARK: open

    func open(_ url: URL) {
        if files != nil { flush() }
        marksWork = nil
        sessionWork = nil
        stop()
        pollTimer?.invalidate()
        let f = ProjectFiles(root: url)
        guard let m = f.read(ProjectMeta.self, "project.json") else {
            status = "프로젝트를 열 수 없습니다: \(url.lastPathComponent)"
            return
        }
        files = f
        root = url
        meta = m
        UserDefaults.standard.set(url.path, forKey: "lastProject")
        peaks = [:]; spectrograms = [:]; loadedSlots = []; loadingSlots = [:]; slotCandidate = [:]
        selection = nil; selectedMarkID = nil; cursor = 0; activeSlot = 0; lastCandidateSlot = nil
        player = Player(sampleRate: Double(m.sample_rate), channels: m.channels)
        _ = f.changed("project.json")
        reloadLyrics(); reloadMarks(); reloadSettings(); reloadCandidates()
        loadSource(slot: 0, file: f.url(m.audio))
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        status = "\(m.title) 열림"
        projectList = Paths.listProjects()
        writeSession()
    }

    func openLastOrFirst() {
        projectList = Paths.listProjects()
        if let p = UserDefaults.standard.string(forKey: "lastProject"),
           FileManager.default.fileExists(atPath: p + "/project.json") {
            open(URL(fileURLWithPath: p))
        } else if let first = projectList.first {
            open(first)
        }
    }

    // MARK: polling and reloads

    private func poll() {
        guard let f = files else { return }
        if f.changed("lyrics.json") { reloadLyrics() }
        if f.changed("candidates.json") { reloadCandidates() }
        if f.changed("marks.json") { reloadMarks() }
        if f.changed("app.json") { reloadSettings() }
    }

    private func reloadLyrics() {
        guard let f = files else { return }
        _ = f.changed("lyrics.json")
        lines = f.read(LyricsFile.self, "lyrics.json")?.lines ?? []
        rebuildWords()
    }

    private func reloadSettings() {
        guard let f = files else { return }
        _ = f.changed("app.json")
        lyricsOffset = f.read(AppSettingsFile.self, "app.json")?.lyrics_offset ?? 0
        rebuildWords()
    }

    private func rebuildWords() {
        var out: [FlatWord] = []
        for (li, line) in lines.enumerated() {
            for (wi, w) in line.words.enumerated() {
                out.append(FlatWord(id: out.count, line: li + 1, index: wi, text: w.w,
                                    s: w.s + lyricsOffset, e: w.e + lyricsOffset, est: w.est))
            }
        }
        words = out
    }

    private func reloadMarks() {
        guard let f = files else { return }
        _ = f.changed("marks.json")
        marks = f.read(MarksFile.self, "marks.json")?.marks ?? []
    }

    private func reloadCandidates() {
        guard let f = files else { return }
        _ = f.changed("candidates.json")
        let all = f.read(CandidatesFile.self, "candidates.json")?.candidates ?? []
        // only candidates whose audio is already on disk (the engine writes the WAV before the JSON)
        candidates = all.filter { FileManager.default.fileExists(atPath: f.url($0.file).path) }
        var wanted: [Int: Candidate] = [:]
        for c in candidates { if let s = c.slot, (1...9).contains(s) { wanted[s] = c } }
        for slot in 1...9 {
            if let c = wanted[slot] {
                let path = f.url(c.file).path
                if slotCandidate[slot] != c.id || loadingSlots[slot] != path {
                    if slotCandidate[slot] != nil { clearSlot(slot) }   // never play the old audio under a new label
                    slotCandidate[slot] = c.id
                    loadSource(slot: slot, file: f.url(c.file))
                }
            } else if loadingSlots[slot] != nil || slotCandidate[slot] != nil {
                clearSlot(slot)
            }
        }
    }

    private func clearSlot(_ slot: Int) {
        loadingSlots[slot] = nil
        slotCandidate[slot] = nil
        if activeSlot == slot { setActive(0) }
        player?.setSource(slot, nil)
        peaks[slot] = nil; spectrograms[slot] = nil
        loadedSlots.remove(slot)
        analysisVersion += 1
    }

    private func loadSource(slot: Int, file: URL) {
        guard let root else { return }
        loadingSlots[slot] = file.path
        let cache = root.appendingPathComponent(".cache")
        if slot == 0 { status = "오디오 읽는 중…" }
        work.async { [weak self] in
            do {
                let pcm = try PCM.load(file, cacheDir: cache)
                let pk = Peaks(pcm)
                DispatchQueue.main.async {
                    guard let self, self.loadingSlots[slot] == file.path else { return }
                    self.player?.setSource(slot, pcm)
                    self.peaks[slot] = pk
                    self.loadedSlots.insert(slot)
                    self.analysisVersion += 1
                    if slot == 0 { self.status = "" }
                    self.applyGains()
                }
                let sp = Spectrogram.compute(pcm)
                DispatchQueue.main.async {
                    guard let self, self.loadingSlots[slot] == file.path else { return }
                    self.spectrograms[slot] = sp
                    self.analysisVersion += 1
                }
            } catch {
                DispatchQueue.main.async { self?.status = "오디오를 읽지 못했습니다: \(file.lastPathComponent)" }
            }
        }
    }

    // MARK: transport

    private func tick() {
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
        }
    }

    func stop() {
        player?.pause()
        isPlaying = false
    }

    func seek(_ t: Double) {
        let c = max(0, min(t, max(duration, player?.source(0)?.duration ?? 0)))
        cursor = c
        if looping, let r = loopRange, !r.contains(c) { looping = false }
        player?.seek(c)
        if loudnessMatch { applyGains() }
        scheduleSession()
    }

    func setActive(_ slot: Int) {
        guard let p = player else { return }
        if slot != 0 && !loadedSlots.contains(slot) {
            status = "\(slot)번 후보가 없습니다"
            return
        }
        if p.setActive(slot) {
            activeSlot = slot
            if slot != 0 { lastCandidateSlot = slot }
            applyGains()
            scheduleSession()
        }
    }

    /// `: original <-> the last candidate heard.
    func toggleAB() {
        if activeSlot != 0 { setActive(0) }
        else if let s = lastCandidateSlot ?? candidates.compactMap({ $0.slot }).min() { setActive(s) }
    }

    func candidate(slot: Int) -> Candidate? { candidates.first { $0.slot == slot } }

    var activeLabel: String {
        activeSlot == 0 ? "원본" : "\(activeSlot). \(candidate(slot: activeSlot)?.label ?? "")"
    }

    /// The range to repeat: the selection, else the selected mark (a point gets ±0.2 s).
    var loopRange: ClosedRange<Double>? {
        if let s = selection, s.upperBound - s.lowerBound > 0.02 { return s }
        if let m = selectedMark { return m.isPoint ? max(0, m.start - 0.2)...(m.start + 0.2) : m.start...m.end }
        return nil
    }

    private func applyLoop() {
        guard let p = player else { return }
        if looping, let r = loopRange {
            p.setLoop(r)
            if !p.isPlaying { p.seek(r.lowerBound); cursor = r.lowerBound }
        } else {
            p.setLoop(nil)
        }
        applyGains()
    }

    /// With loudness match on, every candidate is scaled so its RMS over the loop (or around the cursor)
    /// equals the original's, so a quieter fix does not lose the comparison for being quieter.
    private func applyGains() {
        guard let p = player else { return }
        var gains = [Float](repeating: 1, count: Player.slotCount)
        defer {
            for s in 0..<Player.slotCount { p.setGain(s, gains[s]) }
            if gains != appliedGains { appliedGains = gains }
        }
        guard loudnessMatch, let orig = p.source(0) else { return }
        let r = loopRange ?? max(0, cursor - 2)...(cursor + 2)
        let a = Int(r.lowerBound * orig.sampleRate), b = Int(r.upperBound * orig.sampleRate)
        let ro = orig.rms(a, b)
        for s in 1..<Player.slotCount {
            guard let c = p.source(s) else { continue }
            let rc = c.rms(a, b)
            guard rc > 1e-6, ro > 1e-6 else { continue }
            gains[s] = Float(min(4, max(0.25, ro / rc)))   // ±12 dB
        }
    }

    var gainNote: String? {
        guard loudnessMatch, activeSlot != 0 else { return nil }
        return String(format: "%+.1f dB", 20 * log10(Double(appliedGains[activeSlot])))
    }

    func selectionChanged() {
        if looping { applyLoop() } else if loudnessMatch { applyGains() }
        scheduleSession()
    }

    // MARK: words

    func word(at t: Double) -> FlatWord? { words.first { $0.s <= t && t < $0.e } }

    func playWord(_ w: FlatWord) {
        selectedMarkID = nil
        selection = w.s...w.e
        cursor = w.s
        player?.seek(w.s)
        looping = true
        if !(player?.isPlaying ?? false) { togglePlay() }
        selectionChanged()
    }

    func reveal(_ t: Double) { revealRequest = (t, revealRequest.serial + 1) }

    func nudgeLyrics(_ delta: Double) {
        lyricsOffset = (lyricsOffset + delta).rounded(toPlaces: 3)
        files?.write(AppSettingsFile(lyrics_offset: lyricsOffset), "app.json")
        rebuildWords()
        status = String(format: "가사 오프셋 %+.2f초", lyricsOffset)
    }

    func resetLyricsOffset() { nudgeLyrics(-lyricsOffset) }

    // MARK: marks

    var selectedMark: Mark? { marks.first { $0.id == selectedMarkID } }

    func anchor(for t: Double) -> Anchor? {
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
        return Anchor(line: w.line, word: w.index, text: w.text, word_start: w.s.rounded(toPlaces: 3),
                      offset: (t - w.s).rounded(toPlaces: 3), est: w.est)
    }

    /// M: a range mark from the selection, else a point mark at the cursor.
    func addMark() {
        let (a, b): (Double, Double)
        if let s = selection, s.upperBound - s.lowerBound > 0.005 { (a, b) = (s.lowerBound, s.upperBound) }
        else { (a, b) = (cursor, cursor) }
        let now = ISO.now()
        let m = Mark(id: "m" + String(UUID().uuidString.prefix(6)).lowercased(),
                     start: a.rounded(toPlaces: 4), end: b.rounded(toPlaces: 4), kind: lastKind, note: "",
                     amount: .normal, keep: ["melody", "timing"], anchor: anchor(for: a), status: "open",
                     chosen_candidate_id: nil, created: now, updated: now)
        marks.append(m)
        marks.sort { $0.start < $1.start }
        selectedMarkID = m.id
        selection = nil
        saveMarks()
        selectionChanged()
        status = "짚음: \(describe(m))"
    }

    func updateMark(_ id: String, _ body: (inout Mark) -> Void) {
        guard let i = marks.firstIndex(where: { $0.id == id }) else { return }
        var m = marks[i]
        body(&m)
        if m.end < m.start { swap(&m.start, &m.end) }
        m.start = max(0, m.start); m.end = max(m.start, m.end)
        m.anchor = anchor(for: m.start)
        m.updated = ISO.now()
        marks[i] = m
        saveMarks()
        if looping { applyLoop() }
    }

    func setKind(_ id: String, _ k: MarkKind) {
        lastKind = k
        updateMark(id) { $0.kind = k }
    }

    func deleteMark(_ id: String) {
        marks.removeAll { $0.id == id }
        if selectedMarkID == id { selectedMarkID = nil }
        saveMarks()
    }

    func selectMark(_ id: String?, reveal shouldReveal: Bool = true) {
        selectedMarkID = id
        guard let m = selectedMark else { return }
        selection = nil
        let t = m.isPoint ? max(0, m.start - 0.2) : m.start
        cursor = t
        player?.seek(t)
        if shouldReveal { reveal(m.start) }
        if looping { applyLoop() }
        scheduleSession()
    }

    /// Arrow keys: move the selected mark by `delta` seconds (both edges).
    func nudgeSelectedMark(_ delta: Double) {
        guard let id = selectedMarkID else { return }
        updateMark(id) { $0.start += delta; $0.end += delta }
        if let m = selectedMark { status = "\(describe(m))" }
    }

    func choose(_ c: Candidate, for markID: String?) {
        guard let id = markID ?? c.mark_id ?? selectedMarkID else {
            status = "고를 표시가 없습니다. 표시를 먼저 고르세요"
            return
        }
        updateMark(id) { $0.chosen_candidate_id = c.id; $0.status = "resolved" }
        status = "「\(c.label)」을(를) 골랐습니다"
    }

    func reopen(_ id: String) { updateMark(id) { $0.status = "open"; $0.chosen_candidate_id = nil } }

    func describe(_ m: Mark) -> String {
        var s = m.isPoint ? Fmt.time(m.start, ms: true) : "\(Fmt.time(m.start, ms: true))–\(Fmt.time(m.end, ms: true))"
        if let a = m.anchor {
            let dir = a.offset < 0 ? "앞" : "뒤"
            s += abs(a.offset) < 0.005 ? " 「\(a.text)」 시작" : String(format: " 「%@」 시작 %.2f초 %@", a.text, abs(a.offset), dir)
        }
        return s
    }

    private func saveMarks() {
        marksWork?.cancel()
        let snapshot = marks
        let target = files   // the project these marks belong to, even if another one is opened meanwhile
        let w = DispatchWorkItem { target?.write(MarksFile(marks: snapshot), "marks.json") }
        marksWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    // MARK: session

    func scheduleSession() {
        sessionWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.writeSession() }
        sessionWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
    }

    private func writeSession() {
        guard let f = files else { return }
        let sel = selection.map { SessionFile.Range(start: $0.lowerBound.rounded(toPlaces: 4), end: $0.upperBound.rounded(toPlaces: 4)) }
        let active = activeSlot == 0 ? "original" : (candidate(slot: activeSlot)?.id ?? "original")
        f.write(SessionFile(pid: ProcessInfo.processInfo.processIdentifier, playhead: cursor.rounded(toPlaces: 4),
                            selection: sel, active_source: active, active_label: activeLabel, loop: looping,
                            updated: ISO.now()), "session.json")
    }

    /// On quit: cancel the debounced writes and write the current state now.
    func flush() {
        marksWork?.cancel()
        sessionWork?.cancel()
        if files != nil { files?.write(MarksFile(marks: marks), "marks.json") }
        writeSession()
    }

    // MARK: import

    func importSong(_ dir: URL) {
        guard let uv = Paths.uv else { status = "uv를 찾지 못했습니다"; return }
        status = "가져오는 중: \(dir.lastPathComponent)…"
        let engine = Paths.engineDir.path
        work.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: uv)
            p.arguments = ["run", "--project", engine, "songstudio-engine", "import", dir.path]
            var env = ProcessInfo.processInfo.environment
            env["SONGSTUDIO_PROJECTS"] = Paths.projectsRoot.path
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            do { try p.run() } catch {
                DispatchQueue.main.async { self?.status = "가져오기 실행 실패: \(error.localizedDescription)" }
                return
            }
            p.waitUntilExit()
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                if p.terminationStatus == 0,
                   let line = text.split(separator: "\n").last(where: { $0.hasPrefix("프로젝트: ") }) {
                    self.open(URL(fileURLWithPath: String(line.dropFirst("프로젝트: ".count))))
                } else {
                    self.status = text.split(separator: "\n").last.map(String.init) ?? "가져오기 실패"
                }
            }
        }
    }
}

enum Fmt {
    static func time(_ t: Double, ms: Bool = false) -> String {
        let t = max(0, t)
        let m = Int(t / 60), s = t - Double(m * 60)
        return ms ? String(format: "%d:%06.3f", m, s) : String(format: "%d:%04.1f", m, s)
    }
}

extension Double {
    func rounded(toPlaces p: Int) -> Double {
        let k = pow(10, Double(p))
        return (self * k).rounded() / k
    }
}
