import AppKit
import Foundation

struct BeatMIDIImport: Decodable {
    struct Report: Decodable {
        let start_bar: Int
        let track_count: Int
        let clips: Int
        let drum_hits: Int
        let warnings: [String: Int]
    }
    let beat: BeatDocument
    let report: Report
    let base_updated: String
}

extension BeatModel {
    var canImportMIDI: Bool {
        !unreadable && !isPreviewingProposal && !recordingBusy && !importingAudio && !showVibePicker
    }

    func applyMIDIImport(_ result: BeatMIDIImport, to base: BeatDocument) {
        guard canImportMIDI, doc == base, result.base_updated == base.updated else {
            showError(String(localized: "변환 중 비트가 바뀌었어요. MIDI를 다시 가져와 주세요."))
            return
        }
        let next = result.beat
        let report = result.report
        guard let section = next.locate(bar: report.start_bar), next.sections.count <= BeatDocument.maxSections,
              next.tracks.count <= BeatDocument.maxTracks, next.effectiveClips.count <= BeatDocument.maxClips,
              next.effectiveInstruments.count <= BeatDocument.maxInstruments else {
            showError(String(localized: "변환 결과를 읽지 못했어요."))
            return
        }
        change(String(localized: "MIDI 가져오기")) { $0 = next }
        select(next.sections[section.section].id)
        let first = next.effectiveClips.dropFirst(base.effectiveClips.count).first
        selectedClipID = first?.id
        selectedInstrumentID = first?.track_id
        detailedMode = true
        editorTab = first == nil ? .section : .pianoRoll
        if first == nil { showGrid = true }
        let count = report.warnings.values.reduce(0, +)
        status = String(localized: "MIDI 트랙 \(report.track_count)개 · 클립 \(report.clips)개 · 드럼 \(report.drum_hits)타")
            + (count == 0 ? "" : String(localized: " · 조정 또는 생략 \(count)건"))
    }

    // MARK: DAW helpers

    var selectedClip: MidiClip? { selectedClipID.flatMap { activeDoc.clip($0) } }
    var selectedInstrument: InstrumentTrack? { selectedInstrumentID.flatMap { activeDoc.instrument($0) } }

    func soundForTrack(_ trackID: String) -> String {
        switch trackID {
        case "keys": return activeDoc.keys.sound
        case "bass": return activeDoc.bass.sound
        default: return activeDoc.instrument(trackID)?.sound ?? "lead"
        }
    }

    func gainDBForTrack(_ trackID: String) -> Double {
        switch trackID {
        case "keys": return activeDoc.keys.gain_db
        case "bass": return activeDoc.bass.gain_db
        default: return activeDoc.instrument(trackID)?.gain_db ?? 0
        }
    }

    func octaveShiftForTrack(_ trackID: String) -> Int {
        (activeDoc.instrument(trackID)?.octave ?? 0) * 12
    }

    func trackName(for trackID: String) -> String {
        switch trackID {
        case "keys": return String(localized: "건반")
        case "bass": return String(localized: "베이스")
        default: return activeDoc.instrument(trackID)?.name ?? activeDoc.audioTrack(trackID)?.name ?? trackID
        }
    }

    nonisolated static func shiftClips(_ clips: inout [MidiClip]?, fromBar thresholdBar: Int, deltaBars: Int, minBar: Int = 0) {
        guard deltaBars != 0, var list = clips else { return }
        for i in list.indices where list[i].start_bar >= thresholdBar {
            list[i].start_bar = max(minBar, list[i].start_bar + deltaBars)
        }
        clips = list
    }

    // MARK: step hit parameters & drum tracks

    func setStepParams(_ track: String, _ step: Int, offset: Double?, ratchet: Int?, prob: Double?, gesture g: Int? = nil) {
        guard let i = docSelectedIndex, doc.sections[i].pattern.hit(track, step) != nil else { return }
        let secID = doc.sections[i].id
        let cleanOff = offset.flatMap { v -> Double? in
            let c = min(0.45, max(-0.45, v))
            return abs(c) < 0.005 ? nil : (c * 1000).rounded() / 1000
        }
        let cleanRat: Int? = ratchet.flatMap { r in
            guard r > 1 else { return nil }
            return [2, 3, 4, 6, 8].min { abs($0 - r) < abs($1 - r) }
        }
        let cleanProb = prob.flatMap { p -> Double? in
            let c = min(1.0, max(0.1, p))
            return c >= 0.999 ? nil : (c * 100).rounded() / 100
        }
        change(String(localized: "칸 세부 설정"), gesture: g) { d in
            guard let idx = d.sectionIndex(secID) else { return }
            d.sections[idx].pattern.setHit(track, step, offset: cleanOff, ratchet: cleanRat, prob: cleanProb)
        }
    }

