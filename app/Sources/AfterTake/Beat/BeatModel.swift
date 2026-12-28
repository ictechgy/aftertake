import AppKit
import CryptoKit
import Foundation

/// Where the play head is in a beat, kept apart so only what shows it redraws at 60 Hz.
@MainActor
final class BeatClock: ObservableObject {
    /// Bar of the whole beat (0-based) and 16th step in it; nil when stopped at the start of nothing.
    @Published var bar = 0
    @Published var step = 0
    @Published var seconds = 0.0
}

/// An open beat (project.json `kind: "beat"`): the document, its edits and undo, playback and the export.
/// Writes beat.json (debounced, temp file + rename) and exports the beat as WAV or MIDI.
@MainActor
final class BeatModel: ObservableObject {
    let root: URL
    let files: ProjectFiles
    let title: String
    let clock = BeatClock()
    let meters = BeatMeters()
    @Published private(set) var doc: BeatDocument {
        didSet { if oldValue.linked_song != doc.linked_song { refreshLinkedSong() } }
    }
    @Published var selectedSectionID: String
    @Published private(set) var playing = false
    @Published private(set) var looping = false
    /// 솔로 while listening (not saved, not exported): rows heard; empty = all.
    @Published private(set) var solo: Set<String> = []
    func removeFromSolo(_ id: String) {
        guard solo.remove(id) != nil else { return }
        applySolo()
    }
    @Published var status = ""
    private var errorStatus: String?
    private var soundWarning: String?
    /// The folded parts of the section panel: the step grid (드럼 직접 고치기) and 곡 전체 설정. Closed on opening a
    /// beat, so the first look is the cards (2026-11-26 review).
    @Published var showGrid = false
    @Published var showMore = false
    /// Easy Mode (쉽게 만들기) vs Detailed Mode (자세히 고치기).
    @Published var detailedMode = false
    enum EditorTab: String, CaseIterable { case section, pianoRoll, tracks, mixer }
    @Published var editorTab: EditorTab = .section
    /// The mixer's selected strip (the panel beside the strips shows this one); nil = the first sensible row.
    @Published var mixerRow: String?
    /// The mixer's automation lanes, under the strips.
    @Published var showAutomation = false
    @Published var selectedClipID: String? = nil
    @Published var selectedInstrumentID: String? = nil
    @Published var exportingStems = false
    @Published var armedAudioTracks: Set<String> = []
    @Published var midiArmedTrackID: String?
    @Published var midiRecordingTrackID: String?
    @Published var midiRecordWhenReady = false
    @Published var midiQuantize: BeatMIDIQuantize = .sixteenth
    @Published var midiRecordMode: BeatMIDIRecordMode = .overdub
    @Published var midiTyping = false
    var midiConfigurationOpen = false
    @Published var midiLearn: BeatMIDIRoute?
    let midiController = BeatMIDIController()
    let midiLive = BeatMIDILive()
    let auWindow = BeatAUWindow()
    var midiTake: BeatMIDITake?
    @Published var countInBars = 1
    @Published var metronome = false { didSet { player.mixer.setMetronome(metronome) } }
    @Published var inputMonitor = false { didSet { player.mixer.setInputMonitor(inputMonitor); refreshInput() } }
    @Published var recordingState: BeatRecordingState = .idle
    @Published var inputChannelCount = 0
    @Published var selectedAudioClipID: String?
    @Published var compClipID: String?
    @Published var audioClipPeaks: [String: Peaks] = [:]
    @Published var importingAudio = false
    @Published var bridgingSong = false
    @Published private(set) var linkedSongURL: URL?
    var recordingLatencyAdjustmentMS = 0.0
    var recorder: BeatRecorder?
    var recordAnchor: (startBar: Double, loopBars: Double?, barFrames: Double)?
    var recordWhenReady = false
    @Published var pendingMIDIRecordings: [PendingMIDIRecording] = []
    @Published var audioRecordingCommitFailed = false
    private var pendingMIDIRecordingsOnDisk = false
    var hasPendingRecordingFailure: Bool { !pendingMIDIRecordings.isEmpty || audioRecordingCommitFailed }
    var missingTrackPendingMIDIIDs: [String] {
        pendingMIDIRecordings.filter { !isMIDIRow($0.clip.track_id) }.map(\.clip.id)
    }
    var inputGeneration = 0
    var recordingBusy: Bool { recordingState != .idle || midiRecordingTrackID != nil || midiRecordWhenReady }
    /// First-time 6-card vibe picker shown when creating a brand-new beat or previewing styles on an existing beat.
    @Published var showVibePicker = false
    @Published private(set) var vibePickerIsInitial = false
    @Published private(set) var previewingVibeID: String?
    private var previewingVibeDoc: BeatDocument?
    private var savedLoopBeforeVibePicker: Bool?
    private var savedSectionBeforeVibePicker: String?
    private var savedPlayingBeforeVibePicker: Bool?
    @Published private(set) var canUndo = false
    @Published private(set) var hasPlayed = false
    @Published private(set) var hasEdited = false
    @Published private(set) var lastActionNote: String?
    /// Pending AI beat proposals (`beat_proposals.json`, newest first) and A/B preview state.
    @Published private(set) var proposals: [BeatProposal] = []
    @Published private(set) var previewingProposalID: String?
    @Published private(set) var focusedProposalID: String?
    private var handledProposals: [String: String] = [:]
    private var savedSectionIDBeforePreview: String?
    private var preferredVibeID: String?
    private var tapTimes: [Date] = []
    /// Picking a card while stopped plays it (off in tests, which would otherwise play through the speakers).
    var previewOnPick = true
    /// beat.json could not be read: nothing is saved, so the file stays as it was.
    @Published private(set) var unreadable = false
    /// An edit made here is not in beat.json yet. Leaving the beat writes the file only then: a beat that was only
    /// looked at is never written back, so what something else put in the file meanwhile stays.
    private(set) var isDirty = false
    /// The beat on screen is the file's with repairs (`sanitized`), and the file was not rewritten with them: an
    /// engine run that reads beat.json gets them written first (`flush(forEngine:)`), leaving the beat does not.
    private var repairedAtLoad = false
    /// SHA-256 of beat.json as this app last read or wrote it (nil: it was not there). A file that differs when the
    /// next save comes was changed by something else, and is kept as a copy before it is written over.
    private var diskSignature: Data?
    /// The copy made of a beat.json something else had changed, at the last save that found one.
    @Published private(set) var lastConflictBackup: URL?
    @Published private(set) var exporting = false
    @Published private(set) var exportingMIDI = false
    /// Bumped when the keys should go back to the beat screen (after typing a tempo, after a click in the grid),
    /// so Space plays instead of typing into the field that had them.
    @Published private(set) var keysBack = 0

    func giveKeysBack() { keysBack &+= 1 }
    @Published private(set) var tempoCancel = 0
    func cancelTempoEdit() { tempoCancel &+= 1; giveKeysBack() }
    @Published private(set) var scrollToStart = 0
    @Published private(set) var exportedHashes: Set<String> = []
    @Published private(set) var lastExport: URL?
    @Published private(set) var currentExportURL: URL?
    @Published private(set) var playingSectionID: String?
    private var docHash = ""
    var pendingCrossfade = false

    weak var undoManager: UndoManager?
    let player = BeatPlayer()
    let soundBank: BeatSoundBank
    let sampleLoader: BeatSampleLoader
    private let scheduler: BeatScheduler
    let buildQueue = DispatchQueue(label: "aftertake.beat.build", qos: .userInitiated)
    /// The newest beat waiting to be built; one build at a time, so quick edits (tempo clicks) don't queue up.
    private var pendingBuild: BeatDocument?
    private var building = false
    /// The snapshot playing and the document it was made from (a move maps the play head between them).
    private var installed: (snap: BeatSnapshot, doc: BeatDocument)?
    private var saveWork: DispatchWorkItem?
    private var timer: Timer?
    private var reclaimCount = 0
    private var meterTick = false
    /// The gesture whose first change registered the undo step (a drag is one step).
    private var gesture: Int?
    private var gestureCounter = 0
    private var closed = false
    private let closeFlag = CancelFlag()
    private var playWhenReady = false
    private var playSectionWhenReady: String?
    private var hashGeneration = 0

    deinit {
        closeFlag.set()
    }

