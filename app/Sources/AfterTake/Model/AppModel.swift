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

/// A lyric line where it is actually sung: from its first word's start to its last word's end.
struct LineSpan: Equatable {
    var index: Int       // 0-based line number
    var text: String
    var section: String?
    var s: Double
    var e: Double
    var words: Range<Int>   // indices into AppModel.words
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
    @Published private(set) var lineSpans: [LineSpan] = []
    @Published private(set) var marks: [Mark] = []
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var lyricsOffset: Double = 0
    /// 비슷한 곳 찾기: the engine's searches (suggestions.json), what the user dismissed, and the mark being searched.
    @Published private(set) var searches: [SimilarSearch] = []
    @Published private(set) var dismissedSuggestions: Set<String> = []
    @Published private(set) var searchingMarkID: String?
    /// 다른 반복: the engine's donor searches (donors.json) and the mark being searched.
    @Published private(set) var donorSearches: [DonorSearch] = []
    @Published private(set) var searchingDonorsMarkID: String?
    /// 곡 전체 점검: the engine's findings (checkup.json), what the user dismissed, and whether it is running.
    @Published private(set) var checkup: CheckupFile?
    @Published private(set) var dismissedFindings: Set<String> = []
    @Published private(set) var checkingUp = false
    /// 악기별 소리 (stems.json): the parts, which are loaded, and what the user is listening to.
    @Published private(set) var stems: StemsFile?
    /// 음표 (melody.json) and the part shown in the piano-roll lane (nil: lane hidden).
    @Published private(set) var melody: MelodyFile?
    @Published var notePart: String?
    @Published private(set) var loadedStems: Set<String> = []
    /// Counts 이펙트로 열기 presses, so the open marker can switch to 직접 수정 each time.
    @Published private(set) var cardsOpened = 0
    private(set) var stemPeaks: [String: Peaks] = [:]
    private var stemFiles: [String: String] = [:]          // part -> file path loaded or loading
    @Published private(set) var soloStems: Set<String> = []
    @Published private(set) var mutedStems: Set<String> = []
    /// 처리 카드: the mark whose cards are being rendered, and marks changed meanwhile (rendered next).
    @Published private(set) var renderingMarkID: String?

    // 완성본: the chosen fixes put together by the engine (master.json), played in its own slot
    @Published private(set) var master: MasterFile?
    @Published private(set) var masterSettings = MasterSettings()
    enum MasterWork { case building, exporting, codec }
    @Published private(set) var masterWork: MasterWork?
    @Published private(set) var lastExport: URL?
    /// 코덱 미리듣기 (codec.json), only when it was made from the 완성본 there now: its versions play in the
    /// codec slots (12...14), in order.
    @Published private(set) var codec: CodecFile?
    /// The codec version ` pairs with the 완성본: set by playing one, kept while going back and forth with the
    /// 완성본, dropped when anything else plays (the 완성본's own row pairs it with the original again).
    @Published private(set) var codecPartner: Int?
    private var renderAgain: Set<String> = []
    private(set) var renderWork: [String: DispatchWorkItem] = [:]
    /// After a render: switch to this slot once its audio is loaded, if the user is still at that mark (nil: any)
    /// listening to the original; `removed` goes back to hearing the difference.
    private var autoListen: (slot: Int, markID: String?, candidateID: String, removed: Bool)?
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
    @Published var selection: ClosedRange<Double>? { didSet { if selection == nil, selectionBand != nil { selectionBand = nil } } }
    /// A box dragged on the frequency view: the selection's frequency band (Hz). M makes a mark with it.
    @Published var selectionBand: ClosedRange<Double>? { didSet { applyBand() } }
    @Published var selectedMarkID: String? {
        didSet {
            guard oldValue != selectedMarkID else { return }
            applyBand()
            // a fix still loading for the marker that was open must not play, and reopen that marker, once it is in
            if let w = spareListen, w.markID != selectedMarkID { spareListen = nil }
        }
    }
    /// The window's undo manager (the window's view hands it over): ⌘Z brings a deleted marker back.
    weak var undoManager: UndoManager?
    /// The marker just deleted, for the panel's 되돌리기 (the same as ⌘Z) while it shows.
    struct DeletedMark: Equatable {
        let mark: Mark
        let number: Int
        let title: String
        let wasOpen: Bool
        let token = UUID()
    }
    @Published private(set) var deletedMark: DeletedMark?
    /// The project the marker steps in ⌘Z belong to (reopening the same one keeps them).
    private var shownRoot: URL?
    /// 이 대역만 듣기 (B): play only the band of the selection or the open mark.
    @Published private(set) var bandSolo = false
    /// True right after the user picked a mark (pin, row, drag); a plain timeline click clears it, so the
    /// arrow keys and Delete act on a mark only when the user is working on that mark, not after moving away.
    private(set) var markFocused = false
    @Published private(set) var activeSlot = 0
    /// Hearing what the active fixed version took out (original minus it) instead of the fixed version.
    @Published private(set) var hearingRemoved = false
    @Published private(set) var lastCandidateSlot: Int?
    /// Fixed versions the user put away (보관, app.json): folded under the list, still playable from their rows.
    @Published private(set) var archived: Set<String> = []
    /// The fixed version in the spare slot (one without a number key, played from its row), and the one being
    /// loaded there to play as soon as it is in.
    @Published private(set) var spareLoadingID: String?
    private var spareCandidateID: String?
    private var spareListen: (markID: String?, removed: Bool?, focus: Bool)?
    @Published var looping = false { didSet { applyLoop(); scheduleSession() } }
    /// 재생 속도 (0.5, 0.75, 1): slower with the pitch kept, for hearing a fast spot.
    @Published var speed: Float = 1 { didSet { player?.rate = speed } }
    static let speeds: [Float] = [0.25, 0.5, 0.75, 1]

    /// [ / ]: one step slower or faster.
    func stepSpeed(_ dir: Int) {
        let i = Self.speeds.firstIndex(of: speed) ?? Self.speeds.count - 1
        speed = Self.speeds[min(Self.speeds.count - 1, max(0, i + dir))]
        status = String(localized: "재생 속도 \(Fmt.speed(speed))")
    }
    /// On by default: a quieter fixed version should not lose the comparison for being quieter.
    @Published var loudnessMatch = true { didSet { applyGains() } }
    /// The frequency picture is for hunting clicks; off unless asked for.
    /// A screenshot run (AFTERTAKE_SNAPSHOT) leaves the user's saved view settings alone.
    static let debugRun = ProcessInfo.processInfo.environment["AFTERTAKE_SNAPSHOT"] != nil
    /// One-time bubbles: not in screenshot runs unless AFTERTAKE_HINTS=1 asks to check them.
    static let showsHints = !debugRun || ProcessInfo.processInfo.environment["AFTERTAKE_HINTS"] == "1"
    @Published var showSpectrum = UserDefaults.standard.bool(forKey: "showSpectrum") {
        didSet { if !Self.debugRun { UserDefaults.standard.set(showSpectrum, forKey: "showSpectrum") } }
    }
    @Published private(set) var appliedGains = [Float](repeating: 1, count: Player.slotCount)
    @Published private(set) var isPlaying = false
    @Published var lastKind: MarkKind = .noise
    /// Bumped to ask the timeline to scroll a time into view.
    @Published var revealRequest: (time: Double, serial: Int) = (0, 0)
    /// Bumped to ask the timeline to zoom (top bar buttons).
    @Published var zoomRequest: (command: ZoomCommand, serial: Int) = (.fit, 0)
    /// Debug (AFTERTAKE_VIEW=a,b): viewport to show.
    @Published var debugView: (Double, Double)?

    private var files: ProjectFiles?
    private var pollTimer: Timer?
    private var tickTimer: Timer?
    private var sessionWork: DispatchWorkItem?
    private var marksWork: DispatchWorkItem?
    private var loadingSlots: [Int: String] = [:]   // slot -> file path being decoded or loaded
    private var loadedFiles: [Int: String] = [:]    // slot -> file path of the audio it plays now
    private var slotCandidate: [Int: String] = [:]  // slot -> candidate id whose audio the slot holds
    private let work = DispatchQueue(label: "aftertake.decode", qos: .userInitiated, attributes: .concurrent)

    var duration: Double { meta?.duration ?? 0 }
    var title: String { meta?.title ?? "AfterTake" }

    // MARK: open

    func open(_ url: URL) {
        if files != nil { flush() }
        marksWork = nil
        sessionWork = nil
        stop()
        pollTimer?.invalidate()
        let f = ProjectFiles(root: url)
        guard let m = f.read(ProjectMeta.self, "project.json") else {
            status = String(localized: "프로젝트를 열 수 없어요: \(url.lastPathComponent)")
            return
        }
        files = f
        root = url
        meta = m
        UserDefaults.standard.set(url.path, forKey: "lastProject")
        peaks = [:]; spectrograms = [:]; loadedSlots = []; loadingSlots = [:]; loadedFiles = [:]; slotCandidate = [:]
        spareCandidateID = nil; spareLoadingID = nil; spareListen = nil; archived = []
        selection = nil; selectedMarkID = nil; cursor = 0; activeSlot = 0; lastCandidateSlot = nil
        // a deleted marker belongs to the project it came from: never bring it back into another one
        if url != shownRoot { deletedMark = nil; undoManager?.removeAllActions(withTarget: self) }
        shownRoot = url
        // the previous project's marks and offset must be gone before the new lyrics load: rebuilding the
        // words re-anchors marks and saves them, which would write them into this project
        marks = []; lyricsOffset = 0
        hearingRemoved = false
        bandSolo = false; selectionBand = nil
        searches = []; dismissedSuggestions = []; searchingMarkID = nil
        donorSearches = []; searchingDonorsMarkID = nil
        checkup = nil; dismissedFindings = []; checkingUp = false
        stems = nil; loadedStems = []; stemPeaks = [:]; stemFiles = [:]; soloStems = []; mutedStems = []
        melody = nil; notePart = nil; pickedNote = nil
        master = nil; masterSettings = MasterSettings(); masterWork = nil; lastExport = nil
        codec = nil; codecPartner = nil
        // a render of the previous project finishing later is ignored (files !== f); start clean here
        renderingMarkID = nil; renderAgain = []; autoListen = nil
        renderWork.values.forEach { $0.cancel() }; renderWork = [:]
        player = Player(sampleRate: Double(m.sample_rate), channels: m.channels)
        player?.rate = speed
        _ = f.changed("project.json")
        reloadLyrics(); reloadMarks(); reloadSettings(); reloadCandidates(); reloadSuggestions(); reloadDonors(); reloadCheckup()
        reloadStems(); reloadMelody(); reloadMaster()
        loadSource(slot: 0, file: f.url(m.audio))
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        status = String(localized: "\(m.title) 열림")
        projectList = Paths.listProjects()
        writeSession()
    }