    @discardableResult
    func addDrumTrack(sound: String = "perc", name: String? = nil) -> String? {
        guard doc.tracks.count < BeatDocument.maxTracks else {
            status = String(localized: "드럼 트랙은 최대 \(BeatDocument.maxTracks)개까지 넣을 수 있어요")
            return nil
        }
        let validSound = BeatVoices.drumSounds.contains(where: { $0.id == sound }) ? sound : "perc"
        let existingIDs = Set(doc.mixerRowIDs)
        var tid = validSound
        if existingIDs.contains(tid) {
            repeat { tid = "\(validSound)-\(BeatDocument.newID())" } while existingIDs.contains(tid)
        }
        let displayName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let track = BeatTrack(
            id: tid,
            name: (displayName?.isEmpty == false) ? displayName! : BeatVoices.drumName(validSound),
            sound: validSound
        )
        change(String(localized: "드럼 트랙 추가")) { $0.tracks.append(track) }
        audition(track)
        return tid
    }

    func removeDrumTrack(_ id: String) {
        guard doc.tracks.count > 1, let idx = doc.tracks.firstIndex(where: { $0.id == id }) else { return }
        change(String(localized: "드럼 트랙 삭제")) { d in
            guard d.tracks.count > 1 else { return }
            d.tracks.remove(at: idx)
            for si in d.sections.indices {
                d.sections[si].pattern.hits[id] = nil
                d.sections[si].mute.removeAll { $0 == id }
                if var fills = d.sections[si].fills {
                    for fi in fills.indices { fills[fi].hits[id] = nil }
                    d.sections[si].fills = fills
                }
            }
        }
        removeFromSolo(id)
    }

    func setTrackPitch(_ id: String, _ semitones: Double, gesture g: Int? = nil) {
        guard doc.track(id) != nil else { return }
        let clamped = min(24.0, max(-24.0, semitones))
        let clean: Double? = abs(clamped) < 0.01 ? nil : (clamped * 10).rounded() / 10
        change(String(localized: "드럼 음높이 바꾸기"), gesture: g) { d in
            if let ti = d.tracks.firstIndex(where: { $0.id == id }) { d.tracks[ti].pitch_semi = clean }
        }
    }

    func setTrackPan(_ id: String, _ pan: Double, gesture g: Int? = nil) {
        guard doc.track(id) != nil else { return }
        let clean = min(1.0, max(-1.0, (pan * 100).rounded() / 100))
        change(String(localized: "드럼 팬 바꾸기"), gesture: g) { d in
            if let ti = d.tracks.firstIndex(where: { $0.id == id }) { d.tracks[ti].pan = clean }
        }
    }

    func setTrackRoomSend(_ id: String, _ send: Double?, gesture g: Int? = nil) {
        guard doc.track(id) != nil else { return }
        let clean = send.map { min(1.0, max(0.0, ($0 * 100).rounded() / 100)) }
        change(String(localized: "드럼 공간감 바꾸기"), gesture: g) { d in
            if let ti = d.tracks.firstIndex(where: { $0.id == id }) { d.tracks[ti].room_send = clean }
        }
    }

    func importDrumSample(url: URL, forTrack trackID: String) {
        guard doc.track(trackID) != nil else { return }
        let projectRoot = root
        status = String(localized: "샘플 불러오는 중…")
        buildQueue.async { [weak self] in
            do {
                let relPath = try BeatSampleLoader.importSample(from: url, into: projectRoot)
                DispatchQueue.main.async {
                    guard let self, !self.isClosed, self.doc.track(trackID) != nil else { return }
                    self.change(String(localized: "커스텀 샘플 지정")) { d in
                        if let ti = d.tracks.firstIndex(where: { $0.id == trackID }) {
                            d.tracks[ti].sample = relPath
                        }
                    }
                    if let updated = self.doc.track(trackID) {
                        self.audition(updated)
                        self.status = String(localized: "샘플 적용됨: \(url.lastPathComponent)")
                    }
                }
            } catch BeatSampleError.tooLarge {
                DispatchQueue.main.async {
                    self?.showError(String(localized: "25 MB 이하의 오디오 파일만 불러올 수 있어요"))
                }
            } catch {
                DispatchQueue.main.async {
                    self?.showError(String(localized: "샘플 파일을 읽지 못했어요 (WAV/AIFF/MP3/M4A)"))
                }
            }
        }
    }

    func clearDrumSample(forTrack trackID: String) {
        guard let t = doc.track(trackID), t.sample != nil else { return }
        change(String(localized: "기본 드럼 소리로 되돌리기")) { d in
            if let ti = d.tracks.firstIndex(where: { $0.id == trackID }) { d.tracks[ti].sample = nil }
        }
        if let updated = doc.track(trackID) { audition(updated) }
    }

    // MARK: drum fills

