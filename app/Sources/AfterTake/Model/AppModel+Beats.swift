import Foundation

extension AppModel {
    // MARK: beats

    /// A beat opens on its own screen: the song that was open is saved and closed (its player let go).
    @discardableResult
    func openBeat(_ url: URL, title: String, showVibePicker: Bool = false, force: Bool = false,
                  betaNotice: Bool = true) -> Bool {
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
        activePanePage = nil; markDirectSubpageID = nil; lastClosedMarkID = nil; focusedFindingID = nil; hasPlayedCurrentSong = false
        isSelectingMarks = false; selectedMarkIDsForDeletion = []; lastToggledDeletionMarkID = nil; pendingDeleteMarksPrompt = nil
        deletedMark = nil
        checkup = nil; dismissedFindings = []; checkingUp = false; checkupNotice = nil
        peaks = [:]; spectrograms = [:]; loadedSlots = []; loadingSlots = [:]; loadedFiles = [:]; slotCandidate = [:]
        reads = [:]; pendingSpectrogramPaths.removeAll(); analysed = [:]
        spareLoadingID = nil; spareListen = nil; archived = []
        resetFolds()
        renderWork.values.forEach { $0.cancel() }; renderWork = [:]
        master = nil; masterWork = nil; lastExport = nil; codec = nil; codecPartner = nil
        tempo = nil; analyzingBeats = false; splittingStems = false; localSplitMode = nil; localModelSplitRunning = false; importingMIDI = false
        renderingMarkID = nil; renderingJobID = nil; renderAgain = []; renderAfterStop = []; autoListen = nil
        undoManager?.removeAllActions(withTarget: self)   // the song's steps don't undo in a beat
        staleChosenMarks = []; strengthBaselines = [:]; renderGeneration = [:]; renderFailed = [:]; markDragStart = [:]; showSaveSheet = false
        padShortLoop = true; userDisabledLoop = false; autoCheckupTriedRoot = nil
        syncCanUndo()
        beat?.close(force: true)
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
        noteBeatScreenOpened(betaNotice: betaNotice)
        return true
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
    func newBeat(title: String, template: BeatDocument.Template = .boomBap, showVibePicker: Bool = false,
                 betaAcknowledged: Bool = false) {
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
                    self.openBeat(url, title: title, showVibePicker: showVibePicker, betaNotice: !betaAcknowledged)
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
                                              kind: .retryNewBeat(title: title, template: template, showVibePicker: showVibePicker,
                                                                  betaAcknowledged: betaAcknowledged))]
                )
            }
        }
    }
}