    init(root: URL, title: String, showVibePicker: Bool = false, soundBank: BeatSoundBank = .shared,
         sampleLoader: BeatSampleLoader = .shared) {
        self.root = root
        self.title = title
        self.soundBank = soundBank
        self.sampleLoader = sampleLoader
        scheduler = BeatScheduler(soundBank: soundBank, projectRoot: root, sampleLoader: sampleLoader)
        let f = ProjectFiles(root: root)
        files = f
        var d = BeatDocument.template(.boomBap)
        var bad = false
        var fresh = false
        var signature: Data?
        var repaired = false
        var loadedPending: [PendingMIDIRecording] = []
        if let data = f.data("beat.json") {
            signature = Self.signature(data)
            do {
                let read = try JSONDecoder().decode(BeatDocument.self, from: data)
                d = read.sanitized(soundBank: soundBank)
                repaired = d != read
                let env = try JSONDecoder().decode(BeatRecoveryEnvelope.self, from: data)
                if let rawPending = env.pending_midi_recordings, !rawPending.isEmpty {
                    loadedPending = try Self.sanitizePendingMIDIRecordings(rawPending)
                }
            } catch {
                NSLog("AfterTake: cannot decode beat.json: \(error)")
                bad = true
            }
        } else if f.exists("beat.json") {
            bad = true   // there, and cannot even be read
        } else {
            fresh = true
        }
        doc = d
        unreadable = bad
        diskSignature = signature
        repairedAtLoad = repaired
        self.showVibePicker = showVibePicker
        self.vibePickerIsInitial = showVibePicker
        self.preferredVibeID = BeatVibe.matching(d)?.id
        if showVibePicker { self.previewingVibeID = self.preferredVibeID }
        // the verse when there is one: the intro is often hats only, a poor first look at the cards (Grok)
        selectedSectionID = (d.sections.first { $0.name == String(localized: "1절") } ?? d.sections.first)?.id ?? ""
        refreshLinkedSong()
        if fresh, let data = ProjectFiles.encoded(d), f.write(data: data, "beat.json") {
            diskSignature = Self.signature(data)
        }
        if bad { showError(String(localized: "beat.json을 읽지 못해 저장하지 않아요")) }
        if !loadedPending.isEmpty {
            pendingMIDIRecordings = loadedPending
            pendingMIDIRecordingsOnDisk = true
            showSoundWarnings([String(localized: "복구 사본의 미반영 MIDI 녹음 \(loadedPending.count)건이 대기 중이에요")])
        }
        loadExports()
        refreshCurrentExport(rehash: true)
        if let appState = f.read(BeatAppState.self, "app.json") {
            handledProposals = appState.handled_proposals
        }
        _ = f.changed("beat_proposals.json")
        reloadProposals(announce: false)
        rebuild()
        player.inputInterrupted = { [weak self] in
            guard let self, !self.closed else { return }
            if self.recorder != nil { self.stopRecording() }
            else { self.refreshInput() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    var previewingProposal: BeatProposal? { previewingProposalID.flatMap { id in proposals.first { $0.id == id } } }
    var isPreviewingProposal: Bool { previewingProposal != nil }
    var focusedProposal: BeatProposal? { (focusedProposalID.flatMap { id in proposals.first { $0.id == id } }) ?? proposals.first }
    /// The beat currently shown and heard: an unsaved vibe-picker audition, an AI proposal preview, or saved `doc`.
    var activeDoc: BeatDocument {
        if showVibePicker, let pv = previewingVibeDoc { return pv }
        return previewingProposal?.mergedAudio(with: doc) ?? doc
    }

    var selectedIndex: Int? { activeDoc.sectionIndex(selectedSectionID) }
    var selected: BeatSection? { selectedIndex.map { activeDoc.sections[$0] } }
    /// Index in the editable `doc` (never `activeDoc`), so previewing a larger proposal cannot index out of bounds.
    var docSelectedIndex: Int? {
        let targetID = isPreviewingProposal ? (savedSectionIDBeforePreview ?? selectedSectionID) : selectedSectionID
        return doc.sectionIndex(targetID)
    }

    @discardableResult
    func retryPendingMIDIRecordings() -> Bool {
        while let first = pendingMIDIRecordings.first {
            guard commitSingleMIDIRecording(first) else { return false }
            pendingMIDIRecordings.removeFirst()
        }
        if pendingMIDIRecordings.isEmpty && pendingMIDIRecordingsOnDisk && !isDirty && !unreadable {
            isDirty = true
            scheduleSave()
        }
        return true
    }

    @discardableResult
    func retryPendingRecordingCommit() -> Bool {
        let midiOK = retryPendingMIDIRecordings()
        return midiOK && !audioRecordingCommitFailed
    }

    func discardAudioRecordingFailure() {
        audioRecordingCommitFailed = false
    }

    func discardPendingMIDIRecordings(ids: [String], missingTrackOnly: Bool = false) {
        let targets = Set(ids)
        let before = pendingMIDIRecordings.count
        pendingMIDIRecordings.removeAll { entry in
            targets.contains(entry.clip.id) && (!missingTrackOnly || !isMIDIRow(entry.clip.track_id))
        }
        guard pendingMIDIRecordings.count != before else { return }
        if pendingMIDIRecordingsOnDisk, !unreadable {
            isDirty = true
            scheduleSave()
        }
    }

    @discardableResult
    func rebindMissingPendingMIDITracksToKeys(ids: [String]) -> Bool {
        let targets = Set(ids)
        var kept: [PendingMIDIRecording] = []
        var rebound: [PendingMIDIRecording] = []
        for var entry in pendingMIDIRecordings {
            if targets.contains(entry.clip.id), !isMIDIRow(entry.clip.track_id) {
                entry.clip.track_id = "keys"
                entry.mode = .overdub
                rebound.append(entry)
            } else {
                kept.append(entry)
            }
        }
        guard !rebound.isEmpty else { return retryPendingMIDIRecordings() }
        // Run queued valid takes first (e.g. a keys .replace take) so they cannot erase rebound takes.
        pendingMIDIRecordings = kept + rebound
        let ok = retryPendingMIDIRecordings()
        if !ok, pendingMIDIRecordingsOnDisk, !unreadable {
            isDirty = true
            scheduleSave()
        }
        return ok
    }

    @discardableResult
    func close(force: Bool = false) -> Bool {
        if !force {
            if recordingBusy, !stopRecording(synchronously: true) { return false }
            if !retryPendingRecordingCommit() { return false }
            if isDirty { guard flush() else { return false } }
        }
        saveWork?.cancel()
        saveWork = nil
        stopRecording(synchronously: true)
        pendingMIDIRecordings.removeAll()
        audioRecordingCommitFailed = false
        pendingMIDIRecordingsOnDisk = false
        auWindow.close()
        stopMIDIHardware()
        closed = true
        pendingBuild = nil
        closeFlag.set()
        let root = root
        buildQueue.async { BeatAudioClipLoader.shared.prune(in: root, keeping: []) }
        timer?.invalidate()
        player.shutDown()
        undoManager?.removeAllActions(withTarget: self)
        return true
    }

    // MARK: editing

    func attachUndo(_ manager: UndoManager?) {
        undoManager = manager
        canUndo = manager?.canUndo ?? false
    }

    func undo() {
        guard !recordingBusy else { return }
        // A parameter turned in an Audio Unit's window becomes an edit 0.18 s later. Undone before that, the edit before it
        // would go, and the late capture would then throw the redo away: so it is an edit first, and the one to undo.
        // (Before the preview below ends: until then the unit may hold the proposal's settings, which are not captured.)
        auWindow.settle()
        if previewingProposalID != nil {
            let saved = savedSectionIDBeforePreview
            previewingProposalID = nil
            savedSectionIDBeforePreview = nil
            pendingCrossfade = true
            if doc.sectionIndex(selectedSectionID) == nil {
                selectedSectionID = saved.flatMap { doc.sectionIndex($0) != nil ? $0 : nil } ?? doc.sections.first?.id ?? ""
            }
            if !(undoManager?.canUndo ?? false) {
                syncPlayingSection()
                rebuild()
                return
            }
        }
        undoManager?.undo()
        canUndo = undoManager?.canUndo ?? false
        DispatchQueue.main.async { [weak self] in
            self?.canUndo = self?.undoManager?.canUndo ?? false
        }
    }

    /// ⌘Z does not come through `undo()`: the Edit menu asks the window's undo manager. The key is seen before the menu
    /// is, which is in time for an Audio Unit change that still waits. The event goes on to the menu.
    func settleBeforeUndoKey(_ event: NSEvent) {
        guard event.type == .keyDown, !recordingBusy,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.keyCode == 6 || event.charactersIgnoringModifiers?.lowercased() == "z" else { return }   // 6: Z, in a Hangul layout too
        auWindow.settle()
    }

    /// One edit: undoable (a gesture's changes are one step), saved, heard at once. Always applies to `doc`.
    func change(_ name: String, gesture g: Int? = nil, duringMIDIRecording: Bool = false,
                _ body: (inout BeatDocument) -> Void) {
        guard !recordingBusy || (duringMIDIRecording && recordingState == .idle) else { return }
        let wasPreviewing = previewingProposalID != nil
        let saved = savedSectionIDBeforePreview
        if wasPreviewing {
            previewingProposalID = nil
            savedSectionIDBeforePreview = nil
            pendingCrossfade = true
        }
        var d = doc
        body(&d)
        // Existing audio keeps its duration in seconds. New clips already use the destination
        // tempo, and explicit trims in a proposal take precedence. Undo restores both together.
        if d.tempo != doc.tempo, var clips = d.audio_clips {
            for i in clips.indices {
                guard let old = doc.audioClip(clips[i].id), old.length_bars == clips[i].length_bars else { continue }
                let length = old.length_bars * d.tempo / doc.tempo
                guard length <= BeatDocument.maxAudioBars + 1e-9 else {
                    showError(String(localized: "오디오가 256마디를 넘어 빠르기를 바꾸지 못했어요"))
                    return
                }
                clips[i].length_bars = min(length, BeatDocument.maxAudioBars)
            }
            d.audio_clips = clips
        }
        if wasPreviewing, d.sectionIndex(selectedSectionID) == nil {
            selectedSectionID = saved.flatMap { d.sectionIndex($0) != nil ? $0 : nil } ?? d.sections.first?.id ?? ""
        }
        guard d != doc else {
            if wasPreviewing {
                syncPlayingSection()
                rebuild()
            }
            return
        }
        if g == nil || g != gesture {
            let before = doc
            undoManager?.registerUndo(withTarget: self) { $0.restore(before) }
            undoManager?.setActionName(name)
            gesture = g
        }
        hasEdited = true
        apply(d)
        canUndo = undoManager?.canUndo ?? false
    }

    private func restore(_ d: BeatDocument) {
        previewingProposalID = nil
        savedSectionIDBeforePreview = nil
        pendingCrossfade = true
        let now = doc
        undoManager?.registerUndo(withTarget: self) { $0.restore(now) }
        gesture = nil
        var restored = d
        restored.linked_song = now.linked_song
        apply(restored)
        if doc.sectionIndex(selectedSectionID) == nil { selectedSectionID = doc.sections.first?.id ?? "" }
        syncPlayingSection()
        canUndo = undoManager?.canUndo ?? false
        DispatchQueue.main.async { [weak self] in
            self?.canUndo = self?.undoManager?.canUndo ?? false
        }
    }

    private func apply(_ d: BeatDocument) {
        var d = d
        d.sanitizeAudio()
        d.sanitizeMixer()
        d.updated = ISO.now()
        let oldTracks = doc.effectiveAudioTracks
        doc = d
        isDirty = true
        if let cid = selectedClipID, d.clip(cid) == nil { selectedClipID = nil }
        if let iid = selectedInstrumentID, !isMIDIRow(iid) { selectedInstrumentID = nil }
        if let row = midiArmedTrackID, !isMIDIRow(row) { midiArmedTrackID = nil }
        if let id = selectedAudioClipID, d.audioClip(id) == nil { selectedAudioClipID = nil }
        if let id = compClipID, d.audioClip(id) == nil { compClipID = nil }
        let armed = armedAudioTracks.intersection(d.effectiveAudioTracks.map(\.id))
        if armed != armedAudioTracks { armedAudioTracks = armed }
        let newTracks = d.effectiveAudioTracks
        if oldTracks.count != newTracks.count || zip(oldTracks, newTracks).contains(where: {
            $0.id != $1.id || $0.input_channel != $1.input_channel || $0.monitor != $1.monitor
        }) {
            refreshInput()
        }
        player.mixer.synchronizeInserts(d)
        refreshMIDITarget()
        auWindow.documentDidChange()
        refreshCurrentExport(rehash: true)
        scheduleSave()
        rebuild()
    }

    /// A drag that edits (velocity, painting steps): its changes undo together.
    func beginGesture() -> Int { gestureCounter += 1; return gestureCounter }
    func endGesture(_ id: Int? = nil) {
        if id == nil || gesture == id { gesture = nil }
    }

    func toggleStep(_ track: String, _ step: Int, gesture g: Int? = nil, on: Bool? = nil) {
        guard let i = docSelectedIndex else { return }
        let secID = doc.sections[i].id
        let has = doc.sections[i].pattern.hit(track, step) != nil
        let want = on ?? !has
        guard want != has else { return }
        change(String(localized: "칸 바꾸기"), gesture: g) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            d.sections[idx].pattern.set(track, step, want ? Self.defaultVel(track, step) : nil)
        }
    }

    func setVelocity(_ track: String, _ step: Int, _ vel: Double, gesture g: Int?) {
        guard let i = docSelectedIndex, doc.sections[i].pattern.hit(track, step) != nil else { return }
        let secID = doc.sections[i].id
        change(String(localized: "세기 바꾸기"), gesture: g) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            d.sections[idx].pattern.set(track, step, vel)
        }
    }

    /// Accented on the beat, softer off it.
    static func defaultVel(_ track: String, _ step: Int) -> Double {
        step % 4 == 0 ? 0.9 : (step % 2 == 0 ? 0.7 : 0.5)
    }

    func setChord(_ slot: Int, _ symbol: String?) {
        guard let i = docSelectedIndex, slot < doc.sections[i].chords.count else { return }
        let secID = doc.sections[i].id
        change(String(localized: "코드 바꾸기")) { d in
            guard let idx = d.sectionIndex(secID), slot < d.sections[idx].chords.count else { return }
            d.sections[idx].chords[slot] = symbol
        }
        if previewOnPick, !playing, let symbol, let c = Chord(symbol) { audition(c) }
    }

    func setChordCycle(_ bars: Int) {
        guard let i = docSelectedIndex else { return }
        let secID = doc.sections[i].id
        let n = max(1, min(8, bars))
        change(String(localized: "코드 길이 바꾸기")) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            var ch = d.sections[idx].chords
            if ch.count < n { ch += (ch.count..<n).map { ch.isEmpty ? nil : ch[$0 % ch.count] } } else { ch = Array(ch.prefix(n)) }
            d.sections[idx].chords = ch
        }
    }