    @discardableResult
    func addFill(preset: DrumFillPreset, inSection sectionID: String, atBar startBar: Int) -> String? {
        guard let i = doc.sectionIndex(sectionID) else { return nil }
        let sec = doc.sections[i]
        let sb = min(sec.bars - 1, max(0, startBar))
        var fill = preset.makeFill(atBar: sb)
        fill.bars = min(fill.bars, sec.bars - sb)
        change(String(localized: "드럼 필인 추가")) { d in
            guard let idx = d.sectionIndex(sectionID) else { return }
            var fills = d.sections[idx].fills ?? []
            if fill.replace {
                fills.removeAll { $0.replace && $0.start_bar == sb }
            }
            fills.append(fill)
            fills.sort { $0.start_bar < $1.start_bar }
            d.sections[idx].fills = fills
        }
        return fill.id
    }

    func removeFill(_ fillID: String, inSection sectionID: String) {
        guard doc.sectionIndex(sectionID) != nil else { return }
        change(String(localized: "드럼 필인 삭제")) { d in
            guard let idx = d.sectionIndex(sectionID), var fills = d.sections[idx].fills else { return }
            fills.removeAll { $0.id == fillID }
            d.sections[idx].fills = fills.isEmpty ? nil : fills
        }
    }

    func toggleFillStep(_ fillID: String, inSection sectionID: String, track: String, step: Int) {
        guard doc.sectionIndex(sectionID) != nil else { return }
        change(String(localized: "필인 칸 바꾸기")) { d in
            guard let idx = d.sectionIndex(sectionID),
                  var fills = d.sections[idx].fills,
                  let fi = fills.firstIndex(where: { $0.id == fillID }) else { return }
            let maxStep = fills[fi].bars * 16
            guard (0..<maxStep).contains(step) else { return }
            var row = fills[fi].hits[track] ?? []
            if row.contains(where: { $0.step == step }) {
                row.removeAll { $0.step == step }
            } else {
                row.append(StepHit(step: step, vel: Self.defaultVel(track, step)))
                row.sort { $0.step < $1.step }
            }
            fills[fi].hits[track] = row.isEmpty ? nil : row
            d.sections[idx].fills = fills
        }
    }

    // MARK: instrument tracks

    @discardableResult
    func addInstrumentTrack(name: String? = nil, sound: String = "lead", color: String? = nil,
                            createStarterClip: Bool = true) -> String? {
        guard doc.effectiveInstruments.count < BeatDocument.maxInstruments else {
            status = String(localized: "악기 트랙은 최대 \(BeatDocument.maxInstruments)개까지 넣을 수 있어요")
            return nil
        }
        let validSound = soundBank.sanitized(sound, for: .instrument)
        let existingIDs = Set(doc.mixerRowIDs)
        var iid = "inst-" + BeatDocument.newID()
        while existingIDs.contains(iid) { iid = "inst-" + BeatDocument.newID() }
        let palette = InstrumentTrack.palette
        let chosenColor = color ?? palette[doc.effectiveInstruments.count % palette.count]
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let inst = InstrumentTrack(
            id: iid,
            name: (trimmed?.isEmpty == false) ? trimmed! : BeatVoices.soundName(validSound),
            sound: validSound,
            color: chosenColor
        )
        var newClipID: String?
        let selIdx = docSelectedIndex ?? 0
        let secStart = doc.startBar(of: selIdx)
        let secBars = selIdx < doc.sections.count ? doc.sections[selIdx].bars : 4
        let clipBars = max(1, min(4, secBars))

        change(String(localized: "악기 트랙 추가")) { d in
            var list = d.instruments ?? []
            list.append(inst)
            d.instruments = list
            if createStarterClip && (d.clips?.count ?? 0) < BeatDocument.maxClips {
                let clip = MidiClip(
                    id: "clip-" + BeatDocument.newID(),
                    track_id: iid,
                    name: inst.name,
                    start_bar: secStart,
                    bars: clipBars,
                    notes: []
                )
                var clips = d.clips ?? []
                clips.append(clip)
                d.clips = clips
                newClipID = clip.id
            }
        }
        selectedInstrumentID = iid
        if let cid = newClipID {
            selectedClipID = cid
            editorTab = .pianoRoll
        }
        auditionNote(sound: validSound, midi: 60)
        return iid
    }

    func removeInstrumentTrack(_ id: String) {
        guard doc.instrument(id) != nil else { return }
        guard !pendingMIDIRecordings.contains(where: { $0.clip.track_id == id }) else {
            showSoundWarnings([String(localized: "대기 중인 MIDI 녹음이 남아 있는 트랙은 삭제할 수 없어요")])
            return
        }
        change(String(localized: "악기 트랙 삭제")) { d in
            var list = d.instruments ?? []
            list.removeAll { $0.id == id }
            d.instruments = list.isEmpty ? nil : list
            if var clips = d.clips {
                clips.removeAll { $0.track_id == id }
                d.clips = clips.isEmpty ? nil : clips
            }
        }
        removeFromSolo(id)
        if selectedInstrumentID == id { selectedInstrumentID = doc.effectiveInstruments.first?.id }
    }

