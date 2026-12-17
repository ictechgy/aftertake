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
    static func isUVMissing(_ text: String) -> Bool {
        text.contains(String(localized: "uv를 찾지 못했어요")) || text.contains(String(localized: "엔진 폴더를 찾지 못했어요"))
    }

    func presentUVMissingError(detail: String? = nil) {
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
        }
        projectJobIDs.removeAll()
    }

    private func updateJobDetail(_ id: UUID, _ line: String) {
        guard let i = activeJobs.firstIndex(where: { $0.id == id }) else { return }
        if activeJobs[i].detail != line { activeJobs[i].detail = line }
    }

    func launchEngineJob(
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
                let maxAccBytes = 1_048_576
                let maxLineBytes = 65_536
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    acc.append(chunk)
                    if acc.count > maxAccBytes {
                        acc.removeFirst(acc.count - maxAccBytes)
                    }
                    if args.contains("--json") || args.contains("--preview") { continue }
                    lineBuf.append(chunk)
                    if lineBuf.count > maxLineBytes {
                        lineBuf.removeFirst(lineBuf.count - maxLineBytes)
                    }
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
}
