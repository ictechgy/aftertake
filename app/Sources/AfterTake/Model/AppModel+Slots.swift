import Foundation

extension AppModel {
    /// Player slots 1-9 take fixes 1-9 of `owner` (nil: none), changing only the slots whose fix changed; then the
    /// spare slot follows. Called when a marker opens and whenever candidates.json changes.
    func fillSlots(for owner: String?) {
        fillNumberKeys(for: owner)
        followSpare()
    }

    /// The spare slot follows its fixed version: a new file reloads in place; gone, or now held by a number key too
    /// (its marker came back or arrived, and opened), it empties, and if it was playing the key takes over once loaded.
    private func followSpare() {
        guard let f = files, let id = spareCandidateID else { return }
        let keyed = (1...9).first { slotCandidate[$0] == id }
        if let c = candidates.first(where: { $0.id == id }), keyed == nil {
            if loadingSlots[Player.spareSlot] != f.url(c.file).path { loadSource(slot: Player.spareSlot, file: f.url(c.file)) }
        } else {
            let follow = activeSlot == Player.spareSlot ? keyed : nil, removed = hearingRemoved
            clearSlot(Player.spareSlot)
            if let s = follow { autoListen = (s, nil, id, removed, false) }   // after clearSlot, whose switch drops a waiting one
        }
    }

    private func fillNumberKeys(for owner: String?) {
        slotOwner = owner
        guard let f = files else { return }
        var wanted: [Int: Candidate] = [:]
        for c in candidates where owner != nil && c.mark_id == owner {
            if let n = number(of: c), (1...9).contains(n), wanted[n] == nil { wanted[n] = c }
        }
        for slot in 1...9 {
            if let c = wanted[slot] {
                if slotCandidate[slot] == c.id {
                    // a new render of the same fix (the user's cards): keep playing the previous one until the new
                    // audio has loaded; loadSource swaps it in place
                    if loadingSlots[slot] != f.url(c.file).path { loadSource(slot: slot, file: f.url(c.file)) }
                } else {
                    vacate(slot)   // never play the old audio under a new label
                    slotCandidate[slot] = c.id
                    if !takeSpare(into: slot, c, file: f.url(c.file)) { loadSource(slot: slot, file: f.url(c.file)) }
                }
            } else if loadingSlots[slot] != nil || slotCandidate[slot] != nil {
                vacate(slot)
            }
        }
    }

    /// A fix in the spare slot that now has a number key (its marker opened: one heard from its row before, or
    /// moved there when its marker was deleted) takes its audio along: what plays goes on from the key, the same tap
    /// and mode, instead of the original until the key had read the file again. A newer file of it is then read into
    /// the key and swapped in place, as for a new render. False when the spare has no audio of it.
    private func takeSpare(into slot: Int, _ c: Candidate, file: URL) -> Bool {
        let spare = Player.spareSlot
        guard let p = player, slotCandidate[spare] == c.id, loadedSlots.contains(spare), let had = loadedFiles[spare],
              let pcm = p.source(spare) else { return false }
        give(slot, pcm)
        loadingSlots[slot] = had
        loadedFiles[slot] = had
        peaks[slot] = peaks[spare]
        spectrograms[slot] = spectrograms[spare]
        loadedSlots.insert(slot)
        reads[had]?.slots.insert(slot)   // a spectrogram still being worked out comes here
        applyGains()                     // the same audio gets the same gain here
        if activeSlot == spare, p.moveActive(to: hearingRemoved ? Player.removed(slot) : slot) { activeSlot = slot }
        clearSlot(spare)                 // nothing plays from it any more, so nothing switches
        if had != file.path { loadSource(slot: slot, file: file) }
        return true
    }

    /// Empty a number key's slot for another fix. A fix heard from it (one whose marker was deleted, left playing
    /// when another marker opened) moves to the spare slot with its audio and keeps playing.
    private func vacate(_ slot: Int) {
        if activeSlot == slot, loadedSlots.contains(slot), let id = slotCandidate[slot],
           candidates.contains(where: { $0.id == id }), let p = player, let pcm = p.source(slot) {
            let spare = Player.spareSlot
            clearSlot(spare)
            give(spare, pcm)
            slotCandidate[spare] = id
            loadingSlots[spare] = loadedFiles[slot]
            loadedFiles[spare] = loadedFiles[slot]
            peaks[spare] = peaks[slot]
            spectrograms[spare] = spectrograms[slot]
            loadedSlots.insert(spare)
            if let had = loadedFiles[slot] { reads[had]?.slots.insert(spare) }   // a spectrogram still to come
            applyGains()   // the same audio gets the same gain there
            if p.moveActive(to: hearingRemoved ? Player.removed(spare) : spare) { activeSlot = spare }
        }
        clearSlot(slot)
    }