    func renameInstrumentTrack(_ id: String, _ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, doc.instrument(id) != nil else { return }
        change(String(localized: "악기 이름 바꾸기")) { d in
            if let idx = d.instruments?.firstIndex(where: { $0.id == id }) { d.instruments?[idx].name = trimmed }
        }
    }

    func setInstrumentSound(_ id: String, _ sound: String) {
        guard let inst = doc.instrument(id) else { return }
        let valid = soundBank.sanitized(sound, for: .instrument)
        guard valid != inst.sound || inst.au_instrument != nil else { return }
        pendingCrossfade = true
        change(String(localized: "악기 음색 바꾸기")) { d in
            if let idx = d.instruments?.firstIndex(where: { $0.id == id }) {
                d.instruments?[idx].sound = valid
                d.instruments?[idx].au_instrument = nil
            }
        }
        auditionNote(sound: valid, midi: 60 + (inst.octave ?? 0) * 12, gainDB: inst.gain_db)
    }

    func auditionTrackNote(_ row: String, midi: Int, velocity: Double = 0.85) {
        let pitch = min(108, max(21, midi + octaveShiftForTrack(row)))
        let sound = soundForTrack(row)
        let gainDB = gainDBForTrack(row)
        guard let plugin = activeDoc.instrument(row)?.au_instrument, plugin.bypass != true else {
            auditionNote(sound: sound, midi: pitch, velocity: velocity, gainDB: gainDB)
            return
        }
        let stepFrames = BeatScheduler.stepFrames(tempo: activeDoc.tempo)
        midiLive.queue.async { [weak self] in
            let result = Result {
                let au = try BeatAUHost.instantiateForRender(plugin)
                let renderer = try BeatAURenderUnit(au, instrument: true, offline: true, stepFrames: stepFrames)
                let release = BeatVoices.frames(0.32)
                return try BeatAUHost.renderClip([
                    BeatAUClipEvent(frame: 0, status: 0x90, note: UInt8(pitch), velocity: UInt8(max(1, min(127, velocity * 127)))),
                    BeatAUClipEvent(frame: release, status: 0x80, note: UInt8(pitch), velocity: 0),
                ], stepFrames: stepFrames, maxFrames: release + BeatVoices.frames(6), to: renderer)
            }
            DispatchQueue.main.async {
                guard let self, !self.isClosed else { return }
                if let voice = try? result.get() {
                    self.player.audition(voice, gain: BeatVoices.keysGain * Self.db(gainDB))
                } else {
                    self.auditionNote(sound: sound, midi: pitch, velocity: velocity, gainDB: gainDB)
                    self.showSoundWarnings([BeatAUHost.warning(plugin, instrument: true)])
                }
            }
        }
    }

    func setInstrumentGain(_ id: String, _ db: Double, gesture g: Int? = nil) {
        guard doc.instrument(id) != nil else { return }
        let clamped = min(12.0, max(-24.0, (db * 2).rounded() / 2))
        change(String(localized: "악기 크기 바꾸기"), gesture: g) { d in
            if let idx = d.instruments?.firstIndex(where: { $0.id == id }) { d.instruments?[idx].gain_db = clamped }
        }
    }

    func setInstrumentPan(_ id: String, _ pan: Double, gesture g: Int? = nil) {
        guard doc.instrument(id) != nil else { return }
        let clean = min(1.0, max(-1.0, (pan * 100).rounded() / 100))
        change(String(localized: "악기 팬 바꾸기"), gesture: g) { d in
            if let idx = d.instruments?.firstIndex(where: { $0.id == id }) { d.instruments?[idx].pan = clean }
        }
    }

    func setInstrumentRoomSend(_ id: String, _ send: Double, gesture g: Int? = nil) {
        guard doc.instrument(id) != nil else { return }
        let clean = min(1.0, max(0.0, (send * 100).rounded() / 100))
        change(String(localized: "악기 공간감 바꾸기"), gesture: g) { d in
            if let idx = d.instruments?.firstIndex(where: { $0.id == id }) { d.instruments?[idx].room_send = clean }
        }
    }

    func setInstrumentOctave(_ id: String, _ octave: Int) {
        guard doc.instrument(id) != nil else { return }
        let clean: Int? = octave == 0 ? nil : min(2, max(-2, octave))
        change(String(localized: "옥타브 바꾸기")) { d in
            if let idx = d.instruments?.firstIndex(where: { $0.id == id }) { d.instruments?[idx].octave = clean }
        }
    }

