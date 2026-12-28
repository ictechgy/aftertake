import Foundation
import UniformTypeIdentifiers

extension AppModel {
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
    static let supportedLyricsExtensions: Set<String> = ["lrc", "srt", "txt", "md", "json"]

    enum DropAction { case openProject, beatMIDI, beatAudio, songMIDI, songLyrics, attach, bundle, unsupported }

    static func isMIDI(_ url: URL) -> Bool {
        ["mid", "midi"].contains(url.pathExtension.lowercased())
    }

    static func isLyricsFile(_ url: URL) -> Bool {
        supportedLyricsExtensions.contains(url.pathExtension.lowercased())
    }

    static func isProjectArchive(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "aftertake"
    }

    /// Resolve every item before choosing the route. Finder may complete the callbacks out of order.
    @MainActor
    func resolveDrop(_ providers: [NSItemProvider], audio: (([URL]) -> Void)? = nil) -> Bool {
        let type = UTType.fileURL.identifier
        let items = providers.filter { $0.hasItemConformingToTypeIdentifier(type) }
        guard !items.isEmpty else { return false }
        let origin = root
        let group = DispatchGroup()
        var results = [URL?](repeating: nil, count: items.count)
        for (index, provider) in items.enumerated() {
            group.enter()
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    ?? (item as? String).flatMap { URL(string: $0) }
                DispatchQueue.main.async {
                    if let url, url.isFileURL { results[index] = url }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self, self.root == origin else { return }
            let urls = results.compactMap { $0 }
            guard urls.count == items.count else {
                self.presentError(title: String(localized: "가져올 수 없는 파일이에요"),
                                  summary: String(localized: "일부 파일의 경로를 읽지 못했어요. 다시 놓아 주세요."))
                return
            }
            if let audio, urls.allSatisfy({ Self.supportedAudioExtensions.contains($0.pathExtension.lowercased()) }) {
                audio(urls)
            } else {
                self.handleDroppedURLs(urls)
            }
        }
        return true
    }

    func dropAction(for urls: [URL]) -> DropAction {
        guard let first = urls.first else { return .unsupported }
        let fm = FileManager.default
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        if folders.contains(where: { fm.fileExists(atPath: $0.appendingPathComponent("project.json").path) }) {
            return urls.count == 1 ? .openProject : .unsupported
        }
        if urls.count == 1, folders.isEmpty, Self.isProjectArchive(first) {
            return .bundle
        }
        if files != nil, beat == nil, urls.count == 1, folders.isEmpty, Self.isLyricsFile(first) {
            return .songLyrics
        }
        if beat != nil, urls.allSatisfy({ Self.isMIDI($0) || folders.contains($0) }) { return .beatMIDI }
        if beat != nil, folders.isEmpty, urls.allSatisfy({ Self.supportedAudioExtensions.contains($0.pathExtension.lowercased()) }) {
            return .beatAudio
        }
        if files != nil, urls.allSatisfy(Self.isMIDI) { return .songMIDI }
        if urls.count == 1, folders.isEmpty, !Self.isMIDI(first), first.pathExtension.lowercased() != "zip",
           !Self.isProjectArchive(first), !Self.supportedAudioExtensions.contains(first.pathExtension.lowercased()) { return .unsupported }
        // The engine knows Suno labels, including inside ZIPs. A plain mix still creates a new song.
        return files == nil ? .bundle : .attach
    }

    func handleDroppedURL(_ url: URL) { handleDroppedURLs([url]) }

    func handleDroppedURLs(_ urls: [URL]) {
        switch dropAction(for: urls) {
        case .openProject: open(urls[0])
        case .songMIDI, .beatMIDI: importMIDI(urls)
        case .songLyrics: attachLyrics(urls[0])
        case .beatAudio: beat?.importAudioFiles(urls, track: nil)
        case .bundle: importSong(urls)
        case .attach: importSong(urls, mode: .attach)
        case .unsupported:
            presentError(title: String(localized: "가져올 수 없는 파일이에요"),
                         summary: String(localized: "오디오, 스템, MIDI 파일이나 Suno ZIP, 곡 폴더를 놓아 주세요."))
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

    // MARK: import

    enum SongImportMode { case new, attach, stems, midi }

    private struct SongImportResult: Decodable {
        let folder: String
        let attached: Bool
        let kind: String?
        let title: String?
        let stems: [String]
        let midi: [String]
        let skipped: [String]
    }

    private struct AttachLyricsResult: Decodable {
        let lines: Int
        let words: Int
        let source: String
    }

    func attachLyrics(_ url: URL) {
        guard let target = files, beat == nil, !isImportingOrCreating, !importingMIDI else { return }
        let gen = navigationGeneration
        status = String(localized: "가사 불러오는 중: \(url.lastPathComponent)…")
        launchEngineJob(kind: .importing,
                        title: String(localized: "가사 불러오는 중: \(url.lastPathComponent)"),
                        args: ["attach-lyrics", target.root.path, url.path, "--json"],
                        in: target) { [weak self] ok, cancelled, text in
            guard let self, self.navigationGeneration == gen, self.files === target else { return }
            if cancelled {
                self.status = String(localized: "가사 불러오기를 취소했어요")
                return
            }
            guard ok, let result = Self.engineResult(AttachLyricsResult.self, text) else {
                if !Self.isUVMissing(text) {
                    self.presentError(
                        title: String(localized: "가사를 불러오지 못했어요"),
                        summary: ok ? String(localized: "변환 결과를 읽지 못했어요.") : Self.lastError(text),
                        detail: text
                    )
                }
                return
            }
            self.reloadLyrics()
            self.status = String(localized: "가사 \(result.lines)줄을 불러왔어요")
        }
    }

    var canExportProjectArchive: Bool {
        guard root != nil, !creatingBeatInApp, activeJobs.isEmpty, !splittingStems, !importingMIDI else { return false }
        if let beat {
            return !beat.recordingBusy && !beat.importingAudio && !beat.hasPendingRecordingFailure
        }
        return true
    }

    func exportProjectArchive(to outURL: URL) {
        if let beat, beat.hasPendingRecordingFailure {
            presentUnsavedLeaveError()
            return
        }
        guard let root = self.root, canExportProjectArchive else { return }
        if let beat {
            guard beat.flush(forEngine: true) else { return }
        } else {
            guard flush(closingSession: false) else {
                presentUnsavedLeaveError()
                return
            }
        }
        let targetFiles = files ?? beat?.files
        let gen = navigationGeneration
        status = String(localized: "프로젝트 파일 저장 중…")
        launchEngineJob(kind: .importing,
                        title: String(localized: "프로젝트 파일 저장 중…"),
                        initialDetail: outURL.lastPathComponent,
                        args: ["export-project", root.path, outURL.path, "--json"],
                        in: targetFiles) { [weak self] ok, cancelled, text in
            guard let self, self.navigationGeneration == gen else { return }
            if cancelled {
                self.status = String(localized: "프로젝트 파일 저장을 취소했어요")
                return
            }
            guard ok else {
                if !Self.isUVMissing(text) {
                    self.presentError(
                        title: String(localized: "프로젝트 파일을 저장하지 못했어요"),
                        summary: Self.lastError(text),
                        detail: text
                    )
                }
                return
            }
            self.status = String(localized: "프로젝트 파일을 저장했어요: \(outURL.lastPathComponent)")
        }
    }

    /// Engine JSON is one line. uv can write startup diagnostics on the shared pipe before it.
    static func engineResult<T: Decodable>(_ type: T.Type, _ output: String) -> T? {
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
                    self.enqueueIncomingProject(IncomingProject(
                        url: dest,
                        title: result.title ?? meta?.title ?? dest.lastPathComponent,
                        isBeat: result.kind == "beat"
                    ))
                    return
                }
                self.open(dest)
            }
            if !result.stems.isEmpty || !result.midi.isEmpty {
                if !result.stems.isEmpty {
                    self.revealStemsAfterSplit()
                }
                self.status = String(localized: "스템 파일 \(result.stems.count)개 · MIDI 파일 \(result.midi.count)개를 가져왔어요")
            }
            if !result.skipped.isEmpty {
                self.presentError(title: String(localized: "일부 파일을 건너뛰었어요"),
                                  summary: result.skipped.prefix(3).joined(separator: ", "),
                                  detail: result.skipped.joined(separator: "\n"))
            }
        }
    }

    func enqueueIncomingProject(_ item: IncomingProject) {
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
            " (새 이름으로",
            " (use --force",
            " (use --slug",
            "（もう一度取り込む",
            "（別の名前で",
            "（要重新导入",
            "（要以新名称",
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