    func clearSlot(_ slot: Int) {
        loadingSlots[slot] = nil
        loadedFiles[slot] = nil
        slotCandidate[slot] = nil
        if slot == Player.spareSlot { spareLoadingID = nil; spareListen = nil }
        if slot == Player.masterSlot, lastHeard == .master { lastHeard = nil }
        if codecPartner == slot { codecPartner = nil }
        // a codec version going away (a new 완성본) leaves its 완성본 playing, not the original
        if activeSlot == slot { setActive(Player.isCodec(slot) && loadedSlots.contains(Player.masterSlot) ? Player.masterSlot : 0) }
        slotChanges[slot, default: 0] += 1
        if let p = player, p.source(slot) != nil, p.fadesOut(slot) {
            // just left while playing (a fix of the marker left, when the next one opens without a seek): its audio
            // stays until the crossfade is over (emptied now, the player would fade the blend out as a tail instead,
            // twice as long); nothing switches to it meanwhile. Stopped, a switch is at once and nothing reads it. Not
            // if the slot got audio since (the same audio, even: a read another slot shares)
            let change = slotChanges[slot]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak p] in
                if let self, let p, self.slotChanges[slot] == change { p.setSource(slot, nil) }
            }
        } else {
            player?.setSource(slot, nil)
        }
        peaks[slot] = nil; spectrograms[slot] = nil
        loadedSlots.remove(slot)
        analysisVersion += 1
    }

    /// A slot's audio into the player (an emptying of the slot still put off does not go ahead after this).
    private func give(_ slot: Int, _ pcm: PCM) {
        slotChanges[slot, default: 0] += 1
        player?.setSource(slot, pcm)
    }

    /// `raw`: a raw float32 file (a codec preview) with its layout, mapped as it is instead of decoded to a cache.
    /// A file already being read for another slot is not read again: this slot takes the same audio.
    func loadSource(slot: Int, file: URL, raw: (channels: Int, sampleRate: Double)? = nil) {
        guard let root else { return }
        loadingSlots[slot] = file.path
        if slot == 0 { status = String(localized: "오디오 읽는 중…") }
        if let read = reads[file.path] {
            read.slots.insert(slot)
            if let a = read.audio {
                // read already (its spectrogram is still being worked out): the audio comes in after this call, as
                // from any read, so a switch waiting for it is set up first
                let gen = files
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.files === gen, self.loadingSlots[slot] == file.path else { return }
                    self.took(a.pcm, a.peaks, from: file, into: slot)
                }
            }
            return
        }
        let read = Read(slot)
        reads[file.path] = read
        let cache = root.appendingPathComponent(".cache")
        // this very file worked out before (a marker opened again): only its audio is mapped again
        let stamp = ProjectFiles.stamp(at: file)
        let known = stamp.flatMap { s in analysed[file.path].flatMap { $0.stamp == s ? $0 : nil } }
        if known != nil { analysedClock += 1; analysed[file.path]?.used = analysedClock }
        let wantSpectrum = showSpectrum
        work.async { [weak self] in
            do {
                let pcm = try raw.map { try PCM.map(file, channels: $0.channels, sampleRate: $0.sampleRate) }
                    ?? PCM.load(file, cacheDir: cache)
                let pk = known?.peaks ?? Peaks(pcm)
                DispatchQueue.main.async {
                    guard let self, self.reads[file.path] === read else { return }
                    read.audio = (pcm, pk)
                    for s in read.slots.sorted() where self.loadingSlots[s] == file.path { self.took(pcm, pk, from: file, into: s) }
                }
                let sp: Spectrogram? = (wantSpectrum || known?.spectrogram != nil)
                    ? (known?.spectrogram ?? Spectrogram.compute(pcm))
                    : nil
                DispatchQueue.main.async {
                    guard let self else { return }
                    if known == nil, let stamp, self.root == root { self.remember(file.path, stamp, pk, sp) }
                    guard self.reads[file.path] === read else { return }
                    self.reads[file.path] = nil
                    if let sp {
                        for s in read.slots where self.loadingSlots[s] == file.path {
                            self.spectrograms[s] = sp
                            self.analysisVersion += 1
                        }
                    } else if self.showSpectrum {
                        self.ensureLoadedSpectrograms()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.reads[file.path] === read else { return }
                    self.reads[file.path] = nil
                    self.status = String(localized: "오디오를 읽지 못했어요: \(file.lastPathComponent)")
                    for s in read.slots.sorted() where self.loadingSlots[s] == file.path { self.readFailed(s) }
                }
            }
        }
    }

    /// A slot's audio is in: it plays from there now, and whatever waited for it goes ahead.
    private func took(_ pcm: PCM, _ pk: Peaks, from file: URL, into slot: Int) {
        give(slot, pcm)
        loadedFiles[slot] = file.path
        peaks[slot] = pk
        loadedSlots.insert(slot)
        analysisVersion += 1
        // only its own words: a warning or news said meanwhile (marks.json, AI marks) stays
        if slot == 0, status == String(localized: "오디오 읽는 중…") { status = "" }
        applyGains()
        if slot == 0 { autoCheckupIfNeeded() }
        if slot == Player.spareSlot, let id = spareCandidateID, spareLoadingID == id {
            spareLoadingID = nil
            if let w = spareListen, let c = candidates.first(where: { $0.id == id }) {
                spareListen = nil
                listen(to: c, at: w.markID, removed: w.removed, focus: w.focus)
            }
        }
        // a waiting switch goes once its fix is in; a difference also needs what it is taken from (the original),
        // so it waits for whichever of the two comes in last (the fix's read can finish first)
        if let a = autoListen, a.slot == slot || slot == Player.reference(of: a.slot) {
            guard loadedSlots.contains(a.slot), !a.removed || loadedSlots.contains(Player.reference(of: a.slot)) else { return }
            autoListen = nil
            if a.markID == nil || selectedMarkID == a.markID, slotCandidate[a.slot] == a.candidateID {
                hearingRemoved = a.removed
                setActive(a.slot)
                if a.autoplay { playIfStopped() }
            }
        }
    }

    /// A slot whose file did not read. A fix without a key lets its row go back to clickable. A number key keeps its
    /// fix but is reading nothing now, so opening the marker again, its digit or its row reads it again (the key
    /// used to stay "loading" for good), and nothing waits for it meanwhile.
    private func readFailed(_ slot: Int) {
        if slot == Player.spareSlot { clearSlot(slot); return }
        guard (1...9).contains(slot) else { return }
        loadingSlots[slot] = nil
        if autoListen?.slot == slot { autoListen = nil }
    }

    /// A number key holding a fix with no audio and no read going (its read failed): read it again.
    func readAgain(_ c: Candidate) {
        guard let f = files, let s = playSlot(of: c), (1...9).contains(s), !loadedSlots.contains(s), loadingSlots[s] == nil
        else { return }
        loadSource(slot: s, file: f.url(c.file))
    }

    /// A slot reading audio it does not have yet (its row shows a spinner meanwhile).
    func isReading(_ slot: Int) -> Bool { loadingSlots[slot] != nil && !loadedSlots.contains(slot) }

    private func remember(_ path: String, _ stamp: ProjectFiles.FileStamp, _ peaks: Peaks, _ spectrogram: Spectrogram?) {
        analysedClock += 1
        analysed[path] = (stamp, peaks, spectrogram, analysedClock)
        while analysed.count > Self.analysedLimit, let old = analysed.min(by: { $0.value.used < $1.value.used })?.key {
            analysed[old] = nil
        }
    }

    func ensureLoadedSpectrograms() {
        guard showSpectrum, let root else { return }
        for slot in loadedSlots.sorted() {
            guard spectrograms[slot] == nil, let path = loadedFiles[slot], let pcm = player?.source(slot) else { continue }
            let stamp = ProjectFiles.stamp(at: URL(fileURLWithPath: path))
            if let entry = analysed[path], stamp == nil || entry.stamp == stamp, let cached = entry.spectrogram {
                analysedClock += 1
                analysed[path]?.used = analysedClock
                spectrograms[slot] = cached
                analysisVersion += 1
                continue
            }
            guard !pendingSpectrogramPaths.contains(path) else { continue }
            pendingSpectrogramPaths.insert(path)
            let slotPeak = peaks[slot]
            work.async { [weak self] in
                let sp = Spectrogram.compute(pcm)
                let pk = slotPeak ?? Peaks(pcm)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingSpectrogramPaths.remove(path)
                    guard self.root == root else { return }
                    if let stamp { self.remember(path, stamp, pk, sp) }
                    var updated = false
                    for s in self.loadedSlots where self.loadedFiles[s] == path && self.spectrograms[s] == nil {
                        self.spectrograms[s] = sp
                        updated = true
                    }
                    if updated { self.analysisVersion += 1 }
                }
            }
        }
    }
}