    func toggleInstrumentMute(_ id: String) {
        guard let inst = doc.instrument(id) else { return }
        if doc.mixer?[id]?.mute != nil {
            toggleMixerMute(id)
            return
        }
        let nextMuted: Bool? = (inst.muted == true) ? nil : true
        change(String(localized: "악기 뮤트")) { d in
            if let idx = d.instruments?.firstIndex(where: { $0.id == id }) { d.instruments?[idx].muted = nextMuted }
        }
    }

    /// Audition a single MIDI note for Piano Roll interaction.
    func auditionNote(sound: String, midi: Int, velocity: Double = 0.85, gainDB: Double = 0) {
        let clampedMidi = min(108, max(21, midi))
        let clampedVel = min(1.0, max(0.05, velocity))
        let held = BeatVoices.frames(0.32)
        let gain = BeatVoices.keysGain * Self.db(gainDB)
        if BeatVoices.builtInInstrumentSounds.contains(sound) {
            player.audition(BeatVoices.synthVoice(sound, midi: clampedMidi, held: held, vel: clampedVel), gain: gain)
            return
        }
        let soundBank = soundBank
        buildQueue.async { [weak self] in
            let render = soundBank.makeRenderer(soundBank.resolve(sound), for: .instrument)
            let note = render(clampedMidi, held, clampedVel)
            DispatchQueue.main.async {
                guard let self, !self.isClosed else { return }
                self.player.audition(note.voice, gain: gain)
                if let w = note.warning { self.showSoundWarnings([w]) }
            }
        }
    }

    // MARK: MIDI clips & Piano Roll editing

    @discardableResult
    func addClip(trackID: String, startBar: Int, bars: Int = 4, name: String? = nil,
                 switchToPianoRoll: Bool = true) -> String? {
        let validTarget = trackID == "keys" || trackID == "bass" || doc.instrument(trackID) != nil
        guard validTarget else { return nil }
        guard doc.effectiveClips.count < BeatDocument.maxClips else {
            status = String(localized: "MIDI 클립은 최대 \(BeatDocument.maxClips)개까지 넣을 수 있어요")
            return nil
        }
        let maxStart = max(0, doc.totalBars - 1)
        let sb = min(maxStart, max(0, startBar))
        let cb = min(64, max(1, bars))
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clip = MidiClip(
            id: "clip-" + BeatDocument.newID(),
            track_id: trackID,
            name: (trimmed?.isEmpty == false) ? trimmed! : trackName(for: trackID),
            start_bar: sb,
            bars: cb,
            notes: []
        )
        change(String(localized: "MIDI 클립 추가")) { d in
            var clips = d.clips ?? []
            clips.append(clip)
            d.clips = clips
        }
        selectedClipID = clip.id
        if trackID != "keys" && trackID != "bass" { selectedInstrumentID = trackID }
        if switchToPianoRoll {
            detailedMode = true
            editorTab = .pianoRoll
        }
        return clip.id
    }

    func deleteClip(_ id: String) {
        guard doc.clip(id) != nil else { return }
        change(String(localized: "MIDI 클립 삭제")) { d in
            var clips = d.clips ?? []
            clips.removeAll { $0.id == id }
            d.clips = clips.isEmpty ? nil : clips
        }
        if selectedClipID == id { selectedClipID = doc.effectiveClips.first?.id }
    }

    @discardableResult
    func duplicateClip(_ id: String) -> String? {
        guard doc.effectiveClips.count < BeatDocument.maxClips, let src = doc.clip(id) else { return nil }
        let nextStart = min(max(0, doc.totalBars - 1), src.start_bar + src.bars)
        var copy = src
        copy.id = "clip-" + BeatDocument.newID()
        copy.start_bar = nextStart
        copy.notes = src.notes.map { var n = $0; n.id = BeatDocument.newID(); return n }
        change(String(localized: "MIDI 클립 복제")) { d in
            var clips = d.clips ?? []
            clips.append(copy)
            d.clips = clips
        }
        selectedClipID = copy.id
        return copy.id
    }

