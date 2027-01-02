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

/// The song's three tools, each a page of the right panel.
enum PanePage: CaseIterable, Equatable {
    case checkup, stems, master

    var title: String {
        switch self {
        case .checkup: return String(localized: "곡 점검")
        case .stems: return String(localized: "스템 분리")
        case .master: return String(localized: "완성본")
        }
    }

    /// Compact title for the permanent 32pt tool strip across all 4 languages.
    var stripTitle: String {
        switch self {
        case .checkup:
            return String(localized: "pane.tool.checkup", defaultValue: "곡 점검", comment: "Compact strip label for song checkup")
        case .stems:
            return String(localized: "pane.tool.stems", defaultValue: "스템 분리", comment: "Compact strip label for stem separation")
        case .master:
            return String(localized: "pane.tool.master", defaultValue: "완성본", comment: "Compact strip label for finished song")
        }
    }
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
    @Published var root: URL?
    @Published var meta: ProjectMeta?
    @Published var linkedBeatURL: URL?
    /// An open beat (project.json `kind: "beat"`, 2026-11-25): its own screen and player; the song state is empty.
    @Published var beat: BeatModel?
    @Published var lines: [LyricLine] = []
    @Published var words: [FlatWord] = []
    @Published var lineSpans: [LineSpan] = []
    @Published var marks: [Mark] = [] { didSet { reconcileMarkListSelection() } }
    @Published var candidates: [Candidate] = [] { didSet { syncSpectrumPreference(); syncTakeFold() } }
    @Published var lyricsOffset: Double = 0
    /// 비슷한 곳 찾기: the engine's searches (suggestions.json), what the user dismissed, and the mark being searched.
    @Published var searches: [SimilarSearch] = []
    @Published var dismissedSuggestions: Set<String> = []
    @Published var searchingMarkID: String?
    /// 다른 반복: the engine's donor searches (donors.json) and the mark being searched.
    @Published var donorSearches: [DonorSearch] = []
    @Published var searchingDonorsMarkID: String?
    /// 곡 전체 점검: the engine's findings (checkup.json), what the user dismissed, and whether it is running.
    @Published var checkup: CheckupFile?
    @Published var dismissedFindings: Set<String> = []
    @Published var checkingUp = false
    enum CheckupNotice: Equatable { case running, clean, found(Int) }
    @Published var checkupNotice: CheckupNotice? = nil
    /// 악기별 소리 (stems.json): the parts, which are loaded, and what the user is listening to.
    @Published var stems: StemsFile?
    /// A local split (stems-local) running.
    @Published var splittingStems = false {
        didSet {
            if !splittingStems {
                stemProgressTiming = nil
                activeStemEstimateLabels.removeAll()
            }
        }
    }
    /// A local AI split (engine `stems-local`, which may download its model first) is running: the one stem job
    /// the 스템 다운로드 안내 is about (not 이전 스템 되돌리기 or a custom runner, which also set `splittingStems`).
    @Published var localModelSplitRunning = false
    @Published var localSplitMode: String? = nil
    @Published var stemProgressTiming: StemProgressTiming? = nil
    @Published var activeStemEstimateLabels: [UUID: String] = [:]
    @Published var vocalRetakeMark: Mark?
    /// A MIDI import running.
    @Published var importingMIDI = false
    /// 박자·마디 (tempo.json), and an analysis running.
    @Published var tempo: TempoFile?
    @Published var analyzingBeats = false
    /// 음표 (melody.json) and the part shown in the piano-roll lane (nil: lane hidden).
    @Published var melody: MelodyFile?
    @Published var notePart: String? {
        didSet {
            guard notePart != oldValue else { return }
            if let p = notePart { lastNotePart = p } else if pickedNote != nil { pickedNote = nil }
        }
    }
    /// The part the 음표 lane showed last: unfolding the lane brings it back (this run only, this project only).
    private(set) var lastNotePart: String?
    @Published var loadedStems: Set<String> = []
    /// Counts 이펙트로 열기 presses, so the open marker can switch to 직접 수정 each time.
    @Published var cardsOpened = 0
    var stemPeaks: [String: Peaks] = [:]
    var stemFiles: [String: String] = [:]          // part -> file path loaded or loading
    @Published var soloStems: Set<String> = []
    @Published var mutedStems: Set<String> = []
    /// 처리 카드: the mark whose cards are being rendered, and marks changed meanwhile (rendered next).
    @Published var renderingMarkID: String?
    /// Active card-render job token owning `renderingMarkID` until its process exits.
    var renderingJobID: UUID? = nil
    /// Latest card-render failure summary per marker ID for inline retry display in MarkDetail.
    @Published var renderFailed: [String: String] = [:]

