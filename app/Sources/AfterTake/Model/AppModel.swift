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
    @Published private(set) var linkedBeatURL: URL?
    /// An open beat (project.json `kind: "beat"`, 2026-11-25): its own screen and player; the song state is empty.
    @Published private(set) var beat: BeatModel?
    @Published private(set) var lines: [LyricLine] = []
    @Published private(set) var words: [FlatWord] = []
    @Published private(set) var lineSpans: [LineSpan] = []
    @Published private(set) var marks: [Mark] = []
    @Published private(set) var candidates: [Candidate] = [] { didSet { syncSpectrumPreference(); syncTakeFold() } }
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
    /// A local split (stems-local) running.
    @Published private(set) var splittingStems = false
    @Published var vocalRetakeMark: Mark?
    /// A MIDI import running.
    @Published private(set) var importingMIDI = false
    /// 박자·마디 (tempo.json), and an analysis running.
    @Published private(set) var tempo: TempoFile?
    @Published private(set) var analyzingBeats = false
    /// 음표 (melody.json) and the part shown in the piano-roll lane (nil: lane hidden).
    @Published private(set) var melody: MelodyFile?
    @Published var notePart: String? {
        didSet {
            guard notePart != oldValue else { return }
            if let p = notePart { lastNotePart = p } else if pickedNote != nil { pickedNote = nil }
        }
    }
    /// The part the 음표 lane showed last: unfolding the lane brings it back (this run only, this project only).
    private(set) var lastNotePart: String?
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
    /// Card renders that could not start while saving was stopped (the engine reads the cards from marks.json): made
    /// once it saves again. Not in renderAgain, whose loop would spin on them and hold up the 완성본.
    private var renderAfterStop: Set<String> = []
    /// A switch waiting for audio (a render, a digit, ` or R on a fix still loading, a marker's chosen fix): to
    /// this slot once it is loaded, if the user is still at that mark (nil: any) and the slot still holds that
    /// fix; `removed` hears its difference. Any newer choice (setActive, a row) drops it.
    private var autoListen: (slot: Int, markID: String?, candidateID: String, removed: Bool, autoplay: Bool)?
    @Published var status: String = "" {
        didSet {
            statusSerial &+= 1
            if activeError != nil && status != suppressToastForStatus {
                suppressToastForStatus = nil
            }
        }
    }
    @Published private(set) var statusSerial = 0
    @Published private(set) var activeJobs: [AppJob] = []
    @Published var activeError: AppError?
    @Published var showSetupGuide = false
    @Published var showSaveSheet = false
    @Published var showReleaseChecklist = false
    @Published var showShortcuts = false
    @Published var showLinkSheet = false
    @Published var showNoticesSheet = false
    @Published var showingImportStemsSheet = false
    @Published var importStemsPresetSampleLocked = false
    @Published var linkRunning = false
    @Published var linkPort = 48120
    @Published var linkPIN = ""
    @Published var linkPairingOpen = false
    @Published var linkConnectedCount = 0
    @Published var linkPairedDevices: [LinkPairedDevice] = []
    @Published var linkAddresses: [(name: String, ip: String)] = []
    @Published var linkEnabled: Bool = UserDefaults.standard.bool(forKey: "afterTakeLinkEnabled")
    /// 같은 Wi-Fi 연결 허용 (off unless the user turns it on): the Link server also serves private-network addresses,
    /// over plain HTTP. Off, it serves Tailscale and this Mac only. Changed with `setLinkAllowLAN`.
    @Published var linkAllowLAN: Bool = UserDefaults.standard.bool(forKey: "afterTakeLinkAllowLAN")
    var linkServer: AfterTakeLinkServer?
    let linkDeviceStore = UserDefaultsLinkDeviceStore()
    var linkServerID: String {
        if let existing = UserDefaults.standard.string(forKey: "afterTakeLink.serverID"), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        UserDefaults.standard.set(created, forKey: "afterTakeLink.serverID")
        return created
    }
    @Published private(set) var canUndo = false
    @Published private(set) var staleChosenMarks: Set<String> = []
    @Published private(set) var engineUVPath: String?
    @Published private(set) var engineDirPresent = false
    @Published private(set) var mcpStatus: MCPConnectionStatus = .notConnected
    @Published private(set) var mcpRequestsSeen: [String: Date] = [:]

    var engineReady: Bool { engineUVPath != nil && engineDirPresent }
    var hasSeenMCP: Bool { mcpStatus.hasBeenSeen }
    var isImportingOrCreating: Bool { creatingBeatInApp || activeJobs.contains { $0.kind == .importing || $0.kind == .creatingBeat } }
    var toastText: String {
        if activeError != nil, status == suppressToastForStatus { return "" }
        return status
    }

    private var suppressToastForStatus: String?
    private var runningProcesses: [UUID: Process] = [:]
    private var cancelledJobIDs: Set<UUID> = []
    private var projectJobIDs: Set<UUID> = []
    private var navigationGeneration = 0
    private var lastMCPStamp: ProjectFiles.FileStamp?
    private var undoObservers: [NSObjectProtocol] = []
    private var markDragStart: [String: (start: Double, end: Double)] = [:]

    var staleChosenMarkNumbers: [Int] {
        marks.enumerated().compactMap { i, m in staleChosenMarks.contains(m.id) ? i + 1 : nil }
    }

    struct AppJob: Identifiable, Equatable {
        enum Kind: Equatable {
            case importing, creatingBeat, stems, midi, beats, checkup, master, export, codec, similar, donors, compare, retake
        }
        let id: UUID
        let kind: Kind
        let title: String
        var detail: String?
        let cancellable: Bool
    }

    struct StemImportOptions: Equatable {
        var sampleLocked: Bool = false
        var provider: String? = nil
        var tool: String? = nil
        var termsURL: String? = nil
        var commercialCleared: Bool = false
    }

    struct AppError: Identifiable, Equatable {
        enum ActionKind: Equatable {
            case retryImport([URL], SongImportMode, slug: String?, stemOptions: StemImportOptions? = nil)
            case openExistingProject(URL)
            case retryNewBeat(title: String, template: BeatDocument.Template, showVibePicker: Bool)
            case retryLocalStems(mode: String, quality: String, model: String? = nil, acceptResearch: Bool)
            case retryMIDI([URL])
            case retryBeats(force: Bool)
            case retryCheckup
            case retryBuildMaster
            case retryExport(dir: URL, exportDAW: String?, exportFormat: String?)
            case retryCodec
            case openSetupGuide
        }
        struct Action: Identifiable, Equatable {
            let id = UUID()
            let label: String
            let primary: Bool
            let kind: ActionKind
        }
        let id = UUID()
        let title: String
        let summary: String
        let detail: String?
        let actions: [Action]
    }

    enum MCPConnectionStatus: Equatable {
        case connected(lastSeen: Date, profile: String?)
        case seenBefore(lastSeen: Date, profile: String?)
        case notConnected
        var isConnected: Bool { if case .connected = self { return true }; return false }
        var hasBeenSeen: Bool { if case .notConnected = self { return false }; return true }
        var profile: String? {
            switch self {
            case .connected(_, let p), .seenBefore(_, let p): return p
            case .notConnected: return nil
            }
        }
    }

    private struct MCPStateFile: Decodable {
        var schema_version: Int?
        var last_seen: String?
        var last_tool: String?
        var profile: String?
        var project_requests_seen: [String: String]?
    }

    @Published private(set) var projectList: [URL] = []
    /// A project created/imported in the background or outside the app (e.g. via AI `create_beat`) ready for a 1-click switch.
    struct IncomingProject: Equatable {
        let url: URL
        let title: String
        let isBeat: Bool
    }
    @Published private(set) var incomingProject: IncomingProject?
    private var incomingQueue: [IncomingProject] = []
    private var knownProjects: Set<String> = []
    private var seededKnownProjects = false
    @Published private var creatingBeatInApp = false
    private var sentBeat: String?
    private var projectListTimer: Timer?
    private var activeObserver: NSObjectProtocol?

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
            syncSpectrumPreference()
            syncTakeFold()
            applyBand()
            // a fix still loading for the marker that was open must not play, and reopen that marker, once it is in
            if let w = spareListen, w.markID != selectedMarkID { spareListen = nil }
            scheduleSession()   // open_mark: the AI reads "3번 수정본" as this marker's
        }
    }
    /// The window's undo manager (the window's view hands it over): ⌘Z undoes mark/card/choice/checkup changes.
    weak var undoManager: UndoManager? {
        didSet {
            if oldValue !== undoManager { syncUndoObservers() }
            syncCanUndo()
        }
    }

    func performUndo() {
        guard let u = undoManager, u.canUndo else { return }
        u.undo()
        syncCanUndo()
        DispatchQueue.main.async { [weak self] in self?.syncCanUndo() }
    }

    private func syncCanUndo() {
        let can = undoManager?.canUndo ?? false
        if canUndo != can { canUndo = can }
    }

    private func syncUndoObservers() {
        for obs in undoObservers { NotificationCenter.default.removeObserver(obs) }
        undoObservers = []
        guard let u = undoManager else { return }
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            .NSUndoManagerDidCloseUndoGroup,
            .NSUndoManagerDidUndoChange,
            .NSUndoManagerDidRedoChange,
        ]
        for name in names {
            undoObservers.append(nc.addObserver(forName: name, object: u, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.syncCanUndo() }
            })
        }
        undoObservers.append(nc.addObserver(forName: .NSUndoManagerDidOpenUndoGroup, object: u, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.syncCanUndo() }
        })
    }

    private func registerFieldUndo(named name: String, _ block: @escaping (AppModel) -> Void) {
        undoManager?.registerUndo(withTarget: self, handler: block)
        undoManager?.setActionName(name)
        deletedMark?.commandZ = false
        syncCanUndo()
    }
    /// The marker just deleted, for the panel's 되돌리기 (the same as ⌘Z) while it shows.
    struct DeletedMark: Equatable {
        let mark: Mark
        let number: Int
        let title: String
        let wasOpen: Bool
        let token = UUID()
        /// ⌘Z still brings it back first. False once AI marks came in after it: ⌘Z takes that batch back first.
        var commandZ = true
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
    /// What ` and the top switch go back to from the original: the 완성본, or a fix by its id (the number keys'
    /// slots are refilled per marker, so a slot number would soon point at another fix).
    enum Heard: Equatable { case fix(String), master }
    @Published private(set) var lastHeard: Heard?
    var lastCandidateID: String? { if case .fix(let id)? = lastHeard { return id }; return nil }
    /// Fixed versions the user put away (보관, app.json): folded under the list, still playable from their rows.
    @Published private(set) var archived: Set<String> = [] { didSet { syncSpectrumPreference(); syncTakeFold() } }
    /// The fixed version in the spare slot (one without a number key, played from its row), and the one being
    /// loaded there to play as soon as it is in.
    @Published private(set) var spareLoadingID: String?
    private var spareCandidateID: String? { slotCandidate[Player.spareSlot] }
    private var spareListen: (markID: String?, removed: Bool?, focus: Bool)?
    /// The marker whose fixes 1-9 are in player slots 1-9 (the number keys play them while it is open). It stays
    /// the owner while no marker is open, so a fix being heard keeps playing; opening another refills the slots.
    private(set) var slotOwner: String?
    /// Every candidate's fix number by id, worked out once per read of candidates.json (CandidatesFile.numbers).
    private var numbers: [String: Int] = [:]
    /// marks.json `taken_ai_marks`: the receipts for the AI marks handled, written with every save of the marks.
    private(set) var takenAIMarks: [String: String] = [:]
    /// marks.json is there but did not decode: the marks in memory stay and nothing writes the file until a read
    /// succeeds (a failed read used to become an empty list that the next save wrote over every mark). Shown for as
    /// long as it lasts (a toast said it once, then success messages for changes that were not kept).
    @Published private(set) var marksUnreadable = false
    /// The marks as marks.json held them when this app last read or wrote it. When the file reads again after saving
    /// stopped, each side's changes are told apart from these (mergeAfterStop); nothing changes them while stopped.
    private(set) var marksOnDisk: [Mark] = []
    /// A change to the marks made here is not in marks.json yet. Leaving the project writes the file only then: a
    /// song that was only looked at leaves marks.json byte for byte as it is.
    private(set) var marksDirty = false
    /// Waveform peaks and spectrograms by file (path, with its modification date and size), so opening a marker
    /// visited before refills the number keys without working them out again. The least recently used go first.
    private var analysed: [String: (stamp: ProjectFiles.FileStamp, peaks: Peaks, spectrogram: Spectrogram?, used: Int)] = [:]
    private var analysedClock = 0
    static let analysedLimit = 12
    @Published var looping = false { didSet { applyLoop(); scheduleSession() } }
    /// 재생 속도 (0.5, 0.75, 1): slower with the pitch kept, for hearing a fast spot.
    @Published var speed: Float = 1 { didSet { player?.rate = speed } }
    static let speeds: [Float] = [0.25, 0.5, 0.75, 1]

    /// 쉽게 다듬기 | 자세히 고치기 (2026-12-13): the song screen's easy side, for someone who has never used an audio
    /// tool. The same song, markers and fixed versions as the detailed side; only what is shown and asked differs
    /// (UI/EasyPanel.swift, AppModel+Easy.swift). On until turned off, like the beat screen's 쉽게 만들기.
    @Published var songEasy: Bool = AppModel.easyAtStart {
        didSet {
            guard songEasy != oldValue else { return }
            if !Self.debugRun, !Self.underTest { UserDefaults.standard.set(songEasy, forKey: "songEasy") }
            if songEasy, pickedNote != nil { pickedNote = nil }
            if looping { applyLoop() }   // a short marker's loop is wider on the easy side
        }
    }
    /// The spectrogram as the timeline draws it: the easy side has none.
    var spectrumShown: Bool { showSpectrum && !songEasy }

    /// [ / ]: one step slower or faster.
    func stepSpeed(_ dir: Int) {
        let i = Self.speeds.firstIndex(of: speed) ?? Self.speeds.count - 1
        speed = Self.speeds[min(Self.speeds.count - 1, max(0, i + dir))]
        status = String(localized: "재생 속도 \(Fmt.speed(speed))")
    }
    /// 로컬 스템 분리 품질 (StemsSection's 품질): "fast" (빠르게) or "precise" (정밀하게: more overlap, about twice
    /// the time). Every local split uses it; kept between runs (tests start from fast).
    @Published var stemQuality: String = AppModel.savedStemQuality {
        didSet {
            guard stemQuality != oldValue else { return }
            if !Self.stemQualities.contains(stemQuality) { stemQuality = "fast"; return }
            if !Self.debugRun, !Self.underTest { UserDefaults.standard.set(stemQuality, forKey: "stemQuality") }
        }
    }
    static let stemQualities = ["fast", "precise"]
    static var savedStemQuality: String {
        guard !underTest, let saved = UserDefaults.standard.string(forKey: "stemQuality"),
              stemQualities.contains(saved) else { return "fast" }
        return saved
    }
    /// 4-stem model choice when running `stems-local --mode 4stems`:
    /// "subroformer" (48 kHz native), "scnet" (13 MB fast ONNX), "hybrid" (Kim+SCNet-large), "htdemucs" (research-only MLX).
    @Published var stemFourModel: String = AppModel.savedStemFourModel {
        didSet {
            guard stemFourModel != oldValue else { return }
            if !Self.stemFourModels.contains(stemFourModel) { stemFourModel = "subroformer"; return }
            if !Self.debugRun, !Self.underTest { UserDefaults.standard.set(stemFourModel, forKey: "stemFourModel") }
        }
    }
    static let stemFourModels = ["subroformer", "scnet", "hybrid", "htdemucs"]
    static var savedStemFourModel: String {
        guard !underTest, let saved = UserDefaults.standard.string(forKey: "stemFourModel"),
              stemFourModels.contains(saved) else { return "subroformer" }
        return saved
    }
    /// On by default: a quieter fixed version should not lose the comparison for being quieter.
    @Published var loudnessMatch = true { didSet { applyGains() } }
    /// The frequency picture is for hunting clicks; off unless asked for.
    /// A screenshot run (AFTERTAKE_SNAPSHOT) leaves the user's saved view settings alone.
    static let debugRun = ProcessInfo.processInfo.environment["AFTERTAKE_SNAPSHOT"] != nil
    static let underTest = NSClassFromString("XCTestCase") != nil
    /// Which side the song screen is on: what the person chose the first time the app opened, or later in 설정
    /// (2026-12-13; until they choose, the easy side). AFTERTAKE_EASY=1 or 0 says it for a run; screenshot runs and
    /// tests, written for the detailed side, stay on it unless they ask.
    static let easyAtStart: Bool = {
        if let v = ProcessInfo.processInfo.environment["AFTERTAKE_EASY"] { return v == "1" }
        if debugRun || underTest { return false }
        return UserDefaults.standard.object(forKey: "songEasy") as? Bool ?? true
    }()
    /// Nobody has chosen a side on this Mac yet: the app opens on the question (not in runs that state the side,
    /// screenshot runs or tests).
    static let sideNotChosen: Bool = {
        if ProcessInfo.processInfo.environment["AFTERTAKE_EASY"] != nil || debugRun || underTest { return false }
        return UserDefaults.standard.object(forKey: "songEasy") == nil
    }()
    /// The first-time question (쉽게 다듬기 or 자세히 고치기) fills the window until it is answered.
    @Published var askSide = AppModel.sideNotChosen

    /// The answer to the first-time question, and 설정's choice: kept even when it is the side already shown.
    func chooseSide(easy: Bool) {
        songEasy = easy
        if !Self.debugRun, !Self.underTest { UserDefaults.standard.set(easy, forKey: "songEasy") }
        if askSide { askSide = false }
    }
    /// One-time bubbles: not in screenshot runs unless AFTERTAKE_HINTS=1 asks to check them.
    static let showsHints = !debugRun || ProcessInfo.processInfo.environment["AFTERTAKE_HINTS"] == "1"
    /// The spectrogram lanes. One switch over two preferences: with a marker's fixed versions open it is on unless
    /// turned off there (the fixed versions are compared on it: 원본 over the one heard); otherwise it is folded
    /// unless turned on, as before. The switch sets the preference of where it is used.
    @Published var showSpectrum = AppModel.savedPref("showSpectrum", false) {
        didSet {
            if !syncingSpectrum {
                if spectrumAtMarker { spectrumPreference.marker = showSpectrum } else { spectrumPreference.rest = showSpectrum }
                if !Self.debugRun, !Self.underTest {
                    UserDefaults.standard.set(showSpectrum, forKey: spectrumAtMarker ? "showSpectrumAtMarker" : "showSpectrum")
                }
            }
            if showSpectrum { ensureLoadedSpectrograms() }
        }
    }
    private var spectrumPreference = (rest: AppModel.savedPref("showSpectrum", false),
                                      marker: AppModel.savedPref("showSpectrumAtMarker", true))
    private var spectrumAtMarker = false
    private var syncingSpectrum = false

    /// A view setting kept between runs. Tests always start from `fallback` (a value an earlier test run saved
    /// would decide what the next one sees); a screenshot run still shows the person's own setting.
    static func savedPref(_ key: String, _ fallback: Bool) -> Bool {
        underTest ? fallback : UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }
    /// The same for the settings added on 2026-12-13 (the folds): a screenshot run starts from `fallback` too,
    /// so what it draws does not depend on the Mac it runs on.
    static func viewPref(_ key: String, _ fallback: Bool) -> Bool {
        debugRun || underTest ? fallback : UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }

    // MARK: folding the timeline's groups (2026-12-13)

    /// 수정본 줄: folded, the open marker shows only the fixed version it is compared with (and 차이). A marker
    /// with four or more opens folded; what the person sets by hand stays for that marker until the app quits.
    @Published private(set) var takesFolded = false
    static let takeFoldAt = 4
    /// The markers folded or unfolded by hand (this run only: nothing is saved).
    private(set) var takeFoldChoice: [String: Bool] = [:]
    /// The marker the rule was last settled for, and how many fixed versions it showed then (0: none read yet).
    private var takeFoldMark: String?
    private var takeFoldCount = 0

    /// A marker with one fixed version has nothing to fold; the easy side has no lanes for them.
    var canFoldTakes: Bool {
        guard !songEasy, let id = selectedMark?.id else { return false }
        return shownCandidates(for: id).count >= 2
    }

    func toggleTakesFold() { setTakesFolded(!takesFolded) }

    /// The menu's switch, the fold row and AFTERTAKE_TAKES say which state they want (a toggle called twice for
    /// one press would undo itself).
    func setTakesFolded(_ folded: Bool) {
        guard canFoldTakes, let id = selectedMarkID else { return }
        takeFoldChoice[id] = folded
        if takesFolded != folded { takesFolded = folded }
    }

    /// Another marker opened, or this one's fixed versions were read for the first time: what the person chose
    /// for it, else folded from four. A fixed version arriving while the marker is open never folds the lanes
    /// (the new lane would vanish as it came).
    private func syncTakeFold() {
        let id = selectedMark?.id
        let count = id.map { shownCandidates(for: $0).count } ?? 0
        defer { takeFoldMark = id; takeFoldCount = count }
        var want = takesFolded
        if id != takeFoldMark || (takeFoldCount == 0 && count > 0) {
            want = id.flatMap { takeFoldChoice[$0] } ?? (count >= Self.takeFoldAt)
        }
        if count < 2 { want = false }
        if want != takesFolded { takesFolded = want }
    }

    /// 스템 줄: folded to its header row, the parts still sound as their 솔로 and 뮤트 say.
    @Published var showStems = AppModel.viewPref("showStems", true) {
        didSet {
            guard showStems != oldValue, !Self.debugRun, !Self.underTest else { return }
            UserDefaults.standard.set(showStems, forKey: "showStems")
        }
    }
    var hasStems: Bool { !(stems?.present.isEmpty ?? true) }

    /// 음표: the lane is there while melody.json has notes; with no part shown it is folded to its header row.
    var hasNotes: Bool { !(melody?.tracks.isEmpty ?? true) }
    var notesShown: Bool { noteTrack != nil }
    func toggleNotesLane() { setNotesShown(!notesShown) }

    /// Unfolding shows the part shown last, else the vocal, else the first part.
    func setNotesShown(_ shown: Bool) {
        guard shown != notesShown else { return }
        guard shown else { notePart = nil; return }
        guard let m = melody else { return }
        notePart = [lastNotePart, "vocals"].compactMap { $0 }.first { m.track($0) != nil } ?? m.tracks.first?.part
    }

    /// Another project, or none: the folds chosen by hand and the part last shown belonged to the song left.
    private func resetFolds() {
        takeFoldChoice = [:]; takeFoldMark = nil; takeFoldCount = 0
        if takesFolded { takesFolded = false }
        lastNotePart = nil
        syncSpectrumPreference()
    }

    /// Opening a marker with fixed versions, or leaving it: the spectrogram follows that place's preference.
    private func syncSpectrumPreference() {
        let atMarker = selectedMark.map { !shownCandidates(for: $0.id).isEmpty } ?? false
        guard atMarker != spectrumAtMarker else { return }
        spectrumAtMarker = atMarker
        let want = atMarker ? spectrumPreference.marker : spectrumPreference.rest
        guard want != showSpectrum else { return }
        syncingSpectrum = true
        showSpectrum = want
        syncingSpectrum = false
    }
    private var pendingSpectrogramPaths: Set<String> = []
    @Published private(set) var appliedGains = [Float](repeating: 1, count: Player.slotCount)
    @Published private(set) var isPlaying = false
    @Published var lastKind: MarkKind = .noise
    /// Bumped to ask the timeline to scroll a time into view.
    @Published var revealRequest: (time: Double, serial: Int) = (0, 0)
    /// Bumped to ask the timeline to zoom (top bar buttons).
    @Published var zoomRequest: (command: ZoomCommand, serial: Int) = (.fit, 0)
    /// Debug (AFTERTAKE_VIEW=a,b): viewport to show.
    @Published var debugView: (Double, Double)?

    private(set) var files: ProjectFiles?
    private var pollTimer: Timer?
    private var tickTimer: Timer?
    private var sessionWork: DispatchWorkItem?
    private var marksWork: DispatchWorkItem?
    private var loadingSlots: [Int: String] = [:]   // slot -> file path being decoded or loaded
    private var loadedFiles: [Int: String] = [:]    // slot -> file path of the audio it plays now
    private var slotCandidate: [Int: String] = [:]  // slot -> candidate id whose audio the slot holds
    /// A file being read for player slots (its audio, then its spectrogram): read once however many slots ask for
    /// it meanwhile, each slot taking the same audio. Two reads of one file at once raced on its cache, and a
    /// marker opened again before its fixes were read could keep their number keys loading for good.
    private final class Read {
        var slots: Set<Int>
        var audio: (pcm: PCM, peaks: Peaks)?
        init(_ slot: Int) { slots = [slot] }
    }
    private var reads: [String: Read] = [:]          // file path -> its read in progress
    private let work = DispatchQueue(label: "aftertake.decode", qos: .userInitiated, attributes: .concurrent)

    var duration: Double { meta?.duration ?? 0 }
    var title: String { meta?.title ?? beat?.title ?? "AfterTake" }

    private let engineDirectory: URL

    init(engineDirectory: URL = Paths.engineDir) {
        self.engineDirectory = engineDirectory
        refreshEnvironmentStatus(force: true)
    }

    // MARK: environment, MCP state, jobs, and errors

    func refreshEnvironmentStatus(force: Bool = false, mcpURL: URL = Paths.mcpStateURL) {
        let uv = Paths.uv
        if engineUVPath != uv { engineUVPath = uv }
        let dirOK = FileManager.default.fileExists(atPath: engineDirectory.appendingPathComponent("pyproject.toml").path)
        if engineDirPresent != dirOK { engineDirPresent = dirOK }

        let stamp = ProjectFiles.stamp(at: mcpURL)
        guard force || stamp != lastMCPStamp else { return }
        lastMCPStamp = stamp
        guard stamp != nil,
              let data = try? Data(contentsOf: mcpURL),
              let state = try? JSONDecoder().decode(MCPStateFile.self, from: data),
              let seenStr = state.last_seen,
              let seenDate = ISO.parse(seenStr) else {
            if mcpStatus != .notConnected { mcpStatus = .notConnected }
            if !mcpRequestsSeen.isEmpty { mcpRequestsSeen = [:] }
            return
        }
        let nextStatus: MCPConnectionStatus = Date().timeIntervalSince(seenDate) <= 1800
            ? .connected(lastSeen: seenDate, profile: state.profile)
            : .seenBefore(lastSeen: seenDate, profile: state.profile)
        if mcpStatus != nextStatus { mcpStatus = nextStatus }
        var seenMap: [String: Date] = [:]
        for (slug, ts) in state.project_requests_seen ?? [:] {
            if let d = ISO.parse(ts) { seenMap[slug] = d }
        }
        if mcpRequestsSeen != seenMap { mcpRequestsSeen = seenMap }
    }

    func markRequestSeenByAI(_ mark: Mark) -> Bool {
        guard let reqStr = mark.requested,
              let reqDate = ISO.parse(reqStr),
              let slug = meta?.slug ?? root?.lastPathComponent,
              let seenDate = mcpRequestsSeen[slug] else { return false }
        return seenDate >= reqDate
    }

    func dismissError() {
        activeError = nil
        suppressToastForStatus = nil
    }

    func presentError(title: String, summary: String, detail: String? = nil, actions: [AppError.Action] = []) {
        let cleanDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        activeError = AppError(title: title, summary: summary,
                               detail: (cleanDetail?.isEmpty ?? true) ? nil : cleanDetail,
                               actions: actions)
        suppressToastForStatus = summary
        status = summary
    }

    /// The engine could not be started at all (no uv, or no engine folder): its own error is already up.
    private static func isUVMissing(_ text: String) -> Bool {
        text.contains(String(localized: "uv를 찾지 못했어요")) || text.contains(String(localized: "엔진 폴더를 찾지 못했어요"))
    }

    private func presentUVMissingError(detail: String? = nil) {
        let msg = String(localized: "uv를 찾지 못했어요")
        presentError(
            title: String(localized: "엔진(uv)을 찾지 못했어요"),
            summary: String(localized: "오디오 처리와 곡 가져오기를 쓰려면 Python 패키지 도구 uv가 설치돼 있어야 해요."),
            detail: detail,
            actions: [AppError.Action(label: String(localized: "설치 및 연결 안내"), primary: true, kind: .openSetupGuide)]
        )
        suppressToastForStatus = msg
        status = msg
    }

    /// uv is there and the engine folder is not (the app was moved out of the folder it came in): said here, in
    /// the app's words, before uv fails on the missing folder in its own.
    private func presentEngineMissingError() {
        let msg = String(localized: "엔진 폴더를 찾지 못했어요")
        presentError(
            title: msg,
            summary: String(localized: "앱이 engine 폴더를 찾지 못했어요. AfterTake.app을 받은 폴더 밖으로 옮겼다면 원래 자리(build 폴더)에 두고 다시 열어 주세요."),
            detail: engineDirectory.path,
            actions: [AppError.Action(label: String(localized: "설치 및 연결 안내"), primary: true, kind: .openSetupGuide)]
        )
        suppressToastForStatus = msg
        status = msg
    }

    func performErrorAction(_ action: AppError.Action) {
        dismissError()
        switch action.kind {
        case .retryImport(let urls, let mode, let slug, let stemOptions):
            importSong(urls, slug: slug, mode: mode, stemOptions: stemOptions)
        case .openExistingProject(let url):
            open(url)
        case .retryNewBeat(let title, let template, let showVibePicker):
            newBeat(title: title, template: template, showVibePicker: showVibePicker)
        case .retryLocalStems(let mode, let quality, let model, let acceptResearch):
            separateLocalStems(mode: mode, quality: quality, fourStemModel: model, acceptResearchWeights: acceptResearch)
        case .retryMIDI(let url):
            importMIDI(url)
        case .retryBeats(let force):
            analyzeBeats(force: force)
        case .retryCheckup:
            runCheckup()
        case .retryBuildMaster:
            buildMaster()
        case .retryExport(let dir, let daw, let format):
            exportMaster(to: dir, exportDAW: daw, exportFormat: format)
        case .retryCodec:
            buildCodec()
        case .openSetupGuide:
            refreshEnvironmentStatus(force: true)
            showSetupGuide = true
        }
    }

    func cancelJob(_ id: UUID) {
        guard activeJobs.contains(where: { $0.id == id }) else { return }
        cancelledJobIDs.insert(id)
        updateJobDetail(id, String(localized: "취소하는 중…"))
        guard let p = runningProcesses[id] else { return }
        if p.isRunning {
            p.terminate()
            let pid = p.processIdentifier
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                if let active = self?.runningProcesses[id], active === p, active.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    private func cancelProjectJobs() {
        showReleaseChecklist = false
        vocalRetakeMark = nil
        for id in projectJobIDs {
            cancelledJobIDs.insert(id)
            if let p = runningProcesses[id], p.isRunning {
                p.terminate()
            }
            activeJobs.removeAll { $0.id == id }
        }
        projectJobIDs.removeAll()
    }

    private func updateJobDetail(_ id: UUID, _ line: String) {
        guard let i = activeJobs.firstIndex(where: { $0.id == id }) else { return }
        if activeJobs[i].detail != line { activeJobs[i].detail = line }
    }

    private func launchEngineJob(
        kind: AppJob.Kind,
        title: String,
        initialDetail: String? = nil,
        args: [String],
        extraEnv: [String: String] = [:],
        cancellable: Bool = true,
        in projectFiles: ProjectFiles? = nil,
        done: @escaping (_ ok: Bool, _ cancelled: Bool, _ text: String) -> Void
    ) {
        refreshEnvironmentStatus(force: false)
        guard let uv = Paths.uv else {
            presentUVMissingError()
            done(false, false, "✗ " + String(localized: "uv를 찾지 못했어요"))
            return
        }
        guard engineDirPresent else {
            presentEngineMissingError()
            done(false, false, "✗ " + String(localized: "엔진 폴더를 찾지 못했어요"))
            return
        }
        dismissError()
        let jobID = UUID()
        activeJobs.append(AppJob(id: jobID, kind: kind, title: title, detail: initialDetail, cancellable: cancellable))
        if projectFiles != nil { projectJobIDs.insert(jobID) }

        let engine = engineDirectory.path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: uv)
        p.arguments = ["run", "--project", engine, "aftertake-engine"] + args
        var env = Paths.engineEnvironment
        for (k, v) in extraEnv { env[k] = v }
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        runningProcesses[jobID] = p

        work.async { [weak self] in
            var ok = false
            var acc = Data()
            var lineBuf = Data()
            var launchError: String?
            do {
                try p.run()
                DispatchQueue.main.async { [weak self] in
                    if let self, self.cancelledJobIDs.contains(jobID), p.isRunning { p.terminate() }
                }
                let handle = out.fileHandleForReading
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    acc.append(chunk)
                    if args.contains("--json") || args.contains("--preview") { continue }
                    lineBuf.append(chunk)
                    while let idx = lineBuf.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                        let lineData = lineBuf.prefix(upTo: idx)
                        lineBuf.removeSubrange(...idx)
                        if let raw = String(data: lineData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                           !raw.isEmpty,
                           !raw.hasPrefix("프로젝트: "),
                           !raw.hasPrefix("내보냄: ") {
                            let display = raw.hasPrefix("✗ ") ? String(raw.dropFirst(2)) : raw
                            DispatchQueue.main.async { [weak self] in
                                self?.updateJobDetail(jobID, display)
                            }
                        }
                    }
                }
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {
                launchError = String(localized: "✗ 실행 실패: \(error.localizedDescription)")
            }
            let text = launchError ?? (String(data: acc, encoding: .utf8) ?? "")
            DispatchQueue.main.async {
                guard let self else { return }
                self.runningProcesses.removeValue(forKey: jobID)
                self.projectJobIDs.remove(jobID)
                self.activeJobs.removeAll { $0.id == jobID }
                let cancelled = self.cancelledJobIDs.remove(jobID) != nil
                if let projectFiles, self.files !== projectFiles, self.beat?.files !== projectFiles { return }
                done(ok && !cancelled, cancelled, text)
            }
        }
    }

    static func uniqueProjectSlug(base: String, in root: URL = Paths.projectsRoot) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = trimmed.isEmpty ? "song" : trimmed
        let fm = FileManager.default
        var n = 2
        while fm.fileExists(atPath: root.appendingPathComponent("\(clean)-\(n)").path) {
            n += 1
        }
        return "\(clean)-\(n)"
    }

    static let supportedAudioExtensions: Set<String> = ["wav", "flac", "mp3", "m4a", "aiff", "aif"]

    enum DropAction { case openProject, beatMIDI, beatAudio, songMIDI, attach, bundle, unsupported }

    static func isMIDI(_ url: URL) -> Bool {
        ["mid", "midi"].contains(url.pathExtension.lowercased())
    }

    func dropAction(for urls: [URL]) -> DropAction {
        guard let first = urls.first else { return .unsupported }
        let fm = FileManager.default
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        if folders.contains(where: { fm.fileExists(atPath: $0.appendingPathComponent("project.json").path) }) {
            return urls.count == 1 ? .openProject : .unsupported
        }
        if beat != nil, urls.allSatisfy({ Self.isMIDI($0) || folders.contains($0) }) { return .beatMIDI }
        if beat != nil, folders.isEmpty, urls.allSatisfy({ Self.supportedAudioExtensions.contains($0.pathExtension.lowercased()) }) {
            return .beatAudio
        }
        if files != nil, urls.allSatisfy(Self.isMIDI) { return .songMIDI }
        if urls.count == 1, folders.isEmpty, !Self.isMIDI(first), first.pathExtension.lowercased() != "zip",
           !Self.supportedAudioExtensions.contains(first.pathExtension.lowercased()) { return .unsupported }
        // The engine knows Suno labels, including inside ZIPs. A plain mix still creates a new song.
        return files == nil ? .bundle : .attach
    }

    func handleDroppedURL(_ url: URL) { handleDroppedURLs([url]) }

    func handleDroppedURLs(_ urls: [URL]) {
        switch dropAction(for: urls) {
        case .openProject: open(urls[0])
        case .songMIDI, .beatMIDI: importMIDI(urls)
        case .beatAudio: beat?.importAudioFiles(urls, track: nil)
        case .bundle: importSong(urls)
        case .attach: importSong(urls, mode: .attach)
        case .unsupported:
            presentError(title: String(localized: "가져올 수 없는 파일이에요"),
                         summary: String(localized: "오디오, 스템, MIDI 파일이나 Suno ZIP, 곡 폴더를 놓아 주세요."))
        }
    }

    // MARK: open

    func open(_ url: URL) {
        // the new song is read first: one that cannot be opened leaves the song on screen as it was (still playing,
        // its session still saying open, its 0.5 s check still taking AI marks)
        let f = ProjectFiles(root: url)
        if let k = f.read(ProjectKind.self, "project.json"), k.kind == "beat" {
            openBeat(url, title: k.title ?? url.lastPathComponent)
            return
        }
        guard let m = f.read(ProjectMeta.self, "project.json") else {
            let msg = String(localized: "프로젝트를 열 수 없어요: \(url.lastPathComponent)")
            presentError(title: String(localized: "프로젝트를 열지 못했어요"), summary: msg)
            return
        }
        navigationGeneration &+= 1
        dismissError()
        cancelProjectJobs()
        if files != nil { flush() }
        beat?.close()
        beat = nil
        marksWork = nil
        sessionWork = nil
        stop()
        pollTimer?.invalidate()
        files = f
        root = url
        meta = m
        sentBeat = nil
        UserDefaults.standard.set(url.path, forKey: "lastProject")
        peaks = [:]; spectrograms = [:]; loadedSlots = []; loadingSlots = [:]; loadedFiles = [:]; slotCandidate = [:]
        reads = [:]   // a read of the project left (or of this one before) is not waited for: it reads again here
        pendingSpectrogramPaths.removeAll()
        spareLoadingID = nil; spareListen = nil; archived = []
        selection = nil; selectedMarkID = nil; cursor = 0; activeSlot = 0; lastHeard = nil; slotOwner = nil
        // a deleted marker belongs to the project it came from: never bring it back into another one
        let another = url != shownRoot
        if another { deletedMark = nil; undoManager?.removeAllActions(withTarget: self); analysed = [:] }
        shownRoot = url
        staleChosenMarks = []; markDragStart = [:]; showSaveSheet = false
        syncCanUndo()
        // the previous project's marks and offset must be gone before the new lyrics load: rebuilding the
        // words re-anchors marks and saves them, which would write them into this project
        marks = []; lyricsOffset = 0; takenAIMarks = [:]; marksUnreadable = false; marksOnDisk = []; numbers = [:]
        marksDirty = false
        lastAcceptedAll = []   // 모두 마커 추가 of the song before is not this song's to take back
        hearingRemoved = false
        bandSolo = false; selectionBand = nil
        searches = []; dismissedSuggestions = []; searchingMarkID = nil
        donorSearches = []; searchingDonorsMarkID = nil
        checkup = nil; dismissedFindings = []; checkingUp = false
        stems = nil; loadedStems = []; stemPeaks = [:]; stemFiles = [:]; soloStems = []; mutedStems = []
        splittingStems = false; importingMIDI = false
        melody = nil; notePart = nil; pickedNote = nil
        if another { resetFolds() }
        tempo = nil; analyzingBeats = false
        master = nil; masterSettings = MasterSettings(); masterWork = nil; lastExport = nil
        codec = nil; codecPartner = nil
        // a render of the previous project finishing later is ignored (files !== f); start clean here
        renderingMarkID = nil; renderAgain = []; renderAfterStop = []; autoListen = nil
        renderWork.values.forEach { $0.cancel() }; renderWork = [:]
        player = Player(sampleRate: Double(m.sample_rate), channels: m.channels)
        player?.rate = speed
        _ = f.changed("project.json")
        reloadLyrics(); reloadMarks(); reloadSettings(); reloadCandidates(); reloadSuggestions(); reloadDonors(); reloadCheckup()
        reloadStems(); reloadMelody(); reloadTempo(); reloadMaster()
        loadSource(slot: 0, file: f.url(m.audio))
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        status = marksUnreadable ? String(localized: "marks.json을 읽지 못해 저장을 멈췄어요") : String(localized: "\(m.title) 열림")
        // last: the marks, lyrics (anchors), stems (an AI mark's stem) and fixes (one made on an entry keeps it a
        // marker of its own) are in; its status is the newer news
        reloadAIMarks()
        projectList = Paths.listProjects()
        if !seededKnownProjects {
            knownProjects = Set(projectList.map(\.path))
            seededKnownProjects = true
        }
        knownProjects.insert(url.path)
        incomingQueue.removeAll { $0.url == url }
        if incomingProject?.url == url {
            incomingProject = incomingQueue.isEmpty ? nil : incomingQueue.removeFirst()
        }
        writeSession()
        linkServer?.broadcastChange(slug: url.lastPathComponent)
    }

    func openLastOrFirst() {
        let projects = Paths.projectsRoot
        DispatchQueue.global(qos: .utility).async { BeatSongBridge.sweepStaleStages(in: projects) }
        projectList = Paths.listProjects()
        knownProjects = Set(projectList.map(\.path))
        seededKnownProjects = true
        if !Self.debugRun { startProjectWatch() }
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

    private func startProjectWatch() {
        guard projectListTimer == nil else { return }
        projectListTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshProjectList() }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshProjectList() }
        }
    }

    func refreshProjectList() {
        refreshEnvironmentStatus(force: false)
        let current = Paths.listProjects()
        if current != projectList {
            projectList = current
            refreshLinkedBeat()
            beat?.refreshLinkedSong()
            linkServer?.broadcastChange(slug: nil)
        }
        let currentPaths = Set(current.map(\.path))
        incomingQueue.removeAll { !currentPaths.contains($0.url.path) || $0.url == root }
        if let inc = incomingProject, !currentPaths.contains(inc.url.path) || inc.url == root {
            incomingProject = incomingQueue.isEmpty ? nil : incomingQueue.removeFirst()
        }
        guard seededKnownProjects else {
            knownProjects = currentPaths
            seededKnownProjects = true
            return
        }
        knownProjects.formIntersection(currentPaths)
        guard !creatingBeatInApp else { return }
        let added = current.filter { !knownProjects.contains($0.path) && $0 != root }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if da != db { return da > db }
            return a.lastPathComponent > b.lastPathComponent
        }
        for url in added {
            let f = ProjectFiles(root: url)
            guard let k = f.read(ProjectKind.self, "project.json") else { continue }
            if k.kind == "beat" {
                guard f.exists("beat.json") else { continue }
                knownProjects.insert(url.path)
                let item = IncomingProject(url: url, title: k.title ?? url.lastPathComponent, isBeat: true)
                if incomingProject == nil {
                    incomingProject = item
                } else if incomingProject?.url != url && !incomingQueue.contains(where: { $0.url == url }) {
                    incomingQueue.append(item)
                }
            } else {
                knownProjects.insert(url.path)
            }
        }
    }

    func openIncomingProject() {
        guard let inc = incomingProject else { return }
        incomingProject = incomingQueue.isEmpty ? nil : incomingQueue.removeFirst()
        open(inc.url)
    }

    func dismissIncomingProject() {
        incomingProject = incomingQueue.isEmpty ? nil : incomingQueue.removeFirst()
    }

    // MARK: polling and reloads

    private func poll() {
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
                    DispatchQueue.main.async {
                        guard let self, self.files === f, self.stemFiles[part.part] == key else { return }
                        self.stemFiles.removeValue(forKey: part.part)
                        self.status = String(localized: "스템을 읽지 못했어요: \(part.shown)")
                    }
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
        scheduleSession()
    }

    /// 뮤트 (M): leaves this part out. With no solo on, the other parts play (Suno's own stems, not the song minus
    /// this one: a generative stem does not cancel out of the song).
    func toggleMute(_ part: String) {
        if mutedStems.contains(part) { mutedStems.remove(part) } else { mutedStems.insert(part) }
        stemsReplaceFix()
        applyStemMix()
        scheduleSession()
    }

    func hearAllStems() { soloStems = []; mutedStems = []; applyStemMix(); scheduleSession() }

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
    static let stemCards: Set<CardKind> = [.declick, .deess, .deshimmer, .dyneq, .warmth, .pitch]

    /// 음정/박자 can move a note on this part: a fixable stem that adds up to the original (the engine's
    /// `_pitchable`: the part's own `pitch_ok` when the file says it, else a local split). Suno's stems are
    /// generative: a note moved on one doubles the voice left in the mix.
    func stemPitchable(_ part: String) -> Bool {
        guard let s = stems, let p = s.present.first(where: { $0.part == part }), p.fix ?? false else { return false }
        if let ok = p.pitch_ok { return ok }
        return s.source?.isLocalSplit == true || s.source?.sample_locked == true
    }

    /// A local vocal split here would replace stems worth asking about: Suno's (paid for), a beat's, or a split
    /// into more than two parts. The engine keeps those in stems/.backup (이전 스템 되돌리기).
    var localSplitReplacesKeptStems: Bool {
        guard let s = stems, !s.present.isEmpty else { return false }
        return s.source?.isLocalSplit != true || s.present.count > 2
    }

    /// 어느 소리에서 고칠까요: the whole song (nil) or one part. Re-renders when cards are on.
    func setMarkStem(_ markID: String, _ part: String?) {
        guard let m = marks.first(where: { $0.id == markID }), m.stem != part else { return }
        if m.chosen_candidate_id == "cards-\(markID)" { staleChosenMarks.insert(markID) }
        updateMark(markID) { $0.stem = part }
        if cards(for: m).contains(where: \.isActive) { scheduleRender(markID) }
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

    /// 로컬 분리 (engine `stems-local`, no credits): "vocals" splits vocal and the rest; "4stems" picks among
    /// SubRoformer (`48 kHz`), SCNet Base (`13 MB`), Hybrid (`Kim+SCNet-large`), or HTDemucs (`research-only`);
    /// "6stems" uses HTDemucs-6s. Requires `acceptResearchWeights`.
    func separateLocalStems(mode: String = "vocals", quality: String? = nil, fourStemModel: String? = nil, acceptResearchWeights: Bool = false) {
        guard !splittingStems, !importingMIDI, !isImportingOrCreating, let f = files else { return }
        guard acceptResearchWeights else {
            status = String(localized: "로컬 스템 분리 안내에 동의해야 분리할 수 있어요")
            return
        }
        splittingStems = true
        status = String(localized: "로컬에서 스템 나누는 중… (처음엔 모델을 내려받아요)")
        let quality = quality.flatMap { Self.stemQualities.contains($0) ? $0 : nil } ?? stemQuality
        let chosenFour = mode == "4stems"
            ? (fourStemModel.flatMap { Self.stemFourModels.contains($0) ? $0 : nil } ?? stemFourModel)
            : nil
        var args = ["stems-local", f.root.path, "--mode", mode, "--quality", quality]
        if let chosenFour {
            args.append(contentsOf: ["--model", chosenFour])
        }
        if acceptResearchWeights {
            args.append("--accept-research-weights")
        }
        let jobTitle = mode == "vocals"
            ? String(localized: "목소리와 반주 나누는 중…")
            : String(localized: "로컬 4·6스템 나누는 중…")
        launchEngineJob(
            kind: .stems,
            title: jobTitle,
            initialDetail: String(localized: "처음 실행할 때는 모델을 내려받아 시간이 조금 걸릴 수 있어요"),
            args: args,
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.splittingStems = false
            self.reloadStems(); self.reloadMelody()
            if cancelled {
                self.status = String(localized: "스템 분리를 취소했어요")
            } else if ok {
                self.status = String(localized: "로컬 스템을 나눴어요")
            } else if let msg = Self.missingStemRuntime(text) {
                self.presentError(
                    title: String(localized: "로컬 스템 분리 환경이 아직 준비되지 않았어요"),
                    summary: msg,
                    detail: text,
                    actions: [
                        AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryLocalStems(mode: mode, quality: quality, model: chosenFour, acceptResearch: acceptResearchWeights)),
                        AppError.Action(label: String(localized: "설치 안내"), primary: false, kind: .openSetupGuide),
                    ]
                )
            } else if !Self.isUVMissing(text) {
                let errLine = Self.lastError(text)
                let summary = String(localized: "스템을 나누지 못했어요: ") + errLine
                self.presentError(
                    title: String(localized: "로컬 스템을 나누지 못했어요"),
                    summary: summary,
                    detail: text,
                    actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryLocalStems(mode: mode, quality: quality, model: chosenFour, acceptResearch: acceptResearchWeights))]
                )
            }
        }
    }

    /// The setup step a failed local split names, from the engine's own message: MLX (`[ml-mlx]`, Apple silicon)
    /// or ONNX Runtime (`[ml-onnx]`; `[ml-win]` is the Windows GPU build of the same). nil: another failure.
    static func missingStemRuntime(_ text: String) -> String? {
        if text.contains("ml-mlx") || text.contains("No module named 'mlx") || text.contains("No module named 'demucs_mlx") {
            return String(localized: "로컬 분리에 필요한 MLX 모듈이 없어요. engine에서 uv sync --extra ml-mlx 후 다시 해 주세요")
        }
        if text.contains("ml-onnx") || text.contains("ml-win") || text.contains("No module named 'onnxruntime") {
            return String(localized: "로컬 분리에 필요한 ONNX Runtime이 없어요. engine에서 uv sync --extra ml-onnx 후 다시 해 주세요")
        }
        return nil
    }

    /// 이전 스템 되돌리기 (engine `stems-restore`): the stems a local split replaced, kept in stems/.backup, come
    /// back, and the stems that replaced them go.
    func restorePreviousStems() {
        guard !splittingStems, !importingMIDI, !isImportingOrCreating, let f = files, stems?.backup != nil else { return }
        splittingStems = true
        launchEngineJob(
            kind: .stems,
            title: String(localized: "이전 스템 되돌리는 중…"),
            initialDetail: nil,
            args: ["stems-restore", f.root.path],
            cancellable: false,
            in: f
        ) { [weak self] ok, _, text in
            guard let self else { return }
            self.splittingStems = false
            self.reloadStems(); self.reloadMelody()
            if ok {
                self.status = String(localized: "이전 스템을 되돌렸어요")
            } else if !Self.isUVMissing(text) {
                self.presentError(
                    title: String(localized: "이전 스템을 되돌리지 못했어요"),
                    summary: Self.lastError(text),
                    detail: text,
                    actions: []
                )
            }
        }
    }

    var canImportMIDI: Bool {
        !importingMIDI && !isImportingOrCreating && !splittingStems && (beat?.canImportMIDI ?? (files != nil))
    }

    func importMIDI(_ url: URL) { importMIDI([url]) }

    func importMIDI(_ urls: [URL]) {
        guard canImportMIDI, let first = urls.first else { return }
        guard let beat else {
            importSong(urls, mode: .midi)
            return
        }
        // The engine reads a flushed snapshot and returns a candidate only. Keep edits made while it runs.
        guard beat.flush(forEngine: true) else { return }
        let base = beat.doc
        importingMIDI = true
        beat.status = String(localized: "MIDI 가져오는 중…")
        launchEngineJob(kind: .midi, title: beat.status, initialDetail: first.lastPathComponent,
                        args: ["beat-import-midi", "--preview", "--project", beat.root.path, "--"] + urls.map(\.path),
                        in: beat.files) { [weak self, weak beat] ok, cancelled, text in
            guard let self, let beat, self.beat === beat else { return }
            self.importingMIDI = false
            if cancelled {
                beat.status = String(localized: "MIDI 가져오기를 취소했어요")
                return
            }
            beat.status = ""
            if ok, let result = Self.engineResult(BeatMIDIImport.self, text) {
                beat.applyMIDIImport(result, to: base)
            } else if !Self.isUVMissing(text) {
                self.presentError(title: String(localized: "MIDI를 가져오지 못했어요"),
                                  summary: ok ? String(localized: "변환 결과를 읽지 못했어요.") : Self.lastError(text),
                                  actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true,
                                                            kind: .retryMIDI(urls))])
            }
        }
    }

    /// 박자·마디 분석 (engine `beats`): tempo.json, read again when done. Cached by the engine unless `force`.
    func analyzeBeats(force: Bool = false) {
        guard !analyzingBeats, let f = files else { return }
        analyzingBeats = true
        status = String(localized: "박자·마디 분석 중…")
        launchEngineJob(
            kind: .beats,
            title: String(localized: "박자·마디 분석 중…"),
            args: ["beats", f.root.path] + (force ? ["--force"] : []),
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.analyzingBeats = false
            self.reloadTempo()
            if cancelled {
                self.status = String(localized: "박자 분석을 취소했어요")
            } else if ok, let bpm = self.tempo?.bpm {
                self.status = String(format: String(localized: "박자 분석: %.0f BPM, 마디 %d개"), bpm, self.tempo?.bars?.count ?? 0)
            } else if ok {
                self.status = String(localized: "박자를 찾지 못했어요")
            } else if !Self.isUVMissing(text) {
                let summary = String(localized: "박자를 분석하지 못했어요: ") + Self.lastError(text)
                self.presentError(
                    title: String(localized: "박자를 분석하지 못했어요"),
                    summary: summary,
                    detail: text,
                    actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryBeats(force: force))]
                )
            }
        }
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

    /// Shows `part`'s notes from `melody.json` (or hides the notes lane when `nil`).
    func selectNoteTrack(_ part: String?) {
        if let part, melody?.track(part) == nil { return }
        guard notePart != part else { return }
        notePart = part
        if let pk = pickedNote, pk.part != part { pickedNote = nil }
    }

    var noteTrack: MelodyTrack? { notePart.flatMap { melody?.track($0) } }

    /// tempo.json (engine `beats`): bar lines on the timeline. A file from another audio is still shown: the
    /// engine checks the audio hash itself when asked to analyze again.
    private func reloadTempo() {
        guard let f = files else { return }
        _ = f.changed("tempo.json")
        tempo = f.read(TempoFile.self, "tempo.json")
    }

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
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
    }

    private func reloadSettings() {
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

    /// Only the engine assigns the ID, number and file. A simultaneous render or an iPhone
    /// edit must never make us audition the last row by accident, or change the user's choice.
    func registerVocalRetake(_ session: SongVocalRetake, wav: URL, autoplay: Bool = true,
                             completion: @escaping (String?) -> Void) {
        let mark = session.mark
        let stagedMix = "recordings/" + wav.lastPathComponent
        guard let f = files, f.root == session.project, meta == session.meta,
              f.read(ProjectMeta.self, "project.json") == session.meta,
              SongVocalRetake.Split(f.read(StemsFile.self, "stems.json"), audioHash: meta?.audio_sha256) == session.split,
              marks.contains(where: { $0.id == mark.id && $0.start == mark.start && $0.end == mark.end }) else {
            BeatAudioFiles.removeRecording(stagedMix, in: session.root)
            completion(String(localized: "녹음한 마커가 바뀌었어요. 구간을 다시 확인해 주세요."))
            return
        }
        guard marksWritten() else {
            BeatAudioFiles.removeRecording(stagedMix, in: session.root)
            completion(status)
            return
        }
        var args = ["add-candidate", f.root.path, wav.path, "--label", String(localized: "직접 부른 목소리"),
                    "--mark", mark.id, "--offset", String(session.window.offset), "--no-align", "--xfade-ms", "0",
                    "--retake-range", String(mark.start), String(mark.end)]
        if let gen = session.split.generation {
            args += ["--stem-generation", gen]
        }
        args.append("--json")
        launchEngineJob(kind: .retake, title: String(localized: "수정본 만드는 중…"),
                        args: args, cancellable: false, in: f) { [weak self] ok, _, text in
            // Hold the private staging directory until after the subprocess stopped reading.
            defer { BeatAudioFiles.removeRecording(stagedMix, in: session.root) }
            guard let self else { return }
            self.reloadCandidates()   // refreshes player slots and broadcasts the Link change
            guard ok, let item = Self.engineResult(Candidate.self, text),
                  let added = self.candidates.first(where: { $0.id == item.id && $0.mark_id == mark.id }) else {
                completion(ok ? String(localized: "수정본을 읽지 못했어요") : Self.lastError(text))
                return
            }
            self.selectMark(mark.id, hearChoice: false)
            if self.bandSolo { self.toggleBandSolo() }
            self.hearAllStems()
            self.hearingRemoved = false
            self.looping = true
            self.hearSoon(added, at: mark.id, autoplay: autoplay)
            completion(nil)
        }
    }

    private func reloadCandidates() {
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

    /// Player slots 1-9 take fixes 1-9 of `owner` (nil: none), changing only the slots whose fix changed; then the
    /// spare slot follows. Called when a marker opens and whenever candidates.json changes.
    private func fillSlots(for owner: String?) {
        fillNumberKeys(for: owner)
        followSpare()
    }

    /// The spare slot follows its fixed version: a new file reloads in place; gone, or now held by a number key too
    /// (its marker came back or arrived, and opened), it empties, and if it was playing the key takes over once loaded.
    private func followSpare() {
        guard let f = files, let id = spareCandidateID else { return }
        let keyed = (1...9).first { slotCandidate[$0] == id }
        if let c = candidates.first(where: { $0.id == id }), keyed == nil {
            if loadingSlots[Player.spareSlot] != f.url(c.file).path { loadSource(slot: Player.spareSlot, file: f.url(c.file)) }
        } else {
            let follow = activeSlot == Player.spareSlot ? keyed : nil, removed = hearingRemoved
            clearSlot(Player.spareSlot)
            if let s = follow { autoListen = (s, nil, id, removed, false) }   // after clearSlot, whose switch drops a waiting one
        }
    }

    private func fillNumberKeys(for owner: String?) {
        slotOwner = owner
        guard let f = files else { return }
        var wanted: [Int: Candidate] = [:]
        for c in candidates where owner != nil && c.mark_id == owner {
            if let n = number(of: c), (1...9).contains(n), wanted[n] == nil { wanted[n] = c }
        }
        for slot in 1...9 {
            if let c = wanted[slot] {
                if slotCandidate[slot] == c.id {
                    // a new render of the same fix (the user's cards): keep playing the previous one until the new
                    // audio has loaded; loadSource swaps it in place
                    if loadingSlots[slot] != f.url(c.file).path { loadSource(slot: slot, file: f.url(c.file)) }
                } else {
                    vacate(slot)   // never play the old audio under a new label
                    slotCandidate[slot] = c.id
                    if !takeSpare(into: slot, c, file: f.url(c.file)) { loadSource(slot: slot, file: f.url(c.file)) }
                }
            } else if loadingSlots[slot] != nil || slotCandidate[slot] != nil {
                vacate(slot)
            }
        }
    }

    /// A fix in the spare slot that now has a number key (its marker opened: one heard from its row before, or
    /// moved there when its marker was deleted) takes its audio along: what plays goes on from the key, the same tap
    /// and mode, instead of the original until the key had read the file again. A newer file of it is then read into
    /// the key and swapped in place, as for a new render. False when the spare has no audio of it.
    private func takeSpare(into slot: Int, _ c: Candidate, file: URL) -> Bool {
        let spare = Player.spareSlot
        guard let p = player, slotCandidate[spare] == c.id, loadedSlots.contains(spare), let had = loadedFiles[spare],
              let pcm = p.source(spare) else { return false }
        give(slot, pcm)
        loadingSlots[slot] = had
        loadedFiles[slot] = had
        peaks[slot] = peaks[spare]
        spectrograms[slot] = spectrograms[spare]
        loadedSlots.insert(slot)
        reads[had]?.slots.insert(slot)   // a spectrogram still being worked out comes here
        applyGains()                     // the same audio gets the same gain here
        if activeSlot == spare, p.moveActive(to: hearingRemoved ? Player.removed(slot) : slot) { activeSlot = slot }
        clearSlot(spare)                 // nothing plays from it any more, so nothing switches
        if had != file.path { loadSource(slot: slot, file: file) }
        return true
    }

    /// Empty a number key's slot for another fix. A fix heard from it (one whose marker was deleted, left playing
    /// when another marker opened) moves to the spare slot with its audio and keeps playing.
    private func vacate(_ slot: Int) {
        if activeSlot == slot, loadedSlots.contains(slot), let id = slotCandidate[slot],
           candidates.contains(where: { $0.id == id }), let p = player, let pcm = p.source(slot) {
            let spare = Player.spareSlot
            clearSlot(spare)
            give(spare, pcm)
            slotCandidate[spare] = id
            loadingSlots[spare] = loadedFiles[slot]
            loadedFiles[spare] = loadedFiles[slot]
            peaks[spare] = peaks[slot]
            spectrograms[spare] = spectrograms[slot]
            loadedSlots.insert(spare)
            if let had = loadedFiles[slot] { reads[had]?.slots.insert(spare) }   // a spectrogram still to come
            applyGains()   // the same audio gets the same gain there
            if p.moveActive(to: hearingRemoved ? Player.removed(spare) : spare) { activeSlot = spare }
        }
        clearSlot(slot)
    }

    private func clearSlot(_ slot: Int) {
        loadingSlots[slot] = nil
        loadedFiles[slot] = nil
        slotCandidate[slot] = nil
        if slot == Player.spareSlot { spareLoadingID = nil; spareListen = nil }
        if slot == Player.masterSlot, lastHeard == .master { lastHeard = nil }
        if codecPartner == slot { codecPartner = nil }
        // a codec version going away (a new 완성본) leaves its 완성본 playing, not the original
        if activeSlot == slot { setActive(Player.isCodec(slot) && loadedSlots.contains(Player.masterSlot) ? Player.masterSlot : 0) }
        slotChanges[slot, default: 0] += 1
        if let p = player, p.source(slot) != nil, p.fadesOut(slot) {
            // just left while playing (a fix of the marker left, when the next one opens without a seek): its audio
            // stays until the crossfade is over (emptied now, the player would fade the blend out as a tail instead,
            // twice as long); nothing switches to it meanwhile. Stopped, a switch is at once and nothing reads it. Not
            // if the slot got audio since (the same audio, even: a read another slot shares)
            let change = slotChanges[slot]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak p] in
                if let self, let p, self.slotChanges[slot] == change { p.setSource(slot, nil) }
            }
        } else {
            player?.setSource(slot, nil)
        }
        peaks[slot] = nil; spectrograms[slot] = nil
        loadedSlots.remove(slot)
        analysisVersion += 1
    }

    /// Bumped whenever a slot gets audio or is emptied, so an emptying put off for a crossfade knows if it still holds.
    private var slotChanges: [Int: Int] = [:]

    /// A slot's audio into the player (an emptying of the slot still put off does not go ahead after this).
    private func give(_ slot: Int, _ pcm: PCM) {
        slotChanges[slot, default: 0] += 1
        player?.setSource(slot, pcm)
    }

    /// `raw`: a raw float32 file (a codec preview) with its layout, mapped as it is instead of decoded to a cache.
    /// A file already being read for another slot is not read again: this slot takes the same audio.
    private func loadSource(slot: Int, file: URL, raw: (channels: Int, sampleRate: Double)? = nil) {
        guard let root else { return }
        loadingSlots[slot] = file.path
        if slot == 0 { status = String(localized: "오디오 읽는 중…") }
        if let read = reads[file.path] {
            read.slots.insert(slot)
            if let a = read.audio {
                // read already (its spectrogram is still being worked out): the audio comes in after this call, as
                // from any read, so a switch waiting for it is set up first
                let gen = files
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.files === gen, self.loadingSlots[slot] == file.path else { return }
                    self.took(a.pcm, a.peaks, from: file, into: slot)
                }
            }
            return
        }
        let read = Read(slot)
        reads[file.path] = read
        let cache = root.appendingPathComponent(".cache")
        // this very file worked out before (a marker opened again): only its audio is mapped again
        let stamp = ProjectFiles.stamp(at: file)
        let known = stamp.flatMap { s in analysed[file.path].flatMap { $0.stamp == s ? $0 : nil } }
        if known != nil { analysedClock += 1; analysed[file.path]?.used = analysedClock }
        let wantSpectrum = showSpectrum
        work.async { [weak self] in
            do {
                let pcm = try raw.map { try PCM.map(file, channels: $0.channels, sampleRate: $0.sampleRate) }
                    ?? PCM.load(file, cacheDir: cache)
                let pk = known?.peaks ?? Peaks(pcm)
                DispatchQueue.main.async {
                    guard let self, self.reads[file.path] === read else { return }
                    read.audio = (pcm, pk)
                    for s in read.slots.sorted() where self.loadingSlots[s] == file.path { self.took(pcm, pk, from: file, into: s) }
                }
                let sp: Spectrogram? = (wantSpectrum || known?.spectrogram != nil)
                    ? (known?.spectrogram ?? Spectrogram.compute(pcm))
                    : nil
                DispatchQueue.main.async {
                    guard let self else { return }
                    if known == nil, let stamp, self.root == root { self.remember(file.path, stamp, pk, sp) }
                    guard self.reads[file.path] === read else { return }
                    self.reads[file.path] = nil
                    if let sp {
                        for s in read.slots where self.loadingSlots[s] == file.path {
                            self.spectrograms[s] = sp
                            self.analysisVersion += 1
                        }
                    } else if self.showSpectrum {
                        self.ensureLoadedSpectrograms()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.reads[file.path] === read else { return }
                    self.reads[file.path] = nil
                    self.status = String(localized: "오디오를 읽지 못했어요: \(file.lastPathComponent)")
                    for s in read.slots.sorted() where self.loadingSlots[s] == file.path { self.readFailed(s) }
                }
            }
        }
    }

    /// A slot's audio is in: it plays from there now, and whatever waited for it goes ahead.
    private func took(_ pcm: PCM, _ pk: Peaks, from file: URL, into slot: Int) {
        give(slot, pcm)
        loadedFiles[slot] = file.path
        peaks[slot] = pk
        loadedSlots.insert(slot)
        analysisVersion += 1
        // only its own words: a warning or news said meanwhile (marks.json, AI marks) stays
        if slot == 0, status == String(localized: "오디오 읽는 중…") { status = "" }
        applyGains()
        if slot == Player.spareSlot, let id = spareCandidateID, spareLoadingID == id {
            spareLoadingID = nil
            if let w = spareListen, let c = candidates.first(where: { $0.id == id }) {
                spareListen = nil
                listen(to: c, at: w.markID, removed: w.removed, focus: w.focus)
            }
        }
        // a waiting switch goes once its fix is in; a difference also needs what it is taken from (the original),
        // so it waits for whichever of the two comes in last (the fix's read can finish first)
        if let a = autoListen, a.slot == slot || slot == Player.reference(of: a.slot) {
            guard loadedSlots.contains(a.slot), !a.removed || loadedSlots.contains(Player.reference(of: a.slot)) else { return }
            autoListen = nil
            if a.markID == nil || selectedMarkID == a.markID, slotCandidate[a.slot] == a.candidateID {
                hearingRemoved = a.removed
                setActive(a.slot)
                if a.autoplay { playIfStopped() }
            }
        }
    }

    /// A slot whose file did not read. A fix without a key lets its row go back to clickable. A number key keeps its
    /// fix but is reading nothing now, so opening the marker again, its digit or its row reads it again (the key
    /// used to stay "loading" for good), and nothing waits for it meanwhile.
    private func readFailed(_ slot: Int) {
        if slot == Player.spareSlot { clearSlot(slot); return }
        guard (1...9).contains(slot) else { return }
        loadingSlots[slot] = nil
        if autoListen?.slot == slot { autoListen = nil }
    }

    /// A number key holding a fix with no audio and no read going (its read failed): read it again.
    private func readAgain(_ c: Candidate) {
        guard let f = files, let s = playSlot(of: c), (1...9).contains(s), !loadedSlots.contains(s), loadingSlots[s] == nil
        else { return }
        loadSource(slot: s, file: f.url(c.file))
    }

    /// A slot reading audio it does not have yet (its row shows a spinner meanwhile).
    func isReading(_ slot: Int) -> Bool { loadingSlots[slot] != nil && !loadedSlots.contains(slot) }

    private func remember(_ path: String, _ stamp: ProjectFiles.FileStamp, _ peaks: Peaks, _ spectrogram: Spectrogram?) {
        analysedClock += 1
        analysed[path] = (stamp, peaks, spectrogram, analysedClock)
        while analysed.count > Self.analysedLimit, let old = analysed.min(by: { $0.value.used < $1.value.used })?.key {
            analysed[old] = nil
        }
    }

    private func ensureLoadedSpectrograms() {
        guard showSpectrum, let root else { return }
        for slot in loadedSlots.sorted() {
            guard spectrograms[slot] == nil, let path = loadedFiles[slot], let pcm = player?.source(slot) else { continue }
            let stamp = ProjectFiles.stamp(at: URL(fileURLWithPath: path))
            if let entry = analysed[path], stamp == nil || entry.stamp == stamp, let cached = entry.spectrogram {
                analysedClock += 1
                analysed[path]?.used = analysedClock
                spectrograms[slot] = cached
                analysisVersion += 1
                continue
            }
            guard !pendingSpectrogramPaths.contains(path) else { continue }
            pendingSpectrogramPaths.insert(path)
            let slotPeak = peaks[slot]
            work.async { [weak self] in
                let sp = Spectrogram.compute(pcm)
                let pk = slotPeak ?? Peaks(pcm)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingSpectrogramPaths.remove(path)
                    guard self.root == root else { return }
                    if let stamp { self.remember(path, stamp, pk, sp) }
                    var updated = false
                    for s in self.loadedSlots where self.loadedFiles[s] == path && self.spectrograms[s] == nil {
                        self.spectrograms[s] = sp
                        updated = true
                    }
                    if updated { self.analysisVersion += 1 }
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
        // a move outside the loop ends it. The player gets the place and the loop in one step (applyLoop leaves
        // it alone meanwhile): a render between the two could wrap the place into the old loop, or stop at the end
        // of an old loop that ran to the song's end
        seekingWithLoop = true
        if looping, let r = loopRange, !r.contains(c) { looping = false }
        seekingWithLoop = false
        // the loudness-match levels for there go in with the move (after it, the new place started at the old level)
        let g = loudnessMatch ? computeGains() : nil
        player?.seek(c, loop: looping ? loopRange : nil, tap: nil, gains: g)
        if let g { applyGains(g) }
        scheduleSession()
    }

    /// Set while seek() hands the player its place and loop together.
    private var seekingWithLoop = false

    /// A move (and its loop) the player makes in the same step as the next switch, when one action does both: opening
    /// a marker, listening at a place or a codec spot, going back to an open marker from elsewhere. What was heard then
    /// fades out at the old place only. Made apart, a render between them played the tap switched to at the old place
    /// (R left for the original) or the tap left at the new place with its old level (Codex 10차, 11차). Made on its
    /// own when the action switches nothing; meanwhile applyLoop leaves the player alone, as the loop goes with it.
    /// `.back`: no move asked for, only the range's loop (the player moves to its start if it renders outside it). The
    /// loudness-match levels for there go along, also when no switch comes (Codex 12차, 13차), worked out as the move
    /// goes, from the slots as they are then (worked out before, a fix that moved to its key meanwhile lost its level,
    /// 14차).
    private enum PendingMove {
        case to(Double, loop: ClosedRange<Double>?)
        case back(ClosedRange<Double>)
    }
    private var moveWithSwitch: PendingMove?

    private func moving(_ move: PendingMove, _ body: () -> Void) {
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
    private func playIfStopped() {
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

    /// The range to repeat: the selection, else the selected mark (a point gets ±0.2 s).
    var loopRange: ClosedRange<Double>? {
        if let s = selection, s.upperBound - s.lowerBound > 0.02 { return s }
        if let m = selectedMark {
            if m.isPoint { return max(0, m.start - 0.2)...(m.start + 0.2) }
            // the easy side: a place shorter than a phrase repeats with what is sung around it, or it is a stutter
            // nobody can judge (a 0.2 s ㅅ). Only what is heard widens: the marker and its fix keep their span
            if songEasy, m.end - m.start < Self.easyLoop {
                let pad = (Self.easyLoop - (m.end - m.start)) / 2
                let lo = max(0, m.start - pad)
                return lo...(duration > 0 ? min(duration, m.end + pad) : m.end + pad)
            }
            return m.start...m.end
        }
        return nil
    }

    private func applyLoop() {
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
    private func applyGains(_ worked: [Float]? = nil) {
        guard let p = player else { return }
        let gains = worked ?? computeGains()
        for s in 0..<Player.slotCount { p.setGain(s, gains[s]) }
        if gains != appliedGains { appliedGains = gains }
    }

    /// The loudness-match levels for where it is now (the loop, else around the cursor); all 1 when it is off.
    private func computeGains() -> [Float] {
        var gains = [Float](repeating: 1, count: Player.slotCount)
        guard loudnessMatch, let p = player, let orig = p.source(0) else { return gains }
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

    // MARK: words

    func word(at t: Double) -> FlatWord? { words.first { $0.s <= t && t < $0.e } }
    func lineSpan(at t: Double) -> LineSpan? { lineSpans.first { $0.s <= t && t < $0.e } }

    func playWord(_ w: FlatWord) {
        selectedMarkID = nil
        selection = w.s...w.e
        selectionBand = nil
        cursor = w.s
        player?.seek(w.s, loop: w.s...w.e)   // place and loop in one step
        looping = true
        if !(player?.isPlaying ?? false) { togglePlay() }
        selectionChanged()
    }

    func reveal(_ t: Double) { revealRequest = (t, revealRequest.serial + 1) }
    func zoom(_ c: ZoomCommand) { zoomRequest = (c, zoomRequest.serial + 1) }

    /// 처음으로 (Home): the play position back to 0:00, and the timeline scrolled there at the same zoom. Like any
    /// move outside a loop, it ends the loop.
    func goToStart() {
        seek(0)
        zoom(.start)
    }

    func nudgeLyrics(_ delta: Double) {
        guard meta != nil else { return }
        lyricsOffset = (lyricsOffset + delta).rounded(toPlaces: 3)
        writeSettings()
        rebuildWords()
        status = String(format: String(localized: "가사 오프셋 %+.2f초"), lyricsOffset)
    }

    func resetLyricsOffset() { nudgeLyrics(-lyricsOffset) }

    @discardableResult
    private func writeSettings() -> Bool {
        var settings = AppSettingsFile(lyrics_offset: lyricsOffset,
                                     dismissed_suggestions: dismissedSuggestions.isEmpty ? nil : dismissedSuggestions.sorted(),
                                     dismissed_findings: dismissedFindings.isEmpty ? nil : dismissedFindings.sorted(),
                                     archived_candidates: archived.isEmpty ? nil : archived.sorted(),
                                     master: masterSettings.normalized() == MasterSettings() ? nil : masterSettings)
        settings.linked_beat = sentBeat
        let saved = files?.write(settings, "app.json") == true
        linkServer?.broadcastChange(slug: files?.root.lastPathComponent)
        return saved
    }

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
        syncCanUndo()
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
        syncCanUndo()
        if d.wasOpen { selectMark(d.mark.id) }
        status = String(localized: "마커를 되돌렸어요")
    }

    /// 되돌리기 on the panel: ⌘Z when this delete is the last thing done, else put the marker back directly and
    /// drop older marker steps if needed (preserving newer undoable edits recorded after the delete).
    func undoDelete() {
        guard let d = deletedMark else { return }
        if let u = undoManager, u.canUndo, u.undoActionName == String(localized: "마커 삭제") {
            u.undo()
            syncCanUndo()
            if marks.contains(where: { $0.id == d.mark.id }) { return }
        }
        if !d.commandZ || (undoManager?.canUndo == true && undoManager?.undoActionName == String(localized: "AI 마커 추가")) {
            restoreMark(d)
            return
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

    /// Open a marker (nil: none). `seek: false` keeps the playhead where it is. `hearChoice: false` for a caller
    /// that switches the sound itself next (listening to one of its fixes): one switch, not two.
    func selectMark(_ id: String?, reveal shouldReveal: Bool = true, seek: Bool = true, hearChoice: Bool = true) {
        let changed = id != selectedMarkID
        selectedMarkID = id
        markFocused = id != nil
        guard let m = selectedMark else {
            if looping { applyLoop() }
            scheduleSession()
            return
        }
        selection = nil
        // the easy side: an open marker repeats (its page is for hearing it), from where its loop begins
        if songEasy, !looping { looping = true }
        if seek {
            let t = songEasy ? (loopRange?.lowerBound ?? m.start) : m.isPoint ? max(0, m.start - 0.2) : m.start
            cursor = t
            // place, loop (an old loop must not wrap it) and the switch opening the marker may make (leaving another
            // marker's fix or its R) in one step
            moving(.to(t, loop: looping ? loopRange : nil)) { if changed { followMark(m, hearChoice: hearChoice) } }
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
    private func hearSoon(_ c: Candidate, at markID: String, autoplay: Bool = false) {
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
    private func abCandidate(at m: Mark) -> Candidate? {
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

    /// The fix heard last, while it is still there: ` and R go back to it with no marker open.
    private var lastFix: Candidate? { lastCandidateID.flatMap { id in candidates.first { $0.id == id } } }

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
        guard oldStatus != newStatus || oldChosen != newChosen else {
            staleChosenMarks.remove(id)
            return
        }
        staleChosenMarks.remove(id)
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
        if let id = markID, selectedMarkID != id { selectMark(id, hearChoice: c == nil) }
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
        if markID != nil, let loop = loopRange { moving(.back(loop), act) } else { act() }
        if markID != nil {
            if !looping { looping = true }   // the loop is in the player already: applyLoop changes nothing there
            selectionChanged()
        }
        if !toSpare { playIfStopped() }
    }

    /// A fix without a number key here goes into the spare slot (one at a time: the one there before goes).
    private func loadSpare(_ c: Candidate) {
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
    private var lastSlot: Int? {
        switch lastHeard {
        case .master: return Player.masterSlot
        case .fix(let id): return candidates.first { $0.id == id }.flatMap { playSlot(of: $0) }
        case nil: return nil
        }
    }

    /// What ` goes to before anything was heard: the first fixed version, or the 완성본 when there is none.
    private var otherSlot: Int? {
        firstSlot ?? (loadedSlots.contains(Player.masterSlot) ? Player.masterSlot : nil)
    }

    /// The first number key holding a fixed version not put away (any, if all are): the last open marker's.
    private var firstSlot: Int? {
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
        setMarkBand(id, fmin: nil, fmax: nil, actionName: String(localized: "대역 지우기"), toast: String(localized: "대역 지움"))
    }

    private func setMarkBand(_ id: String, fmin: Double?, fmax: Double?, actionName: String, toast: String? = nil) {
        guard let cur = marks.first(where: { $0.id == id }) else { return }
        let oldMin = cur.fmin, oldMax = cur.fmax
        guard oldMin != fmin || oldMax != fmax else { return }
        updateMark(id) { $0.fmin = fmin; $0.fmax = fmax }
        if let toast { status = toast }
        // the effects fix was made for the band: make it again for the whole range (or say why it can't be)
        if let m = marks.first(where: { $0.id == id }), cardCandidate(for: id) != nil || m.chain != nil,
           cards(for: m).contains(where: \.isActive) {
            scheduleRender(id)
        }
        registerFieldUndo(named: actionName) { model in
            let revertToast = oldMin != nil ? String(localized: "대역 복원됨") : String(localized: "대역 지움")
            model.setMarkBand(id, fmin: oldMin, fmax: oldMax, actionName: actionName, toast: revertToast)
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

    /// What marks.json holds: the marks and the receipts for AI marks (every write has both, or a deleted AI
    /// mark would come back).
    private var marksFile: MarksFile { MarksFile(marks: marks, taken_ai_marks: takenAIMarks.isEmpty ? nil : takenAIMarks) }

    private func saveMarks() {
        marksWork?.cancel()
        marksDirty = true
        guard !marksUnreadable else { return }
        let snapshot = marksFile
        let target = files   // the project these marks belong to, even if another one is opened meanwhile
        let w = DispatchWorkItem { [weak self] in
            if let self, self.files === target {
                // it stopped reading meanwhile, or broke since the last check: saving stops instead of writing over it
                guard !self.marksUnreadable else { return }
                if !self.writeMarks(), !self.marksUnreadable {
                    self.status = String(localized: "marks.json을 저장하지 못했어요")
                }
                return
            }
            // the project was left without its flush (not a path the app takes): its marks as they were then, and
            // never over a file that does not read or is a newer app's
            guard let target, !target.exists("marks.json") || Self.readMarks(target) != nil else { return }
            target.write(snapshot, "marks.json")
        }
        marksWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    /// marks.json now, not after the debounce: the engine is about to read it, or the project is being left. False
    /// when nothing was written (saving stopped: the file there does not read).
    @discardableResult func writeMarksNow() -> Bool { writeMarks() }

    /// marks.json as this app may use it: nil when it is missing, does not decode, or was written by a newer app
    /// (`schema_version` above this app's: writing it back would drop what this app does not know).
    private static func readMarks(_ f: ProjectFiles) -> MarksFile? {
        guard let file = f.read(MarksFile.self, "marks.json"), file.schema_version <= schemaVersion else { return nil }
        return file
    }

    private func readMarks(_ f: ProjectFiles) -> MarksFile? { Self.readMarks(f) }

    @discardableResult private func writeMarks() -> Bool {
        marksWork?.cancel()
        guard let f = files, !marksUnreadable else { return false }
        // The file as it is this moment, read once: the 0.5 s check may not have seen its latest change (the engine,
        // the phone through another window, a hand edit). One that does not read stops saving, as that check would.
        if f.exists("marks.json") {
            guard let onDisk = readMarks(f) else {
                reloadMarks()
                return false
            }
            if onDisk.marks != marksOnDisk {
                // changed there since this app last read or wrote it: both sides' changes are kept, the same three
                // ways as after saving stopped (what the file added or changed stays, with this app's own edits)
                marks = Self.mergeAfterStop(base: marksOnDisk, mine: marks, file: onDisk.marks)
                marksOnDisk = onDisk.marks
                applyBand()
            }
            // a receipt is never taken back, on either side
            takenAIMarks.merge(onDisk.taken_ai_marks ?? [:]) { mine, _ in mine }
        }
        guard f.write(marksFile, "marks.json") else { return false }   // still dirty: the next save tries again
        marksOnDisk = marks
        marksDirty = false
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
        return true
    }

    /// marks.json broke after the last 0.5 s check (a hand edit, another build): a write landing before the next check
    /// would go over it unseen, so saving stops now, as that check would stop it (the marks stay, the warning shows).
    private func marksBrokeUnseen() -> Bool {
        guard let f = files, f.exists("marks.json"), readMarks(f) == nil else { return false }
        reloadMarks()
        return true
    }

    /// Before an engine run that reads marks.json: write it, or say why the run does not start. With saving stopped
    /// the engine would work from the file's old marks and cards, not the ones on screen.
    private func marksWritten() -> Bool {
        if writeMarks() { return true }
        status = marksUnreadable
            ? String(localized: "marks.json을 읽지 못해 저장을 멈췄어요")
            : String(localized: "marks.json을 저장하지 못했어요")
        return false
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
        return MasterFile.Inputs(fixes: fixes, bases: bases, settings: masterSettings, audio_sha256: meta?.audio_sha256)
    }

    /// Made, but the choices, settings, or source audio changed since.
    /// Settings are compared as the engine uses them, so a master.json from before a setting existed (no
    /// `loudness_mode`, no `lra`) is not out of date against the same defaults.
    var masterOutOfDate: Bool {
        guard let m = master else { return false }
        let now = masterInputs
        return m.inputs.fixes != now.fixes || (m.inputs.bases ?? []) != (now.bases ?? [])
            || m.inputs.settings.normalized() != now.settings.normalized()
            || (m.inputs.audio_sha256 != nil && now.audio_sha256 != nil && m.inputs.audio_sha256 != now.audio_sha256)
    }

    private func reloadProjectMeta() {
        guard let f = files, let new = f.read(ProjectMeta.self, "project.json"), new != meta else { return }
        let audioSame = new.audio == meta?.audio
            && new.audio_sha256 == meta?.audio_sha256
            && new.sample_rate == meta?.sample_rate
            && new.channels == meta?.channels
            && new.duration == meta?.duration
        if audioSame {
            let linkChanged = new.linked_beat != meta?.linked_beat
            meta = new
            if linkChanged { refreshLinkedBeat() }
        } else if let root {
            open(root)
        }
    }

    func refreshLinkedBeat() {
        let resolved = root.flatMap {
            BeatSongBridge.counterpart(sentBeat, of: $0, kind: "beat")
                ?? BeatSongBridge.counterpart(meta?.linked_beat, of: $0, kind: "beat")
        }
        if linkedBeatURL != resolved { linkedBeatURL = resolved }
    }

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
        runMaster("master", [], .building, String(localized: "완성본 만드는 중…")) { [weak self] ok, cancelled, text in
            guard let self else { return }
            if cancelled {
                self.status = String(localized: "완성본 만들기를 취소했어요")
            } else if ok {
                self.status = String(localized: "완성본을 만들었어요")
            } else if !Self.isUVMissing(text) {
                let summary = String(localized: "만들지 못했어요: ") + Self.lastError(text)
                self.presentError(
                    title: String(localized: "완성본을 만들지 못했어요"),
                    summary: summary,
                    detail: text,
                    actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryBuildMaster)]
                )
            }
        }
    }

    /// Export to a new `<title>-<date>` folder in `dir` (engine `export`; it makes the 완성본 first if needed).
    /// `exportDAW` "reaper" adds a REAPER project (.rpp) of the song and its fixes.
    func exportMaster(to dir: URL, exportDAW: String? = nil, exportFormat: String? = nil) {
        var args = [dir.path]
        if let exportDAW { args += ["--daw", exportDAW] }
        if let exportFormat { args += ["--format", exportFormat] }
        runMaster("export", args, .exporting,
                  String(localized: "내보내는 중…")) { [weak self] ok, cancelled, text in
            guard let self else { return }
            let line = text.split(separator: "\n").last { $0.hasPrefix("내보냄: ") }
            if cancelled {
                self.status = String(localized: "내보내기를 취소했어요")
            } else if ok, let line {
                let folder = URL(fileURLWithPath: String(line.dropFirst("내보냄: ".count)))
                self.lastExport = folder
                self.status = String(localized: "내보냈어요: \(folder.lastPathComponent)")
                if !AppModel.debugRun { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            } else if !Self.isUVMissing(text) {
                let summary = String(localized: "내보내지 못했어요: ") + Self.lastError(text)
                self.presentError(
                    title: String(localized: "내보내지 못했어요"),
                    summary: summary,
                    detail: text,
                    actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryExport(dir: dir, exportDAW: exportDAW, exportFormat: exportFormat))]
                )
            }
        }
    }

    private func runMaster(_ command: String, _ extra: [String], _ kind: MasterWork, _ busy: String,
                           needsFixes: Bool = true, done: @escaping (Bool, Bool, String) -> Void) {
        guard let f = files, masterWork == nil else { return }
        // the 완성본 is made of the fixes' files: one being made has to finish (a codec preview only reads the 완성본)
        if needsFixes, renderingMarkID != nil || !renderAgain.isEmpty || !renderWork.isEmpty {
            status = String(localized: "이펙트 수정본을 만드는 중이에요. 끝나면 다시 눌러 주세요")
            return
        }
        // the 완성본 is made of the choices in marks.json: not from a file that is not this app's list any more
        if needsFixes { guard marksWritten() else { return } } else { writeMarks() }
        writeSettings()
        masterWork = kind
        status = busy
        let jobKind: AppJob.Kind = kind == .building ? .master : (kind == .exporting ? .export : .codec)
        launchEngineJob(
            kind: jobKind,
            title: busy,
            args: [command, f.root.path] + extra,
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.masterWork = nil
            if !cancelled { self.reloadMaster() }
            done(ok, cancelled, text)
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
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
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
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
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
        var move: (at: Double, loop: ClosedRange<Double>?)?
        if let place, place.count == 2 {
            // to the end of the pair at most (a 완성본 with a longer ending runs past the original)
            let end = max(player?.source(slot)?.duration ?? 0, player?.source(Player.masterSlot)?.duration ?? 0)
            let r = max(0, place[0] - 0.5)...max(place[0], min(place[1] + 0.5, end))
            markFocused = false
            if r.upperBound - r.lowerBound > 0.02 {         // what the player can loop (Player.setLoop)
                selection = r
                selectionBand = nil
                move = (r.lowerBound, r)
            } else {
                if looping { looping = false }               // not an older loop elsewhere either
                move = (r.lowerBound, nil)
            }
            cursor = r.lowerBound
            reveal(place[0])
        }
        hearingRemoved = false      // a row or a place is that version itself, not its difference
        if let move {
            moving(.to(move.at, loop: move.loop)) { setActive(slot) }   // the move, its loop and the switch in one step
            if move.loop != nil {
                if !looping { looping = true }
                selectionChanged()
            }
        } else {
            setActive(slot)
        }
        playIfStopped()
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
        runMaster("codec", [], .codec, String(localized: "코덱 미리듣기 만드는 중…"), needsFixes: false) { [weak self] ok, cancelled, text in
            guard let self else { return }
            if cancelled {
                self.status = String(localized: "코덱 미리듣기를 취소했어요")
            } else if ok {
                self.status = String(localized: "코덱 미리듣기를 만들었어요")
            } else if !Self.isUVMissing(text) {
                let errLine = Self.lastError(text)
                self.presentError(
                    title: String(localized: "코덱 미리듣기를 만들지 못했어요"),
                    summary: errLine,
                    detail: text,
                    actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryCodec)]
                )
            }
        }
    }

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
        updateMark(markID) { $0.chain = chain }
        if markID == selectedMarkID { scheduleSession() }
        if render { scheduleRender(markID) }
    }

    /// 쉽게 다듬기 changing a marker's cards along with what goes with them (its kind, strength, name): saved and
    /// rendered like any card change (AppModel+Easy.swift).
    /// The easy side opening a marker from its list: its place repeats and plays (that page is for hearing).
    func easyOpen(_ id: String) {
        selectMark(id)
        guard selectedMarkID == id else { return }
        if !looping { looping = true }
        playIfStopped()
    }

    func applyEasy(_ markID: String, _ body: (inout Mark) -> Void) {
        guard let m = marks.first(where: { $0.id == markID }) else { return }
        if m.chosen_candidate_id == "cards-\(markID)" { staleChosenMarks.insert(markID) }
        updateMark(markID, body)
        if markID == selectedMarkID { scheduleSession() }
        scheduleRender(markID)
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
        if !cards(for: m).contains(where: \.isActive), cardCandidate(for: markID) == nil {
            status = String(localized: "켜진 이펙트가 없어요")
            return
        }
        // the engine reads the cards from marks.json: with saving stopped, made once it saves again (renderWaiting)
        guard marksWritten() else { renderAfterStop.insert(markID); return }
        guard let uv = Paths.uv else { presentUVMissingError(); return }
        refreshEnvironmentStatus(force: false)
        guard engineDirPresent else { presentEngineMissingError(); return }
        renderingMarkID = markID
        if archived.remove("cards-\(markID)") != nil { writeSettings() }   // changed cards are a live try again
        status = String(localized: "이펙트 수정본 만드는 중…")
        let engine = engineDirectory.path, root = f.root.path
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
                self.renderFinished(markID, ok: ok, text: text)
            }
        }
    }

    /// A card render is over: what came of it (a fix number is its marker's), the new sound when the original is heard
    /// at that marker, then the next render waiting.
    func renderFinished(_ markID: String, ok: Bool, text: String) {
        renderingMarkID = nil
        if ok, text.contains("모두 꺼서") {
            staleChosenMarks.remove(markID)
            reloadCandidates()
            status = String(localized: "이펙트를 모두 꺼서 이펙트 수정본을 지웠어요")
        } else if ok {
            staleChosenMarks.remove(markID)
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
            presentError(title: String(localized: "수정본을 만들지 못했어요"), summary: summary, detail: text)
        }
        // the next one waiting; one that cannot start (nothing on, saving stopped) does not hold up the rest
        while renderingMarkID == nil, let next = renderAgain.first {
            renderAgain.remove(next)
            startRender(next)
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
        checkingUp = true
        status = String(localized: "곡 전체 점검 중…")
        launchEngineJob(
            kind: .checkup,
            title: String(localized: "곡 전체 점검 중…"),
            args: ["checkup", f.root.path],
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.checkingUp = false
            self.reloadCheckup()
            if cancelled {
                self.status = String(localized: "곡 점검을 취소했어요")
            } else if ok {
                let n = self.shownFindings.count
                self.status = n > 0 ? String(localized: "확인할 곳 \(n)개를 찾았어요. 들어 보고 정하세요") : String(localized: "찾은 문제가 없어요")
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
        m.chain = CardKind.allCases.map { k in proposed.first { $0.kind == k.rawValue } ?? Self.missingCard(k) }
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
        moving(.to(r.lowerBound, loop: r)) { setActive(0) }   // the move, its loop and the switch in one step
        reveal(start)
        if !looping { looping = true }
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

    // MARK: AI marks

    /// ai_marks.json (the engine's add_marks): each entry not handled yet becomes a mark with the same id (so fixes
    /// the AI already made on it join it), or gets a receipt saying why not: the id of the mark already on that
    /// spot, or "" when it is not a valid mark. Marks and receipts are written together at once. Nothing else
    /// moves: the open marker, the loop, the cursor, the sound and the focus stay. One ⌘Z takes the batch back.
    private func reloadAIMarks() {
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

    // MARK: session

    func scheduleSession() {
        sessionWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.writeSession() }
        sessionWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
    }

    /// What this build takes from the engine (session.json `caps`): the engine waits for AI marks only from an app
    /// that says "ai_marks".
    static let caps = ["ai_marks", "numbers"]

    /// `open`: false once the app leaves this project (another one opened, or quitting), so the engine no longer
    /// waits for this app to take AI marks here.
    private func writeSession(open: Bool = true) {
        guard let f = files else { return }
        let sel = selection.map { SessionFile.Range(start: $0.lowerBound.rounded(toPlaces: 4), end: $0.upperBound.rounded(toPlaces: 4),
                                                    fmin: selectionBand?.lowerBound.rounded(), fmax: selectionBand?.upperBound.rounded()) }
        let active = activeSlot == 0 ? "original"
            : activeSlot == Player.masterSlot ? "master"
            : codecVersion(slot: activeSlot).map { "codec:\($0.preset)" } ?? (candidate(slot: activeSlot)?.id ?? "original")
        f.write(SessionFile(pid: ProcessInfo.processInfo.processIdentifier, playhead: cursor.rounded(toPlaces: 4),
                            selection: sel, active_source: active, active_label: activeLabel,
                            residual: hearingRemoved && activeSlot != 0, loop: looping,
                            open_mark: selectedMark?.id, open: open, caps: Self.caps,
                            solo_stems: soloStems.isEmpty ? nil : soloStems.sorted(),
                            muted_stems: mutedStems.isEmpty ? nil : mutedStems.sorted(),
                            open_mark_chain: selectedMark.map { cards(for: $0) },
                            updated: ISO.now()), "session.json")
    }

    /// On quit and on leaving the project for another: cancel the debounced writes and write the current state now.
    func flush() {
        beat?.flush()
        sessionWork?.cancel()
        // only what changed here is written. With nothing changed marks.json is left alone: what another program
        // (or the phone, or a newer app) put there is never replaced by this app's unchanged copy.
        if marksDirty || marks != marksOnDisk {
            writeMarks()
        } else {
            marksWork?.cancel()
            _ = marksBrokeUnseen()   // nothing to write, but a file that broke meanwhile is still noticed here
        }
        writeSession(open: false)
    }

    /// 곡 목록 (2026-12-13): the song or beat on screen is saved and let go, and the start screen comes back with the
    /// recent work on it. Nothing is lost: opening it again brings back every marker and fixed version. The last
    /// project is still remembered, so the next launch opens it as before.
    func closeProject() {
        guard root != nil else { return }
        navigationGeneration &+= 1
        dismissError()
        cancelProjectJobs()
        if files != nil { flush() } else { beat?.flush() }
        marksWork = nil
        sessionWork = nil
        stop()
        pollTimer?.invalidate()
        tickTimer?.invalidate()
        player = nil
        files = nil
        meta = nil
        linkedBeatURL = nil
        marks = []; candidates = []; lines = []; words = []; lineSpans = []
        marksOnDisk = []; marksDirty = false; lastAcceptedAll = []
        selection = nil; selectedMarkID = nil; cursor = 0; activeSlot = 0; lastHeard = nil; slotOwner = nil
        deletedMark = nil
        peaks = [:]; spectrograms = [:]; loadedSlots = []; loadingSlots = [:]; loadedFiles = [:]; slotCandidate = [:]
        reads = [:]; pendingSpectrogramPaths.removeAll(); analysed = [:]
        spareLoadingID = nil; spareListen = nil; archived = []
        renderWork.values.forEach { $0.cancel() }; renderWork = [:]
        hearingRemoved = false; bandSolo = false; selectionBand = nil
        searches = []; dismissedSuggestions = []; searchingMarkID = nil
        donorSearches = []; searchingDonorsMarkID = nil
        checkup = nil; dismissedFindings = []; checkingUp = false
        stems = nil; loadedStems = []; stemPeaks = [:]; stemFiles = [:]; soloStems = []; mutedStems = []
        melody = nil; notePart = nil; pickedNote = nil
        resetFolds()
        master = nil; masterWork = nil; lastExport = nil; codec = nil; codecPartner = nil
        tempo = nil; analyzingBeats = false; splittingStems = false; importingMIDI = false
        renderingMarkID = nil; renderAgain = []; renderAfterStop = []; autoListen = nil
        undoManager?.removeAllActions(withTarget: self)
        staleChosenMarks = []; markDragStart = [:]; showSaveSheet = false
        syncCanUndo()
        beat?.close()
        beat = nil
        root = nil
        shownRoot = nil
        clock.time = 0
        projectList = Paths.listProjects()
        status = ""
        linkServer?.broadcastChange(slug: nil)
    }

    // MARK: beats

    private struct ProjectKind: Decodable {
        var kind: String?
        var title: String?
    }

    /// A beat opens on its own screen: the song that was open is saved and closed (its player let go).
    private func openBeat(_ url: URL, title: String, showVibePicker: Bool = false) {
        navigationGeneration &+= 1
        dismissError()
        cancelProjectJobs()
        if files != nil { flush() }
        marksWork = nil
        sessionWork = nil
        stop()
        pollTimer?.invalidate()
        tickTimer?.invalidate()
        player = nil
        files = nil
        meta = nil
        linkedBeatURL = nil
        marks = []; candidates = []; lines = []; words = []; lineSpans = []
        marksOnDisk = []; marksDirty = false; lastAcceptedAll = []
        selection = nil; selectedMarkID = nil
        deletedMark = nil
        peaks = [:]; spectrograms = [:]; loadedSlots = []; loadingSlots = [:]; loadedFiles = [:]; slotCandidate = [:]
        reads = [:]; pendingSpectrogramPaths.removeAll(); analysed = [:]
        spareLoadingID = nil; spareListen = nil; archived = []
        resetFolds()
        renderWork.values.forEach { $0.cancel() }; renderWork = [:]
        master = nil; masterWork = nil; lastExport = nil; codec = nil; codecPartner = nil
        tempo = nil; analyzingBeats = false; splittingStems = false; importingMIDI = false
        renderingMarkID = nil; renderAgain = []; renderAfterStop = []; autoListen = nil
        undoManager?.removeAllActions(withTarget: self)   // the song's steps don't undo in a beat
        staleChosenMarks = []; markDragStart = [:]; showSaveSheet = false
        syncCanUndo()
        beat?.close()
        let b = BeatModel(root: url, title: title, showVibePicker: showVibePicker)
        b.undoManager = undoManager
        beat = b
        root = url
        shownRoot = url
        UserDefaults.standard.set(url.path, forKey: "lastProject")
        projectList = Paths.listProjects()
        if !seededKnownProjects {
            knownProjects = Set(projectList.map(\.path))
            seededKnownProjects = true
        }
        knownProjects.insert(url.path)
        incomingQueue.removeAll { $0.url == url }
        if incomingProject?.url == url {
            incomingProject = incomingQueue.isEmpty ? nil : incomingQueue.removeFirst()
        }
        status = String(localized: "\(title) 열림")
        linkServer?.broadcastChange(slug: nil)
    }

    func sendSongToBeat(original: Bool, midi: Bool) {
        guard let song = files?.root, let meta, canImportMIDI, !analyzingBeats else { return }
        let gen = navigationGeneration, title = meta.title, engine = engineDirectory
        creatingBeatInApp = true
        status = String(localized: "비트 만드는 중…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try BeatSongBridge.createBeat(from: song, title: title, original: original, midi: midi, engine: engine)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.creatingBeatInApp = false
                switch result {
                case .success(let output):
                    self.knownProjects.insert(output.url.path)
                    self.projectList = Paths.listProjects()
                    guard self.navigationGeneration == gen else {
                        self.enqueueIncomingProject(IncomingProject(url: output.url, title: title, isBeat: true))
                        return
                    }
                    self.sentBeat = output.url.lastPathComponent
                    let linked = self.writeSettings()
                    self.openBeat(output.url, title: title)
                    self.beat?.detailedMode = true
                    if !linked {
                        self.beat?.showError(String(localized: "비트를 만들었지만 곡에 연결을 저장하지 못했어요"))
                    } else if let warning = output.warning {
                        self.beat?.status = warning
                    }
                case .failure(let error):
                    guard self.navigationGeneration == gen else { return }
                    self.presentError(title: String(localized: "새 비트를 만들지 못했어요"),
                                      summary: BeatSongBridge.message(for: error))
                }
            }
        }
    }

    /// 새 비트: the engine makes the folder and project.json (`kind: "beat"`), the app writes the beat in it.
    func newBeat(title: String, template: BeatDocument.Template = .boomBap, showVibePicker: Bool = false) {
        guard !isImportingOrCreating else { return }
        creatingBeatInApp = true
        let gen = navigationGeneration
        status = String(localized: "비트 만드는 중…")
        launchEngineJob(
            kind: .creatingBeat,
            title: String(localized: "새 비트 만드는 중: \(title)"),
            args: ["new-beat", "--", title],
            extraEnv: ["AFTERTAKE_PROJECTS": Paths.projectsRoot.path],
            cancellable: true
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.creatingBeatInApp = false
            if cancelled {
                self.status = String(localized: "비트 만들기를 취소했어요")
                return
            }
            if ok,
               let line = text.split(separator: "\n").last(where: { $0.hasPrefix("프로젝트: ") }) {
                let url = URL(fileURLWithPath: String(line.dropFirst("프로젝트: ".count)))
                self.knownProjects.insert(url.path)
                ProjectFiles(root: url).write(BeatDocument.template(template), "beat.json")
                self.projectList = Paths.listProjects()
                if self.navigationGeneration == gen {
                    self.openBeat(url, title: title, showVibePicker: showVibePicker)
                } else {
                    self.enqueueIncomingProject(IncomingProject(url: url, title: title, isBeat: true))
                }
            } else if !Self.isUVMissing(text) {
                let err = Self.lastError(text)
                let summary = err.isEmpty ? String(localized: "비트를 만들지 못했어요") : err
                self.presentError(
                    title: String(localized: "새 비트를 만들지 못했어요"),
                    summary: summary,
                    detail: text,
                    actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true,
                                              kind: .retryNewBeat(title: title, template: template, showVibePicker: showVibePicker))]
                )
            }
        }
    }

    // MARK: import

    enum SongImportMode { case new, attach, stems, midi }

    private struct SongImportResult: Decodable {
        let folder: String
        let attached: Bool
        let stems: [String]
        let midi: [String]
        let skipped: [String]
    }

    /// Engine JSON is one line. uv can write startup diagnostics on the shared pipe before it.
    private static func engineResult<T: Decodable>(_ type: T.Type, _ output: String) -> T? {
        guard let line = output.split(separator: "\n").last(where: { $0.first == "{" }) else { return nil }
        return try? JSONDecoder().decode(type, from: Data(line.utf8))
    }

    static func stemImportArgs(projectPath: String, urls: [URL], options: StemImportOptions = StemImportOptions()) -> [String] {
        var args = ["import", "--json", "--attach-to", projectPath, "--stems-only"]
        let trimmedTool = options.tool?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTerms = options.termsURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let explicitProvider = options.provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasExternalMeta = options.sampleLocked || options.commercialCleared || !trimmedTool.isEmpty || !trimmedTerms.isEmpty
        let provider = !explicitProvider.isEmpty ? explicitProvider : (hasExternalMeta ? "external" : "")
        if !provider.isEmpty { args += ["--provider", provider] }
        if !trimmedTool.isEmpty { args += ["--tool", trimmedTool] }
        if !trimmedTerms.isEmpty { args += ["--terms-url", trimmedTerms] }
        if options.commercialCleared { args.append("--commercial-cleared") }
        if options.sampleLocked { args.append("--sample-locked") }
        args += ["--"] + urls.map(\.path)
        return args
    }

    func presentImportStems(sampleLocked: Bool = false) {
        guard meta != nil, canImportMIDI else { return }
        importStemsPresetSampleLocked = sampleLocked
        showingImportStemsSheet = true
    }

    func importSong(_ url: URL, slug: String? = nil) { importSong([url], slug: slug) }

    func importSong(_ urls: [URL], slug: String? = nil, mode: SongImportMode = .new, stemOptions: StemImportOptions? = nil) {
        guard !isImportingOrCreating, !importingMIDI, let first = urls.first else { return }
        let target = mode == .new ? nil : files
        guard mode == .new || (target != nil && !splittingStems) else { return }
        let gen = navigationGeneration
        var args: [String]
        if mode == .stems, let target {
            args = Self.stemImportArgs(projectPath: target.root.path, urls: urls, options: stemOptions ?? StemImportOptions())
        } else {
            args = ["import", "--json"]
            if let target { args += ["--attach-to", target.root.path] }
            if mode == .stems { args.append("--stems-only") }
            if mode == .midi { args.append("--midi-only"); importingMIDI = true }
            if let slug { args += ["--slug", slug] }
            args += ["--"] + urls.map(\.path)
        }
        status = String(localized: "가져오는 중: \(first.lastPathComponent)…")
        launchEngineJob(kind: mode == .midi ? .midi : .importing,
                        title: String(localized: "가져오는 중: \(first.lastPathComponent)"),
                        args: args, extraEnv: ["AFTERTAKE_PROJECTS": Paths.projectsRoot.path],
                        in: target) { [weak self] ok, cancelled, text in
            guard let self else { return }
            if mode == .midi { self.importingMIDI = false }
            if target != nil { self.reloadStems(); self.reloadMelody() }
            if cancelled {
                self.status = String(localized: "가져오기를 취소했어요")
                return
            }
            guard ok, let result = Self.engineResult(SongImportResult.self, text) else {
                if !Self.isUVMissing(text) {
                    self.presentImportError(sourceURLs: urls, mode: mode, attemptedSlug: slug, stemOptions: stemOptions,
                                            output: ok ? String(localized: "변환 결과를 읽지 못했어요.") : text)
                }
                return
            }
            let dest = URL(fileURLWithPath: result.folder)
            if !result.attached {
                self.projectList = Paths.listProjects()
                guard self.navigationGeneration == gen else {
                    let meta = ProjectFiles(root: dest).read(ProjectMeta.self, "project.json")
                    self.enqueueIncomingProject(IncomingProject(url: dest, title: meta?.title ?? dest.lastPathComponent, isBeat: false))
                    return
                }
                self.open(dest)
            }
            if !result.stems.isEmpty || !result.midi.isEmpty {
                self.status = String(localized: "스템 파일 \(result.stems.count)개 · MIDI 파일 \(result.midi.count)개를 가져왔어요")
            }
            if !result.skipped.isEmpty {
                self.presentError(title: String(localized: "일부 파일을 건너뛰었어요"),
                                  summary: result.skipped.prefix(3).joined(separator: ", "),
                                  detail: result.skipped.joined(separator: "\n"))
            }
        }
    }

    private func enqueueIncomingProject(_ item: IncomingProject) {
        knownProjects.insert(item.url.path)
        if incomingProject == nil {
            incomingProject = item
        } else if incomingProject?.url != item.url && !incomingQueue.contains(where: { $0.url == item.url }) {
            incomingQueue.append(item)
        }
    }

    private func presentImportError(sourceURLs: [URL], mode: SongImportMode, attemptedSlug: String?,
                                    stemOptions: StemImportOptions? = nil, output: String) {
        let errLine = Self.lastError(output)
        if let existingURL = Self.extractDuplicateProjectURL(from: output) {
            let newSlug = Self.uniqueProjectSlug(base: existingURL.lastPathComponent)
            presentError(
                title: String(localized: "같은 이름의 프로젝트가 이미 있어요"),
                summary: String(localized: "'\(existingURL.lastPathComponent)' 프로젝트가 이미 있어요. 기존 작업을 열거나 새 사본('\(newSlug)')으로 가져올 수 있어요."),
                detail: output,
                actions: [
                    AppError.Action(label: String(localized: "기존 작업 열기"), primary: true, kind: .openExistingProject(existingURL)),
                    AppError.Action(label: String(localized: "새 사본으로 가져오기"), primary: false, kind: .retryImport(sourceURLs, mode, slug: newSlug, stemOptions: stemOptions)),
                ]
            )
            return
        }
        let summary = errLine.isEmpty ? String(localized: "가져오기 실패") : errLine
        presentError(
            title: String(localized: "곡을 가져오지 못했어요"),
            summary: summary,
            detail: output,
            actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryImport(sourceURLs, mode, slug: attemptedSlug, stemOptions: stemOptions))]
        )
    }

    static func extractDuplicateProjectURL(from output: String) -> URL? {
        let prefixes = [
            "이미 있는 프로젝트예요: ",
            "The project already exists: ",
            "プロジェクトはすでにあります: ",
            "项目已存在：",
        ]
        let suffixes = [
            " (다시 가져오려면",
            " (use --force",
            "（もう一度取り込む",
            "（要重新导入",
        ]
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine).replacingOccurrences(of: "✗ ", with: "")
            for prefix in prefixes {
                guard let r = line.range(of: prefix) else { continue }
                var rest = String(line[r.upperBound...])
                for suf in suffixes {
                    if let sr = rest.range(of: suf) {
                        rest = String(rest[..<sr.lowerBound])
                        break
                    }
                }
                let path = rest.trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty { return URL(fileURLWithPath: path) }
            }
        }
        return nil
    }
}

enum ZoomCommand { case fit, zoomIn, zoomOut, start }
