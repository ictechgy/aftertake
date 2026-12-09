import Darwin
import Foundation

enum BeatSongBridge {
    private static let stagePrefix = ".aftertake-"
    struct Song: Identifiable {
        let url: URL
        let title: String
        var id: String { url.lastPathComponent }
    }

    struct Source: Identifiable {
        let id: String
        let name: String
        let part: String?
    }

    private struct Kind: Decodable { let kind: String? }

    static func counterpart(_ slug: String?, of root: URL, kind: String) -> URL? {
        guard let slug = BeatDocument.safeSlug(slug), slug != root.lastPathComponent, !slug.hasPrefix(".") else { return nil }
        let parentURL = root.deletingLastPathComponent()
        guard let parent = try? BeatAudioFiles.directory(parentURL) else { return nil }
        defer { Darwin.close(parent) }
        guard let dir = try? BeatAudioFiles.childDirectory(slug, in: parent) else { return nil }
        defer { Darwin.close(dir) }
        guard let meta = try? readJSON(Kind.self, "project.json", directory: dir),
              (meta.kind ?? "song") == kind else { return nil }
        if kind == "song" {
            guard let song = try? readJSON(ProjectMeta.self, "project.json", directory: dir),
                  (try? songFile(song.audio, directory: dir, stem: false)) != nil else { return nil }
        } else if (try? BeatAudioFiles.input("beat.json", in: dir)) == nil {
            return nil
        }
        let url = parentURL.appendingPathComponent(slug, isDirectory: true)
        guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == parentURL.resolvingSymlinksInPath().path
        else { return nil }
        return url
    }