    // 완성본: the chosen fixes put together by the engine (master.json), played in its own slot
    @Published var master: MasterFile?
    @Published var masterSettings = MasterSettings()
    enum MasterWork { case building, exporting, codec }
    @Published var masterWork: MasterWork?
    @Published var lastExport: URL?
    /// 코덱 미리듣기 (codec.json), only when it was made from the 완성본 there now: its versions play in the
    /// codec slots (12...14), in order.
    @Published var codec: CodecFile?
    /// The codec version ` pairs with the 완성본: set by playing one, kept while going back and forth with the
    /// 완성본, dropped when anything else plays (the 완성본's own row pairs it with the original again).
    @Published var codecPartner: Int?
    var renderAgain: Set<String> = []
    var renderWork: [String: DispatchWorkItem] = [:]
    /// Card renders that could not start while saving was stopped (the engine reads the cards from marks.json): made
    /// once it saves again. Not in renderAgain, whose loop would spin on them and hold up the 완성본.
    var renderAfterStop: Set<String> = []
    /// A switch waiting for audio (a render, a digit, ` or R on a fix still loading, a marker's chosen fix): to
    /// this slot once it is loaded, if the user is still at that mark (nil: any) and the slot still holds that
    /// fix; `removed` hears its difference. Any newer choice (setActive, a row) drops it.
    var autoListen: (slot: Int, markID: String?, candidateID: String, removed: Bool, autoplay: Bool)?
    @Published var status: String = "" {
        didSet {
            statusSerial &+= 1
            if activeError != nil && status != suppressToastForStatus {
                suppressToastForStatus = nil
            }
        }
    }
    @Published private(set) var statusSerial = 0
    @Published var activeJobs: [AppJob] = []
    @Published var activeError: AppError?
    @Published var showSetupGuide = false
    @Published var showSaveSheet = false
    @Published var showReleaseChecklist = false
    @Published var showShortcuts = false
    @Published var showLinkSheet = false
    /// The iPhone app link is not offered yet: 휴대폰 앱 연결 shows a 준비 중 notice instead of LinkSheet.
    @Published var showLinkComingSoonAlert = false
    /// The iPhone app (AfterTake Link) ships later. While false nothing of it runs: no server, no Bonjour, no address
    /// bound, no carried-over Link settings, and the menus offer only the 준비 중 notice. Flip it when the app ships.
    nonisolated static let phoneLinkAvailable = false
    /// Tests that drive the Link server through the model turn this on; the shipped app never does.
    nonisolated(unsafe) static var linkServerEnabledForTesting = false
    /// The Link server may start: the feature is available, or a test asked for it.
    nonisolated static var linkServerAllowed: Bool { phoneLinkAvailable || linkServerEnabledForTesting }
    /// 비트 만들기 (베타): shown before 새 비트 and when the beat screen opens; `beatBetaPrompt` says which of the two.
    @Published var showBeatBetaAlert = false
    @Published var beatBetaPrompt: BeatBetaPrompt?
    /// Off under XCTest and in screenshot runs, so automated runs never stop at the notice.
    var beatBetaNoticesEnabled = NSClassFromString("XCTestCase") == nil && !AppModel.debugRun
    /// The entry notice (확인) has been seen once since launch, or 계속하기 was pressed on the new-beat notice:
    /// opening another existing beat does not raise it again until the app is restarted.
    var beatBetaSeenThisSession = false
    @Published var showNoticesSheet = false
    @Published var showReleaseNotesSheet = false
    @Published var releaseNotesOpenedFromUpdate = false
    @Published var showFeedbackSheet = false
    @Published var showWelcomeThankYouAlert = false
    @Published var showHelpSheet = false
    @Published var activePanePage: PanePage? = MasterSection.debugOpen ? .master : nil
    struct DeleteMarksPrompt: Equatable {
        let ids: [String]
        let singleNumber: Int?
        let singleTitle: String?
        var count: Int { ids.count }
    }
    @Published var markDirectSubpageID: String? = nil
    @Published var isSelectingMarks = false
    @Published var selectedMarkIDsForDeletion: Set<String> = []
    var lastToggledDeletionMarkID: String? = nil
    @Published var pendingDeleteMarksPrompt: DeleteMarksPrompt? = nil
    @Published var lastClosedMarkID: String?
    @Published var focusedFindingID: String?
    @Published var hasPlayedCurrentSong = false
    @Published var onboardingReplayToken = 0
    @Published var revealStemsToken = 0
    /// 스템 칩 pressed: the timeline scrolls that part's row into view and lights it (`focusStemPart`).
    @Published var focusStemToken = 0
    var focusStemPart: String?
    @Published var pendingStemAction: PendingStemAction? = nil
    /// Non-persisted temporary loop window created when the user presses `구간 반복` / `L` with no selection or mark.
    @Published var adHocLoopRange: ClosedRange<Double>? = nil
    /// Live visible rects inside `TimelineContentView` (flipped local coordinates) for contextual spotlight cutouts.
    @Published var timelineSpectroRect: CGRect = .zero
    @Published var timelineStemsGutterRect: CGRect = .zero
    @Published var timelineWaveRect: CGRect = .zero

    enum PendingStemAction: String, Identifiable {
        case localVocals
        case localFourStems
        /// HTDemucs-6s (MLX only): research/science weights (#327), guitar and piano also trained on Meta's
        /// internal CC-BY-NC data. Its own notice before anything is downloaded.
        case localSixStems
        case restoreBackup
        var id: String { rawValue }
    }

