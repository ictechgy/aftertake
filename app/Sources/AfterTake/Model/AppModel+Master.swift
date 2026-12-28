import AppKit
import Foundation

extension AppModel {
    // MARK: 완성본

    /// What the 완성본 is made of now, the same shape the engine records (to tell an out-of-date one): the
    /// chosen fixed versions in marker order, then every one they were built on, in the order met going down
    /// each chain (a base made again has a new file; the walk stops at one that is gone).
    var masterInputs: MasterFile.Inputs {
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let fixes = marks.compactMap { m -> MasterFile.Fix? in
            guard let id = m.chosen_candidate_id, id != "original" else { return nil }
            return MasterFile.Fix(mark_id: m.id, candidate_id: id, file: byID[id]?.file)
        }
        var bases: [MasterFile.Base] = []
        var seen = Set<String>()
        for f in fixes where f.file != nil {
            var c = byID[f.candidate_id]
            while let b = c?.base, !seen.contains(b) {
                seen.insert(b)
                let a = byID[b]
                bases.append(MasterFile.Base(id: b, file: a?.file))
                c = a
            }
        }
        return MasterFile.Inputs(fixes: fixes, bases: bases, settings: masterSettings, audio_sha256: meta?.audio_sha256)
    }

    /// Made, but the choices, settings, or source audio changed since.
    /// Settings are compared as the engine uses them, so a master.json from before a setting existed (no
    /// `loudness_mode`, no `lra`) is not out of date against the same defaults.
    var masterOutOfDate: Bool {
        guard let m = master else { return false }
        let now = masterInputs
        return m.inputs.fixes != now.fixes || (m.inputs.bases ?? []) != (now.bases ?? [])
            || m.inputs.settings.normalized() != now.settings.normalized()
            || (m.inputs.audio_sha256 != nil && now.audio_sha256 != nil && m.inputs.audio_sha256 != now.audio_sha256)
    }

    func reloadProjectMeta() {
        guard let f = files, let new = f.read(ProjectMeta.self, "project.json"), new != meta else { return }
        let audioSame = new.audio == meta?.audio
            && new.audio_sha256 == meta?.audio_sha256
            && new.sample_rate == meta?.sample_rate
            && new.channels == meta?.channels
            && new.duration == meta?.duration
        if audioSame {
            let linkChanged = new.linked_beat != meta?.linked_beat
            meta = new
            if linkChanged { refreshLinkedBeat() }
        } else if let root {
            open(root)
        }
    }

    func refreshLinkedBeat() {
        let resolved = root.flatMap {
            BeatSongBridge.counterpart(sentBeat, of: $0, kind: "beat")
                ?? BeatSongBridge.counterpart(meta?.linked_beat, of: $0, kind: "beat")
        }
        if linkedBeatURL != resolved { linkedBeatURL = resolved }
    }

    /// The marks whose chosen fixed version goes in, in order: (number, mark, the fixed version or nil if gone).
    var chosenFixes: [(number: Int, mark: Mark, candidate: Candidate?)] {
        marks.enumerated().compactMap { i, m in
            guard let id = m.chosen_candidate_id, id != "original" else { return nil }
            return (i + 1, m, candidates.first { $0.id == id })
        }
    }

    /// Chosen fixes whose underlying audio file still exists on disk.
    var validChosenFixes: [(number: Int, mark: Mark, candidate: Candidate)] {
        guard let f = files else { return [] }
        return chosenFixes.compactMap { item in
            guard let c = item.candidate, FileManager.default.fileExists(atPath: f.url(c.file).path) else { return nil }
            return (item.number, item.mark, c)
        }
    }

    /// Marker numbers whose chosen candidate or audio file is missing.
    var missingChosenMarks: [Int] {
        guard let f = files else { return [] }
        return chosenFixes.compactMap { item in
            guard let c = item.candidate, FileManager.default.fileExists(atPath: f.url(c.file).path) else { return item.number }
            return nil
        }
    }

