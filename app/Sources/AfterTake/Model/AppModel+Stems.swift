import AppKit
import Foundation

extension AppModel {
    // MARK: 악기별 소리

    /// The player's stem index of a part (its place among the parts that have audio).
    func stemIndex(_ part: String) -> Int? {
        guard let i = stems?.present.firstIndex(where: { $0.part == part }), i < Player.stemCount else { return nil }
        return i
    }

    func reloadStems() {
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
        strengthBaselines.removeValue(forKey: markID)
        updateMark(markID) { $0.stem = part }
        if cards(for: m).contains(where: \.isActive) { scheduleRender(markID) }
    }

    /// The sentence to give an AI so it makes the stems through Suno (the app never calls Suno itself).
    func stemsRequestText(mode: String) -> String {
        let slug = root?.lastPathComponent ?? ""
        let what = mode == "twelve" ? String(localized: "12트랙(보컬, 코러스, 드럼, 베이스, 기타, 건반 등)") : String(localized: "보컬·반주 2트랙")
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
        let jobTitle: String = switch mode {
        case "vocals": String(localized: "목소리와 반주 나누는 중…")
        case "4stems": String(localized: "로컬 4스템 나누는 중…")
        case "6stems": String(localized: "로컬 6스템 나누는 중…")
        default: String(localized: "로컬 스템 나누는 중…")
        }
        localModelSplitRunning = true
        localSplitMode = mode
        let estimate = stemTimeEstimate(for: .fromLocalMode(mode, fourStemModel: chosenFour), quality: quality)
        launchEngineJob(
            kind: .stems,
            title: jobTitle,
            initialDetail: String(localized: "처음 실행할 때는 모델을 내려받아 시간이 조금 걸릴 수 있어요"),
            initialEstimateHint: estimate.hudInitialHintText,
            args: args,
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.splittingStems = false
            self.localModelSplitRunning = false
            self.localSplitMode = nil
            self.reloadStems(); self.reloadMelody()
            if cancelled {
                self.status = String(localized: "스템 분리를 취소했어요")
            } else if ok {
                self.revealStemsAfterSplit()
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
    static func missingStemRuntime(_ text: String, bundledRelease: Bool = Paths.isBundledRelease) -> String? {
        let missingMLX = text.contains("ml-mlx") || text.contains("No module named 'mlx")
            || text.contains("No module named 'demucs_mlx")
        let missingONNX = text.contains("ml-onnx") || text.contains("ml-win") || text.contains("No module named 'onnxruntime")
        // the DMG's engine carries both, or was built without them: uv sync means nothing to it
        if bundledRelease, missingMLX || missingONNX {
            return String(localized: "로컬 분리에 필요한 AI 모듈이 앱의 내장 엔진에 없어요. DMG에서 AfterTake를 다시 설치해 주세요")
        }
        if missingMLX {
            return String(localized: "로컬 분리에 필요한 MLX 모듈이 없어요. engine에서 uv sync --extra ml-mlx 후 다시 해 주세요")
        }
        if missingONNX {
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

    func reloadCustomStemRunners() {
        do {
            customStemRunners = try CustomStemRunnerStore.load(from: Paths.stemRunnersURL)
            customStemRunnersError = nil
        } catch {
            customStemRunners = []
            customStemRunnersError = error.localizedDescription
        }
    }

    /// `deformerGuide`: opened from 12스템 외부 러너 설정 (DeFormer 등)…, the sheet starts with the DeFormer steps.
    /// The sheet's own onAppear reads the registry and asks the engine for the catalog (once, not twice).
    func presentCustomStemRunners(deformerGuide: Bool = false) {
        customStemRunnersDeFormerGuide = deformerGuide
        showingCustomStemRunnersSheet = true
    }

    private struct ManagedRunnerListDoc: Decodable {
        var runners: [ManagedStemRunnerStatus]
    }

    private var managedRunnerEnv: [String: String] {
        var env = Paths.engineEnvironment
        env["AFTERTAKE_STEM_RUNNERS"] = Paths.stemRunnersURL.path
        if !Self.allowNonCommercialRunnerInstall {
            env["AFTERTAKE_DISABLE_NC_RUNNER_INSTALL"] = "1"
        }
        return env
    }

    func refreshManagedStemRunners() {
        refreshEnvironmentStatus(force: false)
        managedRunnerListGeneration += 1
        let generation = managedRunnerListGeneration
        guard let command = engineCommand, command.isBundled || engineDirPresent else {
            managedStemRunners = []
            loadingManagedRunners = false
            return
        }
        loadingManagedRunners = true
        let env = managedRunnerEnv
        work.async { [weak self] in
            let p = Process()
            p.executableURL = command.executableURL
            p.arguments = command.arguments(["stems-runner-list", "--json"])
            p.environment = env
            let outPipe = Pipe()
            let errPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            var list: [ManagedStemRunnerStatus] = []
            var errMsg: String?
            do {
                try p.run()
                // stderr drains beside stdout: a chatty engine can never fill one pipe while the other is read
                var errData = Data()
                let errDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .utility).async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    errDone.signal()
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                errDone.wait()
                p.waitUntilExit()
                if p.terminationStatus == 0 {
                    list = (try? JSONDecoder().decode(ManagedRunnerListDoc.self, from: outData))?.runners ?? []
                } else {
                    errMsg = Self.lastError(String(data: errData, encoding: .utf8) ?? "")
                }
            } catch {
                errMsg = error.localizedDescription
            }
            DispatchQueue.main.async {
                // a newer list was asked for meanwhile (an install finished, 새로고침): this answer is out of date
                guard let self, generation == self.managedRunnerListGeneration else { return }
                self.loadingManagedRunners = false
                self.managedStemRunners = list
                if let errMsg, !errMsg.isEmpty, self.installingRunnerID == nil {
                    self.runnerInstallError = errMsg
                }
            }
        }
    }

    /// Install, or repair a partial install of, a managed runner. A research-only or non-commercial one (DeFormer,
    /// the Demucs CLI) needs `acceptNonCommercial` from the consent dialog.
    func installManagedStemRunner(_ runner: ManagedStemRunnerStatus, acceptNonCommercial: Bool) {
        guard installingRunnerID == nil else { return }
        if runner.non_commercial_only && (!Self.allowNonCommercialRunnerInstall || !acceptNonCommercial) {
            runnerInstallError = String(localized: "비상업·연구 전용 조건에 동의해야 설치할 수 있어요.")
            return
        }
        refreshEnvironmentStatus(force: false)
        guard let command = engineCommand, command.isBundled || engineDirPresent else {
            runnerInstallError = Self.engineMissingText
            return
        }
        installingRunnerID = runner.id
        runnerInstallDetail = String(localized: "설치 준비 중…")
        runnerInstallError = nil
        runnerInstallCancelled = false
        let cancelFlag = CancelFlag()
        runnerInstallCancelFlag = cancelFlag

        var args = ["stems-runner-install", runner.id, "--accept-terms", "--json"]
        if runner.non_commercial_only && acceptNonCommercial {
            args.append("--accept-noncommercial")
        }
        let env = managedRunnerEnv
        let p = Process()
        p.executableURL = command.executableURL
        p.arguments = command.arguments(args)
        p.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        runnerInstallProcess = p

        work.async { [weak self] in
            var ok = false
            var errAcc = Data()
            var launchErr: String?
            let group = DispatchGroup()
            do {
                // 취소 (or quitting) before the engine started: it never starts
                guard !cancelFlag.isSet else { throw CancellationError() }
                try p.run()
                // a 취소 that came between the check above and run(): the process exists now, so stop it
                DispatchQueue.main.async {
                    if cancelFlag.isSet { cancelFlag.terminateOnce(p) }
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    defer { group.leave() }
                    let fh = outPipe.fileHandleForReading
                    while !fh.readData(ofLength: 65536).isEmpty {}
                }
                let errHandle = errPipe.fileHandleForReading
                var lineBuf = Data()
                while true {
                    let chunk = errHandle.availableData
                    if chunk.isEmpty { break }
                    errAcc.append(chunk)
                    if errAcc.count > 524_288 {
                        errAcc.removeFirst(errAcc.count - 524_288)
                    }
                    lineBuf.append(chunk)
                    if lineBuf.count > 65_536 {
                        lineBuf.removeFirst(lineBuf.count - 65_536)
                    }
                    while let idx = lineBuf.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                        let data = lineBuf.prefix(upTo: idx)
                        lineBuf.removeSubrange(...idx)
                        if let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !line.isEmpty, !Self.isLibraryWarningLine(line) {
                            let clean = line.hasPrefix("✗ ") ? String(line.dropFirst(2)) : line
                            DispatchQueue.main.async { [weak self] in
                                self?.runnerInstallDetail = clean
                            }
                        }
                    }
                }
                group.wait()
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch is CancellationError {
                ok = false
            } catch {
                launchErr = error.localizedDescription
            }
            let errText = String(data: errAcc, encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                let wasCancelled = self.runnerInstallCancelled || cancelFlag.isSet
                if self.runnerInstallProcess === p { self.runnerInstallProcess = nil }
                self.installingRunnerID = nil
                self.runnerInstallDetail = ""
                self.runnerInstallCancelled = false
                self.reloadCustomStemRunners()
                self.refreshManagedStemRunners()
                if wasCancelled {
                    self.status = String(localized: "외부 러너 설치를 취소했어요")
                } else if ok {
                    self.runnerInstallError = nil
                    self.status = String(localized: "외부 러너 설치 완료: \(runner.name)")
                } else {
                    let msg = launchErr ?? Self.lastError(errText)
                    self.runnerInstallError = msg.isEmpty ? String(localized: "외부 러너를 설치하지 못했어요") : msg
                }
            }
        }
    }

    /// 취소: the engine gets SIGTERM, stops uv and its children, removes what it was downloading and exits.
    func cancelManagedRunnerInstall() {
        guard installingRunnerID != nil || runnerInstallProcess != nil else { return }
        runnerInstallCancelled = true
        runnerInstallCancelFlag.set()
        if let p = runnerInstallProcess { runnerInstallCancelFlag.terminateOnce(p) }
    }

    /// Quitting mid-install: cancel it and give the engine a moment (at most `timeout`) to stop uv's process tree,
    /// so no installer is left running on its own after the app is gone.
    /// An engine launched in the instant the flag was being set gets its SIGTERM here too (the work queue's own check
    /// would come through the main queue, which is not run again before the app exits).
    func stopRunnerInstallForQuit(timeout: TimeInterval = 1.5) {
        cancelManagedRunnerInstall()
        guard let p = runnerInstallProcess else { return }
        let flag = runnerInstallCancelFlag
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if p.isRunning {
                flag.terminateOnce(p)
            } else if p.processIdentifier != 0 || Date().timeIntervalSince(start) > 0.25 {
                break   // it has stopped, or it never started (the flag stopped it before run())
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// 제거… or 잔여 파일 정리…: the engine removes what the install left (receipt, checkpoint, `.tmp`, the venv when no
    /// other runner uses it) and only the registry entry it still owns.
    func uninstallManagedStemRunner(_ runner: ManagedStemRunnerStatus) {
        guard installingRunnerID == nil else { return }
        refreshEnvironmentStatus(force: false)
        guard let command = engineCommand, command.isBundled || engineDirPresent else { return }
        runnerInstallError = nil
        let env = managedRunnerEnv
        let wasPartial = runner.partial && !runner.installed
        work.async { [weak self] in
            let p = Process()
            p.executableURL = command.executableURL
            p.arguments = command.arguments(["stems-runner-uninstall", runner.id, "--json"])
            p.environment = env
            let outPipe = Pipe()
            let errPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            var ok = false
            var errText = ""
            do {
                try p.run()
                var errData = Data()
                let errDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .utility).async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    errDone.signal()
                }
                _ = outPipe.fileHandleForReading.readDataToEndOfFile()
                errDone.wait()
                errText = String(data: errData, encoding: .utf8) ?? ""
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {
                errText = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.reloadCustomStemRunners()
                self.refreshManagedStemRunners()
                if ok {
                    self.status = wasPartial
                        ? String(localized: "남은 설치 파일을 정리했어요: \(runner.name)")
                        : String(localized: "외부 러너를 제거했어요: \(runner.name)")
                } else {
                    self.runnerInstallError = Self.lastError(errText)
                }
            }
        }
    }

    /// 이미 설치된 경로로 바로 등록: only for a runner with no research-only or non-commercial terms (audio-separator).
    /// DeFormer and the Demucs CLI found on this Mac go through the consent dialog first (the sheet), then here with
    /// `consented`, so their terms are never skipped by one click.
    func registerDetectedSystemRunner(_ runner: ManagedStemRunnerStatus, consented: Bool = false) {
        guard let sysExe = runner.system_executable, !sysExe.isEmpty else { return }
        if runner.isRestricted && !consented {
            runnerInstallError = String(localized: "연구·비상업 전용 가중치를 쓰는 러너예요. 안내에 동의한 뒤 등록할 수 있어요.")
            return
        }
        if runner.kindIsDeFormer && runner.checkpoint_path == nil {
            runnerInstallError = String(localized: "체크포인트 파일 경로를 ‘고급 · 직접 설정’ 탭에서 지정해 주세요.")
            return
        }
        // never over a hand-made entry: the system copy takes its own ID if the runner's is in use
        let taken = Set(customStemRunners.map(\.id))
        var newID = runner.id
        if taken.contains(newID) {
            newID = "system-\(runner.id)"
            var n = 2
            while taken.contains(newID) { newID = "system-\(runner.id)-\(n)"; n += 1 }
        }
        let draft = CustomStemRunner(
            id: newID,
            name: runner.name,
            executable: sysExe,
            args: runner.default_args,
            sample_locked: runner.sample_locked,
            terms_url: runner.terms_url,
            commercial_cleared: false
        )
        do {
            _ = try saveCustomStemRunner(draft)
            refreshManagedStemRunners()
            runnerInstallError = nil
            status = String(localized: "시스템 러너를 등록했어요: \(runner.name)")
        } catch {
            runnerInstallError = error.localizedDescription
        }
    }

    @discardableResult
    func saveCustomStemRunner(_ runner: CustomStemRunner) throws -> CustomStemRunner {
        let saved = try CustomStemRunnerStore.upsert(runner, to: Paths.stemRunnersURL)
        reloadCustomStemRunners()
        return saved
    }

    @discardableResult
    func deleteCustomStemRunner(id: String) throws -> Bool {
        let removed = try CustomStemRunnerStore.remove(id: id, from: Paths.stemRunnersURL)
        reloadCustomStemRunners()
        return removed
    }

    /// Extract a `0.0...1.0` progress fraction from engine log text (e.g. `"보컬 분리 중… 42% (21/50)"`).
    nonisolated static func parseProgressFraction(_ text: String?) -> Double? {
        guard let text, !text.isEmpty else { return nil }
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<![0-9A-Za-z_,./\\-])(\d{1,3}(?:\.\d+)?)\s*%(?![0-9A-Za-z_/\\-]|,[0-9]|\.[0-9A-Za-z_])"#
        ) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: range)
        for match in matches.reversed() {
            guard match.numberOfRanges > 1,
                  let capture = Range(match.range(at: 1), in: text),
                  let value = Double(text[capture]),
                  value >= 0.0, value <= 100.0 else { continue }
            return value / 100.0
        }
        return nil
    }

    /// Strip trailing parenthetical license/variant notes so HUD titles never hide the runner name.
    nonisolated static func conciseStemRunnerTitle(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix(")"), let open = trimmed.range(of: "(", options: .backwards) {
            let prefix = String(trimmed[..<open.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty && !prefix.contains("(") {
                return prefix
            }
        }
        if trimmed.hasSuffix("）"), let open = trimmed.range(of: "（", options: .backwards) {
            let prefix = String(trimmed[..<open.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty && !prefix.contains("（") {
                return prefix
            }
        }
        return trimmed
    }

    func stemTimeEstimate(for target: StemEstimateTarget, quality: String? = nil, runnerArgs: [String] = [], isManagedRunner: Bool = true) -> StemTimeEstimate {
        StemTimeEstimator.estimate(
            target: target,
            songDuration: meta?.duration,
            quality: quality ?? stemQuality,
            isAppleSilicon: SetupGuideSheet.isAppleSilicon,
            runnerArgs: runnerArgs,
            isManagedRunner: isManagedRunner
        )
    }

    func observeStemJobProgress(jobID: UUID, detail: String?, now: Date = Date()) {
        if stemProgressTiming?.jobID != jobID {
            stemProgressTiming = StemProgressTiming(jobID: jobID, now: now)
        }
        stemProgressTiming?.observe(fraction: Self.parseProgressFraction(detail), now: now)
    }

    var activeStemsJob: AppJob? { activeJobs.last(where: { $0.kind == .stems }) }
    var activeStemsProgress: Double? { Self.parseProgressFraction(activeStemsJob?.detail) }
    var activeStemsPercentLabel: String? {
        activeStemsProgress.map { "\(Int(($0 * 100).rounded()))%" }
    }

    var activeStemsRemainingLabel: String? {
        guard let job = activeStemsJob,
              !cancelledJobIDs.contains(job.id),
              let timing = stemProgressTiming,
              timing.jobID == job.id,
              let rem = timing.smoothedRemainingSeconds else { return nil }
        return StemProgressTiming.formatRemaining(seconds: rem)
    }

    var activeStemsTimeHintLabel: String? {
        guard let job = activeStemsJob, !cancelledJobIDs.contains(job.id) else { return nil }
        if let live = activeStemsRemainingLabel { return live }
        if let timing = stemProgressTiming, timing.jobID == job.id, timing.enteredPostProgressPhase { return nil }
        return activeStemEstimateLabels[job.id]
    }

    func runCustomStemRunner(_ runner: CustomStemRunner, sampleLockedOverride: String? = nil) {
        guard !splittingStems, !importingMIDI, !isImportingOrCreating, let f = files else { return }
        if let example = CustomStemRunnerStore.placeholderPaths(executable: runner.executable, args: runner.args).first {
            presentError(title: String(localized: "커스텀 러너를 실행하지 않았어요"),
                         summary: CustomStemRunnerError.placeholderPath(example).localizedDescription)
            return
        }
        splittingStems = true
        let shortName = Self.conciseStemRunnerTitle(runner.name)
        status = String(localized: "커스텀 러너 실행 중: \(shortName)")
        let estimate = stemTimeEstimate(
            for: .fromCustomRunner(runner),
            runnerArgs: runner.args,
            isManagedRunner: StemTimeEstimator.isManagedDeFormerExecutable(runner.executable)
        )
        let sl = (sampleLockedOverride?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap {
            $0.isEmpty ? nil : $0
        }
        var args = ["stems-custom", f.root.path, "--runner", runner.id]
        if let sl {
            args += ["--sample-locked", sl]
        }
        launchEngineJob(
            kind: .stems,
            title: String(localized: "\(shortName) 분리 중…"),
            initialDetail: URL(fileURLWithPath: runner.executable).lastPathComponent,
            initialEstimateHint: estimate.hudInitialHintText,
            args: args,
            extraEnv: ["AFTERTAKE_STEM_RUNNERS": Paths.stemRunnersURL.path],
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.splittingStems = false
            self.reloadStems(); self.reloadMelody()
            if cancelled {
                self.status = String(localized: "커스텀 스템 러너 실행을 취소했어요")
            } else if ok {
                self.status = String(localized: "커스텀 스템 러너로 스템을 가져왔어요")
            } else if !Self.isUVMissing(text) {
                let errLine = Self.lastError(text)
                self.presentError(
                    title: String(localized: "커스텀 스템 러너를 실행하지 못했어요"),
                    summary: errLine.isEmpty ? String(localized: "커스텀 스템 러너를 실행하지 못했어요") : errLine,
                    detail: text,
                    actions: []
                )
            }
        }
    }
}
