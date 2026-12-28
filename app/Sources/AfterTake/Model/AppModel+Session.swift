import Foundation

extension AppModel {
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
    func writeSession(open: Bool = true) {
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

    var hasUnsavedEdits: Bool {
        (files != nil && (marksDirty || marks != marksOnDisk))
            || beat?.isDirty == true
            || beat?.recordingBusy == true
            || beat?.hasPendingRecordingFailure == true
    }

    /// On quit and on leaving the project for another: cancel the debounced writes and write the current state now.
    @discardableResult
    func flush(closingSession: Bool = true) -> Bool {
        var ok = true
        if let b = beat {
            if b.recordingBusy, !b.stopRecording(synchronously: true) { ok = false }
            if !b.retryPendingRecordingCommit() { ok = false }
            if b.isDirty, !b.flush() { ok = false }
        }
        if closingSession {
            sessionWork?.cancel()
        }
        if files != nil {
            if !closingSession && marksUnreadable {
                ok = false
            }
            // only what changed here is written. With nothing changed marks.json is left alone: what another program
            // (or the phone, or a newer app) put there is never replaced by this app's unchanged copy.
            if marksDirty || marks != marksOnDisk {
                if !writeMarks() { ok = false }
            } else {
                marksWork?.cancel()
                let broke = marksBrokeUnseen()   // nothing to write, but a file that broke meanwhile is still noticed here
                if !closingSession && (broke || marksUnreadable) { ok = false }
            }
            if ok && closingSession {
                writeSession(open: false)
            }
        }
        return ok
    }

    @discardableResult
    func saveRecoveryCopy(to url: URL) -> Bool {
        if let b = beat, b.isDirty || b.hasPendingRecordingFailure {
            let data: Data?
            if !b.pendingMIDIRecordings.isEmpty {
                data = ProjectFiles.encoded(BeatRecoveryDocument(beat: b.doc, pending_midi_recordings: b.pendingMIDIRecordings))
            } else {
                data = ProjectFiles.encoded(b.doc)
            }
            guard let data else { return false }
            return (try? data.write(to: url, options: .atomic)) != nil
        }
        if files != nil {
            let file = MarksFile(marks: marks, taken_ai_marks: takenAIMarks.isEmpty ? nil : takenAIMarks)
            guard let data = ProjectFiles.encoded(file) else { return false }
            return (try? data.write(to: url, options: .atomic)) != nil
        }
        return false
    }

    func presentUnsavedLeaveError() {
        if let b = beat, b.hasPendingRecordingFailure {
            var actions: [AppError.Action] = []
            if b.audioRecordingCommitFailed {
                actions.append(AppError.Action(
                    label: String(localized: "실패한 오디오 녹음 무시"),
                    primary: false,
                    kind: .discardAudioRecordingFailure
                ))
            }
            if !b.pendingMIDIRecordings.isEmpty {
                let allPendingIDs = b.pendingMIDIRecordings.map(\.clip.id)
                let missingIDs = b.missingTrackPendingMIDIIDs
                if !missingIDs.isEmpty {
                    actions.append(AppError.Action(
                        label: String(localized: "건반 트랙으로 옮겨 반영"),
                        primary: true,
                        kind: .rebindMissingPendingMIDIToKeys(missingIDs)
                    ))
                }
                if !missingIDs.isEmpty && missingIDs.count < allPendingIDs.count {
                    actions.append(AppError.Action(
                        label: String(localized: "누락 트랙 MIDI 녹음 폐기"),
                        primary: false,
                        kind: .discardPendingMIDIRecordings(missingIDs, missingTrackOnly: true)
                    ))
                    actions.append(AppError.Action(
                        label: String(localized: "대기 중인 MIDI 녹음 모두 폐기"),
                        primary: false,
                        kind: .discardPendingMIDIRecordings(allPendingIDs, missingTrackOnly: false)
                    ))
                } else {
                    actions.append(AppError.Action(
                        label: String(localized: "대기 중인 MIDI 녹음 폐기"),
                        primary: false,
                        kind: .discardPendingMIDIRecordings(allPendingIDs, missingTrackOnly: false)
                    ))
                }
            }
            if b.audioRecordingCommitFailed && !b.pendingMIDIRecordings.isEmpty {
                presentError(
                    title: String(localized: "녹음을 저장하지 못했어요"),
                    summary: String(localized: "대기 중인 MIDI 녹음 \(b.pendingMIDIRecordings.count)건은 복구 사본에 함께 저장되지만, 실패한 오디오 녹음은 복구 가능한 오디오 파일이 없어 문서 사본에 포함되지 않아요."),
                    actions: actions
                )
            } else if b.audioRecordingCommitFailed {
                presentError(
                    title: String(localized: "오디오 녹음을 저장하지 못했어요"),
                    summary: String(localized: "실패한 오디오 녹음은 복구 가능한 오디오 파일이 없어 문서 사본에 포함되지 않아요. 무시하고 닫거나 문서를 별도로 저장할 수 있어요."),
                    actions: actions
                )
            } else if !b.missingTrackPendingMIDIIDs.isEmpty {
                let allCount = b.pendingMIDIRecordings.count
                let missingCount = b.missingTrackPendingMIDIIDs.count
                let summary = missingCount < allCount
                    ? String(localized: "대기 중인 MIDI 녹음 \(allCount)건 중 \(missingCount)건의 대상 트랙이 없어졌어요. 누락된 녹음을 건반 트랙으로 옮겨 반영하거나 폐기하고, 필요하면 복구 사본을 저장하세요.")
                    : String(localized: "대기 중인 MIDI 녹음 \(allCount)건의 대상 트랙이 없어졌어요. 건반 트랙으로 옮겨 반영하거나 폐기하고, 필요하면 복구 사본을 저장하세요.")
                presentError(
                    title: String(localized: "MIDI 녹음을 아직 반영하지 못했어요"),
                    summary: summary,
                    actions: actions
                )
            } else {
                presentError(
                    title: String(localized: "MIDI 녹음을 아직 반영하지 못했어요"),
                    summary: String(localized: "대기 중인 MIDI 녹음 \(b.pendingMIDIRecordings.count)건이 있어요. 클립 자리를 비우거나 삭제한 트랙을 되돌린 뒤 다시 시도하고, 필요하면 복구 사본을 저장하세요."),
                    actions: actions
                )
            }
            return
        }
        presentError(
            title: String(localized: "편집 내용을 저장하지 못했어요"),
            summary: String(localized: "변경 사항이 아직 저장되지 않아 화면을 닫지 않았어요. 저장 권한을 확인한 뒤 다시 시도하거나 복구 사본을 저장하세요.")
        )
    }

    /// 곡 목록 (2026-12-13): the song or beat on screen is saved and let go, and the start screen comes back with the
    /// recent work on it. Nothing is lost: opening it again brings back every marker and fixed version. The last
    /// project is still remembered, so the next launch opens it as before.
    @discardableResult
    func closeProject(force: Bool = false) -> Bool {
        guard root != nil else { return true }
        if !force, files != nil || beat != nil {
            guard flush() else {
                presentUnsavedLeaveError()
                return false
            }
        }
        let closingRoot = root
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
        selection = nil; selectedMarkID = nil; cursor = 0; activeSlot = 0; lastHeard = nil; slotOwner = nil
        adHocLoopRange = nil
        activePanePage = nil; markDirectSubpageID = nil; lastClosedMarkID = nil; focusedFindingID = nil; hasPlayedCurrentSong = false
        isSelectingMarks = false; selectedMarkIDsForDeletion = []; lastToggledDeletionMarkID = nil; pendingDeleteMarksPrompt = nil
        deletedMark = nil
        peaks = [:]; spectrograms = [:]; loadedSlots = []; loadingSlots = [:]; loadedFiles = [:]; slotCandidate = [:]
        reads = [:]; pendingSpectrogramPaths.removeAll(); analysed = [:]
        spareLoadingID = nil; spareListen = nil; archived = []
        renderWork.values.forEach { $0.cancel() }; renderWork = [:]
        hearingRemoved = false; bandSolo = false; selectionBand = nil
        searches = []; dismissedSuggestions = []; searchingMarkID = nil
        donorSearches = []; searchingDonorsMarkID = nil
        checkup = nil; dismissedFindings = []; checkingUp = false; checkupNotice = nil
        stems = nil; loadedStems = []; stemPeaks = [:]; stemFiles = [:]; soloStems = []; mutedStems = []
        melody = nil; notePart = nil; pickedNote = nil
        resetFolds()
        master = nil; masterWork = nil; lastExport = nil; codec = nil; codecPartner = nil
        tempo = nil; analyzingBeats = false; splittingStems = false; localSplitMode = nil; localModelSplitRunning = false; importingMIDI = false
        renderingMarkID = nil; renderingJobID = nil; renderAgain = []; renderAfterStop = []; autoListen = nil
        undoManager?.removeAllActions(withTarget: self)
        staleChosenMarks = []; strengthBaselines = [:]; renderGeneration = [:]; renderFailed = [:]; markDragStart = [:]; showSaveSheet = false
        padShortLoop = true; userDisabledLoop = false; autoCheckupTriedRoot = nil
        syncCanUndo()
        beat?.close(force: true)
        beat = nil
        root = nil
        shownRoot = nil
        clock.time = 0
        projectList = Paths.listProjects()
        loadRecentSummaries(for: projectList, invalidate: closingRoot)
        status = ""
        linkServer?.broadcastChange(slug: nil)
        return true
    }
}