    /// Marks with fixed versions (not put away) but none chosen: they stay original in the 완성본.
    var unchosenMarks: [Int] {
        marks.enumerated().compactMap { i, m in
            m.chosen_candidate_id == nil && !shownCandidates(for: m.id).isEmpty ? i + 1 : nil
        }
    }

    func setMaster(_ body: (inout MasterSettings) -> Void) {
        var s = masterSettings
        body(&s)
        guard s != masterSettings else { return }
        masterSettings = s
        writeSettings()
    }

    /// Where the timeline draws the heard version's change: a fixed version's own ranges, or for the 완성본
    /// the chosen fixes' (not the song pass or the loudness, which touch the whole song).
    func changedRanges(slot: Int) -> [[Double]]? {
        // a codec version changes the whole song a little: the timeline keeps the 완성본's fixed places
        slot == Player.masterSlot || Player.isCodec(slot) ? (master?.changed ?? []) : candidate(slot: slot)?.changed
    }

    func listenMaster() {
        guard master != nil else { return }
        guard loadedSlots.contains(Player.masterSlot) else { status = String(localized: "완성본을 읽는 중이에요"); return }
        if bandSolo { bandSolo = false; applyBand() }
        codecPartner = nil      // the 완성본's own row: ` goes to the original again
        setActive(Player.masterSlot)
        if !isPlaying { togglePlay() }
    }

    /// Hear the 완성본 looping briefly around a specific diagnostic timestamp (max GR or peak-stopped spot).
    func listenMaster(around time: Double) {
        guard time.isFinite else { return }
        guard master != nil else { return }
        guard loadedSlots.contains(Player.masterSlot) else { status = String(localized: "완성본을 읽는 중이에요"); return }
        if bandSolo { bandSolo = false; applyBand() }
        codecPartner = nil
        let end = player?.source(Player.masterSlot)?.duration
            ?? (master?.duration).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            ?? duration
        let target = max(0, end > 0 ? min(time, end) : time)
        let lo = max(0, target - 1.0)
        let hi = end > 0 ? min(end, target + 1.0) : target + 1.0
        let loop: ClosedRange<Double>? = (hi - lo > 0.02) ? (lo...hi) : nil
        markFocused = false
        if let loop {
            selection = loop
            selectionBand = nil
        } else if looping {
            looping = false
        }
        cursor = lo
        reveal(target)
        hearingRemoved = false
        moving(.to(lo, loop: loop)) { setActive(Player.masterSlot) }
        if loop != nil {
            if !looping { looping = true }
            selectionChanged()
        }
        playIfStopped()
    }

    /// Put the chosen fixes together with the song pass and loudness (engine `master`). The marks and settings
    /// are written first; a card fix still being made has to finish (its file is what goes in).
    /// `allowStale`: the user chose to keep card fixes made before their marker moved or changed as they are
    /// (engine `--allow-stale`); without it the engine refuses them (`staleChosenMarkIDs`).
    @discardableResult
    func buildMaster(allowStale: Bool = false) -> Bool {
        runMaster("master", allowStale ? ["--allow-stale"] : [], .building, String(localized: "완성본 만드는 중…")) { [weak self] ok, cancelled, text in
            guard let self else { return }
            if cancelled {
                self.status = String(localized: "완성본 만들기를 취소했어요")
            } else if ok {
                self.status = String(localized: "완성본을 만들었어요")
            } else if !Self.isUVMissing(text) {
                let summary = String(localized: "만들지 못했어요: ") + Self.lastError(text)
                self.presentError(
                    title: String(localized: "완성본을 만들지 못했어요"),
                    summary: summary,
                    detail: text,
                    actions: self.staleRemakeActions() + [AppError.Action(label: String(localized: "다시 시도"), primary: self.staleChosenMarkIDs.isEmpty, kind: .retryBuildMaster)]
                )
            }
        }
    }