    func splitClip(_ id: String, atBar splitBar: Int) {
        guard doc.effectiveClips.count < BeatDocument.maxClips,
              let src = doc.clip(id),
              splitBar > src.start_bar,
              splitBar < src.start_bar + src.bars else { return }
        let leftBars = splitBar - src.start_bar
        let rightBars = (src.start_bar + src.bars) - splitBar
        let loopBars = src.effectiveLoopBars
        let loopSteps = Double(loopBars * 16)
        let reps = max(1, (src.bars + loopBars - 1) / loopBars)
        let splitStep = Double(leftBars * 16)
        let totalSteps = Double(src.bars * 16)

        var leftNotes: [MidiNote] = []
        var rightNotes: [MidiNote] = []
        for rep in 0..<reps {
            let off = Double(rep * loopBars * 16)
            for nt in src.notes where nt.step < loopSteps {
                let absStep = off + nt.step
                guard absStep < totalSteps else { continue }
                let absEnd = min(totalSteps, absStep + nt.len)
                if absStep < splitStep {
                    leftNotes.append(MidiNote(
                        id: BeatDocument.newID(), pitch: nt.pitch,
                        step: absStep, len: max(0.25, min(absEnd, splitStep) - absStep), vel: nt.vel
                    ))
                }
                if absEnd > splitStep {
                    let rStart = max(0.0, absStep - splitStep)
                    let rLen = max(0.25, (absEnd - splitStep) - rStart)
                    rightNotes.append(MidiNote(
                        id: BeatDocument.newID(), pitch: nt.pitch, step: rStart, len: rLen, vel: nt.vel
                    ))
                }
            }
        }
        let left = MidiClip(id: src.id, track_id: src.track_id, name: src.name,
                            start_bar: src.start_bar, bars: leftBars, loop_bars: nil,
                            notes: leftNotes, muted: src.muted)
        let right = MidiClip(id: "clip-" + BeatDocument.newID(), track_id: src.track_id,
                             name: src.name.isEmpty ? "" : "\(src.name) (2)",
                             start_bar: splitBar, bars: rightBars, loop_bars: nil,
                             notes: rightNotes, muted: src.muted)
        change(String(localized: "MIDI 클립 분할")) { d in
            var clips = d.clips ?? []
            if let idx = clips.firstIndex(where: { $0.id == id }) {
                clips[idx] = left
                clips.insert(right, at: idx + 1)
            }
            d.clips = clips
        }
        selectedClipID = left.id
    }

    func moveClip(_ id: String, toStartBar bar: Int, gesture g: Int? = nil) {
        guard doc.clip(id) != nil else { return }
        let sb = max(0, bar)
        change(String(localized: "MIDI 클립 옮기기"), gesture: g) { d in
            if let idx = d.clips?.firstIndex(where: { $0.id == id }) { d.clips?[idx].start_bar = sb }
        }
    }

    func resizeClip(_ id: String, bars: Int, gesture g: Int? = nil) {
        guard doc.clip(id) != nil else { return }
        let cb = min(64, max(1, bars))
        change(String(localized: "MIDI 클립 길이 바꾸기"), gesture: g) { d in
            if let idx = d.clips?.firstIndex(where: { $0.id == id }) {
                d.clips?[idx].bars = cb
                if let lb = d.clips?[idx].loop_bars, lb >= cb { d.clips?[idx].loop_bars = nil }
            }
        }
    }

    func setClipLoopBars(_ id: String, loopBars: Int?) {
        guard let c = doc.clip(id) else { return }
        let clean: Int? = loopBars.flatMap { l -> Int? in
            let v = min(c.bars, max(1, l))
            return v >= c.bars ? nil : v
        }
        change(String(localized: "클립 루프 길이 바꾸기")) { d in
            if let idx = d.clips?.firstIndex(where: { $0.id == id }) { d.clips?[idx].loop_bars = clean }
        }
    }

    func toggleClipMute(_ id: String) {
        guard let c = doc.clip(id) else { return }
        let next: Bool? = (c.muted == true) ? nil : true
        change(String(localized: "클립 뮤트")) { d in
            if let idx = d.clips?.firstIndex(where: { $0.id == id }) { d.clips?[idx].muted = next }
        }
    }

    func renameClip(_ id: String, _ name: String) {
        guard doc.clip(id) != nil else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        change(String(localized: "클립 이름 바꾸기")) { d in
            if let idx = d.clips?.firstIndex(where: { $0.id == id }) { d.clips?[idx].name = clean }
        }
    }

    @discardableResult
    func addMidiNote(clipID: String, pitch: Int, step: Double, len: Double,
                     vel: Double = 0.85, gesture g: Int? = nil) -> String? {
        guard let clip = doc.clip(clipID) else { return nil }
        let maxStep = Double(clip.effectiveLoopBars * 16)
        let s = max(0, min(maxStep - 0.25, (step * 1000).rounded() / 1000))
        let l = min(64, max(0.25, (len * 1000).rounded() / 1000))
        let p = min(108, max(21, pitch))
        let v = min(1.0, max(0.05, vel))
        let note = MidiNote(id: BeatDocument.newID(), pitch: p, step: s, len: l, vel: v)
        change(String(localized: "음표 찍기"), gesture: g) { d in
            if let idx = d.clips?.firstIndex(where: { $0.id == clipID }) {
                d.clips?[idx].notes.append(note)
                d.clips?[idx].notes.sort { ($0.step, $0.pitch) < ($1.step, $1.pitch) }
            }
        }
        return note.id
    }