    static func songs(beside beat: URL) -> [Song] {
        let parent = beat.deletingLastPathComponent()
        guard let urls = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: [],
                                                                      options: [.skipsHiddenFiles]) else { return [] }
        return urls.compactMap { url -> Song? in
            guard let safe = counterpart(url.lastPathComponent, of: beat, kind: "song"),
                  let dir = try? BeatAudioFiles.directory(safe) else { return nil }
            defer { Darwin.close(dir) }
            guard let meta = try? readJSON(ProjectMeta.self, "project.json", directory: dir) else { return nil }
            return Song(url: safe, title: meta.title)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    static func sources(in song: URL) -> [Source] {
        guard let dir = try? BeatAudioFiles.directory(song) else { return [] }
        defer { Darwin.close(dir) }
        guard let meta = try? readJSON(ProjectMeta.self, "project.json", directory: dir),
              (meta.kind ?? "song") == "song",
              (try? songFile(meta.audio, directory: dir, stem: false)) != nil else { return [] }
        let original = Source(id: "", name: String(localized: "원본 오디오"), part: nil)
        let stems = try? readJSON(StemsFile.self, "stems.json", directory: dir)
        return [original] + (stems?.present.compactMap { part -> Source? in
            guard BeatDocument.safeSlug(part.part) != nil, let file = part.file,
                  (try? songFile(file, directory: dir, stem: true)) != nil else { return nil }
            return Source(id: part.part, name: part.shown, part: part.part)
        } ?? [])
    }

    static func importSong(_ slug: String, part: String?, into beat: URL) throws -> (path: String, duration: Double) {
        guard let sibling = counterpart(slug, of: beat, kind: "song") else { throw BeatAudioError.unsafePath }
        let dir = try BeatAudioFiles.directory(sibling)
        defer { Darwin.close(dir) }
        let meta = try readJSON(ProjectMeta.self, "project.json", directory: dir)
        guard (meta.kind ?? "song") == "song" else { throw BeatAudioError.unsafePath }
        let relative: String
        if let part {
            let stems = try readJSON(StemsFile.self, "stems.json", directory: dir)
            guard BeatDocument.safeSlug(part) != nil, let path = stems.present.first(where: { $0.part == part })?.file else {
                throw BeatAudioError.unsafePath
            }
            relative = path
        } else {
            relative = meta.audio
        }
        let file = try songFile(relative, directory: dir, stem: part != nil)
        return try BeatAudioClipLoader.importFile(file, ext: (relative as NSString).pathExtension, into: beat)
    }

    private static func readJSON<T: Decodable>(_ type: T.Type, _ name: String, directory: Int32) throws -> T {
        let file = try BeatAudioFiles.input(name, in: directory)
        guard let data = try file.read(upToCount: 2 * 1024 * 1024 + 1), data.count <= 2 * 1024 * 1024 else {
            throw BeatAudioError.tooLarge
        }
        return try JSONDecoder().decode(type, from: data)
    }

    private static func songFile(_ path: String, directory: Int32, stem: Bool) throws -> FileHandle {
        if stem {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "stems", (String(parts[1]) as NSString).pathExtension.lowercased() == "wav"
            else { throw BeatAudioError.unsafePath }
            let child = try BeatAudioFiles.childDirectory("stems", in: directory)
            defer { Darwin.close(child) }
            return try BeatAudioFiles.input(String(parts[1]), in: child)
        }
        guard BeatDocument.safeSlug(path) != nil,
              BeatSampleLoader.allowedExtensions.contains((path as NSString).pathExtension.lowercased())
        else { throw BeatAudioError.unsafePath }
        return try BeatAudioFiles.input(path, in: directory)
    }

    static func sweepStaleStages(in root: URL, now: Date = Date()) {
        guard let parent = try? BeatAudioFiles.directory(root) else { return }
        defer { Darwin.close(parent) }
        let cutoff = now.timeIntervalSince1970 - 24 * 60 * 60
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix(stagePrefix) {
            guard UUID(uuidString: String(name.dropFirst(stagePrefix.count))) != nil,
                  let dir = try? BeatAudioFiles.childDirectory(name, in: parent) else { continue }
            defer { Darwin.close(dir) }
            var pinned = stat(), current = stat()
            guard flock(dir, LOCK_EX | LOCK_NB) == 0, fstat(dir, &pinned) == 0,
                  pinned.st_uid == geteuid(), pinned.st_mode & 0o077 == 0,
                  Double(pinned.st_mtimespec.tv_sec) < cutoff,
                  fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino else { continue }
            removefileat(parent, name, nil, UInt32(REMOVEFILE_RECURSIVE))
        }
    }

    /// Publish the entire Song in one rename. Its destination is exclusive, including when two windows export.
    static func createSong(from doc: BeatDocument, beatRoot: URL, title: String, snapshot: BeatSnapshot,
                           exportMIDI: (URL, URL) throws -> Void) throws -> URL {
        try snapshot.validateAudioForExport()
        guard let beatSlug = BeatDocument.safeSlug(beatRoot.lastPathComponent) else { throw BeatAudioError.unsafePath }
        let parentURL = beatRoot.deletingLastPathComponent().resolvingSymlinksInPath()
        let parent = try BeatAudioFiles.directory(parentURL)
        defer { Darwin.close(parent) }
        let stagedName = stagePrefix + UUID().uuidString
        guard mkdirat(parent, stagedName, 0o700) == 0 else { throw BeatAudioError.unsafePath }
        var stageFD: Int32 = -1
        defer {
            removefileat(parent, stagedName, nil, UInt32(REMOVEFILE_RECURSIVE))
            if stageFD >= 0 { Darwin.close(stageFD) }
        }
        stageFD = try BeatAudioFiles.childDirectory(stagedName, in: parent)
        guard flock(stageFD, LOCK_EX | LOCK_NB) == 0 else { throw BeatAudioError.unsafePath }
        let stage = parentURL.appendingPathComponent(stagedName, isDirectory: true)
        let files = ProjectFiles(root: stage)
        let stems = stage.appendingPathComponent("stems", isDirectory: true)
        let midi = stage.appendingPathComponent("midi", isDirectory: true)
        let midiSource = stage.appendingPathComponent("midi-source", isDirectory: true)
        for dir in [stems, midi, midiSource] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let midiFiles = ProjectFiles(root: midiSource)
        guard midiFiles.write(doc, "beat.json"),
              midiFiles.write(["kind": "beat", "slug": beatSlug, "title": title], "project.json") else {
            throw BeatAudioError.unreadable
        }
        let midiURL = midi.appendingPathComponent("arrangement.mid")
        try exportMIDI(midiSource, midiURL)
        guard let midiHeader = try FileHandle(forReadingFrom: midiURL).read(upToCount: 10),
              midiHeader.count == 10, midiHeader.prefix(4) == Data("MThd".utf8),
              midiHeader.suffix(2) == Data([0, 1]) else { throw BeatAudioError.unreadable }
        try FileManager.default.removeItem(at: midiSource)

        let duration = Double(snapshot.totalFrames) / BeatMixer.sampleRate
        try write(BeatMixer.renderExport(snapshot), to: stage.appendingPathComponent("audio.wav"))
        let groups = stemGroups(snapshot, doc)
        var parts: [StemPart] = []
        try BeatMixer.renderStemExport(snapshot, groups: groups.map(\.rows)) { index, pcm in
            let group = groups[index]
            let name = group.id + ".wav"
            try write(pcm, to: stems.appendingPathComponent(name))
            parts.append(StemPart(part: group.id, name: group.name, file: "stems/" + name, fix: true, gain: 1, lag: 0,
                                  pieces: [.init(start: 0, end: duration, lag: 0)]))
        }
        guard files.write(StemsFile(at: ISO.now(), parts: parts, source: .init(provider: "aftertake-beat", sample_locked: true),
                                    schema_version: 1), "stems.json") else { throw BeatAudioError.unreadable }

        let base = String(beatSlug.prefix(80)) + "-song"
        let source = ProjectMeta.Source(beat: beatSlug, audio: "audio.wav", imported_at: ISO.now())
        for retry in 0..<1000 {
            let slug = retry == 0 ? base : "\(base)-\(retry + 1)"
            let meta = ProjectMeta(title: title, slug: slug, audio: "audio.wav", sample_rate: 48_000,
                                   channels: 2, duration: duration, kind: "song", linked_beat: beatSlug,
                                   schema_version: 1, source: source)
            guard files.write(meta, "project.json") else { throw BeatAudioError.unreadable }
            if renameatx_np(parent, stagedName, parent, slug, UInt32(RENAME_EXCL)) == 0 {
                return parentURL.appendingPathComponent(slug, isDirectory: true)
            }
            guard errno == EEXIST else { throw BeatAudioError.unsafePath }
        }
        throw BeatAudioError.unsafePath
    }

    static func exportMIDI(from source: URL, to target: URL, uv: String, engine: URL,
                           environment: [String: String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: uv)
        process.arguments = ["run", "--project", engine.path, "aftertake-engine", "beat-midi", source.path, "--out", target.path]
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BeatAudioError.unreadable }
    }