    var hasActiveProjectJob: Bool {
        activeJobs.contains { projectJobIDs.contains($0.id) }
    }
    @Published var showingImportStemsSheet = false
    @Published var importStemsPresetSampleLocked = false
    @Published var showingCustomStemRunnersSheet = false
    /// The custom-runner sheet opens on the DeFormer (12-stem) steps.
    @Published var customStemRunnersDeFormerGuide = false
    /// Free open-source builds allow optional on-demand install of non-commercial / research-only external runners
    /// (DeFormer CC-BY-NC-4.0, the Demucs CLI's #327 weights) into `~/Library/Application Support/AfterTake/runners/`
    /// after explicit user consent. Flip to `false` for any commercial/paid release.
    nonisolated static let allowNonCommercialRunnerInstall = true
    /// The runners in `stem_runners.json`: read in `init` (a small local file, no engine call), so the stem chips
    /// and the 외부 러너 menu know them from the first window on.
    @Published var customStemRunners: [CustomStemRunner] = []
    @Published var customStemRunnersError: String? = nil
    @Published var managedStemRunners: [ManagedStemRunnerStatus] = []
    @Published var loadingManagedRunners = false
    /// Bumped by every `stems-runner-list` started: an older answer that comes back late is dropped.
    var managedRunnerListGeneration = 0
    @Published var installingRunnerID: String? = nil
    @Published var runnerInstallDetail = ""
    @Published var runnerInstallError: String? = nil
    var runnerInstallProcess: Process? = nil
    var runnerInstallCancelled = false
    /// The cancel of the install in flight, readable off the main thread: a 취소 (or quitting) that comes before the
    /// engine process has started keeps it from starting at all.
    var runnerInstallCancelFlag = CancelFlag()
    /// A spotlight tour, the library tour or a contextual guide is up over the song window: it takes the keys
    /// (←/→, Esc), so the timeline does not (ContentView keeps this in step).
    @Published var keyCapturingOverlayOpen = false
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
    let linkSummaryCache = LinkSummaryCache()
    @Published var recentSummaries: [URL: ProjectListSummary] = [:]
    let projectSummaryCache = ProjectListSummaryCache()
    var recentSummaryTask: Task<Void, Never>?
    var linkServerID: String {
        if let existing = UserDefaults.standard.string(forKey: "afterTakeLink.serverID"), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        UserDefaults.standard.set(created, forKey: "afterTakeLink.serverID")
        return created
    }
    @Published private(set) var canUndo = false
    @Published var staleChosenMarks: Set<String> = []
    struct StrengthBaseline: Equatable {
        let baseAmount: MarkAmount
        let chain: [ChainCard]
        let harmonics: String?
        let stem: String?
    }
    var strengthBaselines: [String: StrengthBaseline] = [:]
    var renderGeneration: [String: UInt64] = [:]
    var autoCheckupTriedRoot: URL?
    @Published var engineUVPath: String?
    @Published var engineDirPresent = false
    /// The app carries its own engine (AfterTake.app/Contents/Resources/engine, a DMG install): no uv, no repo needed.
    @Published var engineBundled = false
    @Published var mcpStatus: MCPConnectionStatus = .notConnected
    @Published var mcpRequestsSeen: [String: Date] = [:]
    var requestPasteboard: NSPasteboard = .general

    var engineReady: Bool { engineBundled || (engineUVPath != nil && engineDirPresent) }

    /// The command that runs the engine for this model (bundled Python, else `uv run` in `engineDirectory`).
    var engineCommand: EngineCommand? { Paths.engineCommand(engineDirectory: engineDirectory) }
    var hasSeenMCP: Bool { mcpStatus.hasBeenSeen }
    var isImportingOrCreating: Bool { creatingBeatInApp || activeJobs.contains { $0.kind == .importing || $0.kind == .creatingBeat } }
    var toastText: String {
        if activeError != nil, status == suppressToastForStatus { return "" }
        return status
    }

    var suppressToastForStatus: String?
    var runningProcesses: [UUID: Process] = [:]
    var cancelledJobIDs: Set<UUID> = []
    var projectJobIDs: Set<UUID> = []
    var navigationGeneration = 0
    var lastMCPStamp: ProjectFiles.FileStamp?
    private var undoObservers: [NSObjectProtocol] = []
    var markDragStart: [String: (start: Double, end: Double)] = [:]

    /// Marks whose chosen fix is their own card fix made at another place or with other settings than the mark
    /// has now: the changes seen this session (`staleChosenMarks`) and what the files say (`persistentStaleMarkIDs`),
    /// so neither reopening the project nor choosing the same fix again hides it. The 완성본 and the export are
    /// refused for these unless the user keeps the old fix on purpose (SaveSongSheet, engine `--allow-stale`).
    var staleChosenMarkIDs: Set<String> { staleChosenMarks.union(persistentStaleMarkIDs) }

    /// Marks whose chosen `cards-<mark>` fix does not match the mark by the candidate's `rendered_mark` (or, for
    /// an older fix without one, the mark reaching outside the stretch that was rendered). Engine
    /// `master.stale_chosen_marks` decides the same way.
    var persistentStaleMarkIDs: Set<String> {
        var out: Set<String> = []
        for m in marks {
            guard m.chosen_candidate_id == "cards-\(m.id)",
                  let c = candidates.first(where: { $0.id == "cards-\(m.id)" }) else { continue }
            if !Self.staleReasons(m, c).isEmpty { out.insert(m.id) }
        }
        return out
    }