    func updateMidiNotes(clipID: String, actionName: String, gesture g: Int? = nil,
                         _ transform: (inout [MidiNote]) -> Void) {
        guard let clip = doc.clip(clipID) else { return }
        let maxStep = Double(clip.effectiveLoopBars * 16)
        change(actionName, gesture: g) { d in
            guard let idx = d.clips?.firstIndex(where: { $0.id == clipID }),
                  var notes = d.clips?[idx].notes else { return }
            transform(&notes)
            notes = notes.compactMap { nt -> MidiNote? in
                guard nt.step.isFinite, nt.len.isFinite, nt.vel.isFinite else { return nil }
                let s = max(0, (nt.step * 1000).rounded() / 1000)
                guard s < maxStep else { return nil }
                return MidiNote(
                    id: nt.id,
                    pitch: min(108, max(21, nt.pitch)),
                    step: s,
                    len: min(64, max(0.25, (nt.len * 1000).rounded() / 1000)),
                    vel: min(1.0, max(0.05, (nt.vel * 1000).rounded() / 1000))
                )
            }.sorted { ($0.step, $0.pitch) < ($1.step, $1.pitch) }
            d.clips?[idx].notes = notes
        }
    }

    func quantizeClip(_ id: String, gridSteps: Double) {
        guard gridSteps > 0, let clip = doc.clip(id) else { return }
        let maxStep = Double(clip.effectiveLoopBars * 16)
        updateMidiNotes(clipID: id, actionName: String(localized: "음표 박자 맞추기")) { notes in
            for i in notes.indices {
                let q = (notes[i].step / gridSteps).rounded() * gridSteps
                notes[i].step = min(maxStep - 0.25, max(0, q))
            }
        }
    }

    func humanizeClip(_ id: String) {
        guard let clip = doc.clip(id) else { return }
        let maxStep = Double(clip.effectiveLoopBars * 16)
        let seed = doc.seed
        updateMidiNotes(clipID: id, actionName: String(localized: "음표 사람 손맛")) { notes in
            for i in notes.indices {
                var r = SplitMix.hash(seed &+ i, notes[i].pitch, Int(notes[i].step * 4), 77)
                let dt = max(-0.08, min(0.08, r.gauss() * 0.03))
                let dv = (r.unit() - 0.5) * 0.14
                notes[i].step = min(maxStep - 0.25, max(0, notes[i].step + dt))
                notes[i].vel = min(1.0, max(0.25, notes[i].vel + dv))
            }
        }
    }

    func transposeClip(_ id: String, semitones: Int, noteIDs: Set<String>? = nil) {
        guard semitones != 0 else { return }
        updateMidiNotes(clipID: id, actionName: String(localized: "음표 높낮이 옮기기")) { notes in
            for i in notes.indices {
                if let noteIDs, !noteIDs.contains(notes[i].id) { continue }
                notes[i].pitch = min(108, max(21, notes[i].pitch + semitones))
            }
        }
    }

    /// Materialize the auto-generated keys chords or bassline of a section into an editable Piano Roll clip.
    @discardableResult
    func convertChordsToMidiClip(part: String, sectionID: String) -> String? {
        guard part == "keys" || part == "bass",
              let secIdx = doc.sectionIndex(sectionID) else { return nil }
        let sec = doc.sections[secIdx]
        let startBar = doc.startBar(of: secIdx)
        let endBar = startBar + sec.bars

        var held: Chord?
        for idx in 0..<secIdx {
            let prev = doc.sections[idx]
            for j in 0..<prev.bars {
                let slot = prev.chordSlot(j)
                if slot < prev.chords.count, let sym = prev.chords[slot] {
                    if sym == Chord.noChord { held = nil } else if let c = Chord(sym) { held = c }
                }
            }
        }

        let kickTrackID = doc.tracks.first { $0.sound == "kick" || $0.sound == "808-kick" }?.id
        var notes: [MidiNote] = []
        for j in 0..<sec.bars {
            let slot = sec.chordSlot(j)
            var chord = held
            var rest = false
            if slot < sec.chords.count, let sym = sec.chords[slot] {
                if sym == Chord.noChord { rest = true; chord = nil } else if let c = Chord(sym) { chord = c }
            }
            held = rest ? nil : chord
            guard let c = chord, !rest else { continue }
            if part == "keys" {
                for strike in BeatScheduler.keysRhythm(doc.keys.rhythm) {
                    let s = Double(j * 16 + strike.step)
                    let l = max(0.5, Double(strike.len) - 0.15)
                    for m in c.voicing {
                        notes.append(MidiNote(id: BeatDocument.newID(), pitch: m, step: s, len: l, vel: strike.vel))
                    }
                }
            } else {
                let pBar = j % max(1, sec.pattern.bars)
                let kickSteps = (kickTrackID.flatMap { sec.pattern.hits[$0] } ?? [])
                    .filter { $0.step / 16 == pBar }.map { $0.step % 16 }
                for nt in BeatScheduler.bassRhythm(doc.bass.rhythm, kicks: kickSteps) {
                    let s = Double(j * 16 + nt.step)
                    let l = max(0.5, Double(nt.len) - 0.1)
                    notes.append(MidiNote(id: BeatDocument.newID(), pitch: c.bassNote, step: s, len: l, vel: nt.vel))
                }
            }
        }

        let clip = MidiClip(
            id: "clip-" + BeatDocument.newID(),
            track_id: part,
            name: "\(sec.name) · \(trackName(for: part))",
            start_bar: startBar,
            bars: sec.bars,
            loop_bars: nil,
            notes: notes
        )
        change(String(localized: "코드/베이스를 피아노 롤로 변환")) { d in
            var clips = d.clips ?? []
            clips.removeAll { $0.track_id == part && $0.start_bar >= startBar && $0.start_bar < endBar }
            clips.append(clip)
            d.clips = clips
        }
        selectedClipID = clip.id
        detailedMode = true
        editorTab = .pianoRoll
        return clip.id
    }