    func openLastOrFirst() {
        projectList = Paths.listProjects()
        if let debug = ProcessInfo.processInfo.environment["AFTERTAKE_OPEN"] {   // debug: open this folder, remember nothing
            let last = UserDefaults.standard.string(forKey: "lastProject")
            open(URL(fileURLWithPath: debug))
            UserDefaults.standard.set(last, forKey: "lastProject")
            return
        }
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
        if f.changed("suggestions.json") { reloadSuggestions() }
        if f.changed("donors.json") { reloadDonors() }
        if f.changed("checkup.json") { reloadCheckup() }
        if f.changed("stems.json") { reloadStems() }
        if f.changed("melody.json") { reloadMelody() }
        if f.changed("master.json") { reloadMaster() }
        if f.changed("codec.json") { reloadCodec() }
    }

    // MARK: 악기별 소리

    /// The player's stem index of a part (its place among the parts that have audio).
    func stemIndex(_ part: String) -> Int? {
        guard let i = stems?.present.firstIndex(where: { $0.part == part }), i < Player.stemCount else { return nil }
        return i
    }

    private func reloadStems() {
        guard let f = files, let root else { return }
        _ = f.changed("stems.json")
        let new = f.read(StemsFile.self, "stems.json")
        let reindexed = new?.present.map(\.part) != stems?.present.map(\.part)
        stems = new
        let present = new?.present ?? []
        let names = Set(present.map(\.part))
        soloStems.formIntersection(names); mutedStems.formIntersection(names)
        if reindexed {
            // indices moved: reload every part so no index plays another part's audio
            for i in 0..<Player.stemCount { player?.setStem(i, nil) }
            stemFiles = [:]; loadedStems = []; stemPeaks = [:]
        }
        let cache = root.appendingPathComponent(".cache/stems")
        for part in present {
            guard let rel = part.file, let i = stemIndex(part.part) else { continue }
            let url = f.url(rel)
            let key = url.path + "|" + (new?.at ?? "")
            if stemFiles[part.part] == key { continue }
            stemFiles[part.part] = key
            work.async { [weak self] in
                guard let pcm = try? PCM.load(url, cacheDir: cache) else {
                    DispatchQueue.main.async { self?.status = String(localized: "스템을 읽지 못했어요: \(part.shown)") }
                    return
                }
                let pk = Peaks(pcm)
                DispatchQueue.main.async {
                    guard let self, self.files === f, self.stemFiles[part.part] == key else { return }
                    self.player?.setStem(i, pcm)
                    self.stemPeaks[part.part] = pk
                    self.loadedStems.insert(part.part)
                    self.analysisVersion += 1
                    self.applyStemMix()
                }
            }
        }
        applyStemMix()
        analysisVersion += 1
    }

    /// 만 듣기: hear only the chosen parts (several can be on). Clears 빼기.
    /// 솔로 (S): adds this part to the parts heard; `only` (⌥-click) makes it the one part soloed.
    /// Solo and mute are separate, as in a DAW: with any solo on, the soloed parts that are not muted play.
    func toggleSolo(_ part: String, only: Bool = false) {
        if only { soloStems = soloStems == [part] ? [] : [part] }
        else if soloStems.contains(part) { soloStems.remove(part) } else { soloStems.insert(part) }
        stemsReplaceFix()
        applyStemMix()
    }

    /// 뮤트 (M): leaves this part out. With no solo on, the other parts play (Suno's own stems, not the song minus
    /// this one: a generative stem does not cancel out of the song).
    func toggleMute(_ part: String) {
        if mutedStems.contains(part) { mutedStems.remove(part) } else { mutedStems.insert(part) }
        stemsReplaceFix()
        applyStemMix()
    }

    func hearAllStems() { soloStems = []; mutedStems = []; applyStemMix() }

    /// A solo or mute plays the original's own stems, never a fixed version: the switch goes to the original so it
    /// says what is heard. Going back to a fixed version turns the solo and mute off again (setActive).
    private func stemsReplaceFix() {
        guard activeSlot != 0, !soloStems.isEmpty || !mutedStems.isEmpty else { return }
        setActive(0)
        status = String(localized: "솔로·뮤트 중에는 원곡 스템이 들려요. 수정본을 고르면 풀려요")
    }

    /// Whether a part is heard now (for drawing).
    func stemHeard(_ part: String) -> Bool {
        !mutedStems.contains(part) && (soloStems.isEmpty || soloStems.contains(part))
    }

