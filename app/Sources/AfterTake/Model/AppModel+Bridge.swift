import CryptoKit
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
        choices(in: song).sources
    }

    static func choices(in song: URL) -> (sources: [Source], warning: String?) {
        guard let dir = try? BeatAudioFiles.directory(song) else { return ([], nil) }
        defer { Darwin.close(dir) }
        guard let meta = try? readJSON(ProjectMeta.self, "project.json", directory: dir),
              (meta.kind ?? "song") == "song",
              let audio = try? songFile(meta.audio, directory: dir, stem: false) else { return ([], nil) }
        let original = Source(id: "", name: String(localized: "원본 오디오"), part: nil)
        do {
            guard let stems = try optionalJSON(StemsFile.self, "stems.json", in: dir) else { return ([original], nil) }
            guard let hash = stems.audio_sha256, try digest(audio) == hash else { throw Failure.stale }
            var ids = Set<String>()
            let parts = stems.present.compactMap { part -> Source? in
                guard BeatDocument.safeSlug(part.part) != nil, let file = part.file,
                      (try? songFile(file, directory: dir, stem: true)) != nil,
                      ids.insert(part.part).inserted else { return nil }
                return Source(id: part.part, name: part.shown, part: part.part)
            }
            let stale = parts.count < stems.present.count || stems.parts.contains { $0.stale == true }
            return ([original] + parts, stale ? message(for: Failure.stale) : nil)
        } catch {
            return ([original], message(for: Failure.stale))
        }
    }

    enum Failure: Error {
        case stale, staleTempo, capacity, duration, changed, midi, noStems
    }

    static func message(for error: Error) -> String {
        switch error as? Failure {
        case .stale: String(localized: "현재 원본과 스템이 일치하지 않아요. 스템을 다시 가져오거나 나눠 주세요.")
        case .staleTempo: String(localized: "현재 원본의 박자 분석이 아니에요. 박자를 다시 분석해 주세요.")
        case .capacity: String(localized: "오디오 트랙은 16개까지 넣을 수 있어요. 파일을 더 적게 골라 주세요.")
        case .duration: String(localized: "첫 마디 뒤에 오디오가 없거나 256마디를 넘어요.")
        case .changed: String(localized: "가져오는 동안 작업이 바뀌었어요. 다시 시도해 주세요.")
        case .midi: String(localized: "MIDI를 변환하지 못했어요. MIDI를 빼고 다시 시도해 주세요.")
        case .noStems: String(localized: "보낼 스템이 없어요. 원본 오디오를 선택해 주세요.")
        case nil: String(localized: "오디오 파일을 가져오지 못했어요")
        }
    }

    static func digest(_ file: FileHandle) throws -> String {
        var hash = SHA256()
        var count = 0
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
            count += data.count
            guard count <= BeatAudioFiles.maxBytes else { throw BeatAudioError.tooLarge }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func optionalJSON<T: Decodable>(_ type: T.Type, _ name: String, in dir: Int32) throws -> T? {
        var info = stat()
        if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return nil }
        return try readJSON(type, name, directory: dir)
    }

    static func importSong(_ slug: String, part: String?, into beat: URL) throws -> (path: String, duration: Double) {
        let batch = try importBatch(slug, parts: part.map { [$0] } ?? [], original: part == nil, into: beat)
        return (batch.items[0].path, batch.items[0].duration)
    }

    static func variableTempo(_ tempo: TempoFile) -> Bool {
        func spread(_ samples: [Double]) -> Bool {
            guard let low = samples.min(), let high = samples.max() else { return false }
            return low <= 0 || high > low * 1.05
        }
        func intervals(_ times: [Double]?) -> [Double] {
            let values = times ?? []
            return zip(values.dropFirst(), values).map(-)
        }
        // Analysis clips the final bar at EOF. A short final bar alone is not rubato.
        return spread(intervals(tempo.beats)) || spread(intervals(tempo.downbeats))
            || spread(tempo.bars?.compactMap(\.bpm) ?? [])
            || spread(intervals(tempo.bars?.map(\.start)))
    }

    /// A nil selection means the complete manifest, never just the subset whose URLs happened
    /// to resolve in the picker. Verify the actual audio and generation again after copying.
    static func importBatch(_ slug: String, parts: [String]?, original: Bool, into beat: URL) throws -> BeatAudioBatch {
        guard let sibling = counterpart(slug, of: beat, kind: "song") else { throw BeatAudioError.unsafePath }
        let dir = try BeatAudioFiles.directory(sibling)
        defer { Darwin.close(dir) }
        let meta = try readJSON(ProjectMeta.self, "project.json", directory: dir)
        guard (meta.kind ?? "song") == "song" else { throw BeatAudioError.unsafePath }
        let hash = try digest(songFile(meta.audio, directory: dir, stem: false))
        let stems = parts?.isEmpty == true ? nil : try optionalJSON(StemsFile.self, "stems.json", in: dir)
        let selected = parts ?? stems?.present.map(\.part) ?? []
        if let stems, parts == nil && stems.parts.contains(where: { $0.stale == true }) { throw Failure.stale }
        if !selected.isEmpty {
            guard let stems, stems.audio_sha256 == hash, Set(selected).count == selected.count else { throw Failure.stale }
        }
        guard !selected.isEmpty || original else { throw Failure.noStems }
        guard selected.count + (original ? 1 : 0) <= BeatDocument.maxAudioTracks else { throw Failure.capacity }
        var batch = BeatAudioBatch()
        if !selected.isEmpty, let source = stems?.source, source.isResearchWeights {
            batch.weightsLicense = source.weights_license
        }
        if let tempo = try optionalJSON(TempoFile.self, "tempo.json", in: dir) {
            guard tempo.audio_sha256 == nil || tempo.audio_sha256 == hash else { throw Failure.staleTempo }
            if let bpm = tempo.bpm, bpm.isFinite, bpm > 0 {
                batch.tempo = min(BeatDocument.tempoRange.upperBound, max(BeatDocument.tempoRange.lowerBound, bpm))
            }
            batch.offset = tempo.downbeats?.first(where: { $0.isFinite && $0 >= 0 }) ?? 0
            if variableTempo(tempo) {
                batch.warning = String(localized: "박자 분석에서 곡 템포가 흔들려 고정 격자와 어긋날 수 있어요")
            }
        }
        func copy(_ relative: String, name: String, stem: Bool) throws {
            let file = try songFile(relative, directory: dir, stem: stem)
            let asset = try BeatAudioClipLoader.importFile(file, ext: (relative as NSString).pathExtension, into: beat)
            batch.items.append(.init(path: asset.path, duration: asset.duration, name: name, muted: !stem && !selected.isEmpty))
        }
        do {
            for id in selected {
                guard BeatDocument.safeSlug(id) != nil, let part = stems?.present.first(where: { $0.part == id }),
                      let file = part.file else { throw Failure.stale }
                try copy(file, name: part.shown, stem: true)
            }
            if original { try copy(meta.audio, name: meta.title, stem: false) }
            guard try readJSON(ProjectMeta.self, "project.json", directory: dir) == meta,
                  try digest(songFile(meta.audio, directory: dir, stem: false)) == hash else { throw Failure.stale }
            if let stems, try readJSON(StemsFile.self, "stems.json", directory: dir) != stems { throw Failure.stale }
            return batch
        } catch {
            batch.discard(in: beat)
            throw error
        }
    }

    private struct MIDIManifest: Decodable {
        struct Entry: Decodable {
            let clock: String?
            let stem_at: String?
            let pieces: [StemPart.Piece]?
        }
        let files: [String: Entry]
    }

    private struct SongClock: Encodable {
        let bpm: Double
        let offset: Double
        let rate: Int
        var pieces: [String: [StemPart.Piece]] = [:]
    }

    private static func midiPreview(song: URL, stage: URL, batch: BeatAudioBatch, engine: URL) throws -> BeatDocument {
        guard let uv = Paths.uv else { throw Failure.midi }
        let dir = try BeatAudioFiles.directory(song)
        defer { Darwin.close(dir) }
        let midi = try BeatAudioFiles.childDirectory("midi", in: dir)
        defer { Darwin.close(midi) }
        let meta = try readJSON(ProjectMeta.self, "project.json", directory: dir)
        let stems = try optionalJSON(StemsFile.self, "stems.json", in: dir)
        let manifest = try optionalJSON(MIDIManifest.self, "manifest.json", in: midi)
        let input = stage.appendingPathComponent("midi-source", isDirectory: true)
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: input) }
        var clock = SongClock(bpm: batch.tempo ?? 120, offset: batch.offset, rate: meta.sample_rate)
        let names = try FileManager.default.contentsOfDirectory(atPath: song.appendingPathComponent("midi").path)
        for name in names where !name.hasPrefix(".") && ["mid", "midi"].contains((name as NSString).pathExtension.lowercased()) {
            let file = try BeatAudioFiles.input(name, in: midi)
            let entry = manifest?.files[name]
            if entry?.clock != "song" {
                if let at = entry?.stem_at, at != stems?.at { throw Failure.stale }
                let part = stems?.present.first { $0.part == (name as NSString).deletingPathExtension }
                clock.pieces[name] = entry?.pieces ?? part?.pieces
            }
            guard let data = try file.read(upToCount: 16 * 1024 * 1024 + 1),
                  data.count <= 16 * 1024 * 1024 else { throw Failure.midi }
            try data.write(to: input.appendingPathComponent(name), options: .withoutOverwriting)
        }
        let timing = input.appendingPathComponent("clock.json")
        try JSONEncoder().encode(clock).write(to: timing)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: uv)
        process.arguments = ["run", "--project", engine.path, "aftertake-engine", "beat-import-midi", "--preview",
                             "--song-clock", "--", input.path]
        process.environment = Paths.engineEnvironment
        process.standardInput = try FileHandle(forReadingFrom: timing)
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let preview = try? JSONDecoder().decode(BeatMIDIImport.self, from: data),
              preview.report.start_bar == 0 else { throw Failure.midi }
        return preview.beat
    }

    private struct BeatMeta: Encodable {
        let kind = "beat", schema_version = 1, sample_rate = 48_000, channels = 2
        let created = ISO.now()
        let title: String
        let slug: String
    }

    static func createBeat(from song: URL, title: String, original: Bool, midi: Bool,
                           engine: URL) throws -> (url: URL, warning: String?) {
        guard let slug = BeatDocument.safeSlug(song.lastPathComponent), !slug.hasPrefix(".") else {
            throw BeatAudioError.unsafePath
        }
        let parentURL = song.deletingLastPathComponent().resolvingSymlinksInPath()
        let parent = try BeatAudioFiles.directory(parentURL)
        defer { Darwin.close(parent) }
        let name = stagePrefix + UUID().uuidString
        guard mkdirat(parent, name, 0o700) == 0 else { throw BeatAudioError.unsafePath }
        var published = false
        defer { if !published { removeDirectoryTree(named: name, in: parent) } }
        let fd = try BeatAudioFiles.childDirectory(name, in: parent)
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw BeatAudioError.unsafePath }
        let stage = parentURL.appendingPathComponent(name, isDirectory: true)
        let batch = try importBatch(slug, parts: nil, original: original, into: stage)
        var doc = BeatDocument.template(.empty)
        if midi {
            do { doc = try midiPreview(song: song, stage: stage, batch: batch, engine: engine) }
            catch Failure.stale { throw Failure.stale }
            catch { throw Failure.midi }
        } else {
            doc.sections[0].chords = ["N.C."]
            doc.humanize = false
            doc.room = nil
        }
        doc = try batch.inserting(into: doc, track: nil, at: 0)
        doc.linked_song = slug
        let files = ProjectFiles(root: stage)
        guard files.write(doc, "beat.json") else { throw BeatAudioError.unreadable }
        let base = String(slug.prefix(48)) + "-beat"
        for retry in 0..<1000 {
            let target = retry == 0 ? base : "\(base)-\(retry + 1)"
            guard files.write(BeatMeta(title: title, slug: target), "project.json") else { throw BeatAudioError.unreadable }
            if renameatx_np(parent, name, parent, target, UInt32(RENAME_EXCL)) == 0 {
                published = true
                return (parentURL.appendingPathComponent(target, isDirectory: true), batch.warning)
            }
            guard errno == EEXIST else { throw BeatAudioError.unsafePath }
        }
        throw BeatAudioError.unsafePath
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

    private static func removeDirectoryTree(named name: String, in parent: Int32) {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            _ = unlinkat(parent, name, 0)
            return
        }
        if let dir = fdopendir(fd) {
            defer { closedir(dir) }
            var children: [String] = []
            while let entry = readdir(dir) {
                let dName = entry.pointee.d_name
                let child = withUnsafePointer(to: dName) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: dName)) {
                        String(cString: $0)
                    }
                }
                if child != ".", child != ".." { children.append(child) }
            }
            let dirFD = dirfd(dir)
            for child in children {
                var st = stat()
                if fstatat(dirFD, child, &st, AT_SYMLINK_NOFOLLOW) == 0,
                   (st.st_mode & S_IFMT) == S_IFDIR {
                    removeDirectoryTree(named: child, in: dirFD)
                } else {
                    _ = unlinkat(dirFD, child, 0)
                }
            }
        } else {
            Darwin.close(fd)
        }
        _ = unlinkat(parent, name, AT_REMOVEDIR)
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
            removeDirectoryTree(named: name, in: parent)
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
            removeDirectoryTree(named: stagedName, in: parent)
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
        let hash = try digest(BeatAudioFiles.input("audio.wav", in: stageFD))
        // research stems brought into the beat (#327) still mark the song for release (ReleaseChecklist, master)
        var manifest = StemsFile(at: ISO.now(), parts: parts,
                                 source: .init(provider: "aftertake-beat", weights_license: doc.stems_weights_license,
                                               sample_locked: true),
                                 schema_version: 1)
        manifest.audio_sha256 = hash
        guard files.write(manifest, "stems.json") else { throw BeatAudioError.unreadable }

        let base = String(beatSlug.prefix(80)) + "-song"
        let source = ProjectMeta.Source(beat: beatSlug, audio: "audio.wav", imported_at: ISO.now())
        for retry in 0..<1000 {
            let slug = retry == 0 ? base : "\(base)-\(retry + 1)"
            let meta = ProjectMeta(title: title, slug: slug, audio: "audio.wav", sample_rate: 48_000,
                                   channels: 2, duration: duration, audio_sha256: hash, kind: "song", linked_beat: beatSlug,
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
        guard Paths.engineReady else { beat.showError(String(localized: "엔진 폴더를 찾지 못했어요")); return }
        guard beat.flush(forEngine: true) else { return }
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

    func importSongAudio(_ song: BeatSongBridge.Song, sources: [BeatSongBridge.Source], into beat: BeatModel, track: String?) {
        guard self.beat === beat, !sources.isEmpty else { return }
        let root = beat.root, parts = sources.compactMap(\.part)
        beat.importAudio(track: track, at: 0) {
            try BeatSongBridge.importBatch(song.id, parts: parts, original: parts.count < sources.count, into: root)
        }
    }
}