    /// 변경된 마커 다시 만들기: the card fix of every marker whose chosen fix is stale, made again at the
    /// marker's place and settings now. Returns how many were started.
    @discardableResult
    func remakeStaleChosenFixes() -> Int {
        let ids = marks.map(\.id).filter { staleChosenMarkIDs.contains($0) }
        for id in ids { scheduleRender(id) }
        if !ids.isEmpty {
            let nums = staleChosenMarkNumbers.map(String.init).joined(separator: ", ")
            status = String(localized: "마커 \(nums)의 이펙트 수정본을 다시 만들어요")
        }
        return ids.count
    }

    /// The error action that remakes stale card fixes, when there are any.
    func staleRemakeActions() -> [AppError.Action] {
        staleChosenMarkIDs.isEmpty ? [] : [AppError.Action(label: String(localized: "변경된 마커 다시 만들기"), primary: true, kind: .remakeStaleFixes)]
    }

    /// Export to a new `<title>-<date>` folder in `dir` (engine `export`; it makes the 완성본 first if needed).
    /// `exportDAW` "reaper" adds a REAPER project (.rpp) of the song and its fixes.
    @discardableResult
    func exportMaster(to dir: URL, exportDAW: String? = nil, exportFormat: String? = nil, allowStale: Bool = false) -> Bool {
        var args = [dir.path]
        if let exportDAW { args += ["--daw", exportDAW] }
        if let exportFormat { args += ["--format", exportFormat] }
        if allowStale { args.append("--allow-stale") }
        return runMaster("export", args, .exporting,
                  String(localized: "내보내는 중…")) { [weak self] ok, cancelled, text in
            guard let self else { return }
            let line = text.split(separator: "\n").last { $0.hasPrefix("내보냄: ") }
            if cancelled {
                self.status = String(localized: "내보내기를 취소했어요")
            } else if ok, let line {
                let folder = URL(fileURLWithPath: String(line.dropFirst("내보냄: ".count)))
                self.lastExport = folder
                self.status = String(localized: "내보냈어요: \(folder.lastPathComponent)")
                if !AppModel.debugRun { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            } else if !Self.isUVMissing(text) {
                let summary = String(localized: "내보내지 못했어요: ") + Self.lastError(text)
                self.presentError(
                    title: String(localized: "내보내지 못했어요"),
                    summary: summary,
                    detail: text,
                    actions: self.staleRemakeActions() + [AppError.Action(label: String(localized: "다시 시도"), primary: self.staleChosenMarkIDs.isEmpty, kind: .retryExport(dir: dir, exportDAW: exportDAW, exportFormat: exportFormat, allowStale: allowStale))]
                )
            }
        }
    }

    @discardableResult
    private func runMaster(_ command: String, _ extra: [String], _ kind: MasterWork, _ busy: String,
                           needsFixes: Bool = true, done: @escaping (Bool, Bool, String) -> Void) -> Bool {
        guard let f = files, masterWork == nil else { return false }
        // the 완성본 is made of the fixes' files: one being made has to finish (a codec preview only reads the 완성본)
        if needsFixes, renderingMarkID != nil || !renderAgain.isEmpty || !renderWork.isEmpty {
            status = String(localized: "이펙트 수정본을 만드는 중이에요. 끝나면 다시 눌러 주세요")
            return false
        }
        // the 완성본 is made of the choices in marks.json: not from a file that is not this app's list any more
        if needsFixes { guard marksWritten() else { return false } } else { _ = writeMarks() }
        guard writeSettings() else {
            status = String(localized: "설정을 저장하지 못했어요")
            return false
        }
        masterWork = kind
        status = busy
        let jobKind: AppJob.Kind = kind == .building ? .master : (kind == .exporting ? .export : .codec)
        let started = launchEngineJob(
            kind: jobKind,
            title: busy,
            args: [command, f.root.path] + extra,
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.masterWork = nil
            if !cancelled { self.reloadMaster() }
            done(ok, cancelled, text)
        }
        if !started { masterWork = nil }
        return started
    }

    nonisolated static func lastError(_ text: String) -> String {
        let last = text.split(separator: "\n").last { $0.hasPrefix("✗") } ?? text.split(separator: "\n").last
        return last.map { String($0).replacingOccurrences(of: "✗ ", with: "") } ?? ""
    }

    func reloadMaster() {
        guard let f = files else { return }
        _ = f.changed("master.json")
        if let m = f.read(MasterFile.self, "master.json"), FileManager.default.fileExists(atPath: f.url(m.file).path) {
            master = m
            // a new 완성본: the old one keeps playing until the new audio is in
            if loadingSlots[Player.masterSlot] != f.url(m.file).path {
                if Player.isCodec(activeSlot) { leaveCodec() }
                codecPartner = nil
                // each one has a new file name, so the PCM cache of the earlier ones would pile up (80 MB each)
                let cache = f.root.appendingPathComponent(".cache")
                let keep = (m.file as NSString).deletingPathExtension + "-"
                for name in (try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []
                where name.hasPrefix("master-") && name.hasSuffix(".f32") && !name.hasPrefix(keep) {
                    try? FileManager.default.removeItem(at: cache.appendingPathComponent(name))
                }
                loadSource(slot: Player.masterSlot, file: f.url(m.file))
            }
        } else {
            master = nil
            if loadingSlots[Player.masterSlot] != nil || loadedSlots.contains(Player.masterSlot) { clearSlot(Player.masterSlot) }
        }
        reloadCodec()   // a preview belongs to one 완성본 file
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
    }

    /// codec.json: its versions into the codec slots when it was made from the 완성본 there now, else nothing
    /// (a new 완성본 removes it; an older one left behind is not that file's sound).
    func reloadCodec() {
        guard let f = files else { return }
        _ = f.changed("codec.json")
        // only the 완성본 there now, by the recipe the engine uses now (an older one is made again, not played)
        let c = f.read(CodecFile.self, "codec.json").flatMap { c in
            c.master_file == master?.file && c.recipe == CodecFile.currentRecipe
                && c.versions.allSatisfy { FileManager.default.fileExists(atPath: f.url($0.file).path) } ? c : nil
        }
        codec = c
        for (i, slot) in Player.codecSlots.enumerated() {
            if let c, let v = c.versions.first(where: { $0.preset == Self.codecPresets[i] }) {
                let url = f.url(v.file)
                if loadingSlots[slot] != url.path {
                    // new audio for this version: off it first, so its name never sits on the old sound
                    if activeSlot == slot { leaveCodec() }
                    loadSource(slot: slot, file: url, raw: (c.channels, c.sample_rate))   // mapped, no cache
                }
            } else if loadingSlots[slot] != nil || loadedSlots.contains(slot) {
                clearSlot(slot)
            }
        }
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
    }

    /// Each codec preset has its own slot, so a preview made again without one never moves another's name
    /// onto the audio still playing there.
    static let codecPresets = ["apple", "youtube", "spotify"]

    func codecSlot(of v: CodecFile.Version) -> Int? {
        guard codec?.versions.contains(where: { $0.preset == v.preset }) == true,
              let i = Self.codecPresets.firstIndex(of: v.preset) else { return nil }
        return Player.codecSlots.lowerBound + i
    }

    func codecVersion(slot: Int) -> CodecFile.Version? {
        guard Player.isCodec(slot) else { return nil }
        let preset = Self.codecPresets[slot - Player.codecSlots.lowerBound]
        return codec?.versions.first { $0.preset == preset }
    }

    /// A codec version is heard against its own 완성본 only while both slots hold those very files (a new
    /// 완성본 or preview keeps the old audio playing until the new is in).
    func codecReady(_ slot: Int) -> Bool {
        guard let f = files, let c = codec, let v = codecVersion(slot: slot) else { return false }
        return loadedFiles[slot] == f.url(v.file).path && loadedFiles[Player.masterSlot] == f.url(c.master_file).path
    }

    /// Why a codec version can't be heard yet: its own audio, or its 완성본's, is still coming in.
    func codecWait(_ slot: Int) -> String {
        guard let f = files, let v = codecVersion(slot: slot), loadedFiles[slot] == f.url(v.file).path else {
            return String(localized: "코덱 미리듣기를 읽는 중이에요")
        }
        return String(localized: "완성본을 읽는 중이에요")
    }

    /// Off a codec version (its audio is being replaced): to its 완성본, plainly, and out of the pair.
    private func leaveCodec() {
        codecPartner = nil
        hearingRemoved = false
        setActive(loadedSlots.contains(Player.masterSlot) ? Player.masterSlot : 0)
    }

    /// "YouTube · Opus 128"
    static func codecName(_ v: CodecFile.Version) -> String { "\(v.service) · \(v.codec) \(v.kbps)" }

    /// The codec version the top bar's switch pairs with the 완성본 now: the one playing, or the 완성본 heard
    /// after it with `.
    var codecPair: Int? {
        guard let c = codecPartner, activeSlot == c || activeSlot == Player.masterSlot else { return nil }
        return c
    }

    /// Hear a codec version (around a place, looping, when given): the 완성본 is the other side of `.
    func listenCodec(_ v: CodecFile.Version, around place: [Double]? = nil) {
        guard let slot = codecSlot(of: v) else { return }
        guard codecReady(slot) else { status = codecWait(slot); return }
        if bandSolo { bandSolo = false; applyBand() }
        var move: (at: Double, loop: ClosedRange<Double>?)?
        if let place, place.count == 2 {
            // to the end of the pair at most (a 완성본 with a longer ending runs past the original)
            let end = max(player?.source(slot)?.duration ?? 0, player?.source(Player.masterSlot)?.duration ?? 0)
            let r = max(0, place[0] - 0.5)...max(place[0], min(place[1] + 0.5, end))
            markFocused = false
            if r.upperBound - r.lowerBound > 0.02 {         // what the player can loop (Player.setLoop)
                selection = r
                selectionBand = nil
                move = (r.lowerBound, r)
            } else {
                if looping { looping = false }               // not an older loop elsewhere either
                move = (r.lowerBound, nil)
            }
            cursor = r.lowerBound
            reveal(place[0])
        }
        hearingRemoved = false      // a row or a place is that version itself, not its difference
        if let move {
            moving(.to(move.at, loop: move.loop)) { setActive(slot) }   // the move, its loop and the switch in one step
            if move.loop != nil {
                if !looping { looping = true }
                selectionChanged()
            }
        } else {
            setActive(slot)
        }
        playIfStopped()
    }

    /// The 완성본's row: hear it (against the original), or pause and play it. Either way it leaves a pair
    /// with a codec version: the row is the 완성본 itself.
    func masterRowTapped() {
        if activeSlot == Player.masterSlot {
            codecPartner = nil
            togglePlay()
        } else {
            listenMaster()
        }
    }

    /// 코덱 미리듣기 (engine `codec`): the 완성본 through the streaming codecs, decoded back. Needs a 완성본.
    func buildCodec() {
        runMaster("codec", [], .codec, String(localized: "코덱 미리듣기 만드는 중…"), needsFixes: false) { [weak self] ok, cancelled, text in
            guard let self else { return }
            if cancelled {
                self.status = String(localized: "코덱 미리듣기를 취소했어요")
            } else if ok {
                self.status = String(localized: "코덱 미리듣기를 만들었어요")
            } else if !Self.isUVMissing(text) {
                let errLine = Self.lastError(text)
                self.presentError(
                    title: String(localized: "코덱 미리듣기를 만들지 못했어요"),
                    summary: errLine,
                    detail: text,
                    actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryCodec)]
                )
            }
        }
    }
}