    var stemListening: String? {
        let names = { (set: Set<String>) in (self.stems?.present ?? []).filter { set.contains($0.part) }.map(\.shown).joined(separator: "·") }
        var parts: [String] = []
        if !soloStems.isEmpty { parts.append(String(localized: "스템 솔로: \(names(soloStems))")) }
        if !mutedStems.isEmpty { parts.append(String(localized: "스템 뮤트: \(names(mutedStems))")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func applyStemMix() {
        guard let p = player else { return }
        var coefs = [Float](repeating: 0, count: Player.stemCount)
        var base: Float = 1
        let present = stems?.present ?? []
        if !soloStems.isEmpty || !mutedStems.isEmpty {
            base = 0
            for part in present where stemHeard(part.part) { if let i = stemIndex(part.part) { coefs[i] = 1 } }
        }
        p.setStemMix(base: base, coefs: coefs)
    }

    /// Parts a fix can be made on: those with audio that line up with the song.
    var fixableStems: [StemPart] { (stems?.present ?? []).filter { $0.fix ?? false } }

    /// The cards that work on one instrument (the engine's STEM_CARDS); the rest stay whole-song.
    static let stemCards: Set<CardKind> = [.declick, .deess, .deshimmer]

    /// 어느 소리에서 고칠까요: the whole song (nil) or one part. Re-renders when cards are on.
    func setMarkStem(_ markID: String, _ part: String?) {
        guard let m = marks.first(where: { $0.id == markID }), m.stem != part else { return }
        updateMark(markID) { $0.stem = part }
        if cards(for: m).contains(where: { $0.on && $0.amount > 0 }) { scheduleRender(markID) }
    }

    /// The sentence to give an AI so it makes the stems through Suno (the app never calls Suno itself).
    func stemsRequestText(mode: String) -> String {
        let slug = root?.lastPathComponent ?? ""
        let what = mode == "twelve" ? String(localized: "12트랙(보컬, 코러스, 드럼, 베이스, 기타, 건반 등, 50크레딧)") : String(localized: "보컬·반주 2트랙(10크레딧)")
        return String(localized: "AfterTake 프로젝트 \(slug)(「\(title)」)의 원곡을 Suno에서 \(what)로 나눠 줘. 크레딧을 쓰기 전에 곡 ID와 비용을 나한테 확인하고, 받은 파일을 aftertake-engine stems로 가져와 줘.")
    }

    func copyStemsRequest(mode: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(stemsRequestText(mode: mode), forType: .string)
        status = String(localized: "요청문 복사됨. Claude Code 같은 AI 창에 붙여 넣으세요")
    }

    /// The vocal's notes show by default; a part that lost its notes hides the lane.
    private func reloadMelody() {
        guard let f = files else { return }
        _ = f.changed("melody.json")
        let had = melody != nil
        melody = f.read(MelodyFile.self, "melody.json")
        // first notes, or the shown part lost its notes: show the vocal (or the first part). A lane the user
        // hid stays hidden.
        var lost = false
        if let p = notePart, melody?.track(p) == nil { notePart = nil; lost = true }
        if notePart == nil, !had || lost, let first = melody?.track("vocals") ?? melody?.tracks.first {
            notePart = first.part
        }
        // a picked note the new notes no longer have is let go
        if let pk = pickedNote, !(melody?.track(pk.part)?.notes.contains { $0.pitch == pk.pitch && pk.span.contains($0.s + 0.01) } ?? false) {
            pickedNote = nil
        }
    }

    /// The note picked in the 음표 lane. It counts only while the selection is still its span.
    @Published private(set) var pickedNote: PickedNote?
    var activePickedNote: PickedNote? { pickedNote.flatMap { $0.span == selection ? $0 : nil } }

    /// A note in the 음표 lane: select its time (Suno's MIDI starts a little before the sound, so a little after
    /// the note is kept too) and move there. `mark`: make it a mark right away (a double click).
    func pickNote(_ n: MelodyTrack.Note, part: String, mark: Bool = false) {
        // within the song: a note Suno's MIDI runs past the end still gives a valid (maybe empty) span
        let start = max(0, n.s - 0.01).rounded(toPlaces: 4)
        var end = n.e + 0.04
        if duration > 0 { end = min(end, duration) }
        let span = start...max(start, end.rounded(toPlaces: 4))
        selectedMarkID = nil
        markFocused = false
        selection = span
        selectionBand = nil
        pickedNote = PickedNote(part: part, pitch: n.pitch, span: span)
        seek(span.lowerBound)
        selectionChanged()
        if mark { addMark() }
    }

    /// The mark made on this note, if any (its span covers the note, give or take a frame).
    func mark(on n: MelodyTrack.Note, part: String, among list: [Mark]? = nil) -> Mark? {
        (list ?? marks).first { $0.pitch_part == part && $0.pitch == n.pitch && $0.start <= n.s + 0.02 && n.e <= $0.end + 0.02 }
    }

    /// 음표: show this part's notes in the piano-roll lane, or hide the lane when it is already shown.
    func toggleNotes(_ part: String) {
        notePart = notePart == part ? nil : part
    }

    var noteTrack: MelodyTrack? { notePart.flatMap { melody?.track($0) } }

    private func reloadCheckup() {
        guard let f = files else { return }
        _ = f.changed("checkup.json")
        checkup = f.read(CheckupFile.self, "checkup.json")
    }

    private func reloadSuggestions() {
        guard let f = files else { return }
        _ = f.changed("suggestions.json")
        searches = f.read(SuggestionsFile.self, "suggestions.json")?.searches ?? []
    }

    private func reloadDonors() {
        guard let f = files else { return }
        _ = f.changed("donors.json")
        donorSearches = f.read(DonorsFile.self, "donors.json")?.searches ?? []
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
        let settings = f.read(AppSettingsFile.self, "app.json")
        lyricsOffset = settings?.lyrics_offset ?? 0
        dismissedSuggestions = Set(settings?.dismissed_suggestions ?? [])
        dismissedFindings = Set(settings?.dismissed_findings ?? [])
        archived = Set(settings?.archived_candidates ?? [])
        masterSettings = settings?.master ?? MasterSettings()
        rebuildWords()
    }

    private func rebuildWords() {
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

    private func reloadMarks() {
        guard let f = files else { return }
        _ = f.changed("marks.json")
        marks = f.read(MarksFile.self, "marks.json")?.marks ?? []
        applyBand()   // the open mark's band may have changed or gone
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
                if slotCandidate[slot] == c.id, loadingSlots[slot] != path {
                    // a new render of the same candidate (the user's cards): keep playing the previous one
                    // until the new audio has loaded; loadSource swaps it in place
                    loadSource(slot: slot, file: f.url(c.file))
                } else if slotCandidate[slot] != c.id || loadingSlots[slot] != path {
                    if slotCandidate[slot] != nil { clearSlot(slot) }   // never play the old audio under a new label
                    slotCandidate[slot] = c.id
                    loadSource(slot: slot, file: f.url(c.file))
                }
            } else if loadingSlots[slot] != nil || slotCandidate[slot] != nil {
                clearSlot(slot)
            }
        }
        // the spare slot follows its fixed version: a new file reloads in place; gone, or given a number key, it
        // empties (and if it was playing, the keyed slot takes over once loaded)
        if let id = spareCandidateID {
            if let c = candidates.first(where: { $0.id == id }), c.slot == nil {
                if loadingSlots[Player.spareSlot] != f.url(c.file).path { loadSource(slot: Player.spareSlot, file: f.url(c.file)) }
            } else {
                if activeSlot == Player.spareSlot, let c = candidates.first(where: { $0.id == id }), let s = c.slot {
                    autoListen = (s, nil, id, hearingRemoved)   // it was playing: follow it to its number key
                }
                clearSlot(Player.spareSlot)
            }
        }
    }

    private func clearSlot(_ slot: Int) {
        loadingSlots[slot] = nil
        loadedFiles[slot] = nil
        slotCandidate[slot] = nil
        if slot == Player.spareSlot {
            spareCandidateID = nil; spareLoadingID = nil; spareListen = nil
        }
        if slot >= Player.spareSlot, lastCandidateSlot == slot { lastCandidateSlot = nil }
        if codecPartner == slot { codecPartner = nil }
        // a codec version going away (a new 완성본) leaves its 완성본 playing, not the original
        if activeSlot == slot { setActive(Player.isCodec(slot) && loadedSlots.contains(Player.masterSlot) ? Player.masterSlot : 0) }
        player?.setSource(slot, nil)
        peaks[slot] = nil; spectrograms[slot] = nil
        loadedSlots.remove(slot)
        analysisVersion += 1
    }

    /// `raw`: a raw float32 file (a codec preview) with its layout, mapped as it is instead of decoded to a cache.
    private func loadSource(slot: Int, file: URL, raw: (channels: Int, sampleRate: Double)? = nil) {
        guard let root else { return }
        loadingSlots[slot] = file.path
        let cache = root.appendingPathComponent(".cache")
        if slot == 0 { status = String(localized: "오디오 읽는 중…") }
        work.async { [weak self] in
            do {
                let pcm = try raw.map { try PCM.map(file, channels: $0.channels, sampleRate: $0.sampleRate) }
                    ?? PCM.load(file, cacheDir: cache)
                let pk = Peaks(pcm)
                DispatchQueue.main.async {
                    guard let self, self.loadingSlots[slot] == file.path else { return }
                    self.player?.setSource(slot, pcm)
                    self.loadedFiles[slot] = file.path
                    self.peaks[slot] = pk
                    self.loadedSlots.insert(slot)
                    self.analysisVersion += 1
                    if slot == 0 { self.status = "" }
                    self.applyGains()
                    if slot == Player.spareSlot, let id = self.spareCandidateID, self.spareLoadingID == id {
                        self.spareLoadingID = nil
                        if let w = self.spareListen, let c = self.candidates.first(where: { $0.id == id }) {
                            self.spareListen = nil
                            self.listen(to: c, at: w.markID, removed: w.removed, focus: w.focus)
                        }
                    }
                    if let a = self.autoListen, a.slot == slot {
                        self.autoListen = nil
                        if a.markID == nil || self.selectedMarkID == a.markID, self.activeSlot == 0,
                           self.slotCandidate[slot] == a.candidateID {
                            if a.removed { self.hearingRemoved = true }
                            self.setActive(slot)
                        }
                    }
                }
                let sp = Spectrogram.compute(pcm)
                DispatchQueue.main.async {
                    guard let self, self.loadingSlots[slot] == file.path else { return }
                    self.spectrograms[slot] = sp
                    self.analysisVersion += 1
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.status = String(localized: "오디오를 읽지 못했어요: \(file.lastPathComponent)")
                    // a fix without a key that failed to load: let its row go back to clickable
                    if slot == Player.spareSlot, self.loadingSlots[slot] == file.path { self.clearSlot(slot) }
                }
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
        if looping, let r = loopRange, !r.contains(c) { looping = false }
        player?.seek(c)
        if loudnessMatch { applyGains() }
        scheduleSession()
    }

    /// Switch to a slot (0 = original). In removed mode a fixed version's slot plays what it took out;
    /// going back to the original ends removed mode.
    func setActive(_ slot: Int) {
        spareListen = nil   // a newer choice: a fix still loading into the spare slot does not take over when it is in
        guard let p = player else { return }
        if slot != 0 && !loadedSlots.contains(slot) {
            status = slot == Player.masterSlot ? String(localized: "완성본이 아직 없어요")
                : Player.isCodec(slot) ? String(localized: "코덱 미리듣기를 읽는 중이에요")
                : String(localized: "\(slot)번 수정본이 없어요")
            return
        }
        if Player.isCodec(slot), !codecReady(slot) { status = codecWait(slot); return }
        if slot == 0 || slot == Player.masterSlot { hearingRemoved = false }
        if p.setActive(hearingRemoved ? Player.removed(slot) : slot) {
            activeSlot = slot
            // a codec version pairs with the 완성본 (` flips between them); it is not "the last fixed version"
            if Player.isCodec(slot) { codecPartner = slot } else if slot != Player.masterSlot { codecPartner = nil }
            if slot != 0 && !Player.isCodec(slot) { lastCandidateSlot = slot }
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
        if codecPair == nil, activeSlot == 0, lastCandidateSlot != Player.masterSlot, let m = selectedMark {
            guard let c = abCandidate(at: m) else { status = String(localized: "이 마커에는 아직 수정본이 없어요"); return }
            if hear(c, at: m, removed: true) {
                status = String(localized: "차이 듣기: 목소리나 악기가 들리면 너무 강하게 수정한 거예요")
            }
            return
        }
        // the 완성본 heard against a codec version: R hears what that codec changed
        let slot = codecPair ?? (activeSlot != 0 ? activeSlot : (lastCandidateSlot ?? firstSlot))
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
        if let s = lastCandidateSlot, s == Player.masterSlot, loadedSlots.contains(s) { setActive(s); return }   // the 완성본 pair
        if let m = selectedMark {
            // another marker's fix sounds like the original here: with none of its own, stay (Grok)
            guard let c = abCandidate(at: m) else { status = String(localized: "이 마커에는 아직 수정본이 없어요"); return }
            hear(c, at: m, removed: false)
            return
        }
        if let s = lastCandidateSlot ?? otherSlot { setActive(s) }
    }

    /// ` and R on an open marker's fix: switch to it, load one without a number key (it plays once it is in), or
    /// wait for one whose key is still loading. True when it switched now.
    @discardableResult private func hear(_ c: Candidate, at m: Mark, removed: Bool) -> Bool {
        if let s = playSlot(of: c), loadedSlots.contains(s) {
            hearingRemoved = removed
            setActive(s)
            return true
        }
        if let s = c.slot {
            status = String(localized: "\(s)번 수정본을 읽는 중이에요")
            autoListen = (s, m.id, c.id, removed)
        } else {
            listen(to: c, at: m.id, removed: removed, focus: false)
        }
        return false
    }

    func candidate(slot: Int) -> Candidate? {
        if slot == Player.spareSlot { return spareCandidateID.flatMap { id in candidates.first { $0.id == id } } }
        return candidates.first { $0.slot == slot }
    }

    /// Where a fixed version plays: its number key, or the spare slot while it is loaded there.
    func playSlot(of c: Candidate) -> Int? {
        if let s = c.slot { return s }
        return spareCandidateID == c.id ? Player.spareSlot : nil
    }

    var activeLabel: String {
        guard activeSlot != 0 else { return String(localized: "원본") }
        if activeSlot == Player.masterSlot { return String(localized: "완성본") }
        if let v = codecVersion(slot: activeSlot) {
            return hearingRemoved ? String(localized: "차이: \(Self.codecName(v))") : Self.codecName(v)
        }
        let label = candidate(slot: activeSlot).map(title(of:)) ?? ""
        let name = activeSlot == Player.spareSlot ? label : "\(activeSlot). \(label)"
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
            if !p.isPlaying, !r.contains(cursor) { p.seek(r.lowerBound); cursor = r.lowerBound }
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
        for s in 1..<Player.slotCount where !Player.isCodec(s) {
            guard let c = p.source(s) else { continue }
            let rc = c.rms(a, b)
            guard rc > 1e-6, ro > 1e-6 else { continue }
            gains[s] = Float(min(4, max(0.25, ro / rc)))   // ±12 dB
        }
        // a codec version plays at the 완성본's gain, so a level the codec itself moved is still heard
        for s in Player.codecSlots { gains[s] = gains[Player.masterSlot] }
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

    // MARK: words

    func word(at t: Double) -> FlatWord? { words.first { $0.s <= t && t < $0.e } }
    func lineSpan(at t: Double) -> LineSpan? { lineSpans.first { $0.s <= t && t < $0.e } }

    func playWord(_ w: FlatWord) {
        selectedMarkID = nil
        selection = w.s...w.e
        selectionBand = nil
        cursor = w.s
        player?.seek(w.s)
        looping = true
        if !(player?.isPlaying ?? false) { togglePlay() }
        selectionChanged()
    }

    func reveal(_ t: Double) { revealRequest = (t, revealRequest.serial + 1) }
    func zoom(_ c: ZoomCommand) { zoomRequest = (c, zoomRequest.serial + 1) }

    func nudgeLyrics(_ delta: Double) {
        lyricsOffset = (lyricsOffset + delta).rounded(toPlaces: 3)
        writeSettings()
        rebuildWords()
        status = String(format: String(localized: "가사 오프셋 %+.2f초"), lyricsOffset)
    }

    func resetLyricsOffset() { nudgeLyrics(-lyricsOffset) }

    private func writeSettings() {
        files?.write(AppSettingsFile(lyrics_offset: lyricsOffset,
                                     dismissed_suggestions: dismissedSuggestions.isEmpty ? nil : dismissedSuggestions.sorted(),
                                     dismissed_findings: dismissedFindings.isEmpty ? nil : dismissedFindings.sorted(),
                                     archived_candidates: archived.isEmpty ? nil : archived.sorted(),
                                     master: masterSettings == MasterSettings() ? nil : masterSettings),
                     "app.json")
    }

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
        if let same = marks.first(where: { abs($0.start - m.start) < 0.01 && abs($0.end - m.end) < 0.01
                && $0.fmin == m.fmin && $0.fmax == m.fmax && $0.pitch == m.pitch && $0.pitch_part == m.pitch_part }) {
            selection = nil
            selectMark(same.id, seek: false)
            selectionChanged()
            status = String(localized: "같은 곳에 이미 마커가 있어서 열었어요")
            return
        }
        marks.append(m)
        marks.sort { $0.start < $1.start }
        selectMark(m.id, reveal: false, seek: false)   // another marker's fix stops, the loop moves here (Grok)
        selection = nil
        saveMarks()
        selectionChanged()
        status = String(localized: "마커 추가됨: \(describe(m))")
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
        if m.id == selectedMarkID { applyBand() }
    }

    func setKind(_ id: String, _ k: MarkKind) {
        lastKind = k
        updateMark(id) { $0.kind = k }
    }

    /// Delete a marker. It can come back (⌘Z, or 되돌리기 on the panel) with everything it had: the memo, band,
    /// effect cards, request and choice. Its fixes never left candidates.json, so they rejoin it by its id.
    func deleteMark(_ id: String) {
        guard let i = marks.firstIndex(where: { $0.id == id }) else { return }
        let m = marks.remove(at: i)
        let wasOpen = selectedMarkID == id
        if wasOpen {
            selectedMarkID = nil; markFocused = false
            if looping, selection == nil { looping = false }   // it was looping this marker's range
        }
        saveMarks()
        let d = DeletedMark(mark: m, number: i + 1, title: markName(m), wasOpen: wasOpen)
        deletedMark = d
        undoManager?.registerUndo(withTarget: self) { $0.restoreMark(d) }
        undoManager?.setActionName(String(localized: "마커 삭제"))
    }

    /// Put a deleted marker back where it was (in time order), and reopen it if it was open.
    func restoreMark(_ d: DeletedMark) {
        guard !marks.contains(where: { $0.id == d.mark.id }) else { return }
        // back at its number: a marker sharing its start must not swap places with it (numbers, ↑/↓ order)
        marks.insert(d.mark, at: min(d.number - 1, marks.count))
        if !zip(marks, marks.dropFirst()).allSatisfy({ $0.start <= $1.start }) {
            marks = marks.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        }
        saveMarks()
        if deletedMark?.mark.id == d.mark.id { deletedMark = nil }
        // only as ⌘Z's step: its redo deletes again. Put back from the panel, nothing is left to undo.
        if let u = undoManager, u.isUndoing || u.isRedoing {
            u.registerUndo(withTarget: self) { $0.deleteMark(d.mark.id) }
            u.setActionName(String(localized: "마커 삭제"))
        }
        if d.wasOpen { selectMark(d.mark.id) }
        status = String(localized: "마커를 되돌렸어요")
    }

    /// 되돌리기 on the panel: ⌘Z when this delete is the last thing done, else put the marker back directly and
    /// drop the marker steps from ⌘Z (an older step would act on a list that has changed since).
    func undoDelete() {
        guard let d = deletedMark else { return }
        if let u = undoManager, u.canUndo, u.undoActionName == String(localized: "마커 삭제") {
            u.undo()
            if marks.contains(where: { $0.id == d.mark.id }) { return }
        }
        undoManager?.removeAllActions(withTarget: self)
        restoreMark(d)
    }

    /// ‹ 마커 목록 and Esc: back to the list; the selection and the loop that went with the marker end too.
    func closeMark() {
        selectMark(nil)
        selection = nil
        looping = false
    }

    func dismissDeleted(_ token: UUID) {
        if deletedMark?.token == token { deletedMark = nil }
    }

    /// Open a marker (nil: none). `seek: false` keeps the playhead where it is.
    func selectMark(_ id: String?, reveal shouldReveal: Bool = true, seek: Bool = true) {
        let changed = id != selectedMarkID
        selectedMarkID = id
        markFocused = id != nil
        if changed, let m = selectedMark { followMark(m) }
        guard let m = selectedMark else {
            if looping { applyLoop() }
            scheduleSession()
            return
        }
        selection = nil
        if seek {
            let t = m.isPoint ? max(0, m.start - 0.2) : m.start
            cursor = t
            player?.seek(t)
        }
        if shouldReveal { reveal(m.start) }
        if looping { applyLoop() }
        scheduleSession()
    }

    /// Opening a marker while a fix made for another marker is heard: hear this marker's chosen fix (when it is
    /// loaded) or the original, so ` and R compare at this marker, and point ` at this marker's chosen or first
    /// fix. The 완성본, the codec previews and fixes without a marker are left as they are.
    private func followMark(_ m: Mark) {
        let chosenSlot = candidates.first { $0.id == m.chosen_candidate_id && $0.mark_id == m.id }
            .flatMap { playSlot(of: $0) }.flatMap { loadedSlots.contains($0) ? $0 : nil }
        if activeSlot != 0, let c = candidate(slot: activeSlot), let other = c.mark_id, other != m.id,
           marks.contains(where: { $0.id == other }) {
            hearingRemoved = false   // A's difference must not become B's (Codex)
            setActive(chosenSlot ?? 0)
        }
        // the 완성본 or a codec preview being compared with the original stays the pair
        guard activeSlot != Player.masterSlot, !Player.isCodec(activeSlot), lastCandidateSlot != Player.masterSlot else { return }
        let first = shownCandidates(for: m.id).compactMap(\.slot).filter { loadedSlots.contains($0) }.min()
        if let s = chosenSlot ?? first { lastCandidateSlot = s }
    }

    /// What ` compares the original with at an open marker: the fix of it heard last, its choice, else its first
    /// (one without a number key included: it loads first).
    private func abCandidate(at m: Mark) -> Candidate? {
        let mine = shownCandidates(for: m.id)
        if let s = lastCandidateSlot, let c = candidate(slot: s), c.mark_id == m.id { return c }
        return mine.first { $0.id == m.chosen_candidate_id } ?? mine.first { $0.slot != nil } ?? mine.first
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
        guard let id = selectedMarkID else { return }
        updateMark(id) { $0.start += delta; $0.end += delta }
        if let m = selectedMark { status = "\(describe(m))" }
    }

    /// Record the choice for a mark: a fixed version, or `nil` to keep the original there.
    func choose(_ c: Candidate?, for markID: String?) {
        guard let id = markID ?? c?.mark_id ?? selectedMarkID else {
            status = String(localized: "마커를 먼저 선택하세요")
            return
        }
        updateMark(id) { $0.chosen_candidate_id = c?.id ?? "original"; $0.status = "resolved" }
        status = c.map { String(localized: "선택됨: \($0.shownLabel)") } ?? String(localized: "원본 유지로 선택함")
    }

    func reopen(_ id: String) {
        updateMark(id) { $0.status = "open"; $0.chosen_candidate_id = nil }
        status = String(localized: "선택 취소됨")
    }

    // MARK: asking Claude

    /// 고쳐 달라고 하기: the mark is flagged in marks.json; Claude Code finds it with get_requests.
    func request(_ id: String) {
        updateMark(id) { $0.requested = ISO.now() }
        status = String(localized: "요청 목록에 추가함")
    }

    func cancelRequest(_ id: String) {
        updateMark(id) { $0.requested = nil }
        status = String(localized: "요청 목록에서 뺌")
    }

    /// The same request as a sentence to paste into Claude Code.
    func requestText(for m: Mark) -> String {
        let range = m.isPoint ? Fmt.time(m.start) : "\(Fmt.time(m.start))–\(Fmt.time(m.end))"
        var s = String(localized: "AfterTake 「\(title)」의 \(number(of: m))번 마커를 수정해 줘.\n")
        s += String(localized: "위치: \(describe(m)) (\(range))\n")
        s += String(localized: "유형: \(m.kind.label), 강도: \(m.amount.label)\n")
        if !m.note.isEmpty { s += String(localized: "메모: \(m.note)\n") }
        if let p = m.pitch, let part = m.pitch_part {
            let name = melody?.track(part)?.shown ?? stems?.parts.first { $0.part == part }?.shown ?? Names.part(part, fallback: part)
            s += String(localized: "음: \(name)의 \(MelodyTrack.name(p)) 한 음\n")
        }
        if let b = m.band { s += String(localized: "주파수: \(Fmt.band(b)) (이 대역만 수정해 줘. extract_region의 band_path, add_candidate의 band_only)\n") }
        if m.harmonics == "partials" { s += String(localized: "배음 제한: 배음만 (그 음의 배음만 고쳐 줘. render_chain은 마커의 배음 제한을 따라요)\n") }
        if m.harmonics == "gaps" { s += String(localized: "배음 제한: 배음 사이 (음의 배음은 두고 그 사이만 고쳐 줘. render_chain은 마커의 배음 제한을 따라요)\n") }
        s += String(localized: "aftertake MCP에서 프로젝트 \(root?.path ?? meta?.slug ?? "")의 마커 \(m.id)를 읽고, 멜로디는 그대로 둔 채 ")
        s += String(localized: "수정본을 add_candidate로 넣어 줘.")
        return s
    }

    func copyRequest(_ m: Mark) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(requestText(for: m), forType: .string)
        status = String(localized: "요청문 복사됨. AI에 붙여 넣으세요")
    }

    /// What a mark is waiting for, for the list on the right.
    enum MarkState: Equatable { case fresh, requested, fixes(Int), chosen, keptOriginal, chosenMissing }

    func state(of m: Mark) -> MarkState {
        if m.status == "resolved" {
            if m.chosen_candidate_id == "original" { return .keptOriginal }
            // the chosen fix was removed (by an AI, or by hand): it needs a choice again, it is not finished
            return candidates.contains { $0.id == m.chosen_candidate_id } ? .chosen : .chosenMissing
        }
        let n = Self.listenItems(shownCandidates(for: m.id)).count   // three strengths count once; put away ones not
        if n > 0 { return .fixes(n) }
        return m.requested == nil ? .fresh : .requested
    }

    /// Fixed versions for a mark made after the user asked (none yet means Claude has not answered).
    func answers(to m: Mark) -> Int {
        guard let asked = m.requested.flatMap({ ISO.parse($0) }) else { return 0 }
        return shownCandidates(for: m.id).filter { c in c.created.flatMap { ISO.parse($0) }.map { $0 >= asked } ?? false }.count
    }

    /// Where a mark is, in words: "「어느새」 바로 앞", "「어느새」 0.4초 뒤", "「어느새」에서".
    func describe(_ m: Mark) -> String {
        let place = describePlace(m)
        guard let p = m.pitch else { return place }
        return "\(place) · \(MelodyTrack.name(p))"
    }

    private func describePlace(_ m: Mark) -> String {
        guard let a = m.anchor else { return Fmt.clock(m.start) }
        let off = a.offset
        if !m.isPoint, m.end >= a.word_start, m.start <= a.word_start + 0.05 {
            return String(localized: "「\(a.text)」에서")
        }
        if abs(off) < 0.15 { return off < 0 ? String(localized: "「\(a.text)」 바로 앞") : String(localized: "「\(a.text)」 시작") }
        if off > 0, let w = words.first(where: { $0.line == a.line && $0.index == a.word }), m.start < w.e {
            return String(localized: "「\(a.text)」 중간")
        }
        return String(format: String(localized: "「%@」 %.1f초 %@"), a.text, abs(off), off < 0 ? String(localized: "앞") : String(localized: "뒤"))
    }

    func number(of m: Mark) -> Int { (marks.firstIndex { $0.id == m.id } ?? 0) + 1 }

    /// Fixed versions made for a mark; `nil` gives the ones not tied to any mark.
    func candidates(for markID: String?) -> [Candidate] {
        candidates.filter { c in
            if let id = markID { return c.mark_id == id }
            return c.mark_id == nil || !marks.contains { $0.id == c.mark_id }
        }
    }

    /// The fixed versions listed for a mark (`nil`: those tied to none), without the ones put away.
    func shownCandidates(for markID: String?) -> [Candidate] { candidates(for: markID).filter { !archived.contains($0.id) } }
    /// The ones put away (보관), folded under the list.
    func archivedCandidates(for markID: String?) -> [Candidate] { candidates(for: markID).filter { archived.contains($0.id) } }

    /// 보관: put tried fixes away. They fold under the list and still play from their rows; when all nine number
    /// keys are taken, the engine hands the oldest one's key to the next new fix. A chosen one is never put away.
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
        if let c, c.slot == nil, spareCandidateID != c.id || !loadedSlots.contains(Player.spareSlot) {
            // no number key: load it into the spare slot; it plays from here once it is in
            guard let f = files else { return }
            let mode = removed ?? (hearingRemoved && activeSlot != 0)   // clearing the slot below ends the difference
            if spareCandidateID != c.id {
                clearSlot(Player.spareSlot)
                spareCandidateID = c.id
                spareLoadingID = c.id
                loadSource(slot: Player.spareSlot, file: f.url(c.file))
            }
            spareListen = (markID, mode, focus)
            return
        }
        if let id = markID, selectedMarkID != id { selectMark(id) }
        if markID != nil, focus { markFocused = true }
        // a preview of a suggestion elsewhere may still be the loop: listening at a mark means the mark
        if markID != nil, selection != nil { selection = nil; selectionChanged() }
        if let removed { hearingRemoved = removed && c != nil }
        setActive(c.flatMap { playSlot(of: $0) } ?? 0)
        if markID != nil, !looping { looping = true }
        if !isPlaying { togglePlay() }
    }

    /// The fixed side of the 원본 | 고친 소리 switch: the one playing, else the last one heard, else the first.
    /// The fixed version the top bar's switch plays: the one playing, else the last heard, else the first.
    var fixedSlot: Int {
        if activeSlot != 0 { return activeSlot }
        if lastCandidateSlot == Player.masterSlot, loadedSlots.contains(Player.masterSlot) { return Player.masterSlot }
        if let m = selectedMark { return abCandidate(at: m).flatMap { playSlot(of: $0) }.flatMap { loadedSlots.contains($0) ? $0 : nil } ?? 0 }
        return lastCandidateSlot ?? otherSlot ?? 0
    }

    /// What ` goes to before anything was heard: the first fixed version, or the 완성본 when there is none.
    private var otherSlot: Int? {
        firstSlot ?? (loadedSlots.contains(Player.masterSlot) ? Player.masterSlot : nil)
    }

    /// The lowest number key of a fixed version not put away (any, if all are).
    private var firstSlot: Int? {
        candidates.filter { !archived.contains($0.id) }.compactMap(\.slot).min() ?? candidates.compactMap(\.slot).min()
    }

    var fixedLabel: String {
        if fixedSlot == Player.masterSlot { return String(localized: "완성본") }
        if let v = codecVersion(slot: fixedSlot) {
            return activeSlot != 0 && hearingRemoved ? String(localized: "차이: \(Self.codecName(v))") : Self.codecName(v)
        }
        // at an open marker its fix, named even before it is loaded (one without a number key)
        guard let c = candidate(slot: fixedSlot) ?? (activeSlot == 0 ? selectedMark.flatMap(abCandidate(at:)) : nil)
        else { return String(localized: "수정본") }
        let name = title(of: c)
        return activeSlot != 0 && hearingRemoved ? String(localized: "차이: \(name)") : name
    }

    // MARK: frequency bands

    /// The band 이 대역만 듣기 plays: a box being selected, else the open mark's band.
    var soloBand: ClosedRange<Double>? { selectionBand ?? selectedMark?.band }

    func toggleBandSolo() {
        if bandSolo { bandSolo = false; applyBand(); status = String(localized: "전체 대역 재생"); return }
        guard let b = soloBand else {
            status = String(localized: "대역이 있는 마커나 스펙트로그램에서 그린 네모에서 쓸 수 있어요")
            return
        }
        bandSolo = true
        applyBand()
        status = String(localized: "\(Fmt.band(b))만 재생 중 (B로 해제)")
    }

    /// The player follows the band; with no band left (another mark, the box cleared) solo turns itself off.
    private func applyBand() {
        if bandSolo, soloBand == nil { bandSolo = false }
        player?.setBand(bandSolo ? soloBand : nil)
    }

    func clearBand(_ id: String) {
        updateMark(id) { $0.fmin = nil; $0.fmax = nil }
        status = String(localized: "대역 지움")
        // the effects fix was made for the band: make it again for the whole range (or say why it can't be)
        if let m = marks.first(where: { $0.id == id }), cardCandidate(for: id) != nil || m.chain != nil,
           cards(for: m).contains(where: { $0.on && $0.amount > 0 }) {
            scheduleRender(id)
        }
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

    private func saveMarks() {
        marksWork?.cancel()
        let snapshot = marks
        let target = files   // the project these marks belong to, even if another one is opened meanwhile
        let w = DispatchWorkItem { target?.write(MarksFile(marks: snapshot), "marks.json") }
        marksWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    // MARK: 완성본

    /// What the 완성본 is made of now, the same shape the engine records (to tell an out-of-date one): the
    /// chosen fixed versions in marker order, then every one they were built on, in the order met going down
    /// each chain (a base made again has a new file; the walk stops at one that is gone).
    var masterInputs: MasterFile.Inputs {
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let fixes = marks.compactMap { m -> MasterFile.Fix? in
            guard let id = m.chosen_candidate_id, id != "original" else { return nil }
            return MasterFile.Fix(mark_id: m.id, candidate_id: id, file: byID[id]?.file)
        }
        var bases: [MasterFile.Base] = []
        var seen = Set<String>()
        for f in fixes where f.file != nil {
            var c = byID[f.candidate_id]
            while let b = c?.base, !seen.contains(b) {
                seen.insert(b)
                let a = byID[b]
                bases.append(MasterFile.Base(id: b, file: a?.file))
                c = a
            }
        }
        return MasterFile.Inputs(fixes: fixes, bases: bases, settings: masterSettings)
    }

    /// Made, but the choices or the settings changed since.
    var masterOutOfDate: Bool { master.map { $0.inputs != masterInputs } ?? false }

    /// The marks whose chosen fixed version goes in, in order: (number, mark, the fixed version or nil if gone).
    var chosenFixes: [(number: Int, mark: Mark, candidate: Candidate?)] {
        marks.enumerated().compactMap { i, m in
            guard let id = m.chosen_candidate_id, id != "original" else { return nil }
            return (i + 1, m, candidates.first { $0.id == id })
        }
    }

    /// Marks with fixed versions (not put away) but none chosen: they stay original in the 완성본.
    var unchosenMarks: [Int] {
        marks.enumerated().compactMap { i, m in
            m.chosen_candidate_id == nil && !shownCandidates(for: m.id).isEmpty ? i + 1 : nil
        }
    }

    func setMaster(_ body: (inout MasterSettings) -> Void) {
        var s = masterSettings
        body(&s)
        guard s != masterSettings else { return }
        masterSettings = s
        writeSettings()
    }

    /// Where the timeline draws the heard version's change: a fixed version's own ranges, or for the 완성본
    /// the chosen fixes' (not the song pass or the loudness, which touch the whole song).
    func changedRanges(slot: Int) -> [[Double]]? {
        // a codec version changes the whole song a little: the timeline keeps the 완성본's fixed places
        slot == Player.masterSlot || Player.isCodec(slot) ? (master?.changed ?? []) : candidate(slot: slot)?.changed
    }

    func listenMaster() {
        guard master != nil else { return }
        guard loadedSlots.contains(Player.masterSlot) else { status = String(localized: "완성본을 읽는 중이에요"); return }
        if bandSolo { bandSolo = false; applyBand() }
        codecPartner = nil      // the 완성본's own row: ` goes to the original again
        setActive(Player.masterSlot)
        if !isPlaying { togglePlay() }
    }

    /// Put the chosen fixes together with the song pass and loudness (engine `master`). The marks and settings
    /// are written first; a card fix still being made has to finish (its file is what goes in).
    func buildMaster() {
        runMaster("master", [], .building, String(localized: "완성본 만드는 중…")) { [weak self] ok, text in
            guard let self else { return }
            self.status = ok ? String(localized: "완성본을 만들었어요") : String(localized: "만들지 못했어요: ") + Self.lastError(text)
        }
    }

    /// Export to a new `<title>-<date>` folder in `dir` (engine `export`; it makes the 완성본 first if needed).
    func exportMaster(to dir: URL) {
        runMaster("export", [dir.path], .exporting, String(localized: "내보내는 중…")) { [weak self] ok, text in
            guard let self else { return }
            let line = text.split(separator: "\n").last { $0.hasPrefix("내보냄: ") }
            if ok, let line {
                let folder = URL(fileURLWithPath: String(line.dropFirst("내보냄: ".count)))
                self.lastExport = folder
                self.status = String(localized: "내보냈어요: \(folder.lastPathComponent)")
                if !AppModel.debugRun { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            } else {
                self.status = String(localized: "내보내지 못했어요: ") + Self.lastError(text)
            }
        }
    }

    private func runMaster(_ command: String, _ extra: [String], _ kind: MasterWork, _ busy: String,
                           needsFixes: Bool = true, done: @escaping (Bool, String) -> Void) {
        guard let f = files, masterWork == nil else { return }
        // the 완성본 is made of the fixes' files: one being made has to finish (a codec preview only reads the 완성본)
        if needsFixes, renderingMarkID != nil || !renderAgain.isEmpty || !renderWork.isEmpty {
            status = String(localized: "이펙트 수정본을 만드는 중이에요. 끝나면 다시 눌러 주세요")
            return
        }
        guard let uv = Paths.uv else { status = String(localized: "uv를 찾지 못했어요"); return }
        marksWork?.cancel()
        f.write(MarksFile(marks: marks), "marks.json")
        writeSettings()
        masterWork = kind
        status = busy
        let full = [command, f.root.path] + extra
        let engine = Paths.engineDir.path
        work.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: uv)
            p.arguments = ["run", "--project", engine, "aftertake-engine"] + full
            p.environment = Paths.engineEnvironment
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            var ok = false
            var text = ""
            do {
                try p.run()
                text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {
                text = String(localized: "✗ 실행 실패: \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                guard let self, self.files === f else { return }
                self.masterWork = nil
                self.reloadMaster()
                done(ok, text)
            }
        }
    }

    private static func lastError(_ text: String) -> String {
        let last = text.split(separator: "\n").last { $0.hasPrefix("✗") } ?? text.split(separator: "\n").last
        return last.map { String($0).replacingOccurrences(of: "✗ ", with: "") } ?? ""
    }

    private func reloadMaster() {
        guard let f = files else { return }
        _ = f.changed("master.json")
        if let m = f.read(MasterFile.self, "master.json"), FileManager.default.fileExists(atPath: f.url(m.file).path) {
            master = m
            // a new 완성본: the old one keeps playing until the new audio is in
            if loadingSlots[Player.masterSlot] != f.url(m.file).path {
                if Player.isCodec(activeSlot) { leaveCodec() }
                codecPartner = nil
                // each one has a new file name, so the PCM cache of the earlier ones would pile up (80 MB each)
                let cache = f.root.appendingPathComponent(".cache")
                let keep = (m.file as NSString).deletingPathExtension + "-"
                for name in (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
                where name.hasPrefix("master-") && name.hasSuffix(".f32") && !name.hasPrefix(keep) {
                    try? FileManager.default.removeItem(at: cache.appendingPathComponent(name))
                }
                loadSource(slot: Player.masterSlot, file: f.url(m.file))
            }
        } else {
            master = nil
            if loadingSlots[Player.masterSlot] != nil || loadedSlots.contains(Player.masterSlot) { clearSlot(Player.masterSlot) }
        }
        reloadCodec()   // a preview belongs to one 완성본 file
    }

    /// codec.json: its versions into the codec slots when it was made from the 완성본 there now, else nothing
    /// (a new 완성본 removes it; an older one left behind is not that file's sound).
    private func reloadCodec() {
        guard let f = files else { return }
        _ = f.changed("codec.json")
        // only the 완성본 there now, by the recipe the engine uses now (an older one is made again, not played)
        let c = f.read(CodecFile.self, "codec.json").flatMap { c in
            c.master_file == master?.file && c.recipe == CodecFile.currentRecipe
                && c.versions.allSatisfy { FileManager.default.fileExists(atPath: f.url($0.file).path) } ? c : nil
        }
        codec = c
        for (i, slot) in Player.codecSlots.enumerated() {
            if let c, let v = c.versions.first(where: { $0.preset == Self.codecPresets[i] }) {
                let url = f.url(v.file)
                if loadingSlots[slot] != url.path {
                    // new audio for this version: off it first, so its name never sits on the old sound
                    if activeSlot == slot { leaveCodec() }
                    loadSource(slot: slot, file: url, raw: (c.channels, c.sample_rate))   // mapped, no cache
                }
            } else if loadingSlots[slot] != nil || loadedSlots.contains(slot) {
                clearSlot(slot)
            }
        }
    }

    /// Each codec preset has its own slot, so a preview made again without one never moves another's name
    /// onto the audio still playing there.
    static let codecPresets = ["apple", "youtube", "spotify"]

    func codecSlot(of v: CodecFile.Version) -> Int? {
        guard codec?.versions.contains(where: { $0.preset == v.preset }) == true,
              let i = Self.codecPresets.firstIndex(of: v.preset) else { return nil }
        return Player.codecSlots.lowerBound + i
    }

    func codecVersion(slot: Int) -> CodecFile.Version? {
        guard Player.isCodec(slot) else { return nil }
        let preset = Self.codecPresets[slot - Player.codecSlots.lowerBound]
        return codec?.versions.first { $0.preset == preset }
    }

    /// A codec version is heard against its own 완성본 only while both slots hold those very files (a new
    /// 완성본 or preview keeps the old audio playing until the new is in).
    func codecReady(_ slot: Int) -> Bool {
        guard let f = files, let c = codec, let v = codecVersion(slot: slot) else { return false }
        return loadedFiles[slot] == f.url(v.file).path && loadedFiles[Player.masterSlot] == f.url(c.master_file).path
    }

    /// Why a codec version can't be heard yet: its own audio, or its 완성본's, is still coming in.
    private func codecWait(_ slot: Int) -> String {
        guard let f = files, let v = codecVersion(slot: slot), loadedFiles[slot] == f.url(v.file).path else {
            return String(localized: "코덱 미리듣기를 읽는 중이에요")
        }
        return String(localized: "완성본을 읽는 중이에요")
    }

    /// Off a codec version (its audio is being replaced): to its 완성본, plainly, and out of the pair.
    private func leaveCodec() {
        codecPartner = nil
        hearingRemoved = false
        setActive(loadedSlots.contains(Player.masterSlot) ? Player.masterSlot : 0)
    }

    /// "YouTube · Opus 128"
    static func codecName(_ v: CodecFile.Version) -> String { "\(v.service) · \(v.codec) \(v.kbps)" }

    /// The codec version the top bar's switch pairs with the 완성본 now: the one playing, or the 완성본 heard
    /// after it with `.
    var codecPair: Int? {
        guard let c = codecPartner, activeSlot == c || activeSlot == Player.masterSlot else { return nil }
        return c
    }

    /// Hear a codec version (around a place, looping, when given): the 완성본 is the other side of `.
    func listenCodec(_ v: CodecFile.Version, around place: [Double]? = nil) {
        guard let slot = codecSlot(of: v) else { return }
        guard codecReady(slot) else { status = codecWait(slot); return }
        if bandSolo { bandSolo = false; applyBand() }
        if let place, place.count == 2 {
            // to the end of the pair at most (a 완성본 with a longer ending runs past the original)
            let end = max(player?.source(slot)?.duration ?? 0, player?.source(Player.masterSlot)?.duration ?? 0)
            let r = max(0, place[0] - 0.5)...max(place[0], min(place[1] + 0.5, end))
            markFocused = false
            if r.upperBound - r.lowerBound > 0.02 {         // what the player can loop (Player.setLoop)
                selection = r
                selectionBand = nil
                cursor = r.lowerBound
                player?.seek(r.lowerBound)
                if !looping { looping = true }
                selectionChanged()
            } else {
                if looping { looping = false }               // not an older loop elsewhere either
                seek(r.lowerBound)
            }
            reveal(place[0])
        }
        hearingRemoved = false      // a row or a place is that version itself, not its difference
        setActive(slot)
        if !isPlaying { togglePlay() }
    }

    /// The 완성본's row: hear it (against the original), or pause and play it. Either way it leaves a pair
    /// with a codec version: the row is the 완성본 itself.
    func masterRowTapped() {
        if activeSlot == Player.masterSlot {
            codecPartner = nil
            togglePlay()
        } else {
            listenMaster()
        }
    }

    /// 코덱 미리듣기 (engine `codec`): the 완성본 through the streaming codecs, decoded back. Needs a 완성본.
    func buildCodec() {
        runMaster("codec", [], .codec, String(localized: "코덱 미리듣기 만드는 중…"), needsFixes: false) { [weak self] ok, text in
            guard let self else { return }
            // the engine's own message says what failed (no second "만들지 못했어요" in front of it)
            self.status = ok ? String(localized: "코덱 미리듣기를 만들었어요") : Self.lastError(text)
        }
    }

    // MARK: 처리 카드

    /// The cards a mark starts with (the engine's default_chain): its kind, length and band decide which are
    /// on, its 고칠 세기 how strong.
    static func defaultChain(for m: Mark) -> [ChainCard] {
        let amt: Double = m.amount == .soft ? 0.3 : m.amount == .hard ? 0.8 : 0.5
        // the broad cards start gentler (the engine's START)
        let start: [CardKind: Double] = [.declick: 1.0, .tonal: 0.5, .attenuate: 1.0, .denoise: 0.6, .deess: 1.0, .deshimmer: 0.6, .eq: 0.6]
        var on: Set<CardKind> = []
        if m.kind == .noise {
            if m.isPoint || m.end - m.start < 0.3 { on = [.declick] }   // a short sound, inside the band if any
            else if m.band != nil { on = [.deshimmer, .eq] }
            else { on = [.denoise] }
        }
        return CardKind.allCases.map {
            ChainCard(kind: $0.rawValue, on: on.contains($0), amount: (amt * (start[$0] ?? 1) * 100).rounded() / 100)
        }
    }

    func cards(for m: Mark) -> [ChainCard] {
        let mine = m.chain ?? Self.defaultChain(for: m)
        return CardKind.allCases.map { k in mine.first { $0.kind == k.rawValue } ?? ChainCard(kind: k.rawValue, on: false, amount: 0.5) }
    }

    /// The user's own card render for a mark, if made.
    func cardCandidate(for markID: String) -> Candidate? { candidates.first { $0.id == "cards-\(markID)" } }

    /// Change one card. `render` false while a slider is being dragged; true on release or a switch.
    func setCard(_ markID: String, _ kind: CardKind, on: Bool? = nil, amount: Double? = nil, render: Bool = true) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        var chain = cards(for: m)
        guard let i = chain.firstIndex(where: { $0.kind == kind.rawValue }) else { return }
        if let on { chain[i].on = on }
        if let amount { chain[i].amount = (min(1, max(0, amount)) * 100).rounded() / 100 }
        updateMark(markID) { $0.chain = chain }
        if render { scheduleRender(markID) }
    }

    /// 처음대로: back to the defaults for this spot.
    func resetCards(_ markID: String) {
        updateMark(markID) { $0.chain = nil }
        scheduleRender(markID)
    }

    /// 기준만큼 줄이기의 기준: "near" (the stretches around the mark; needs a band) or "repeat" (another repetition
    /// of the line). 다른 반복 starts without a pick (the engine takes the best one) and looks the repetitions up.
    func setCardReference(_ markID: String, _ ref: String) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        var chain = cards(for: m)
        guard let i = chain.firstIndex(where: { $0.kind == CardKind.attenuate.rawValue }), chain[i].ref ?? "near" != ref else { return }
        chain[i].ref = ref
        chain[i].offset = nil
        updateMark(markID) { $0.chain = chain }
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
        updateMark(markID) { $0.chain = chain }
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
        guard let uv = Paths.uv else { status = String(localized: "uv를 찾지 못했어요"); return }
        marksWork?.cancel()
        f.write(MarksFile(marks: marks), "marks.json")
        searchingDonorsMarkID = markID
        let engine = Paths.engineDir.path, root = f.root.path
        work.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: uv)
            p.arguments = ["run", "--project", engine, "aftertake-engine", "donors", root, markID]
            p.environment = Paths.engineEnvironment
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            var ok = false
            var text = ""
            do {
                try p.run()
                text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {
                text = String(localized: "✗ 실행 실패: \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                guard let self, self.files === f else { return }
                self.searchingDonorsMarkID = nil
                self.reloadDonors()
                if !ok {
                    let last = text.split(separator: "\n").last { $0.hasPrefix("✗") } ?? text.split(separator: "\n").last
                    self.status = last.map { String($0).replacingOccurrences(of: "✗ ", with: "") } ?? String(localized: "찾지 못했어요")
                }
            }
        }
    }

    /// 배음 제한: keep every effect on the note's partials ("partials"), between them ("gaps"), or nil.
    func setHarmonics(_ markID: String, _ mode: String?) {
        guard let m = marks.first(where: { $0.id == markID }), m.harmonics != mode else { return }
        updateMark(markID) { $0.harmonics = mode }
        if cards(for: m).contains(where: { $0.on && $0.amount > 0 }) { scheduleRender(markID) }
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
        updateMark(id) { m in
            m.chain = chain
            m.harmonics = c.harmonics                         // the draft's 배음 제한 too (none when it had none)
        }
        cardsOpened += 1   // the open marker turns to 직접 수정 even when the chain was already this one
        status = String(localized: "\(c.shownLabel)의 이펙트 설정을 불러왔어요. 강도를 바꾸면 다시 만들어요")
    }

    /// Debounced and coalesced: one render at a time; a change during a render renders once more after it.
    func scheduleRender(_ markID: String) {
        renderWork[markID]?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.startRender(markID) }
        renderWork[markID] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    private func startRender(_ markID: String) {
        renderWork[markID] = nil
        guard let f = files, let m = marks.first(where: { $0.id == markID }) else { return }
        if renderingMarkID != nil { renderAgain.insert(markID); return }
        // with every card off the engine removes the card sound (nothing to make)
        if !cards(for: m).contains(where: { $0.on && $0.amount > 0 }), cardCandidate(for: markID) == nil {
            status = String(localized: "켜진 이펙트가 없어요")
            return
        }
        guard let uv = Paths.uv else { status = String(localized: "uv를 찾지 못했어요"); return }
        marksWork?.cancel()
        f.write(MarksFile(marks: marks), "marks.json")      // the engine reads the cards from marks.json
        renderingMarkID = markID
        if archived.remove("cards-\(markID)") != nil { writeSettings() }   // changed cards are a live try again
        status = String(localized: "이펙트 수정본 만드는 중…")
        let engine = Paths.engineDir.path, root = f.root.path
        work.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: uv)
            p.arguments = ["run", "--project", engine, "aftertake-engine", "render", root, markID]
            p.environment = Paths.engineEnvironment
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            var ok = false
            var text = ""
            do {
                try p.run()
                text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {
                text = String(localized: "✗ 실행 실패: \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                guard let self, self.files === f else { return }
                self.renderingMarkID = nil
                if ok, text.contains("모두 꺼서") {
                    self.reloadCandidates()
                    self.status = String(localized: "이펙트를 모두 꺼서 이펙트 수정본을 지웠어요")
                } else if ok {
                    self.reloadCandidates()
                    if let c = self.cardCandidate(for: markID), c.slot == nil {
                        self.status = String(localized: "이펙트 수정본 완성 (숫자 키 없음: 줄을 눌러 들어요)")
                    } else if let c = self.cardCandidate(for: markID), let slot = c.slot {
                        self.status = String(localized: "이펙트 수정본 완성 (\(slot)번)")
                        // hearing the original at this spot: switch to the new sound (not if another fix is playing)
                        if self.selectedMarkID == markID, self.activeSlot == 0 {
                            if self.loadedSlots.contains(slot), self.slotCandidate[slot] == c.id { self.setActive(slot) }
                            else { self.autoListen = (slot, markID, c.id, false) }
                        }
                    }
                } else {
                    // the previous render stays as it was
                    let last = text.split(separator: "\n").last { $0.hasPrefix("✗") } ?? text.split(separator: "\n").last
                    self.status = String(localized: "만들지 못했어요: ") + (last.map { String($0).replacingOccurrences(of: "✗ ", with: "") } ?? "")
                }
                if let next = self.renderAgain.first {
                    self.renderAgain.remove(next)
                    self.startRender(next)
                }
            }
        }
    }

    // MARK: 비슷한 곳 찾기

    /// Marks longer than this are not searched (the engine refuses them too).
    static let similarMaxLength = 1.0

    /// Marks made by the last 모두 짚기, so it can be undone in one step.
    @Published private(set) var lastAcceptedAll: [String] = []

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
    var allSuggestions: [(markID: String, suggestion: Suggestion)] {
        searches.flatMap { s in suggestions(for: s.mark_id).map { (markID: s.mark_id, suggestion: $0) } }
    }

    /// On the timeline only the open mark's suggestions show, so the ruler isn't full of guesses.
    var shownSuggestions: [(markID: String, suggestion: Suggestion)] {
        guard let id = selectedMarkID else { return [] }
        return suggestions(for: id).map { (markID: id, suggestion: $0) }
    }

    func findSimilar(_ markID: String) {
        guard searchingMarkID == nil, let f = files, let m = marks.first(where: { $0.id == markID }) else { return }
        guard let uv = Paths.uv else { status = String(localized: "uv를 찾지 못했어요"); return }
        if m.end - m.start > Self.similarMaxLength, !toneSearch(m) {
            status = String(localized: "1초보다 긴 마커는 비슷한 곳 찾기를 할 수 없어요")
            return
        }
        // the engine reads marks.json: write the latest now rather than after the debounce
        marksWork?.cancel()
        f.write(MarksFile(marks: marks), "marks.json")
        searchingMarkID = markID
        status = String(localized: "비슷한 곳 찾는 중…")
        let engine = Paths.engineDir.path, root = f.root.path
        work.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: uv)
            p.arguments = ["run", "--project", engine, "aftertake-engine", "similar", root, markID]
            p.environment = Paths.engineEnvironment
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            var ok = false
            var text = ""
            do {
                try p.run()
                text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {
                text = String(localized: "✗ 실행 실패: \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                guard let self, self.files === f else { return }
                self.searchingMarkID = nil
                self.reloadSuggestions()
                if ok {
                    let n = self.suggestions(for: markID).count
                    self.status = n > 0 ? String(localized: "비슷한 곳 \(n)개를 찾았어요. 들어 보고 같은 소리면 마커 추가를 누르세요") : String(localized: "비슷한 곳이 없어요")
                } else {
                    let last = text.split(separator: "\n").last { $0.hasPrefix("✗") } ?? text.split(separator: "\n").last
                    self.status = last.map { String($0).replacingOccurrences(of: "✗ ", with: "") } ?? String(localized: "찾지 못했어요")
                }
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
        if m.chain?.contains(where: { $0.on && $0.amount > 0 }) == true { scheduleRender(m.id) }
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

    // MARK: 곡 전체 점검

    /// Findings still to look at: not dismissed, and (for short places) not already marked.
    var shownFindings: [Finding] {
        (checkup?.findings ?? []).filter { f in
            guard !dismissedFindings.contains(f.id) else { return false }
            guard f.isPlace, let s = f.start, let e = f.end, e - s < 5 else { return true }
            return !marks.contains { $0.start - 0.05 <= e && s <= $0.end + 0.05 }
        }
    }

    func runCheckup() {
        guard !checkingUp, let f = files else { return }
        guard let uv = Paths.uv else { status = String(localized: "uv를 찾지 못했어요"); return }
        checkingUp = true
        status = String(localized: "곡 전체 점검 중…")
        let engine = Paths.engineDir.path, root = f.root.path
        work.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: uv)
            p.arguments = ["run", "--project", engine, "aftertake-engine", "checkup", root]
            p.environment = Paths.engineEnvironment
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            var ok = false
            var text = ""
            do {
                try p.run()
                text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {
                text = String(localized: "✗ 실행 실패: \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                guard let self, self.files === f else { return }
                self.checkingUp = false
                self.reloadCheckup()
                if ok {
                    let n = self.shownFindings.count
                    self.status = n > 0 ? String(localized: "확인할 곳 \(n)개를 찾았어요. 들어 보고 정하세요") : String(localized: "찾은 문제가 없어요")
                } else {
                    let last = text.split(separator: "\n").last { $0.hasPrefix("✗") } ?? text.split(separator: "\n").last
                    self.status = last.map { String($0).replacingOccurrences(of: "✗ ", with: "") } ?? String(localized: "점검 실패")
                }
            }
        }
    }

    /// Accept a finding: it becomes an ordinary mark with the finding's band and cards, opened, and its cards are
    /// rendered so it can be heard against the original right away. A finding that proposes no cards starts with
    /// all of them off (the usual defaults would put EQ on its band: a high cut on 8-16 kHz).
    @discardableResult
    func acceptFinding(_ f: Finding) -> String? {
        guard f.isPlace, let s = f.start, let e = f.end else { return nil }
        let now = ISO.now()
        var m = Mark(id: "m" + String(UUID().uuidString.prefix(6)).lowercased(),
                     start: s.rounded(toPlaces: 4), end: max(s, e).rounded(toPlaces: 4), kind: f.kind, note: f.shownTitle,
                     amount: .normal, keep: ["melody", "timing"], anchor: anchor(for: s), status: "open",
                     chosen_candidate_id: nil, created: now, updated: now)
        if let lo = f.fmin, let hi = f.fmax, hi > lo { m.fmin = lo; m.fmax = hi }
        if let p = f.pitch, let part = f.pitch_part {
            m.pitch = p; m.pitch_part = part
            if fixableStems.contains(where: { $0.part == part }) { m.stem = part }
        }
        let proposed = f.chain ?? []
        m.chain = CardKind.allCases.map { k in
            proposed.first { $0.kind == k.rawValue } ?? ChainCard(kind: k.rawValue, on: false, amount: 0.5)
        }
        marks.append(m)
        marks.sort { $0.start < $1.start }
        saveMarks()
        selectMark(m.id)
        if m.chain?.contains(where: { $0.on }) == true { scheduleRender(m.id) }
        status = String(localized: "마커 추가됨: \(describe(m))")
        return m.id
    }

    func dismissFinding(_ f: Finding) {
        dismissedFindings.insert(f.id)
        writeSettings()
        if let s = f.start, let e = f.end, isHearing(s, min(e, s + 6)) { selection = nil; selectionChanged() }
        status = String(localized: "목록에서 제외함")
    }

    /// Hear a finding on the original (at most its first 6 s).
    func listenFinding(_ f: Finding) {
        guard let s = f.start, let e = f.end else { return }
        // 음정: show that part's notes, so the sung line is seen against its note
        if let part = f.pitch_part, melody?.track(part) != nil { notePart = part }
        listenAt(s, min(e, s + 6))
    }

    /// Repeat the original around a place (a suggestion, or the sound a search used); the open mark stays open.
    func listenAt(_ start: Double, _ end: Double) {
        let r = max(0, start - 0.2)...(end + 0.2)
        selection = r
        selectionBand = nil
        markFocused = false   // the open mark is elsewhere: Delete and the arrow keys must not act on it
        setActive(0)
        cursor = r.lowerBound
        player?.seek(r.lowerBound)
        reveal(start)
        if !looping { looping = true }
        if !isPlaying { togglePlay() }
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

    // MARK: session

    func scheduleSession() {
        sessionWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.writeSession() }
        sessionWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
    }

    private func writeSession() {
        guard let f = files else { return }
        let sel = selection.map { SessionFile.Range(start: $0.lowerBound.rounded(toPlaces: 4), end: $0.upperBound.rounded(toPlaces: 4),
                                                    fmin: selectionBand?.lowerBound.rounded(), fmax: selectionBand?.upperBound.rounded()) }
        let active = activeSlot == 0 ? "original"
            : activeSlot == Player.masterSlot ? "master"
            : codecVersion(slot: activeSlot).map { "codec:\($0.preset)" } ?? (candidate(slot: activeSlot)?.id ?? "original")
        f.write(SessionFile(pid: ProcessInfo.processInfo.processIdentifier, playhead: cursor.rounded(toPlaces: 4),
                            selection: sel, active_source: active, active_label: activeLabel,
                            residual: hearingRemoved && activeSlot != 0, loop: looping,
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
        guard let uv = Paths.uv else { status = String(localized: "uv를 찾지 못했어요"); return }
        status = String(localized: "가져오는 중: \(dir.lastPathComponent)…")
        let engine = Paths.engineDir.path
        work.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: uv)
            p.arguments = ["run", "--project", engine, "aftertake-engine", "import", dir.path]
            var env = Paths.engineEnvironment
            env["AFTERTAKE_PROJECTS"] = Paths.projectsRoot.path
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            do { try p.run() } catch {
                DispatchQueue.main.async { self?.status = String(localized: "가져오기 실행 실패: \(error.localizedDescription)") }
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
                    self.status = text.split(separator: "\n").last.map(String.init) ?? String(localized: "가져오기 실패")
                }
            }
        }
    }
}

enum ZoomCommand { case fit, zoomIn, zoomOut }

enum Fmt {
    static func time(_ t: Double, ms: Bool = false) -> String {
        let t = max(0, t)
        let m = Int(t / 60), s = t - Double(m * 60)
        return ms ? String(format: "%d:%06.3f", m, s) : String(format: "%d:%04.1f", m, s)
    }

    /// "2.1–6.0kHz", "300Hz–1.2kHz".
    static func band(_ b: ClosedRange<Double>) -> String {
        func f(_ hz: Double, unit: Bool) -> String {
            hz >= 1000 ? String(format: "%.1f", hz / 1000) + (unit ? "kHz" : "") : "\(Int(hz.rounded()))Hz"
        }
        let bothK = b.lowerBound >= 1000
        return "\(f(b.lowerBound, unit: !bothK))–\(f(b.upperBound, unit: true))"
    }

    /// "0:30.25": hundredths, for range edges.
    static func cs(_ t: Double) -> String {
        let t = max(0, t)
        let m = Int(t / 60), s = t - Double(m * 60)
        return String(format: "%d:%05.2f", m, s)
    }

    /// "0.5×".
    static func speed(_ r: Float) -> String { r == 1 ? "1×" : String(format: "%g×", r) }

    /// "2.00초" (a length in seconds).
    static func seconds(_ d: Double) -> String { String(format: String(localized: "%.2f초"), d) }

    /// m:ss, for the ruler and anything shown to a person at song scale.
    static func clock(_ t: Double) -> String {
        let t = max(0, t)
        return String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }
}

extension Double {
    func rounded(toPlaces p: Int) -> Double {
        let k = pow(10, Double(p))
        return (self * k).rounded() / k
    }
}
