import Foundation

extension AppModel {
    // MARK: environment, MCP state, jobs, and errors

    private struct MCPStateFile: Decodable {
        var schema_version: Int?
        var last_seen: String?
        var last_tool: String?
        var profile: String?
        var project_requests_seen: [String: String]?
    }

    /// How long after the AI last used a tool it still counts as connected.
    static let mcpConnectedWindow: TimeInterval = 1800

    /// Connected while the AI was seen within `mcpConnectedWindow`, else seen before.
    static func mcpConnectionStatus(lastSeen: Date, profile: String?, now: Date = Date()) -> MCPConnectionStatus {
        now.timeIntervalSince(lastSeen) <= mcpConnectedWindow
            ? .connected(lastSeen: lastSeen, profile: profile)
            : .seenBefore(lastSeen: lastSeen, profile: profile)
    }

    func refreshEnvironmentStatus(force: Bool = false, mcpURL: URL = Paths.mcpStateURL, now: Date = Date()) {
        let uv = Paths.uv
        if engineUVPath != uv { engineUVPath = uv }
        let dirOK = FileManager.default.fileExists(atPath: engineDirectory.appendingPathComponent("pyproject.toml").path)
        if engineDirPresent != dirOK { engineDirPresent = dirOK }
        let bundled = Paths.engineBundled
        if engineBundled != bundled { engineBundled = bundled }

        let stamp = ProjectFiles.stamp(at: mcpURL)
        guard force || stamp != lastMCPStamp else {
            // the file did not change, but time did: "AI 연결됨" turns into seen before 30 minutes after it
            if case .connected(let seen, let profile) = mcpStatus {
                let next = Self.mcpConnectionStatus(lastSeen: seen, profile: profile, now: now)
                if mcpStatus != next { mcpStatus = next }
            }
            return
        }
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
        let nextStatus = Self.mcpConnectionStatus(lastSeen: seenDate, profile: state.profile, now: now)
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

    /// The engine could not be started at all (no uv, no engine folder, or a DMG install's engine damaged): its own
    /// error is already up.
    static func isUVMissing(_ text: String) -> Bool {
        text.contains(String(localized: "uv를 찾지 못했어요")) || text.contains(String(localized: "엔진 폴더를 찾지 못했어요"))
            || text.contains(String(localized: "내장 엔진이 손상됐어요"))
    }

    /// What the engine's runner reports when there is nothing to run: uv is missing (a source build), or the DMG
    /// install's own engine is (reinstalling is the only fix).
    static var engineMissingText: String {
        Paths.bundledEngineBroken ? String(localized: "내장 엔진이 손상됐어요") : String(localized: "uv를 찾지 못했어요")
    }

    /// A DMG install whose engine is missing or damaged: reinstall from the DMG (never uv, which it does not use).
    func presentReinstallError(detail: String? = nil) {
        let msg = String(localized: "내장 엔진이 손상됐어요")
        presentError(
            title: String(localized: "앱의 내장 엔진을 찾지 못했어요"),
            summary: String(localized: "AfterTake 안의 오디오 처리 엔진이 없거나 손상됐어요. 응용 프로그램 폴더의 AfterTake를 지우고 DMG에서 앱을 다시 설치하세요. 곡과 프로젝트는 그대로 남아요."),
            detail: detail,
            actions: [AppError.Action(label: String(localized: "설치 및 연결 안내"), primary: true, kind: .openSetupGuide)]
        )
        suppressToastForStatus = msg
        status = msg
    }

    func presentUVMissingError(detail: String? = nil) {
        if Paths.bundledEngineBroken {
            presentReinstallError(detail: detail)
            return
        }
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
    func presentEngineMissingError() {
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
        case .retryNewBeat(let title, let template, let showVibePicker, let betaAcknowledged):
            newBeat(title: title, template: template, showVibePicker: showVibePicker, betaAcknowledged: betaAcknowledged)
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
        case .retryExport(let dir, let daw, let format, let allowStale):
            exportMaster(to: dir, exportDAW: daw, exportFormat: format, allowStale: allowStale)
        case .remakeStaleFixes:
            remakeStaleChosenFixes()
        case .retryCodec:
            buildCodec()
        case .openSetupGuide:
            refreshEnvironmentStatus(force: true)
            showSetupGuide = true
        case .discardAudioRecordingFailure:
            beat?.discardAudioRecordingFailure()
        case .rebindMissingPendingMIDIToKeys(let ids):
            _ = beat?.rebindMissingPendingMIDITracksToKeys(ids: ids)
        case .discardPendingMIDIRecordings(let ids, let missingTrackOnly):
            beat?.discardPendingMIDIRecordings(ids: ids, missingTrackOnly: missingTrackOnly)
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                if let active = self?.runningProcesses[id], active === p, active.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    func cancelProjectJobs() {
        showReleaseChecklist = false
        vocalRetakeMark = nil
        for id in projectJobIDs {
            cancelledJobIDs.insert(id)
            if let p = runningProcesses[id], p.isRunning {
                p.terminate()
            }
            activeJobs.removeAll { $0.id == id }
            activeStemEstimateLabels.removeValue(forKey: id)
            if stemProgressTiming?.jobID == id { stemProgressTiming = nil }
        }
        projectJobIDs.removeAll()
    }

    /// Filters out third-party library warnings (such as Hugging Face Hub notices) so they never overwrite job progress.
    nonisolated static func isLibraryWarningLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if trimmed.hasPrefix("Warning:") || trimmed.contains("Warning:") { return true }
        if trimmed.contains("HF_TOKEN") || trimmed.contains("unauthenticated requests to the HF Hub") { return true }
        if trimmed.hasPrefix("Traceback") || trimmed.contains("UserWarning:") || trimmed.contains("FutureWarning:") { return true }
        return false
    }

    private func updateJobDetail(_ id: UUID, _ line: String) {
        guard let i = activeJobs.firstIndex(where: { $0.id == id }) else { return }
        if activeJobs[i].detail != line {
            activeJobs[i].detail = line
            if activeJobs[i].kind == .stems && !cancelledJobIDs.contains(id) {
                observeStemJobProgress(jobID: id, detail: line)
            }
        }
    }

    @discardableResult
    func launchEngineJob(
        kind: AppJob.Kind,
        title: String,
        initialDetail: String? = nil,
        initialEstimateHint: String? = nil,
        args: [String],
        extraEnv: [String: String] = [:],
        cancellable: Bool = true,
        in projectFiles: ProjectFiles? = nil,
        done: @escaping (_ ok: Bool, _ cancelled: Bool, _ text: String) -> Void
    ) -> Bool {
        refreshEnvironmentStatus(force: false)
        guard let command = engineCommand else {
            presentUVMissingError()
            done(false, false, "✗ " + Self.engineMissingText)
            return false
        }
        guard command.isBundled || engineDirPresent else {
            presentEngineMissingError()
            done(false, false, "✗ " + String(localized: "엔진 폴더를 찾지 못했어요"))
            return false
        }
        dismissError()
        let jobID = UUID()
        activeJobs.append(AppJob(id: jobID, kind: kind, title: title, detail: initialDetail, cancellable: cancellable))
        if kind == .stems {
            if let initialEstimateHint {
                activeStemEstimateLabels[jobID] = initialEstimateHint
            }
            observeStemJobProgress(jobID: jobID, detail: initialDetail)
        }
        if projectFiles != nil { projectJobIDs.insert(jobID) }

        let p = Process()
        p.executableURL = command.executableURL
        p.arguments = command.arguments(args)
        var env = Paths.engineEnvironment
        for (k, v) in extraEnv { env[k] = v }
        p.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        runningProcesses[jobID] = p

        let structuredOutput = args.contains("--json") || args.contains("--preview")
        work.async { [weak self] in
            var ok = false
            var outAcc = Data()
            var errAcc = Data()
            var launchError: String?
            let maxOutBytes = 1_048_576
            let maxErrBytes = 524_288
            let maxLineBytes = 65_536

            let group = DispatchGroup()
            do {
                try p.run()
                DispatchQueue.main.async { [weak self] in
                    if let self, self.cancelledJobIDs.contains(jobID), p.isRunning { p.terminate() }
                }

                // Drain stderr concurrently into errAcc only (never into live progress banner).
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    defer { group.leave() }
                    let errHandle = errPipe.fileHandleForReading
                    while true {
                        let chunk = errHandle.availableData
                        if chunk.isEmpty { break }
                        errAcc.append(chunk)
                        if errAcc.count > maxErrBytes {
                            errAcc.removeFirst(errAcc.count - maxErrBytes)
                        }
                    }
                }

                // Drain stdout and emit filtered live progress lines.
                let outHandle = outPipe.fileHandleForReading
                var lineBuf = Data()
                func emitLine(_ data: Data) {
                    guard let raw = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                          !raw.isEmpty,
                          !raw.hasPrefix("프로젝트: "),
                          !raw.hasPrefix("내보냄: "),
                          !Self.isLibraryWarningLine(raw) else { return }
                    let display = raw.hasPrefix("✗ ") ? String(raw.dropFirst(2)) : raw
                    DispatchQueue.main.async { [weak self] in
                        self?.updateJobDetail(jobID, display)
                    }
                }

                while true {
                    let chunk = outHandle.availableData
                    if chunk.isEmpty { break }
                    outAcc.append(chunk)
                    if outAcc.count > maxOutBytes {
                        outAcc.removeFirst(outAcc.count - maxOutBytes)
                    }
                    if structuredOutput { continue }
                    lineBuf.append(chunk)
                    if lineBuf.count > maxLineBytes {
                        lineBuf.removeFirst(lineBuf.count - maxLineBytes)
                    }
                    while let idx = lineBuf.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                        let lineData = lineBuf.prefix(upTo: idx)
                        lineBuf.removeSubrange(...idx)
                        emitLine(lineData)
                    }
                }
                if !structuredOutput && !lineBuf.isEmpty {
                    emitLine(lineBuf)
                }
                group.wait()
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {
                launchError = String(localized: "✗ 실행 실패: \(error.localizedDescription)")
            }

            let outText = String(data: outAcc, encoding: .utf8) ?? ""
            let errText = String(data: errAcc, encoding: .utf8) ?? ""
            let text: String = {
                if let launchError { return launchError }
                if structuredOutput && ok { return outText }
                if errText.isEmpty { return outText }
                if outText.isEmpty { return errText }
                return outText + "\n" + errText
            }()
            DispatchQueue.main.async {
                guard let self else { return }
                self.runningProcesses.removeValue(forKey: jobID)
                self.projectJobIDs.remove(jobID)
                self.activeJobs.removeAll { $0.id == jobID }
                self.activeStemEstimateLabels.removeValue(forKey: jobID)
                if self.stemProgressTiming?.jobID == jobID { self.stemProgressTiming = nil }
                let cancelled = self.cancelledJobIDs.remove(jobID) != nil
                if let projectFiles, self.files !== projectFiles, self.beat?.files !== projectFiles { return }
                done(ok && !cancelled, cancelled, text)
            }
        }
        return true
    }
}