    // MARK: per-track WAV stem export

    func exportStems() {
        guard !exporting, !exportingMIDI, !exportingStems, !unreadable else { return }
        exportingStems = true
        let d = doc
        let masterNotice = d.master?.au_inserts?.contains(where: { $0.bypass != true }) == true
            ? String(localized: "마스터 Audio Unit 이펙트가 각 스템에 적용돼요.") : ""
        status = [String(localized: "트랙별 스템 파일 만드는 중…"), masterNotice].filter { !$0.isEmpty }.joined(separator: "\n")
        let bank = soundBank
        let loader = sampleLoader
        let projectRoot = root
        let baseDir = root.appendingPathComponent("bases")

        buildQueue.async { [weak self] in
            let h = Self.hash(d, soundBank: bank, sampleLoader: loader, projectRoot: projectRoot)
            let snap = BeatScheduler(soundBank: bank, projectRoot: projectRoot, sampleLoader: loader).build(d, offline: true)
            let outDir = baseDir.appendingPathComponent("stems-\(h)", isDirectory: true)
            let stage = baseDir.appendingPathComponent(".stems-\(UUID().uuidString)", isDirectory: true)
            let activeRows = snap.activeRows
            let stemRows = snap.rowIDs.indices.filter { row in
                activeRows.contains(row) && !snap.renderPlan.rows[row].mute
            }

            var written = 0
            var failure: Error?
            do {
                try snap.validateAudioForExport()
                let files = FileManager.default
                try files.createDirectory(at: stage, withIntermediateDirectories: true)
                defer { try? files.removeItem(at: stage) }
                try BeatMixer.renderStemExport(snap, groups: stemRows.map { [$0] }) { index, pcm in
                    let row = stemRows[index]
                    let rowID = snap.rowIDs[row]
                    let displayName: String
                    if let t = d.track(rowID) {
                        displayName = t.name
                    } else if rowID == "keys" {
                        displayName = String(localized: "건반")
                    } else if rowID == "bass" {
                        displayName = String(localized: "베이스")
                    } else if let inst = d.instrument(rowID) {
                        displayName = inst.name
                    } else if let track = d.audioTrack(rowID) {
                        displayName = track.name
                    } else {
                        displayName = rowID
                    }
                    let safeName = displayName.replacingOccurrences(of: #"[^\w가-힣\-]+"#, with: "-", options: .regularExpression)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                    let stemName = String(format: "%02d-%@.wav", index + 1, safeName.isEmpty ? rowID : safeName)
                    let wavURL = stage.appendingPathComponent(stemName)
                    try WAV.write24(wavURL, interleaved: pcm, channels: 2, sampleRate: Int(BeatMixer.sampleRate))
                    written += 1
                }
                if written > 0 {
                    if files.fileExists(atPath: outDir.path) {
                        _ = try files.replaceItemAt(outDir, withItemAt: stage)
                    } else {
                        try files.moveItem(at: stage, to: outDir)
                    }
                }
            } catch {
                NSLog("AfterTake: beat stems export failed: \(error)")
                failure = error
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.exportingStems = false
                guard !self.isClosed else { return }
                if failure == nil && written > 0 {
                    self.status = [String(localized: "트랙별 스템 \(written)개 저장됨: \(outDir.lastPathComponent)"), masterNotice]
                        .filter { !$0.isEmpty }.joined(separator: "\n")
                    if !AppModel.debugRun, !self.player.headless { NSWorkspace.shared.activateFileViewerSelecting([outDir]) }
                } else {
                    self.showError((failure as? BeatAUExportError)?.localizedDescription ??
                                   (failure as? BeatAudioExportError)?.localizedDescription ??
                                   String(localized: "트랙별 스템 파일을 만들지 못했어요"))
                }
            }
        }
    }
}