    /// Why the card fix `c` no longer matches the mark `m` (empty when it does).
    static func staleReasons(_ m: Mark, _ c: Candidate) -> [String] {
        let current = (m.chain?.isEmpty == false) ? m.chain! : defaultChain(for: m)
        return RenderedMark.staleReasons(record: c.rendered_mark, region: c.region, start: m.start, end: m.end,
                                         fmin: m.fmin, fmax: m.fmax, stem: m.stem, harmonics: m.harmonics,
                                         currentChain: current)
    }

    var staleChosenMarkNumbers: [Int] {
        let ids = staleChosenMarkIDs
        return marks.enumerated().compactMap { i, m in ids.contains(m.id) ? i + 1 : nil }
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
            case retryNewBeat(title: String, template: BeatDocument.Template, showVibePicker: Bool, betaAcknowledged: Bool)
            case retryLocalStems(mode: String, quality: String, model: String? = nil, acceptResearch: Bool)
            case retryMIDI([URL])
            case retryBeats(force: Bool)
            case retryCheckup
            case retryBuildMaster
            case retryExport(dir: URL, exportDAW: String?, exportFormat: String?, allowStale: Bool = false)
            case remakeStaleFixes
            case retryCodec
            case openSetupGuide
            case discardAudioRecordingFailure
            case rebindMissingPendingMIDIToKeys([String])
            case discardPendingMIDIRecordings([String], missingTrackOnly: Bool)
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

    @Published var projectList: [URL] = []
    /// A project created/imported in the background or outside the app (e.g. via AI `create_beat`) ready for a 1-click switch.
    struct IncomingProject: Equatable {
        let url: URL
        let title: String
        let isBeat: Bool
    }
    @Published var incomingProject: IncomingProject?
    var incomingQueue: [IncomingProject] = []
    var knownProjects: Set<String> = []
    var seededKnownProjects = false
    @Published var creatingBeatInApp = false
    var sentBeat: String?
    var projectListTimer: Timer?
    var activeObserver: NSObjectProtocol?

    // audio + analysis
    var player: Player?
    @Published var loadedSlots: Set<Int> = []
    var peaks: [Int: Peaks] = [:]
    var spectrograms: [Int: Spectrogram] = [:]
    @Published var analysisVersion = 0

    // interaction
    var cursor: Double {
        get { clock.time }
        set { clock.time = newValue }
    }
    @Published var selection: ClosedRange<Double>? {
        didSet {
            if selection == nil, selectionBand != nil { selectionBand = nil }
            if let s = selection, s.upperBound - s.lowerBound > 0.02, adHocLoopRange != nil {
                adHocLoopRange = nil
            }
        }
    }
    /// A box dragged on the frequency view: the selection's frequency band (Hz). M makes a mark with it.
    @Published var selectionBand: ClosedRange<Double>? { didSet { applyBand() } }
    @Published var selectedMarkID: String? {
        didSet {
            if markDirectSubpageID != nil, markDirectSubpageID != selectedMarkID {
                markDirectSubpageID = nil
            }
            if selectedMarkID != nil, isSelectingMarks || !selectedMarkIDsForDeletion.isEmpty {
                exitMarkSelectionMode()
            }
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

    func syncCanUndo() {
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

    func registerFieldUndo(named name: String, _ block: @escaping (AppModel) -> Void) {
        undoManager?.registerUndo(withTarget: self, handler: block)
        undoManager?.setActionName(name)
        deletedMark?.commandZ = false
        syncCanUndo()
    }
    /// The marker(s) just deleted, for the panel's 되돌리기 (the same as ⌘Z) while it shows.
    struct DeletedMark: Equatable {
        struct Entry: Equatable {
            let mark: Mark
            let number: Int
            let title: String
            let wasOpen: Bool
            var hadPendingRender: Bool = false
        }
        let entries: [Entry]
        var mark: Mark { entries[0].mark }
        var number: Int { entries[0].number }
        var title: String { entries[0].title }
        var wasOpen: Bool { entries[0].wasOpen }
        var count: Int { entries.count }
        var isBatch: Bool { entries.count > 1 }
        let token = UUID()
        /// ⌘Z still brings it back first. False once AI marks or field edits came in after it: ⌘Z takes those back first.
        var commandZ = true

        init(entries: [Entry]) {
            precondition(!entries.isEmpty)
            self.entries = entries
        }

        init(mark: Mark, number: Int, title: String, wasOpen: Bool) {
            self.entries = [Entry(mark: mark, number: number, title: title, wasOpen: wasOpen)]
        }
    }
    @Published var deletedMark: DeletedMark?
    /// The project the marker steps in ⌘Z belong to (reopening the same one keeps them).
    var shownRoot: URL?
    /// 이 대역만 듣기 (B): play only the band of the selection or the open mark.
    @Published var bandSolo = false
    /// True right after the user picked a mark (pin, row, drag); a plain timeline click clears it, so the
    /// arrow keys and Delete act on a mark only when the user is working on that mark, not after moving away.
    var markFocused = false
    @Published var activeSlot = 0
    /// Hearing what the active fixed version took out (original minus it) instead of the fixed version.
    @Published var hearingRemoved = false
    /// What ` and the top switch go back to from the original: the 완성본, or a fix by its id (the number keys'
    /// slots are refilled per marker, so a slot number would soon point at another fix).
    enum Heard: Equatable { case fix(String), master }
    @Published var lastHeard: Heard?
    var lastCandidateID: String? { if case .fix(let id)? = lastHeard { return id }; return nil }
    /// Fixed versions the user put away (보관, app.json): folded under the list, still playable from their rows.
    @Published var archived: Set<String> = [] { didSet { syncSpectrumPreference(); syncTakeFold() } }
    /// The fixed version in the spare slot (one without a number key, played from its row), and the one being
    /// loaded there to play as soon as it is in.
    @Published var spareLoadingID: String?
    var spareCandidateID: String? { slotCandidate[Player.spareSlot] }
    var spareListen: (markID: String?, removed: Bool?, focus: Bool)?
    /// The marker whose fixes 1-9 are in player slots 1-9 (the number keys play them while it is open). It stays
    /// the owner while no marker is open, so a fix being heard keeps playing; opening another refills the slots.
    var slotOwner: String?
    /// Every candidate's fix number by id, worked out once per read of candidates.json (CandidatesFile.numbers).
    var numbers: [String: Int] = [:]
    /// marks.json `taken_ai_marks`: the receipts for the AI marks handled, written with every save of the marks.
    var takenAIMarks: [String: String] = [:]
    /// marks.json is there but did not decode: the marks in memory stay and nothing writes the file until a read
    /// succeeds (a failed read used to become an empty list that the next save wrote over every mark). Shown for as
    /// long as it lasts (a toast said it once, then success messages for changes that were not kept).
    @Published var marksUnreadable = false
    /// The marks as marks.json held them when this app last read or wrote it. When the file reads again after saving
    /// stopped, each side's changes are told apart from these (mergeAfterStop); nothing changes them while stopped.
    var marksOnDisk: [Mark] = []
    /// A change to the marks made here is not in marks.json yet. Leaving the project writes the file only then: a
    /// song that was only looked at leaves marks.json byte for byte as it is.
    var marksDirty = false
    /// Waveform peaks and spectrograms by file (path, with its modification date and size), so opening a marker
    /// visited before refills the number keys without working them out again. The least recently used go first.
    var analysed: [String: (stamp: ProjectFiles.FileStamp, peaks: Peaks, spectrogram: Spectrogram?, used: Int)] = [:]
    var analysedClock = 0
    static let analysedLimit = 12
    @Published var looping = false { didSet { applyLoop(); scheduleSession() } }
    /// Phase 1 (2026-12-18): short range markers pad out to 3 s for context by default in all views;
    /// toggled live via "구간만 듣기" / "앞뒤 3초 포함" without saving to disk.
    @Published var padShortLoop = true {
        didSet {
            guard padShortLoop != oldValue else { return }
            selectionChanged()
        }
    }
    /// Session-scoped intent: user explicitly turned loop off via L / button, so listening/switching marks
    /// won't auto-re-enable loop until the user turns loop back on or changes song.
    @Published var userDisabledLoop = false
    /// 재생 속도 (0.5, 0.75, 1): slower with the pitch kept, for hearing a fast spot.
    @Published var speed: Float = 1 { didSet { player?.rate = speed } }
    static let speeds: [Float] = [0.25, 0.5, 0.75, 1]

    /// Whether the bottom detail stage (zoomed waveform, take comparison lanes, spectrogram, notes, stems) is open.
    /// Closed by default for new installs so the whole-song waveform fills the stage; toggled via 정밀 보기, ⌘0, or ⌘2.
    @Published var showDetailStage: Bool = AppModel.detailStageAtStart {
        didSet {
            guard showDetailStage != oldValue else { return }
            if !Self.debugRun, !Self.underTest {
                UserDefaults.standard.set(showDetailStage, forKey: "showDetailStage")
            }
            if !showDetailStage, pickedNote != nil { pickedNote = nil }
        }
    }
    /// Bumped when ⌘2 asks to reveal the spectrogram even though `showSpectrum` was already true in preferences.
    @Published var spectrumRevealSerial = 0
    /// The spectrogram as the timeline draws it: shown only while the detail stage is open.
    var spectrumShown: Bool { showDetailStage && showSpectrum }

    func setDetailStage(_ open: Bool) {
        if showDetailStage != open { showDetailStage = open }
        if open, showSpectrum { ensureLoadedSpectrograms() }
    }

    func openTool(_ page: PanePage) {
        exitMarkSelectionMode()
        activePanePage = page
    }

    func showTool(_ page: PanePage) {
        exitMarkSelectionMode()
        activePanePage = page
    }

    func closeTool() {
        activePanePage = nil
    }

    func jumpToStems() {
        setDetailStage(true)
        showStems = true
        revealStemsToken &+= 1
    }

    /// A stem chip ([보컬], [반주] …) in the stem pane: solo that part (pressed again: solo off), open the detail
    /// stage with the stem rows, and have the timeline bring the part's row into view and light it for a moment,
    /// also when it is already in view.
    func toggleSoloAndFocusStem(_ part: String) {
        guard stems?.present.contains(where: { $0.part == part }) ?? false else { return }
        toggleSolo(part)
        setDetailStage(true)
        showStems = true
        focusStemPart = part
        focusStemToken &+= 1
    }

    func revealStemsAfterSplit() {
        if !showDetailStage { showDetailStage = true }
        showStems = true
        let count = stems?.present.count ?? 0
        if selectedMarkID == nil && vocalRetakeMark == nil {
            revealStemsToken &+= 1
            if count > 0 {
                status = String(localized: "스템 \(count)개가 왼쪽 줄에 생겼어요")
            }
        } else if count > 0 {
            status = String(localized: "스템 \(count)개가 왼쪽 줄에 생겼어요")
        }
    }

    func replayOnboarding() {
        onboardingReplayToken &+= 1
    }

    func setSpectrumVisible(_ on: Bool) {
        if on {
            if !showDetailStage { showDetailStage = true }
            if !showSpectrum {
                showSpectrum = true
            } else {
                ensureLoadedSpectrograms()
                spectrumRevealSerial &+= 1
            }
        } else {
            showSpectrum = false
        }
    }

    func setTakesExpandedFromMenu(_ expanded: Bool) {
        if expanded && !showDetailStage { showDetailStage = true }
        setTakesFolded(!expanded)
    }

    func setNotesVisibleFromMenu(_ on: Bool) {
        if on && !showDetailStage { showDetailStage = true }
        setNotesShown(on)
    }

    func setStemsVisibleFromMenu(_ on: Bool) {
        if on && !showDetailStage { showDetailStage = true }
        showStems = on
    }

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
    /// User-selectable app appearance (`system`, `light`, `dark`).
    enum AppAppearance: String, CaseIterable, Sendable {
        case system
        case light
        case dark

        var nsAppearance: NSAppearance? {
            switch self {
            case .system: return nil
            case .light: return NSAppearance(named: .aqua)
            case .dark: return NSAppearance(named: .darkAqua)
            }
        }

        var symbol: String {
            switch self {
            case .system: return "circle.lefthalf.filled"
            case .light: return "sun.max"
            case .dark: return "moon"
            }
        }

        var label: String {
            switch self {
            case .system: return String(localized: "시스템")
            case .light: return String(localized: "라이트")
            case .dark: return String(localized: "다크")
            }
        }

        var menuLabel: String {
            switch self {
            case .system: return String(localized: "시스템 설정 따르기")
            case .light: return String(localized: "라이트 모드")
            case .dark: return String(localized: "다크 모드")
            }
        }
    }

    @Published var appearance: AppAppearance = AppModel.savedAppearance {
        didSet {
            guard appearance != oldValue else { return }
            if !Self.debugRun, !Self.underTest {
                UserDefaults.standard.set(appearance.rawValue, forKey: "appAppearance")
            }
            applyAppearance()
        }
    }

    /// 언어 (설정, 시작 화면, 보기 메뉴, first launch): saved at once, shown once the app is opened again (`AppLanguage`).
    @Published var appLanguage: AppLanguage = AppModel.savedLanguage {
        didSet {
            guard appLanguage != oldValue else { return }
            if !Self.debugRun, !Self.underTest { AppLanguage.save(appLanguage, to: .standard) }
        }
    }
    /// The first-launch language sheet is up: the tours and the timeline's keys wait for it.
    @Published var showFirstLaunchLanguageSheet = false
    /// 언어를 변경할까요? after a language that needs the app opened again was picked from the start screen or a menu.
    @Published var showLanguageRelaunchAlert = false
    /// Prevents starting a second copy while a language-change relaunch is already underway.
    @Published var languageRelaunchInProgress = false

    static var savedLanguage: AppLanguage {
        guard !underTest else { return .system }
        return AppLanguage.load(from: .standard, perAppLanguages: AppLanguage.perAppLanguages())
    }

    static var savedAppearance: AppAppearance {
        guard !underTest, let raw = UserDefaults.standard.string(forKey: "appAppearance"),
              let parsed = AppAppearance(rawValue: raw) else { return .system }
        return parsed
    }

    static func resolveNSAppearance(
        for appearance: AppAppearance,
        envOverride: String? = ProcessInfo.processInfo.environment["AFTERTAKE_APPEARANCE"]
    ) -> NSAppearance? {
        if let envOverride, !envOverride.isEmpty {
            return NSAppearance(named: envOverride == "dark" ? .darkAqua : .aqua)
        }
        return appearance.nsAppearance
    }

    func applyAppearance() {
        guard !Self.underTest, let app = NSApp else { return }
        app.appearance = Self.resolveNSAppearance(for: appearance)
        for window in app.windows {
            window.viewsNeedDisplay = true
        }
    }

    /// On by default: a quieter fixed version should not lose the comparison for being quieter.
    @Published var loudnessMatch = true { didSet { applyGains() } }
    /// The frequency picture is for hunting clicks; off unless asked for.
    /// A screenshot run (AFTERTAKE_SNAPSHOT) leaves the user's saved view settings alone. Debug and test-hook builds only:
    /// in the signed release the variable means nothing.
    #if DEBUG || AFTERTAKE_TESTHOOKS
    static let debugRun = ProcessInfo.processInfo.environment["AFTERTAKE_SNAPSHOT"] != nil
    #else
    static let debugRun = false
    #endif
    static let underTest = NSClassFromString("XCTestCase") != nil
    /// Resolves whether the bottom detail stage opens at startup, migrating legacy `"songEasy"` preferences once.
    static func resolveInitialDetailStage(
        envDetail: String?,
        envEasy: String?,
        savedDetail: Bool?,
        legacyEasy: Bool?,
        underTestOrDebug: Bool
    ) -> Bool {
        if let v = envDetail { return v == "1" }
        if let v = envEasy { return v != "1" }
        if underTestOrDebug { return true }
        if let savedDetail { return savedDetail }
        if let legacyEasy { return !legacyEasy }
        return false
    }

    static let detailStageAtStart: Bool = resolveInitialDetailStage(
        envDetail: ProcessInfo.processInfo.environment["AFTERTAKE_DETAIL"],
        envEasy: ProcessInfo.processInfo.environment["AFTERTAKE_EASY"],
        savedDetail: UserDefaults.standard.object(forKey: "showDetailStage") as? Bool,
        legacyEasy: UserDefaults.standard.object(forKey: "songEasy") as? Bool,
        underTestOrDebug: debugRun || underTest
    )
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

    /// A marker with one fixed version has nothing to fold.
    var canFoldTakes: Bool {
        guard let id = selectedMark?.id else { return false }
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
    /// 가사 줄: toggleable from the left workbench rail.
    @Published var showLyrics = AppModel.viewPref("showLyrics", true) {
        didSet {
            guard showLyrics != oldValue, !Self.debugRun, !Self.underTest else { return }
            UserDefaults.standard.set(showLyrics, forKey: "showLyrics")
        }
    }

    // MARK: resizable workbench layout axes (Hybrid v3, 2027-01-01)

    /// `store` is for tests: without it a test or debug run reads nothing the user saved.
    static func savedAxisValue(_ key: String, min lo: CGFloat, max hi: CGFloat, in store: UserDefaults? = nil) -> CGFloat? {
        guard store != nil || (!debugRun && !underTest) else { return nil }
        let defaults = store ?? .standard
        guard defaults.object(forKey: key) != nil else { return nil }
        let v = CGFloat(defaults.double(forKey: key))
        guard v.isFinite, v >= 0 else { return nil }
        return min(hi, max(lo, v))
    }

    /// A tall window lets the spectrogram be dragged past `spectroDragMax`, so what was saved is only held to a sane
    /// ceiling here (the same as the Windows app's); `TimelineLayout` fits it to the window.
    static func savedSpectroHeight(in store: UserDefaults? = nil) -> CGFloat? {
        savedAxisValue("workbench.spectroHeight", min: TimelineLayout.spectroDragMin, max: 4096, in: store)
    }

    private static func storeAxisValue(_ value: CGFloat?, key: String) {
        guard !debugRun, !underTest else { return }
        if let value, value.isFinite {
            UserDefaults.standard.set(Double(value), forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    @Published var timelineGutterWidth: CGFloat = AppModel.savedAxisValue(
        "workbench.gutterWidth", min: TimelineLayout.gutterMin, max: TimelineLayout.gutterMax
    ) ?? TimelineLayout.gutterPlain {
        didSet {
            let clamped = min(TimelineLayout.gutterMax, max(TimelineLayout.gutterMin, timelineGutterWidth))
            if clamped != timelineGutterWidth { timelineGutterWidth = clamped; return }
            guard timelineGutterWidth != oldValue else { return }
            Self.storeAxisValue(timelineGutterWidth == TimelineLayout.gutterPlain ? nil : timelineGutterWidth,
                                key: "workbench.gutterWidth")
        }
    }

    @Published var rightPanelWidth: CGFloat = AppModel.savedAxisValue(
        "workbench.inspectorWidth", min: TimelineLayout.inspectorMin, max: TimelineLayout.inspectorMax
    ) ?? TimelineLayout.inspectorDefault {
        didSet {
            let clamped = min(TimelineLayout.inspectorMax, max(TimelineLayout.inspectorMin, rightPanelWidth))
            if clamped != rightPanelWidth { rightPanelWidth = clamped; return }
            guard rightPanelWidth != oldValue else { return }
            Self.storeAxisValue(rightPanelWidth == TimelineLayout.inspectorDefault ? nil : rightPanelWidth,
                                key: "workbench.inspectorWidth")
        }
    }

    @Published var overviewHeightOverride: CGFloat? = AppModel.savedAxisValue(
        "workbench.overviewHeight", min: TimelineLayout.overviewDragMin, max: TimelineLayout.overviewDragMax
    ) {
        didSet {
            guard overviewHeightOverride != oldValue else { return }
            Self.storeAxisValue(overviewHeightOverride, key: "workbench.overviewHeight")
        }
    }

    @Published var waveHeightOverride: CGFloat? = AppModel.savedAxisValue(
        "workbench.waveHeight", min: TimelineLayout.waveDragMin, max: TimelineLayout.waveDragMax
    ) {
        didSet {
            guard waveHeightOverride != oldValue else { return }
            Self.storeAxisValue(waveHeightOverride, key: "workbench.waveHeight")
        }
    }

    @Published var spectroHeightOverride: CGFloat? = AppModel.savedSpectroHeight() {
        didSet {
            guard spectroHeightOverride != oldValue else { return }
            Self.storeAxisValue(spectroHeightOverride, key: "workbench.spectroHeight")
        }
    }

    @Published var stemRowHeightOverride: CGFloat? = AppModel.savedAxisValue(
        "workbench.stemRowHeight", min: TimelineLayout.stemRowDragMin, max: TimelineLayout.stemRowDragMax
    ) {
        didSet {
            guard stemRowHeightOverride != oldValue else { return }
            Self.storeAxisValue(stemRowHeightOverride, key: "workbench.stemRowHeight")
        }
    }

    var hasCustomWorkbenchLayout: Bool {
        timelineGutterWidth != TimelineLayout.gutterPlain
            || rightPanelWidth != TimelineLayout.inspectorDefault
            || overviewHeightOverride != nil
            || waveHeightOverride != nil
            || spectroHeightOverride != nil
            || stemRowHeightOverride != nil
    }

    func resetWorkbenchLayoutSizes() {
        timelineGutterWidth = TimelineLayout.gutterPlain
        rightPanelWidth = TimelineLayout.inspectorDefault
        overviewHeightOverride = nil
        waveHeightOverride = nil
        spectroHeightOverride = nil
        stemRowHeightOverride = nil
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
    func resetFolds() {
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
    var pendingSpectrogramPaths: Set<String> = []
    @Published var appliedGains = [Float](repeating: 1, count: Player.slotCount)
    @Published var isPlaying = false
    @Published var lastKind: MarkKind = .noise
    /// Bumped to ask the timeline to scroll a time into view.
    @Published var revealRequest: (time: Double, serial: Int) = (0, 0)
    /// Bumped to ask the timeline to zoom (top bar buttons).
    @Published var zoomRequest: (command: ZoomCommand, serial: Int) = (.fit, 0)
    /// Debug (AFTERTAKE_VIEW=a,b): viewport to show.
    @Published var debugView: (Double, Double)?

    var files: ProjectFiles?
    var pollTimer: Timer?
    var tickTimer: Timer?
    var sessionWork: DispatchWorkItem?
    var marksWork: DispatchWorkItem?
    var loadingSlots: [Int: String] = [:]   // slot -> file path being decoded or loaded
    var loadedFiles: [Int: String] = [:]    // slot -> file path of the audio it plays now
    var slotCandidate: [Int: String] = [:]  // slot -> candidate id whose audio the slot holds
    /// A file being read for player slots (its audio, then its spectrogram): read once however many slots ask for
    /// it meanwhile, each slot taking the same audio. Two reads of one file at once raced on its cache, and a
    /// marker opened again before its fixes were read could keep their number keys loading for good.
    final class Read {
        var slots: Set<Int>
        var audio: (pcm: PCM, peaks: Peaks)?
        init(_ slot: Int) { slots = [slot] }
    }
    var reads: [String: Read] = [:]          // file path -> its read in progress
    let work = DispatchQueue(label: "aftertake.decode", qos: .userInitiated, attributes: .concurrent)

    var duration: Double { meta?.duration ?? 0 }
    var title: String { meta?.title ?? beat?.title ?? "AfterTake" }

    let engineDirectory: URL

    /// The note picked in the 음표 lane. It counts only while the selection is still its span.
    @Published var pickedNote: PickedNote?

    /// Bumped whenever a slot gets audio or is emptied, so an emptying put off for a crossfade knows if it still holds.
    var slotChanges: [Int: Int] = [:]

    /// Set while seek() hands the player its place and loop together.
    var seekingWithLoop = false

    /// A move (and its loop) the player makes in the same step as the next switch, when one action does both: opening
    /// a marker, listening at a place or a codec spot, going back to an open marker from elsewhere. What was heard then
    /// fades out at the old place only. Made apart, a render between them played the tap switched to at the old place
    /// (R left for the original) or the tap left at the new place with its old level (Codex 10차, 11차). Made on its
    /// own when the action switches nothing; meanwhile applyLoop leaves the player alone, as the loop goes with it.
    /// `.back`: no move asked for, only the range's loop (the player moves to its start if it renders outside it). The
    /// loudness-match levels for there go along, also when no switch comes (Codex 12차, 13차), worked out as the move
    /// goes, from the slots as they are then (worked out before, a fix that moved to its key meanwhile lost its level,
    /// 14차).
    enum PendingMove {
        case to(Double, loop: ClosedRange<Double>?)
        case back(ClosedRange<Double>)
    }
    var moveWithSwitch: PendingMove?

    /// Marks made by the last 모두 짚기, so it can be undone in one step.
    @Published var lastAcceptedAll: [String] = []

    init(engineDirectory: URL = Paths.engineDir) {
        self.engineDirectory = engineDirectory
        refreshEnvironmentStatus(force: true)
        reloadCustomStemRunners()
    }
}

/// A yes/no flag set on the main thread and read on a work queue (the runner install's cancel), and the one SIGTERM
/// its engine gets: the engine stops on the first and cleans up (uv's process tree, `.tmp` files), and a second one
/// would cut that clean-up short.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var signalled = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
    /// SIGTERM `p` if it is running and has not had one from here yet. Whether it was ever sent.
    @discardableResult
    func terminateOnce(_ p: Process) -> Bool {
        let send: Bool = lock.withLock {
            guard !signalled, p.isRunning else { return false }
            signalled = true
            return true
        }
        if send { p.terminate() }
        return lock.withLock { signalled }
    }
}

enum ZoomCommand { case fit, zoomIn, zoomOut, start }
