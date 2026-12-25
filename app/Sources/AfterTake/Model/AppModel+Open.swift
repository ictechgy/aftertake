import AppKit
import Foundation

extension AppModel {
    // MARK: open

    private struct ProjectKind: Decodable {
        var kind: String?
        var title: String?
    }

    @discardableResult
    func open(_ url: URL, force: Bool = false) -> Bool {
        // the new song is read first: one that cannot be opened leaves the song on screen as it was (still playing,
        // its session still saying open, its 0.5 s check still taking AI marks)
        let f = ProjectFiles(root: url)
        if let k = f.read(ProjectKind.self, "project.json"), k.kind == "beat" {
            return openBeat(url, title: k.title ?? url.lastPathComponent, force: force)
        }
        guard let m = f.read(ProjectMeta.self, "project.json") else {
            let msg = String(localized: "프로젝트를 열 수 없어요: \(url.lastPathComponent)")
            presentError(title: String(localized: "프로젝트를 열지 못했어요"), summary: msg)
            return false
        }
        if !force, files != nil || beat != nil {
            guard flush() else {
                presentUnsavedLeaveError()
                return false
            }
        }
        navigationGeneration &+= 1
        dismissError()
        cancelProjectJobs()
        if force {
            sessionWork?.cancel()
            marksWork?.cancel()
            if files != nil { writeSession(open: false) }
        }
        beat?.close(force: true)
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
        activePanePage = nil; markDirectSubpageID = nil; lastClosedMarkID = nil; focusedFindingID = nil; hasPlayedCurrentSong = false
        isSelectingMarks = false; selectedMarkIDsForDeletion = []; lastToggledDeletionMarkID = nil; pendingDeleteMarksPrompt = nil
        // a deleted marker belongs to the project it came from: never bring it back into another one
        let another = url != shownRoot
        if another {
            deletedMark = nil; undoManager?.removeAllActions(withTarget: self); analysed = [:]
            padShortLoop = true; userDisabledLoop = false; autoCheckupTriedRoot = nil
        }
        shownRoot = url
        staleChosenMarks = []; strengthBaselines = [:]; renderGeneration = [:]; renderFailed = [:]; markDragStart = [:]; showSaveSheet = false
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
        checkup = nil; dismissedFindings = []; checkingUp = false; checkupNotice = nil
        stems = nil; loadedStems = []; stemPeaks = [:]; stemFiles = [:]; soloStems = []; mutedStems = []
        splittingStems = false; localSplitMode = nil; localModelSplitRunning = false; importingMIDI = false
        melody = nil; notePart = nil; pickedNote = nil
        if another { resetFolds() }
        tempo = nil; analyzingBeats = false
        master = nil; masterSettings = MasterSettings(); masterWork = nil; lastExport = nil
        codec = nil; codecPartner = nil
        adHocLoopRange = nil
        // a render of the previous project finishing later is ignored (files !== f); start clean here
        renderingMarkID = nil; renderingJobID = nil; renderAgain = []; renderAfterStop = []; autoListen = nil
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
        return true
    }

    func openLastOrFirst() {
        let projects = Paths.projectsRoot
        DispatchQueue.global(qos: .utility).async { BeatSongBridge.sweepStaleStages(in: projects) }
        projectList = Paths.listProjects()
        knownProjects = Set(projectList.map(\.path))
        seededKnownProjects = true
        if !Self.debugRun { startProjectWatch() }
        #if DEBUG || AFTERTAKE_TESTHOOKS
        if let debug = ProcessInfo.processInfo.environment["AFTERTAKE_OPEN"] {   // debug: open this folder, remember nothing
            let last = UserDefaults.standard.string(forKey: "lastProject")
            open(URL(fileURLWithPath: debug))
            UserDefaults.standard.set(last, forKey: "lastProject")
            return
        }
        #endif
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

    func loadRecentSummaries(for urls: [URL], invalidate: URL? = nil) {
        if let invalidate { projectSummaryCache.invalidate(invalidate) }
        let visible = urls
        let visibleKeys = Set(visible.map(\.standardizedFileURL))
        recentSummaries = recentSummaries.filter { visibleKeys.contains($0.key) }
        recentSummaryTask?.cancel()
        guard !visible.isEmpty else { return }
        let cache = projectSummaryCache
        recentSummaryTask = Task.detached(priority: .utility) { [weak self] in
            var loaded: [URL: ProjectListSummary] = [:]
            for url in visible {
                if Task.isCancelled { return }
                let key = url.standardizedFileURL
                loaded[key] = cache.summary(for: url)
            }
            let snapshot = loaded
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                if self.recentSummaries != snapshot {
                    self.recentSummaries = snapshot
                }
            }
        }
    }

    func dismissIncomingProject() {
        incomingProject = incomingQueue.isEmpty ? nil : incomingQueue.removeFirst()
    }
}