    private struct Group {
        var rows: [Int]
        var id: String
        var name: String
    }

    private static func stemGroups(_ snap: BeatSnapshot, _ doc: BeatDocument) -> [Group] {
        let active = snap.activeRows.sorted().filter { !snap.renderPlan.rows[$0].mute }
        var used: Set<String> = ["drums", "other", "keyboard", "bass"]
        var groups: [Group] = []
        var drumRows: [Int] = []
        for row in active {
            let id = snap.rowIDs[row]
            if let track = doc.track(id) {
                if active.count > Player.stemCount { drumRows.append(row) }
                else { groups.append(Group(rows: [row], id: "track-\(row + 1)", name: track.name)) }
            } else if id == "keys" || id == "bass" {
                groups.append(Group(rows: [row], id: id == "keys" ? "keyboard" : "bass",
                                    name: id == "keys" ? String(localized: "건반") : String(localized: "베이스")))
            } else {
                let name = doc.audioTrack(id)?.name ?? doc.instrument(id)?.name ?? id
                let isVocal = doc.audioTrack(id) != nil && ["vocals", "vocal", "보컬"].contains(name.lowercased())
                let part = isVocal && used.insert("vocals").inserted ? "vocals" : "track-\(row + 1)"
                groups.append(Group(rows: [row], id: part, name: name))
            }
        }
        if !drumRows.isEmpty {
            groups.insert(Group(rows: drumRows, id: "drums", name: String(localized: "드럼")), at: 0)
        }
        if groups.count > Player.stemCount {
            let start = Player.stemCount - 1
            let remaining = groups[start...].flatMap(\.rows)
            groups.replaceSubrange(start..., with: [Group(rows: remaining, id: "other", name: String(localized: "그 외"))])
        }
        return groups
    }

    private static func write(_ pcm: [Float], to url: URL) throws {
        try WAV.write24(url, interleaved: pcm, channels: 2, sampleRate: 48_000)
    }
}

extension AppModel {
    func openLinkedBeat() {
        refreshLinkedBeat()
        if let linkedBeatURL { open(linkedBeatURL) }
    }

    func openLinkedSong(for beat: BeatModel) {
        guard self.beat === beat, !beat.recordingBusy, !beat.bridgingSong else { return }
        beat.refreshLinkedSong()
        if let linked = beat.linkedSongURL { open(linked) }
    }

    func openBeatAsSong(_ beat: BeatModel, rebounce: Bool = false) {
        guard self.beat === beat, !beat.bridgingSong, !beat.recordingBusy, !beat.unreadable, !beat.isPreviewingProposal else { return }
        if !rebounce {
            beat.refreshLinkedSong()
            if let linked = beat.linkedSongURL { open(linked); return }
        }
        guard let uv = Paths.uv else { beat.showError(String(localized: "uv를 찾지 못했어요")); return }
        guard beat.flush() else { return }
        beat.bridgingSong = true
        beat.status = String(localized: "곡 프로젝트 만드는 중…")
        let doc = beat.doc, root = beat.root, title = beat.title
        let bank = beat.soundBank, loader = beat.sampleLoader, engine = Paths.engineDir, env = Paths.engineEnvironment
        beat.buildQueue.async { [weak self, weak beat] in
            let result = Result {
                let snap = BeatScheduler(soundBank: bank, projectRoot: root, sampleLoader: loader).build(doc, offline: true)
                return try BeatSongBridge.createSong(from: doc, beatRoot: root, title: title, snapshot: snap) {
                    try BeatSongBridge.exportMIDI(from: $0, to: $1, uv: uv, engine: engine, environment: env)
                }
            }
            DispatchQueue.main.async {
                guard let self, let beat, self.beat === beat else { return }
                beat.bridgingSong = false
                switch result {
                case .success(let song):
                    if beat.linkSong(song.lastPathComponent) { self.open(song) }
                    else { beat.showError(String(localized: "곡을 만들었지만 비트에 연결하지 못했어요")) }
                case .failure(let error):
                    beat.showError((error as? BeatAUExportError)?.localizedDescription ??
                                   (error as? BeatAudioExportError)?.localizedDescription ??
                                   String(localized: "곡 프로젝트를 만들지 못했어요"))
                }
            }
        }
    }

    func importSongAudio(_ song: BeatSongBridge.Song, source: BeatSongBridge.Source, into beat: BeatModel, track: String?) {
        guard self.beat === beat else { return }
        let root = beat.root
        let name = source.part == nil ? song.title : source.name
        beat.importAudio(name: name, track: track) { try BeatSongBridge.importSong(song.id, part: source.part, into: root) }
    }
}