    func setPatternBars(_ bars: Int) {
        guard let i = docSelectedIndex else { return }
        let secID = doc.sections[i].id
        change(String(localized: "패턴 길이 바꾸기")) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            d.sections[idx].pattern.resize(bars)
        }
    }

    func setSectionBars(_ bars: Int) {
        guard let i = docSelectedIndex else { return }
        setBars(doc.sections[i].id, bars)
    }

    /// A section's length (its block's edge dragged on the timeline: one undo step per drag).
    func setBars(_ id: String, _ bars: Int, gesture g: Int? = nil) {
        guard let i = doc.sectionIndex(id) else { return }
        let secID = doc.sections[i].id
        let clamped = max(1, min(BeatDocument.maxSectionBars, bars))
        change(String(localized: "마디 수 바꾸기"), gesture: g) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            let oldBars = d.sections[idx].bars
            let delta = clamped - oldBars
            let secEnd = d.startBar(of: idx) + oldBars
            d.sections[idx].bars = clamped
            Self.shiftClips(&d.clips, fromBar: secEnd, deltaBars: delta, minBar: d.startBar(of: idx))
        }
    }

    /// A named drum pattern for the selected section. Picked while stopped, it plays from the section's start, so
    /// choosing one is hearing it.
    func setPattern(_ preset: DrumPreset) {
        guard let i = docSelectedIndex else { return }
        let secID = doc.sections[i].id
        change(String(localized: "드럼 바꾸기")) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            d.sections[idx].pattern = preset.pattern
        }
        hearSelected()
    }

    /// A named progression for the selected section (its chord cycle becomes the progression's length).
    func setProgression(_ p: ChordProgression) {
        guard let i = docSelectedIndex else { return }
        let secID = doc.sections[i].id
        let chords = p.symbols(doc.key)
        change(String(localized: "코드 진행 바꾸기")) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            d.sections[idx].chords = chords
        }
        hearSelected()
    }

    /// Keys or bass on or off in the selected section (the plain switch for 이 구간에서 빼기).
    func setPart(_ row: String, on: Bool) {
        guard let i = docSelectedIndex, doc.sections[i].mute.contains(row) == on else { return }
        toggleMute(row)
    }

    private var isPlayheadInSelectedSection: Bool {
        guard let (s, d) = installed, let i = d.sectionIndex(selectedSectionID), i + 1 < s.sectionStarts.count else {
            return false
        }
        return (s.sectionStarts[i]..<s.sectionStarts[i + 1]).contains(player.mixer.renderFrame)
    }

    /// Picked while stopped: loop and play the section. Picked while playing another section: move playback to this
    /// section's start so the change is heard at once (while already in this section, playback stays on its beat).
    /// Waits for a pending build so beat 1 plays the newly picked pattern/chords, not the old snapshot's.
    private func hearSelected() {
        guard previewOnPick else { return }
        if !playing {
            looping = true
            playFromSection(selectedSectionID)
        } else if !isPlayheadInSelectedSection {
            jumpToSectionWhenReady(selectedSectionID)
        }
    }

    func playFromSection(_ id: String) {
        guard !recordingBusy else { return }
        selectedSectionID = id
        playing = true
        hasPlayed = true
        if let (s, d) = installed, d == activeDoc, !building, let i = d.sectionIndex(id), i < s.sectionStarts.count {
            playSectionWhenReady = nil
            playWhenReady = false
            player.mixer.seek(s.sectionStarts[i], loop: .some(loopRange(s, d)))
            if !player.mixer.isActivelyPlaying { player.play() }
            tick()
        } else {
            playSectionWhenReady = id
        }
    }

    private func jumpToSectionWhenReady(_ id: String) {
        if let (s, d) = installed, d == activeDoc, !building, let i = d.sectionIndex(id), i < s.sectionStarts.count {
            playSectionWhenReady = nil
            player.mixer.seek(s.sectionStarts[i], loop: .some(loopRange(s, d)))
            tick()
        } else {
            playSectionWhenReady = id
        }
    }

    /// Play from a bar of the whole beat (a click on the timeline's ruler): that bar's section is selected.
    func seek(bar: Int) {
        guard !recordingBusy, let (s, d) = installed, d.arrangementBars > 0 else { return }
        let b = min(max(0, bar), d.arrangementBars - 1)
        playSectionWhenReady = nil
        if let at = d.locate(bar: b) { selectedSectionID = d.sections[at.section].id }
        else if looping { looping = false }
        player.mixer.seek(Int(Double(b * 16) * s.stepFrames), loop: .some(loopRange(s, d)))
        tick()
    }

    func renameSection(_ id: String, _ name: String) {
        guard let i = doc.sectionIndex(id) else { return }
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        change(String(localized: "구간 이름 바꾸기")) { $0.sections[i].name = n }
    }

    func toggleMute(_ row: String) {
        guard let i = docSelectedIndex else { return }
        let secID = doc.sections[i].id
        change(String(localized: "구간에서 빼기")) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            if d.sections[idx].mute.contains(row) { d.sections[idx].mute.removeAll { $0 == row } } else { d.sections[idx].mute.append(row) }
        }
    }

    /// A new section after the selected one: an empty grid, the selected one's chords.
    func addSection(_ name: String) {
        guard doc.sections.count < BeatDocument.maxSections else {
            status = String(localized: "구간은 최대 \(BeatDocument.maxSections)개까지 넣을 수 있어요")
            return
        }
        let baseIdx = docSelectedIndex
        let at = (baseIdx ?? doc.sections.count - 1) + 1
        let chords = baseIdx.map { doc.sections[$0].chords } ?? ["C"]
        let s = BeatSection(id: BeatDocument.newID(), name: name, bars: 8, pattern: DrumPattern(bars: 1, hits: [:]), chords: chords)
        change(String(localized: "구간 추가")) { d in
            let insertAt = min(at, d.sections.count)
            let startB = d.startBar(of: insertAt)
            d.sections.insert(s, at: insertAt)
            Self.shiftClips(&d.clips, fromBar: startB, deltaBars: s.bars, minBar: startB)
        }
        selectedSectionID = s.id
    }

    /// A copy right after it, played and edited on its own (the reviewers' default, 2026-11-25).
    func duplicateSection(_ id: String) {
        guard doc.sections.count < BeatDocument.maxSections else {
            status = String(localized: "구간은 최대 \(BeatDocument.maxSections)개까지 넣을 수 있어요")
            return
        }
        guard let i = doc.sectionIndex(id) else { return }
        var s = doc.sections[i]
        s.id = BeatDocument.newID()
        if let fills = s.fills {
            s.fills = fills.map { f in var copy = f; copy.id = "fill-" + BeatDocument.newID(); return copy }
        }
        change(String(localized: "구간 복제")) { d in
            guard let idx = d.sectionIndex(id) else { return }
            let origStart = d.startBar(of: idx)
            let origBars = d.sections[idx].bars
            let origEnd = origStart + origBars
            d.sections.insert(s, at: idx + 1)
            Self.shiftClips(&d.clips, fromBar: origEnd, deltaBars: origBars, minBar: origEnd)
            if var clips = d.clips {
                let clones = clips.filter { $0.start_bar >= origStart && $0.start_bar < origEnd }.map { c -> MidiClip in
                    var copy = c
                    copy.id = "clip-" + BeatDocument.newID()
                    copy.start_bar += origBars
                    copy.notes = copy.notes.map { n in
                        var nn = n; nn.id = BeatDocument.newID(); return nn
                    }
                    return copy
                }
                if !clones.isEmpty {
                    let cap = BeatDocument.maxClips - clips.count
                    if cap > 0 { clips.append(contentsOf: clones.prefix(cap)) }
                    d.clips = clips
                }
            }
        }
        selectedSectionID = s.id
    }

    func deleteSection(_ id: String) {
        guard doc.sections.count > 1, let i = doc.sectionIndex(id) else { return }
        change(String(localized: "구간 삭제")) { d in
            guard d.sections.count > 1, let idx = d.sectionIndex(id) else { return }
            let origStart = d.startBar(of: idx)
            let origBars = d.sections[idx].bars
            let origEnd = origStart + origBars
            d.sections.remove(at: idx)
            if var clips = d.clips {
                clips.removeAll { $0.start_bar >= origStart && $0.start_bar < origEnd }
                d.clips = clips.isEmpty ? nil : clips
            }
            Self.shiftClips(&d.clips, fromBar: origEnd, deltaBars: -origBars, minBar: origStart)
        }
        if selectedSectionID == id { selectedSectionID = doc.sections[min(i, doc.sections.count - 1)].id }
    }

    func moveSection(_ id: String, by delta: Int) {
        guard let i = doc.sectionIndex(id) else { return }
        let j = i + delta
        guard j >= 0, j < doc.sections.count else { return }
        change(String(localized: "구간 옮기기")) { d in
            guard let idx = d.sectionIndex(id) else { return }
            let other = idx + delta
            guard other >= 0, other < d.sections.count else { return }
            let lo = min(idx, other), hi = max(idx, other)
            if hi == lo + 1 {
                let sLo = d.startBar(of: lo)
                let bLo = d.sections[lo].bars
                let sHi = sLo + bLo
                let bHi = d.sections[hi].bars
                let hiEnd = sHi + bHi
                if var clips = d.clips {
                    for ci in clips.indices {
                        let sb = clips[ci].start_bar
                        if sb >= sLo && sb < sHi {
                            clips[ci].start_bar += bHi
                        } else if sb >= sHi && sb < hiEnd {
                            clips[ci].start_bar -= bLo
                        }
                    }
                    d.clips = clips
                }
            }
            d.sections.swapAt(idx, other)
        }
    }

    func setTempo(_ bpm: Double, gesture g: Int? = nil) {
        let t = (min(BeatDocument.tempoRange.upperBound, max(BeatDocument.tempoRange.lowerBound, bpm)) * 10).rounded() / 10
        change(String(localized: "템포 바꾸기"), gesture: g) { $0.tempo = t }
    }

    func setSwing(_ s: Double) { change(String(localized: "스윙 바꾸기")) { $0.swing = s } }

    /// A new key moves the chords with it (the same progression, a step up or down); major/minor only changes
    /// which chords the picker offers first.
    func setKey(root: Int, minor: Bool) {
        let key = BeatKey(root: root, mode: minor ? "minor" : "major")
        let delta = root - doc.key.root
        change(String(localized: "키 바꾸기")) { d in
            d.key = key
            guard delta != 0 else { return }
            for i in d.sections.indices {
                d.sections[i].chords = d.sections[i].chords.map { s in
                    guard let s, s != Chord.noChord, let c = Chord(s) else { return s }
                    return Chord(root: c.root + delta, quality: c.quality).symbol(flats: key.prefersFlats)
                }
            }
        }
    }

    func setKeysRhythm(_ r: String) { change(String(localized: "건반 리듬 바꾸기")) { $0.keys.rhythm = r } }
    func setBassRhythm(_ r: String) { change(String(localized: "베이스 리듬 바꾸기")) { $0.bass.rhythm = r } }

    func setKeysSound(_ sound: String) {
        let sound = soundBank.sanitized(sound, for: .keys)
        guard sound != doc.keys.sound else { return }
        pendingCrossfade = true
        change(String(localized: "건반 음색 바꾸기")) { $0.keys.sound = sound }
        hearSelected()
    }

    func setBassSound(_ sound: String) {
        let sound = soundBank.sanitized(sound, for: .bass)
        guard sound != doc.bass.sound else { return }
        pendingCrossfade = true
        change(String(localized: "베이스 음색 바꾸기")) { $0.bass.sound = sound }
        hearSelected()
    }

    func setHumanize(_ on: Bool) { change(String(localized: "사람 손맛 바꾸기")) { $0.humanize = on } }

    func setRoom(_ amount: Double, gesture g: Int? = nil) {
        let clamped = amount.isFinite ? (min(1, max(0, amount)) * 100).rounded() / 100 : 0
        change(String(localized: "공간감 바꾸기"), gesture: g) { $0.room = clamped }
    }

    func setTrackSound(_ track: String, _ sound: String) {
        guard let t = doc.tracks.firstIndex(where: { $0.id == track }) else { return }
        change(String(localized: "소리 바꾸기")) { $0.tracks[t].sound = sound }
        audition(doc.tracks[t])
    }

    func setGain(_ row: String, _ db: Double, gesture g: Int?) {
        change(String(localized: "음량 바꾸기"), gesture: g) { d in
            switch row {
            case "keys": d.keys.gain_db = db
            case "bass": d.bass.gain_db = db
            default: if let t = d.tracks.firstIndex(where: { $0.id == row }) { d.tracks[t].gain_db = db }
            }
        }
    }

    // MARK: easy mode

    var currentVibe: BeatVibe? {
        let d = activeDoc
        if !isPreviewingProposal, let id = preferredVibeID, let v = BeatVibe.all.first(where: { $0.id == id }),
           d.sections.contains(where: { v.energy(of: $0) != nil }) {
            return v
        }
        return BeatVibe.matching(d)
    }

    var activeVibe: BeatVibe { currentVibe ?? BeatVibe.all[0] }

    var currentMood: BeatMood? {
        selected.flatMap { BeatMood.matching(chords: $0.chords, key: activeDoc.key) }
    }

    var currentTempoStep: BeatTempoStep? {
        let v = activeVibe
        let candidates = BeatTempoStep.allCases.map { ($0, abs(activeDoc.tempo - v.tempo(for: $0))) }
        guard let best = candidates.min(by: { $0.1 < $1.1 }), best.1 <= 3.0 else { return nil }
        return best.0
    }

    func energy(of section: BeatSection) -> BeatEnergy? {
        BeatVibe.inferredEnergy(of: section, preferred: activeVibe)
    }

    func sectionSeconds(_ section: BeatSection) -> Double {
        Double(section.bars) * 4.0 * 60.0 / activeDoc.tempo
    }

    var totalSeconds: Double {
        activeDoc.arrangementEndBar * 240 / activeDoc.tempo
    }

    var playingSectionName: String? {
        playingSectionID.flatMap { id in activeDoc.sections.first { $0.id == id }?.name }
    }

    private func syncPlayingSection() {
        let next: String? = if playing, let at = activeDoc.locate(bar: clock.bar) {
            activeDoc.sections[at.section].id
        } else {
            nil
        }
        if next != playingSectionID { playingSectionID = next }
    }

    func applyVibe(_ vibe: BeatVibe, keepStructure: Bool = true, previewSection: String? = nil) {
        let oldVibe = currentVibe ?? activeVibe
        preferredVibeID = vibe.id
        pendingCrossfade = true
        change(String(localized: "스타일 바꾸기")) { d in
            if !keepStructure {
                d = vibe.makeDocument(seed: d.seed)
                return
            }
            for i in d.sections.indices {
                let e = BeatVibe.inferredEnergy(of: d.sections[i], preferred: oldVibe) ?? .normal
                let r = vibe.recipe(for: e)
                d.sections[i].pattern = DrumPreset.named(r.drumID).pattern
                d.sections[i].mute = r.mute
            }
            d.tempo = vibe.normalTempo
            d.swing = vibe.swing
            d.keys.rhythm = vibe.keysRhythm
            d.bass.rhythm = vibe.bassRhythm
            let mood = vibe.defaultMood
            d.key.mode = mood.isMinor ? "minor" : "major"
            let syms = mood.symbols(root: d.key.root)
            for i in d.sections.indices { d.sections[i].chords = syms }
        }
        if !keepStructure || doc.sectionIndex(selectedSectionID) == nil {
            selectedSectionID = (doc.sections.first { $0.name == String(localized: "1절") } ?? doc.sections.first)?.id ?? ""
        }
        lastActionNote = String(localized: "'\(vibe.name)' 스타일로 바꿨어요")
        guard previewOnPick else { return }
        if let name = previewSection {
            let target = doc.sections.first { $0.name == name } ?? doc.sections.first
            if let target {
                looping = true
                playFromSection(target.id)
            }
        } else {
            hearSelected()
        }
    }

    func openVibePicker() {
        if isPreviewingProposal { stopPreviewingProposal() }
        vibePickerIsInitial = false
        savedLoopBeforeVibePicker = looping
        savedSectionBeforeVibePicker = selectedSectionID
        savedPlayingBeforeVibePicker = playing
        previewingVibeID = currentVibe?.id
        previewingVibeDoc = nil
        showVibePicker = true
    }

    func previewVibe(_ vibe: BeatVibe) {
        let candidate = vibe.makeDocument(seed: doc.seed)
        previewingVibeID = vibe.id
        previewingVibeDoc = candidate
        let target = candidate.sections.first { $0.name == String(localized: "후렴") } ?? candidate.sections.first
        pendingCrossfade = true
        if let target { selectedSectionID = target.id }
        rebuild()
        if previewOnPick, let target {
            looping = true
            playFromSection(target.id)
        }
    }

    func cancelVibePicker() {
        previewingVibeID = nil
        previewingVibeDoc = nil
        showVibePicker = false
        looping = savedLoopBeforeVibePicker ?? false
        if let saved = savedSectionBeforeVibePicker, doc.sectionIndex(saved) != nil {
            selectedSectionID = saved
        } else if doc.sectionIndex(selectedSectionID) == nil {
            selectedSectionID = (doc.sections.first { $0.name == String(localized: "1절") } ?? doc.sections.first)?.id ?? ""
        }
        if savedPlayingBeforeVibePicker == false && playing {
            player.pause()
            playing = false
            playWhenReady = false
            playSectionWhenReady = nil
            syncPlayingSection()
        }
        savedLoopBeforeVibePicker = nil
        savedSectionBeforeVibePicker = nil
        savedPlayingBeforeVibePicker = nil
        pendingCrossfade = true
        applyLoop()
        rebuild()
    }

    func applyPickedVibe(keepStructure: Bool) {
        let picked = previewingVibeID.flatMap { id in BeatVibe.all.first { $0.id == id } }
        if vibePickerIsInitial {
            previewingVibeID = nil
            previewingVibeDoc = nil
            if let picked {
                doc = picked.makeDocument(seed: doc.seed)
                isDirty = true
                preferredVibeID = picked.id
                save()
                pendingCrossfade = true
                rebuild()
            }
            startFromVibePicker(empty: false)
            return
        }
        let savedSec = savedSectionBeforeVibePicker
        previewingVibeID = nil
        previewingVibeDoc = nil
        showVibePicker = false
        looping = false
        savedLoopBeforeVibePicker = nil
        savedSectionBeforeVibePicker = nil
        savedPlayingBeforeVibePicker = nil
        if let savedSec, doc.sectionIndex(savedSec) != nil {
            selectedSectionID = savedSec
        } else if doc.sectionIndex(selectedSectionID) == nil {
            selectedSectionID = (doc.sections.first { $0.name == String(localized: "1절") } ?? doc.sections.first)?.id ?? ""
        }
        applyLoop()
        if let picked {
            applyVibe(picked, keepStructure: keepStructure)
        } else {
            pendingCrossfade = true
            rebuild()
        }
    }

    func startFromVibePicker(empty: Bool = false) {
        previewingVibeID = nil
        previewingVibeDoc = nil
        vibePickerIsInitial = false
        savedLoopBeforeVibePicker = nil
        savedSectionBeforeVibePicker = nil
        savedPlayingBeforeVibePicker = nil
        if empty {
            change(String(localized: "빈 비트")) { d in d = BeatDocument.template(.empty, seed: d.seed) }
            selectedSectionID = doc.sections.first?.id ?? ""
            preferredVibeID = nil
            looping = false
            applyLoop()
            if playing { togglePlay() }
        } else {
            selectedSectionID = (doc.sections.first { $0.name == String(localized: "1절") } ?? doc.sections.first)?.id ?? ""
            looping = false
            applyLoop()
            if playing { playFromSection(selectedSectionID) }
        }
        undoManager?.removeAllActions(withTarget: self)
        canUndo = false
        showVibePicker = false
        hasEdited = false
        lastActionNote = nil
    }

    func setTempoStep(_ step: BeatTempoStep) {
        setTempo(activeVibe.tempo(for: step))
        lastActionNote = String(localized: "빠르기를 '\(step.label)' 단계로 바꿨어요")
    }

    func tapTempo() {
        let now = Date()
        if let last = tapTimes.last, now.timeIntervalSince(last) > 2.0 { tapTimes = [] }
        tapTimes.append(now)
        if tapTimes.count > 6 { tapTimes.removeFirst() }
        guard tapTimes.count >= 2 else {
            status = String(localized: "박자에 맞춰 한 번 더 눌러 주세요")
            return
        }
        let intervals = zip(tapTimes, tapTimes.dropFirst()).map { $1.timeIntervalSince($0) }
        let avg = intervals.reduce(0, +) / Double(intervals.count)
        guard avg > 0.05 else { return }
        let bpm = (60.0 / avg).rounded()
        setTempo(bpm)
        lastActionNote = String(localized: "두드린 빠르기로 맞췄어요 (\(Int(doc.tempo)) BPM)")
        status = String(localized: "두드린 빠르기로 맞췄어요 (\(Int(doc.tempo)) BPM)")
    }

    func setMood(_ mood: BeatMood) {
        change(String(localized: "분위기 바꾸기")) { d in
            let oldRoot = d.key.root
            let matchedAny = d.sections.contains { BeatMood.isKnownProgression($0.chords, root: oldRoot) }
            d.key.mode = mood.isMinor ? "minor" : "major"
            let syms = mood.symbols(root: d.key.root)
            for i in d.sections.indices {
                if !matchedAny || BeatMood.isKnownProgression(d.sections[i].chords, root: oldRoot) {
                    d.sections[i].chords = syms
                }
            }
        }
        lastActionNote = String(localized: "분위기를 '\(mood.name)' 느낌으로 바꿨어요")
        hearSelected()
    }

    func setEnergy(_ energy: BeatEnergy) {
        guard let i = docSelectedIndex else { return }
        let secID = doc.sections[i].id
        let recipe = activeVibe.recipe(for: energy)
        let secName = doc.sections[i].name
        change(String(localized: "소리 세기 바꾸기")) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            d.sections[idx].pattern = DrumPreset.named(recipe.drumID).pattern
            d.sections[idx].mute = recipe.mute
        }
        lastActionNote = String(localized: "\(secName) 구간을 '\(energy.label)' 세기로 바꿨어요")
        hearSelected()
    }

    func nudgeSectionLength(longer: Bool) {
        guard let i = docSelectedIndex else { return }
        let s = doc.sections[i]
        let steps = [2, 4, 8, 12, 16, 20, 24, 32, 40, 48, 64]
        let next = longer
            ? (steps.first { $0 > s.bars } ?? BeatDocument.maxSectionBars)
            : (steps.last { $0 < s.bars } ?? max(1, s.bars - 1))
        setBars(s.id, next)
        lastActionNote = String(localized: "\(s.name) 길이를 바꿨어요")
    }

    func addSectionEasy(_ name: String) {
        guard doc.sections.count < BeatDocument.maxSections else {
            status = String(localized: "구간은 최대 \(BeatDocument.maxSections)개까지 넣을 수 있어요")
            return
        }
        let baseIdx = docSelectedIndex
        let at = (baseIdx ?? doc.sections.count - 1) + 1
        let chords = baseIdx.map { doc.sections[$0].chords } ?? activeVibe.defaultMood.symbols(root: doc.key.root)
        let bars: Int
        let energy: BeatEnergy
        switch name {
        case String(localized: "전주"), String(localized: "후주"), String(localized: "브릿지"), String(localized: "간주"):
            bars = 4
            energy = .quiet
        case String(localized: "후렴"):
            bars = 8
            energy = .full
        default:
            bars = 8
            energy = .normal
        }
        let recipe = activeVibe.recipe(for: energy)
        let s = BeatSection(id: BeatDocument.newID(), name: name, bars: bars,
                            pattern: DrumPreset.named(recipe.drumID).pattern, chords: chords, mute: recipe.mute)
        change(String(localized: "구간 추가")) { d in
            let insertAt = min(at, d.sections.count)
            let startB = d.startBar(of: insertAt)
            d.sections.insert(s, at: insertAt)
            Self.shiftClips(&d.clips, fromBar: startB, deltaBars: s.bars, minBar: startB)
        }
        selectedSectionID = s.id
        lastActionNote = String(localized: "'\(name)' 구간을 추가했어요")
    }

    func toggleWholePlay() {
        if playing {
            togglePlay()
        } else {
            looping = false
            hasPlayed = true
            if let (s, d) = installed {
                player.mixer.seek(player.mixer.renderFrame, loop: .some(loopRange(s, d)))
            }
            togglePlay()
        }
    }

    func toggleSectionLoopPlay() {
        if playing && looping {
            togglePlay()
        } else {
            looping = true
            playFromSection(selectedSectionID)
        }
    }

    func exitSectionLoop() {
        looping = false
        applyLoop()
    }

    func copyAIPrompt() {
        let slug = root.lastPathComponent
        let wavPart = currentExportURL.map { " · bases/\($0.lastPathComponent)" } ?? ""
        let prompt = String(localized: "이 비트(\(title) · 프로젝트: \(slug) · 경로: \(root.path)\(wavPart))로 곡 뽑아 줘. 빠르기와 구간 순서, 조용했다 꽉 차는 느낌을 살려 줘.")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        status = String(localized: "AI에게 보낼 말을 복사했어요. 채팅창에 붙여넣어 보세요.")
    }

    func copyAICollabPrompt() {
        let slug = root.lastPathComponent
        let prompt = String(localized: "AfterTake 비트(\(title) · 프로젝트: \(slug) · 경로: \(root.path))를 get_beat으로 보고, 더 좋게 다듬은 수정안을 propose_beat으로 제안해 줘.")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        status = String(localized: "AI에게 보낼 말을 복사했어요. 원하는 느낌을 덧붙여 붙여넣어 보세요.")
    }

    // MARK: AI beat proposals

    func isProposalStale(_ p: BeatProposal) -> Bool {
        !p.base_updated.isEmpty && !doc.updated.isEmpty && p.base_updated != doc.updated
    }

    func proposalChanges(_ p: BeatProposal) -> [String] {
        let a = doc, b = p.beat
        var out: [String] = []
        if a.tempo != b.tempo {
            out.append(String(localized: "빠르기 \(Int(a.tempo.rounded()))→\(Int(b.tempo.rounded())) BPM"))
        }
        if a.key != b.key {
            out.append(String(localized: "키 \(a.key.name)→\(b.key.name)"))
        }
        let aIDs = Set(a.sections.map(\.id))
        let bIDs = Set(b.sections.map(\.id))
        let added = b.sections.filter { !aIDs.contains($0.id) }.map(\.name)
        let removed = a.sections.filter { !bIDs.contains($0.id) }.map(\.name)
        if !added.isEmpty { out.append(String(localized: "구간 추가: \(added.joined(separator: ", "))")) }
        if !removed.isEmpty { out.append(String(localized: "구간 삭제: \(removed.joined(separator: ", "))")) }
        let oldMap = Dictionary(uniqueKeysWithValues: a.sections.map { ($0.id, $0) })
        let edited = b.sections.filter { if let o = oldMap[$0.id] { return o != $0 }; return false }.map(\.name)
        if !edited.isEmpty {
            out.append(String(localized: "구간 바뀜: \(edited.joined(separator: ", "))"))
        } else if a.sections.map(\.id) != b.sections.map(\.id), added.isEmpty, removed.isEmpty {
            out.append(String(localized: "구간 순서 바뀜"))
        }
        if a.swing != b.swing || a.keys != b.keys || a.bass != b.bass || a.humanize != b.humanize || a.effectiveRoom != b.effectiveRoom {
            out.append(String(localized: "연주 스타일 바뀜"))
        }
        if a.effectiveInstruments != b.effectiveInstruments {
            out.append(String(localized: "악기 트랙 바뀜"))
        }
        if a.effectiveClips != b.effectiveClips {
            out.append(String(localized: "MIDI 클립 바뀜"))
        }
        if a.mixer != b.mixer || a.delay != b.delay || a.master != b.master {
            out.append(String(localized: "믹서 설정 바뀜"))
        }
        if a.automation != b.automation {
            out.append(String(localized: "오토메이션 바뀜"))
        }
        return Array(out.prefix(4))
    }

    func checkProposalsNow() {
        if files.changed("beat_proposals.json") {
            reloadProposals(announce: true)
        }
    }

    private func reloadProposals(announce: Bool) {
        if !files.exists("beat_proposals.json") {
            guard !proposals.isEmpty else { return }
            proposals = []
            if previewingProposalID != nil {
                let saved = savedSectionIDBeforePreview
                previewingProposalID = nil
                savedSectionIDBeforePreview = nil
                pendingCrossfade = true
                if let saved, doc.sectionIndex(saved) != nil {
                    selectedSectionID = saved
                } else if doc.sectionIndex(selectedSectionID) == nil {
                    selectedSectionID = doc.sections.first?.id ?? ""
                }
                syncPlayingSection()
                rebuild()
            }
            focusedProposalID = nil
            return
        }
        guard let file = files.read(BeatProposalsFile.self, "beat_proposals.json") else {
            showError(String(localized: "AI 제안 파일을 읽지 못했어요"))
            return
        }
        var seen = Set<String>()
        var next: [BeatProposal] = []
        for p in file.proposals.reversed() {
            let trimmedID = p.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, handledProposals[trimmedID] == nil, seen.insert(trimmedID).inserted else { continue }
            var copy = p
            copy.id = trimmedID
            copy.beat = copy.beat.sanitized(soundBank: soundBank)
            next.append(copy)
        }
        let oldIDs = Set(proposals.map(\.id))
        let arrived = next.filter { !oldIDs.contains($0.id) }
        guard next != proposals else { return }
        proposals = next
        if let pid = previewingProposalID, !next.contains(where: { $0.id == pid }) {
            let saved = savedSectionIDBeforePreview
            previewingProposalID = nil
            savedSectionIDBeforePreview = nil
            pendingCrossfade = true
            if let saved, doc.sectionIndex(saved) != nil {
                selectedSectionID = saved
            } else if doc.sectionIndex(selectedSectionID) == nil {
                selectedSectionID = doc.sections.first?.id ?? ""
            }
            syncPlayingSection()
            rebuild()
        }
        if let firstNew = arrived.first, !isPreviewingProposal {
            focusedProposalID = firstNew.id
        } else if let fid = focusedProposalID, !next.contains(where: { $0.id == fid }) {
            focusedProposalID = next.first?.id
        } else if focusedProposalID == nil {
            focusedProposalID = next.first?.id
        }
        if announce, let firstNew = arrived.first {
            status = String(localized: "AI 비트 제안이 도착했어요: \(firstNew.label)")
        }
    }

    func previewProposal(_ id: String) {
        guard !recordingBusy, let p = proposals.first(where: { $0.id == id }) else { return }
        previewingVibeID = nil
        previewingVibeDoc = nil
        showVibePicker = false
        playSectionWhenReady = nil
        pendingCrossfade = true
        if previewingProposalID == nil { savedSectionIDBeforePreview = selectedSectionID }
        focusedProposalID = id
        previewingProposalID = id
        if p.beat.sectionIndex(selectedSectionID) == nil {
            let curName = doc.sections.first { $0.id == selectedSectionID }?.name
            selectedSectionID = (curName.flatMap { n in p.beat.sections.first { $0.name == n } }
                                 ?? p.beat.sections.first { $0.name == String(localized: "1절") }
                                 ?? p.beat.sections.first)?.id ?? ""
        }
        syncPlayingSection()
        rebuild()
        if previewOnPick, !playing {
            playing = true
            hasPlayed = true
            playWhenReady = true
            syncPlayingSection()
        }
    }

    func stopPreviewingProposal() {
        guard let p = previewingProposal else { return }
        let curName = p.beat.sectionIndex(selectedSectionID).map { p.beat.sections[$0].name }
        previewingProposalID = nil
        playSectionWhenReady = nil
        pendingCrossfade = true
        if let saved = savedSectionIDBeforePreview, doc.sectionIndex(saved) != nil {
            selectedSectionID = saved
        } else if let curName, let match = doc.sections.first(where: { $0.name == curName }) {
            selectedSectionID = match.id
        } else {
            selectedSectionID = doc.sections.first?.id ?? ""
        }
        savedSectionIDBeforePreview = nil
        syncPlayingSection()
        rebuild()
    }

    func toggleProposalAB() {
        if isPreviewingProposal {
            stopPreviewingProposal()
        } else if let p = focusedProposal {
            previewProposal(p.id)
        }
    }

    func applyProposal(_ id: String) {
        guard !recordingBusy, !unreadable, let p = proposals.first(where: { $0.id == id }) else { return }
        let wantedName = p.beat.sectionIndex(selectedSectionID).map { p.beat.sections[$0].name }
        let prevID = selectedSectionID
        previewingProposalID = nil
        savedSectionIDBeforePreview = nil
        previewingVibeID = nil
        previewingVibeDoc = nil
        showVibePicker = false
        pendingCrossfade = true
        change(String(localized: "AI 제안 적용")) { d in
            d = p.mergedAudio(with: d).sanitized(soundBank: soundBank)
        }
        guard flush() else { return }
        if doc.sectionIndex(prevID) != nil {
            selectedSectionID = prevID
        } else if let wantedName, let match = doc.sections.first(where: { $0.name == wantedName }) {
            selectedSectionID = match.id
        } else {
            selectedSectionID = (doc.sections.first { $0.name == String(localized: "1절") } ?? doc.sections.first)?.id ?? ""
        }
        syncPlayingSection()
        preferredVibeID = BeatVibe.matching(doc)?.id
        let recorded = recordHandledProposal(id, outcome: "applied")
        lastActionNote = String(localized: "AI 제안 적용: \(p.label)")
        if recorded {
            status = String(localized: "AI 제안을 적용했어요 (⌘Z로 되돌릴 수 있어요)")
        }
    }

    func dismissProposal(_ id: String) {
        guard let p = proposals.first(where: { $0.id == id }) else { return }
        if previewingProposalID == id { stopPreviewingProposal() }
        if recordHandledProposal(id, outcome: "dismissed") {
            status = String(localized: "AI 제안 닫음: \(p.label)")
        }
    }

    @discardableResult
    private func recordHandledProposal(_ id: String, outcome: String) -> Bool {
        var nextHandled = handledProposals
        nextHandled[id] = outcome
        guard files.write(BeatAppState(schema_version: 1, handled_proposals: nextHandled), "app.json") else {
            showError(String(localized: "제안 처리 기록(app.json)을 저장하지 못했어요"))
            return false
        }
        handledProposals = nextHandled
        proposals.removeAll { $0.id == id }
        if focusedProposalID == id || !(proposals.contains { $0.id == focusedProposalID }) {
            focusedProposalID = proposals.first?.id
        }
        return true
    }

    // MARK: listening

    func togglePlay() {
        if recordingBusy { stopRecording(); return }
        if playing {
            player.pause()
            playing = false
            playWhenReady = false
            playSectionWhenReady = nil
            syncPlayingSection()
        } else {
            playing = true
            hasPlayed = true
            syncPlayingSection()
            if installed == nil { playWhenReady = true; return }   // the first build is still on its way
            applyLoop()
            player.play()
        }
    }

    /// 처음으로: always goes to 0:00 (bar 1), ending a section loop that does not start at 0:00 (as in song mode).
    func goToStart() {
        guard !recordingBusy else { return }
        if looping && selectedIndex != 0 { looping = false }
        playSectionWhenReady = nil
        if let (s, d) = installed {
            player.mixer.seek(0, loop: .some(loopRange(s, d)))
        } else {
            player.mixer.seek(0)
        }
        scrollToStart &+= 1
        tick()
    }

    /// Play from a section's start (clicking it while playing).
    func jump(toSection id: String) {
        guard !recordingBusy else { return }
        selectedSectionID = id
        if let f = start(of: id), let (s, d) = installed {
            playSectionWhenReady = nil
            player.mixer.seek(f, loop: .some(loopRange(s, d)))
            tick()
        } else if playing {
            playSectionWhenReady = id
        } else {
            playSectionWhenReady = nil
        }
    }

    /// Where a section starts in the snapshot playing (found by id: a section just added isn't in it yet).
    private func start(of id: String) -> Int? {
        guard let (s, d) = installed, let i = d.sectionIndex(id), i < s.sectionStarts.count else { return nil }
        return s.sectionStarts[i]
    }

    func toggleLoop() {
        guard !recordingBusy else { return }
        looping.toggle()
        applyLoop()
    }

    func select(_ id: String) {
        guard !recordingBusy else { return }
        selectedSectionID = id
        if looping { applyLoop() }
    }

    private func loopRange(_ s: BeatSnapshot, _ d: BeatDocument) -> Range<Int>? {
        guard looping, let i = d.sectionIndex(selectedSectionID), i + 1 < s.sectionStarts.count else { return nil }
        return s.sectionStarts[i]..<s.sectionStarts[i + 1]
    }

    private func applyLoop() {
        guard let (s, d) = installed else { return }
        player.mixer.setLoop(loopRange(s, d))
    }

    /// 쉽게 만들기: picking a section turns 구간 반복 on and goes to its start, so what is changed is what is heard.
    func selectLooping(_ id: String) {
        guard !recordingBusy else { return }
        if looping, id == selectedSectionID { return }
        looping = true
        jump(toSection: id)
    }

    func toggleSolo(_ row: String) {
        if solo.contains(row) { solo.remove(row) } else { solo.insert(row) }
        applySolo()
    }

    func applySolo() {
        guard !solo.isEmpty else { player.mixer.setHeardRows(nil); return }
        let rows = Set(activeDoc.mixerRowIDs.enumerated().compactMap { solo.contains($1) ? $0 : nil })
        player.mixer.setHeardRows(rows)
    }

    /// A chord as the keys and the bass play it (picking one in the chord lane), at their level in the beat
    /// (the mixer adds the master gain, as for the beat's own notes).
    func audition(_ c: Chord) {
        let held = BeatVoices.frames(0.9)
        let d = activeDoc
        let keys = BeatVoices.keysGain * Self.db(d.keys.gain_db), bass = BeatVoices.bassGain * Self.db(d.bass.gain_db)
        if d.keys.sound == "ep", d.bass.sound == "808" {
            for m in c.voicing { player.audition(BeatVoices.ep(midi: m, held: held, vel: 0.85), gain: keys) }
            player.audition(BeatVoices.bass(midi: c.bassNote, held: held), gain: bass)
            return
        }

        let soundBank = soundBank
        let closeFlag = closeFlag
        buildQueue.async { [weak self] in
            guard !closeFlag.isSet else { return }
            let renderKeys = soundBank.makeRenderer(soundBank.resolve(d.keys.sound), for: .keys)
            let renderBass = soundBank.makeRenderer(soundBank.resolve(d.bass.sound), for: .bass)
            let notes = c.voicing.map { renderKeys($0, held, 0.85) }
            let bassNote = renderBass(c.bassNote, held, 1)
            DispatchQueue.main.async {
                guard let self, !self.closed, !self.playing, self.activeDoc == d else { return }
                for note in notes { self.player.audition(note.voice, gain: keys) }
                self.player.audition(bassNote.voice, gain: bass)
                let warnings = Set((notes + [bassNote]).compactMap(\.warning))
                if !warnings.isEmpty { self.showSoundWarnings(warnings.sorted()) }
            }
        }
    }

    /// A row's sound at its level in the beat (clicking its name, or picking a sound for it).
    func audition(_ track: BeatTrack) {
        let gain = BeatVoices.drumGain(track.sound) * Self.db(track.gain_db)
        if track.sample == nil, abs(track.pitch_semi ?? 0) < 0.01 {
            player.audition(BeatVoices.drum(track.sound), gain: gain)
            return
        }
        let sampleLoader = sampleLoader
        let projectRoot = root
        let closeFlag = closeFlag
        buildQueue.async { [weak self] in
            guard !closeFlag.isSet else { return }
            let voice: VoiceBuffer
            var warning: String?
            if let samplePath = track.sample {
                let res = sampleLoader.load(relativePath: samplePath, in: projectRoot, pitchSemi: track.pitch_semi ?? 0)
                warning = res.warning
                voice = res.voice ?? BeatVoices.drum(track.sound)
            } else {
                voice = BeatSampleLoader.pitchShift(BeatVoices.drum(track.sound), semitones: track.pitch_semi ?? 0)
            }
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                self.player.audition(voice, gain: gain)
                if let warning { self.showSoundWarnings([warning]) }
            }
        }
    }

    static func db(_ d: Double) -> Float { Float(pow(10, d / 20)) }
    var isClosed: Bool { closed }
    func refreshLinkedSong() {
        let resolved = BeatSongBridge.counterpart(doc.linked_song, of: root, kind: "song")
        if linkedSongURL != resolved { linkedSongURL = resolved }
    }

    func linkSong(_ slug: String) -> Bool {
        guard !closed, !unreadable, BeatDocument.safeSlug(slug) != nil else { return false }
        var linked = doc
        linked.linked_song = slug
        linked.updated = ISO.now()
        guard writeBeat(linked) else { return false }
        doc = linked
        rebuild()
        return true
    }
    var recordingPlan: (snap: BeatSnapshot, frame: Int, loop: Range<Int>?)? {
        guard let (snap, d) = installed, d == doc, pendingBuild == nil else { return nil }
        let loop = loopRange(snap, d)
        let barFrames = snap.stepFrames * 16
        let now = player.mixer.renderFrame
        let frame = now >= snap.lengthFrames ? 0 : Int((floor(Double(now) / barFrames + 0.00001) * barFrames).rounded())
        return (snap, loop?.lowerBound ?? frame, loop)
    }

    func startRecordingPlayback(frame: Int, loop: Range<Int>?, midi: Bool = false) {
        playWhenReady = false
        playSectionWhenReady = nil
        player.pause()
        player.mixer.seek(frame, loop: .some(loop))
        playing = true
        hasPlayed = true
        player.play(countInBars: countInBars, recording: !midi, midi: midi)
    }

    func stopRecordingPlayback() {
        player.pause()
        playing = false
        syncPlayingSection()
    }

    // MARK: build, save, clock

    func isPreparingAU(at slot: BeatAUSlot, matching descriptor: AUPluginDescriptor, waitForBuild: Bool) -> Bool {
        switch slot {
        case .instrument(let row):
            return midiLive.route?.row == row && midiLive.route?.au == descriptor.renderIdentity && midiLive.load != nil
        case .insert:
            return waitForBuild && building && descriptor.bypass != true
        }
    }

    private func rebuild() {
        guard !closed, !closeFlag.isSet else { return }
        pendingBuild = activeDoc
        guard !building else { return }
        building = true
        nextBuild()
    }

    private func nextBuild() {
        guard !closed, !closeFlag.isSet, let d = pendingBuild else { building = false; return }
        pendingBuild = nil
        let scheduler = scheduler
        let closeFlag = closeFlag
        buildQueue.async { [weak self] in
            guard !closeFlag.isSet,
                  let snap = scheduler.buildCancellable(d, isCancelled: { closeFlag.isSet }) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                guard !self.closed else { return }
                if self.pendingBuild == nil { self.install(snap, d) }   // a newer beat is coming: skip this one
                self.nextBuild()
            }
        }
    }

    private func install(_ snap: BeatSnapshot, _ d: BeatDocument) {
        let before = installed
        installed = (snap, d)
        if !d.effectiveAudioClips.isEmpty || !audioClipPeaks.isEmpty { audioClipPeaks = snap.clipPeaks }
        var remap: ((Int) -> Int)?
        var retimed = false
        let crossfade = pendingCrossfade
        pendingCrossfade = false
        if let b = before {
            if Self.timeBaseChanged(b, (snap, d)) {
                remap = Self.remap(from: b, to: (snap, d))
            } else {
                retimed = b.doc.swing != d.swing || b.doc.humanize != d.humanize || b.doc.seed != d.seed
            }
        }
        player.mixer.install(snap, remap: remap, loop: .some(loopRange(snap, d)), retimed: retimed, crossfade: crossfade)
        showSoundWarnings(snap.warnings)
        applySolo()
        syncPlayingSection()
        if let secID = playSectionWhenReady {
            playSectionWhenReady = nil
            playWhenReady = false
            if let i = d.sectionIndex(secID), i < snap.sectionStarts.count {
                player.mixer.seek(snap.sectionStarts[i], loop: .some(loopRange(snap, d)))
            }
            if playing && !player.mixer.isActivelyPlaying { player.play() }
            tick()
        } else if playWhenReady {
            playWhenReady = false
            player.play()
        }
        startRecordingWhenReady()
        startMIDIRecordingWhenReady()
        refreshMIDITarget()
        auWindow.liveAUChanged()
    }

    func showError(_ message: String) {
        errorStatus = message
        status = message
    }

    func showSoundWarnings(_ warnings: [String]) {
        guard !exporting, !exportingMIDI, !exportingStems, status != errorStatus else { return }
        let message = warnings.joined(separator: "\n")
        guard !message.isEmpty || status == soundWarning else { return }
        soundWarning = message.isEmpty ? nil : message
        if status != message { status = message }
    }

    func openSoundFontsFolder() {
        do {
            try FileManager.default.createDirectory(at: soundBank.directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(soundBank.directory)
        } catch {
            showError(String(localized: "SoundFont 폴더를 열지 못했어요"))
        }
    }

    /// Whether the play head has to move with an edit: tempo or swing, section lengths, or their order (two
    /// sections of the same length swapped keep every boundary, Codex).
    nonisolated static func timeBaseChanged(_ a: (snap: BeatSnapshot, doc: BeatDocument), _ b: (snap: BeatSnapshot, doc: BeatDocument)) -> Bool {
        a.snap.stepFrames != b.snap.stepFrames || a.snap.sectionStarts != b.snap.sectionStarts
            || a.doc.sections.map(\.id) != b.doc.sections.map(\.id)
    }

    /// The same musical place in a changed beat: the same section (by id) and the same step into it.
    nonisolated static func remap(from a: (snap: BeatSnapshot, doc: BeatDocument), to b: (snap: BeatSnapshot, doc: BeatDocument)) -> (Int) -> Int {
        { frame in
            let starts = a.snap.sectionStarts
            guard let i = starts.lastIndex(where: { $0 <= frame }), i < a.doc.sections.count else {
                return Int((Double(frame) / a.snap.stepFrames * b.snap.stepFrames).rounded())
            }
            let steps = Double(frame - starts[i]) / a.snap.stepFrames
            guard let j = b.doc.sectionIndex(a.doc.sections[i].id) else { return b.snap.sectionStarts[min(i, b.snap.sectionStarts.count - 1)] }
            let maxSteps = Double(b.doc.sections[j].bars * 16)
            return b.snap.sectionStarts[j] + Int((min(steps, maxSteps) * b.snap.stepFrames).rounded())
        }
    }

    private func scheduleSave() {
        guard !unreadable else { return }
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    @discardableResult
    private func save() -> Bool {
        guard !unreadable else { return false }
        let saving = doc
        guard writeBeat(saving) else {
            // still dirty: the edits are only in memory, and the next edit or leaving the beat tries again
            showError(String(localized: "beat.json을 저장하지 못했어요. 편집은 남아 있고 다음 편집 때 다시 저장해요"))
            return false
        }
        isDirty = false
        repairedAtLoad = false
        return true
    }

    /// beat.json now, if there is anything of this app's to write. False when it could not be written (or does not
    /// read: nothing is saved then). `forEngine`: an engine run is about to read the file, so the repairs made when
    /// it was opened are written too, not only edits.
    @discardableResult
    func flush(forEngine: Bool = false) -> Bool {
        saveWork?.cancel()
        saveWork = nil
        guard !unreadable else { return false }
        guard isDirty || (forEngine && repairedAtLoad) else { return true }
        return save()
    }

    nonisolated static func signature(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    /// Writes the beat, never over something it has not seen: when beat.json is not what this app last read or
    /// wrote (another program, a hand edit, a second window), those bytes are first kept beside it as
    /// `beat.conflict-<time>.json`, and the status says so. If that copy cannot be made, nothing is written.
    private func writeBeat(_ d: BeatDocument) -> Bool {
        let data: Data? = pendingMIDIRecordings.isEmpty
            ? ProjectFiles.encoded(d)
            : ProjectFiles.encoded(BeatRecoveryDocument(beat: d, pending_midi_recordings: pendingMIDIRecordings))
        guard let data else { return false }
        var kept: URL?
        if let onDisk = files.data("beat.json") {
            if Self.signature(onDisk) != diskSignature, onDisk != data {
                guard let copy = keepConflictCopy(onDisk) else { return false }
                kept = copy
            }
        } else if files.exists("beat.json") {
            return false   // there, and cannot be read: not written over blind
        }
        guard files.write(data: data, "beat.json") else { return false }
        diskSignature = Self.signature(data)
        pendingMIDIRecordingsOnDisk = !pendingMIDIRecordings.isEmpty
        if let kept {
            lastConflictBackup = kept
            showError(String(localized: "beat.json이 다른 곳에서 바뀌어 있었어요. 그 내용은 \(kept.lastPathComponent)에 남겨 두고 지금 비트를 저장했어요"))
        }
        return true
    }

    private func keepConflictCopy(_ bytes: Data) -> URL? {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let base = "beat.conflict-\(stamp.string(from: Date()))"
        var url = root.appendingPathComponent("\(base).json")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = root.appendingPathComponent("\(base)-\(n).json")
            n += 1
        }
        do {
            try bytes.write(to: url, options: .atomic)
            return url
        } catch {
            NSLog("AfterTake: cannot keep a copy of the changed beat.json: \(error)")
            return nil
        }
    }

    private func tick() {
        if player.mixer.takeEnded() { playing = false }
        updateMIDITransport()
        meterTick.toggle()
        if meterTick, player.capture != nil || recordingBusy || !meters.inputPeaks.isEmpty {
            updateRecordingMeters()
        }
        if let s = installed?.snap {
            if meterTick, detailedMode, editorTab == .mixer, let reading = player.mixer.meterSnapshot(),
               reading.snapshotID == s.id {
                meters.publish(reading, rowIDs: s.rowIDs)
            }
            // playing, the speakers are behind the frame being rendered; stopped, the place is where it stopped
            let state = player.mixer.playbackState()
            var f = state.frame - (playing ? Int(player.latency * BeatMixer.sampleRate) : 0)
            if playing, let l = state.loop, f < l.lowerBound {
                f = state.wrapped ? f + l.count : l.lowerBound
            }
            f = max(0, f)
            let step = Int(Double(f) / s.stepFrames)
            let bar = step / 16, st = step % 16
            if bar != clock.bar { clock.bar = bar }
            if st != clock.step { clock.step = st }
            let wholeSec = floor(Double(f) / BeatMixer.sampleRate)
            if wholeSec != clock.seconds { clock.seconds = wholeSec }
        }
        syncPlayingSection()
        reclaimCount += 1
        if reclaimCount >= 30 {
            reclaimCount = 0
            let freed = player.mixer.reclaim()
            withExtendedLifetime(freed) {}   // released here, on the main thread
            refreshCurrentExport(rehash: false)
            if files.changed("beat_proposals.json") {
                reloadProposals(announce: true)
            }
        }
    }

    // MARK: export

    private func loadExports() {
        let dir = root.appendingPathComponent("bases")
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var hashes: Set<String> = []
        var latest: (url: URL, date: Date)?
        for url in urls where url.pathExtension == "wav" && url.lastPathComponent.hasPrefix("beat-") {
            let sidecar = url.deletingPathExtension().appendingPathExtension("json")
            guard FileManager.default.fileExists(atPath: sidecar.path) else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            hashes.insert(String(name.dropFirst("beat-".count)))
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if latest == nil || date > latest!.date { latest = (url, date) }
        }
        exportedHashes = hashes
        lastExport = latest?.url
    }

    func refreshCurrentExport(rehash: Bool = false) {
        if rehash || docHash.isEmpty {
            let d = doc
            let instSounds = d.effectiveInstruments.map(\.sound)
            let hasSamples = d.tracks.contains { $0.sample != nil } || !d.effectiveAudioClips.isEmpty
            let cachedInsts = hasSamples ? nil : instSounds.compactMap { s in soundBank.cachedFingerprint(for: s).map { (s, $0) } }
            if let kf = soundBank.cachedFingerprint(for: d.keys.sound),
               let bf = soundBank.cachedFingerprint(for: d.bass.sound),
               let cachedInsts, cachedInsts.count == instSounds.count {
                hashGeneration += 1
                docHash = Self.hash(d, keysFingerprint: kf, bassFingerprint: bf,
                                    instrumentFingerprints: Dictionary(cachedInsts, uniquingKeysWith: { a, _ in a }),
                                    sampleFingerprints: [:])
            } else {
                hashGeneration += 1
                let gen = hashGeneration
                let bank = soundBank
                let loader = sampleLoader
                let projectRoot = root
                let closeFlag = closeFlag
                buildQueue.async { [weak self] in
                    guard !closeFlag.isSet else { return }
                    let computed = Self.hash(d, soundBank: bank, sampleLoader: loader, projectRoot: projectRoot)
                    DispatchQueue.main.async {
                        guard let self, !self.closed, self.hashGeneration == gen else { return }
                        self.docHash = computed
                        self.refreshCurrentExport(rehash: false)
                    }
                }
            }
        }
        var next: URL?
        if exportedHashes.contains(docHash) {
            let base = root.appendingPathComponent("bases")
            let wav = base.appendingPathComponent("beat-\(docHash).wav")
            let json = base.appendingPathComponent("beat-\(docHash).json")
            if FileManager.default.fileExists(atPath: wav.path),
               FileManager.default.fileExists(atPath: json.path) {
                next = wav
            }
        }
        if next != currentExportURL { currentExportURL = next }
    }

    var isCurrentExported: Bool { currentExportURL != nil }

    /// 비트 저장: the beat as heard, a 48 kHz 24-bit WAV in bases/, named by the beat's content, with a copy of
    /// the beat it was made from (beat-<hash>.json). The same beat gives the same name and the same samples.
    func exportBase(thenCopyPrompt: Bool = false) {
        guard !exporting, !exportingMIDI, !exportingStems, !unreadable else { return }
        exporting = true
        status = String(localized: "비트 파일 만드는 중…")
        let d = doc
        let soundBank = soundBank
        let sampleLoader = sampleLoader
        let projectRoot = root
        let dir = root.appendingPathComponent("bases")
        buildQueue.async { [weak self] in
            let instruments = (keys: soundBank.resolve(d.keys.sound), bass: soundBank.resolve(d.bass.sound))
            let h = Self.hash(d, soundBank: soundBank, sampleLoader: sampleLoader, projectRoot: projectRoot)
            let name = "beat-" + h
            let snap = BeatScheduler(soundBank: soundBank, projectRoot: projectRoot, sampleLoader: sampleLoader)
                .build(d, instruments: instruments, offline: true)
            var result: URL?
            var failure: Error?
            do {
                let audio = try BeatMixer.renderExport(snap)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let wav = dir.appendingPathComponent(name + ".wav")
                try WAV.write24(wav, interleaved: audio, channels: 2, sampleRate: Int(BeatMixer.sampleRate))
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try enc.encode(d).write(to: dir.appendingPathComponent(name + ".json"), options: .atomic)
                result = wav
            } catch {
                failure = error
                NSLog("AfterTake: beat export failed: \(error)")
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.exporting = false
                if let result {
                    self.exportedHashes.insert(h)
                    self.lastExport = result
                    self.refreshCurrentExport(rehash: true)
                    if thenCopyPrompt {
                        self.copyAIPrompt()
                        return
                    }
                }
                if let result {
                    self.status = String(localized: "비트 파일 저장됨: \(result.lastPathComponent)")
                } else {
                    self.showError((failure as? BeatAUExportError)?.localizedDescription ??
                                   (failure as? BeatAudioExportError)?.localizedDescription ??
                                   String(localized: "비트 파일을 만들지 못했어요"))
                }
            }
        }
    }

    private struct MIDIExport: Decodable { let file: String }

    func exportMIDI() {
        guard !exporting, !exportingMIDI, !exportingStems, !isPreviewingProposal, !unreadable else { return }
        guard let command = Paths.engineCommand(engineDirectory: Paths.engineDir) else {
            showError(AppModel.engineMissingText); return   // a DMG app without its engine: reinstall, never uv
        }
        guard Paths.engineReady else { showError(String(localized: "엔진 폴더를 찾지 못했어요")); return }
        guard flush() else { return }

        exportingMIDI = true
        status = String(localized: "MIDI 파일 만드는 중…")
        let root = URL(fileURLWithPath: root.path, isDirectory: true)
        let environment = Paths.engineEnvironment
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let process = Process()
            process.executableURL = command.executableURL
            process.arguments = command.arguments(["beat-midi", root.path])
            process.environment = environment
            let stdout = Pipe()
            process.standardOutput = stdout
            let result: URL?
            do {
                try process.run()
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0,
                   let output = try? JSONDecoder().decode(MIDIExport.self, from: data), !output.file.isEmpty {
                    result = URL(fileURLWithPath: output.file, relativeTo: root).standardizedFileURL
                } else {
                    NSLog("AfterTake: beat-midi did not return an export file (exit %d)", process.terminationStatus)
                    result = nil
                }
            } catch {
                NSLog("AfterTake: beat-midi failed: %@", error.localizedDescription)
                result = nil
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.exportingMIDI = false
                guard !self.closed else { return }
                if let result {
                    self.status = String(localized: "MIDI 파일 저장됨: \(result.lastPathComponent)")
                    if !AppModel.debugRun { NSWorkspace.shared.activateFileViewerSelecting([result]) }
                } else {
                    self.showError(String(localized: "MIDI 파일을 만들지 못했어요"))
                }
            }
        }
    }

    /// The beat's content (not when it was saved) and the sound's version: 12 hex digits.
    nonisolated static let rendererVersion = 2
    nonisolated static func hash(_ d: BeatDocument, soundBank: BeatSoundBank = .shared,
                                 sampleLoader: BeatSampleLoader = .shared, projectRoot: URL? = nil) -> String {
        let instFP = Dictionary(
            d.effectiveInstruments.map { ($0.sound, soundBank.fingerprint(for: $0.sound)) },
            uniquingKeysWith: { a, _ in a }
        )
        let sampleFP = Dictionary(
            d.tracks.compactMap { t -> (String, String)? in
                guard let s = t.sample else { return nil }
                return (t.id, sampleLoader.fingerprint(relativePath: s, in: projectRoot))
            },
            uniquingKeysWith: { a, _ in a }
        )
        let paths = Set(d.effectiveAudioClips.flatMap(\.mediaPaths))
        let audioFP = paths.sorted().map { path in
            [path, BeatAudioClipLoader.shared.fingerprint(path, in: projectRoot)]
        }
        return hash(d, keysFingerprint: soundBank.fingerprint(for: d.keys.sound),
                    bassFingerprint: soundBank.fingerprint(for: d.bass.sound),
                    instrumentFingerprints: instFP, sampleFingerprints: sampleFP, audioFingerprints: audioFP)
    }

    private nonisolated static func hash(
        _ d: BeatDocument,
        keysFingerprint: String,
        bassFingerprint: String,
        instrumentFingerprints: [String: String],
        sampleFingerprints: [String: String],
        audioFingerprints: [[String]] = []
    ) -> String {
        var d = d
        d.updated = ""
        d.linked_song = nil
        d.midi_mappings = nil
        d.stems_weights_license = nil
        d.sanitizeMixer()
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        enc.userInfo[AUPluginDescriptor.encodeStateDigests] = true
        var data = (try? enc.encode(d)) ?? Data()
        data.append(contentsOf: Array("renderer:\(rendererVersion)".utf8))
        if d.effectiveInstruments.contains(where: { $0.au_instrument.map { $0.bypass != true } ?? false })
            || d.mixer?.values.contains(where: { $0.au_inserts?.contains(where: { $0.bypass != true }) == true }) == true
            || d.master?.au_inserts?.contains(where: { $0.bypass != true }) == true {
            data.append(contentsOf: "|au-renderer:2".utf8)
        }
        // Keep existing WAV names for beats using only the original synths.
        if d.keys.sound != "ep" || d.bass.sound != "808" {
            data.append(contentsOf: "|keys:\(keysFingerprint)|bass:\(bassFingerprint)".utf8)
        }
        if !d.effectiveInstruments.isEmpty {
            let parts = d.effectiveInstruments.map { "\($0.id):\(instrumentFingerprints[$0.sound] ?? "")" }.joined(separator: ",")
            data.append(contentsOf: "|inst:\(parts)".utf8)
        }
        if !sampleFingerprints.isEmpty {
            let parts = sampleFingerprints.keys.sorted().map { "\($0):\(sampleFingerprints[$0]!)" }.joined(separator: ",")
            data.append(contentsOf: "|smp:\(parts)".utf8)
        }
        if !d.effectiveAudioClips.isEmpty, let fingerprints = try? enc.encode(audioFingerprints) {
            data.append(contentsOf: "|audio:".utf8)
            data.append(fingerprints)
        }
        return SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

enum WAV {
    enum WAVError: Error { case invalidFormat, tooLarge }

    static func header24(frames: Int, channels: Int, sampleRate: Int) -> Data {
        header(frames: frames, channels: channels, sampleRate: sampleRate, float: false)
    }

    static func headerFloat32(frames: Int, channels: Int, sampleRate: Int) -> Data {
        header(frames: frames, channels: channels, sampleRate: sampleRate, float: true)
    }

    private static func header(frames: Int, channels: Int, sampleRate: Int, float: Bool) -> Data {
        let bytesPerFrame = channels * (float ? 4 : 3)
        let dataBytes = frames * bytesPerFrame
        let factBytes = float ? 12 : 0
        var h = Data()
        func u32(_ v: Int) { var le = UInt32(v).littleEndian; h.append(Data(bytes: &le, count: 4)) }
        func u16(_ v: Int) { var le = UInt16(v).littleEndian; h.append(Data(bytes: &le, count: 2)) }
        h.append(contentsOf: Array("RIFF".utf8)); u32(36 + factBytes + dataBytes + (dataBytes & 1))
        h.append(contentsOf: Array("WAVE".utf8))
        h.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(float ? 3 : 1); u16(channels); u32(sampleRate)
        u32(sampleRate * bytesPerFrame); u16(bytesPerFrame); u16(float ? 32 : 24)
        if float { h.append(contentsOf: Array("fact".utf8)); u32(4); u32(frames) }
        h.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return h
    }

    /// 24-bit PCM, temp file then rename (the JSON that names it is written after).
    static func write24(_ url: URL, interleaved x: [Float], channels: Int, sampleRate: Int) throws {
        guard channels > 0, sampleRate > 0, x.count % channels == 0 else { throw WAVError.invalidFormat }
        let frames = x.count / channels
        let bytesPerFrame = channels * 3
        let maxDataBytes = Int(UInt32.max) - 37
        guard frames <= maxDataBytes / bytesPerFrame else { throw WAVError.tooLarge }
        let dataBytes = frames * bytesPerFrame
        var h = header24(frames: frames, channels: channels, sampleRate: sampleRate)
        var body = [UInt8](repeating: 0, count: dataBytes)
        for i in 0..<(frames * channels) {
            let v = Int32((max(-1, min(1, Double(x[i]))) * 8_388_607).rounded())
            body[3 * i] = UInt8(truncatingIfNeeded: v)
            body[3 * i + 1] = UInt8(truncatingIfNeeded: v >> 8)
            body[3 * i + 2] = UInt8(truncatingIfNeeded: v >> 16)
        }
        h.append(contentsOf: body)
        if dataBytes & 1 != 0 { h.append(0) }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        do {
            try h.write(to: tmp)
            if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp) } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }
}
