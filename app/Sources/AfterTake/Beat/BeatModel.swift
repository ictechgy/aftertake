import AppKit
import CryptoKit
import Foundation

/// Where the play head is in a beat, kept apart so only what shows it redraws at 60 Hz.
@MainActor
final class BeatClock: ObservableObject {
    /// Bar of the whole beat (0-based) and 16th step in it; nil when stopped at the start of nothing.
    @Published var bar = 0
    @Published var step = 0
    @Published var seconds = 0.0
}

/// An open beat (project.json `kind: "beat"`): the document, its edits and undo, playback and the export.
/// Writes beat.json (debounced, temp file + rename) and the exported bases; nothing else.
@MainActor
final class BeatModel: ObservableObject {
    let root: URL
    let files: ProjectFiles
    let title: String
    let clock = BeatClock()
    @Published private(set) var doc: BeatDocument
    @Published var selectedSectionID: String
    @Published private(set) var playing = false
    @Published private(set) var looping = false
    /// 솔로 while listening (not saved, not exported): rows heard; empty = all.
    @Published private(set) var solo: Set<String> = []
    @Published var status = ""
    /// beat.json could not be read: nothing is saved, so the file stays as it was.
    @Published private(set) var unreadable = false
    @Published private(set) var exporting = false
    /// Bumped when the keys should go back to the beat screen (after typing a tempo, after a click in the grid),
    /// so Space plays instead of typing into the field that had them.
    @Published private(set) var keysBack = 0

    func giveKeysBack() { keysBack &+= 1 }
    @Published private(set) var lastExport: URL?

    weak var undoManager: UndoManager?
    let player = BeatPlayer()
    private let scheduler = BeatScheduler()
    private let buildQueue = DispatchQueue(label: "aftertake.beat.build", qos: .userInitiated)
    /// The newest beat waiting to be built; one build at a time, so quick edits (tempo clicks) don't queue up.
    private var pendingBuild: BeatDocument?
    private var building = false
    /// The snapshot playing and the document it was made from (a move maps the play head between them).
    private var installed: (snap: BeatSnapshot, doc: BeatDocument)?
    private var saveWork: DispatchWorkItem?
    private var timer: Timer?
    private var reclaimCount = 0
    /// The gesture whose first change registered the undo step (a drag is one step).
    private var gesture: Int?
    private var gestureCounter = 0
    private var closed = false
    private var playWhenReady = false

    init(root: URL, title: String) {
        self.root = root
        self.title = title
        let f = ProjectFiles(root: root)
        files = f
        var d = BeatDocument.template(.boomBap)
        var bad = false
        var fresh = false
        if f.exists("beat.json") {
            if let read = f.read(BeatDocument.self, "beat.json") { d = read.sanitized() } else { bad = true }
        } else {
            fresh = true
        }
        doc = d
        unreadable = bad
        selectedSectionID = d.sections.first?.id ?? ""
        if fresh { f.write(d, "beat.json") }
        if bad { status = String(localized: "beat.json을 읽지 못해 저장하지 않아요") }
        rebuild()
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    var selectedIndex: Int? { doc.sectionIndex(selectedSectionID) }
    var selected: BeatSection? { selectedIndex.map { doc.sections[$0] } }

    func close() {
        closed = true
        flush()
        timer?.invalidate()
        player.shutDown()
        undoManager?.removeAllActions(withTarget: self)
    }

    // MARK: editing

    /// One edit: undoable (a gesture's changes are one step), saved, heard at once.
    func change(_ name: String, gesture g: Int? = nil, _ body: (inout BeatDocument) -> Void) {
        var d = doc
        body(&d)
        guard d != doc else { return }
        if g == nil || g != gesture {
            let before = doc
            undoManager?.registerUndo(withTarget: self) { $0.restore(before) }
            undoManager?.setActionName(name)
            gesture = g
        }
        apply(d)
    }

    private func restore(_ d: BeatDocument) {
        let now = doc
        undoManager?.registerUndo(withTarget: self) { $0.restore(now) }
        gesture = nil
        apply(d)
        if doc.sectionIndex(selectedSectionID) == nil { selectedSectionID = doc.sections.first?.id ?? "" }
    }

    private func apply(_ d: BeatDocument) {
        var d = d
        d.updated = ISO.now()
        doc = d
        scheduleSave()
        rebuild()
    }

    /// A drag that edits (velocity, painting steps): its changes undo together.
    func beginGesture() -> Int { gestureCounter += 1; return gestureCounter }
    func endGesture() { gesture = nil }

    func toggleStep(_ track: String, _ step: Int, gesture g: Int? = nil, on: Bool? = nil) {
        guard let i = selectedIndex else { return }
        let has = doc.sections[i].pattern.hit(track, step) != nil
        let want = on ?? !has
        guard want != has else { return }
        change(String(localized: "칸 바꾸기"), gesture: g) { $0.sections[i].pattern.set(track, step, want ? Self.defaultVel(track, step) : nil) }
    }

    func setVelocity(_ track: String, _ step: Int, _ vel: Double, gesture g: Int?) {
        guard let i = selectedIndex, doc.sections[i].pattern.hit(track, step) != nil else { return }
        change(String(localized: "세기 바꾸기"), gesture: g) { $0.sections[i].pattern.set(track, step, vel) }
    }

    /// Accented on the beat, softer off it.
    static func defaultVel(_ track: String, _ step: Int) -> Double {
        step % 4 == 0 ? 0.9 : (step % 2 == 0 ? 0.7 : 0.5)
    }

    func setChord(_ slot: Int, _ symbol: String?) {
        guard let i = selectedIndex, slot < doc.sections[i].chords.count else { return }
        change(String(localized: "코드 바꾸기")) { $0.sections[i].chords[slot] = symbol }
        if let symbol, let c = Chord(symbol) { audition(c) }
    }

    func setChordCycle(_ bars: Int) {
        guard let i = selectedIndex else { return }
        let n = max(1, min(8, bars))
        change(String(localized: "코드 길이 바꾸기")) { d in
            var ch = d.sections[i].chords
            if ch.count < n { ch += (ch.count..<n).map { ch.isEmpty ? nil : ch[$0 % ch.count] } } else { ch = Array(ch.prefix(n)) }
            d.sections[i].chords = ch
        }
    }

    func setPatternBars(_ bars: Int) {
        guard let i = selectedIndex else { return }
        change(String(localized: "패턴 길이 바꾸기")) { $0.sections[i].pattern.resize(bars) }
    }

    func setSectionBars(_ bars: Int) {
        guard let i = selectedIndex else { return }
        change(String(localized: "마디 수 바꾸기")) { $0.sections[i].bars = max(1, min(BeatDocument.maxSectionBars, bars)) }
    }

    func renameSection(_ id: String, _ name: String) {
        guard let i = doc.sectionIndex(id) else { return }
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        change(String(localized: "구간 이름 바꾸기")) { $0.sections[i].name = n }
    }

    func toggleMute(_ row: String) {
        guard let i = selectedIndex else { return }
        change(String(localized: "구간에서 빼기")) { d in
            if d.sections[i].mute.contains(row) { d.sections[i].mute.removeAll { $0 == row } } else { d.sections[i].mute.append(row) }
        }
    }

    /// A new section after the selected one: an empty grid, the selected one's chords.
    func addSection(_ name: String) {
        let at = (selectedIndex ?? doc.sections.count - 1) + 1
        let chords = selected?.chords ?? ["C"]
        let s = BeatSection(id: BeatDocument.newID(), name: name, bars: 8, pattern: DrumPattern(bars: 1, hits: [:]), chords: chords)
        change(String(localized: "구간 추가")) { $0.sections.insert(s, at: min(at, $0.sections.count)) }
        selectedSectionID = s.id
    }

    /// A copy right after it, played and edited on its own (the reviewers' default, 2026-11-25).
    func duplicateSection(_ id: String) {
        guard let i = doc.sectionIndex(id) else { return }
        var s = doc.sections[i]
        s.id = BeatDocument.newID()
        change(String(localized: "구간 복제")) { $0.sections.insert(s, at: i + 1) }
        selectedSectionID = s.id
    }

    func deleteSection(_ id: String) {
        guard doc.sections.count > 1, let i = doc.sectionIndex(id) else { return }
        change(String(localized: "구간 삭제")) { $0.sections.remove(at: i) }
        if selectedSectionID == id { selectedSectionID = doc.sections[min(i, doc.sections.count - 1)].id }
    }

    func moveSection(_ id: String, by delta: Int) {
        guard let i = doc.sectionIndex(id) else { return }
        let j = i + delta
        guard j >= 0, j < doc.sections.count else { return }
        change(String(localized: "구간 옮기기")) { $0.sections.swapAt(i, j) }
    }

    func setTempo(_ bpm: Double, gesture g: Int? = nil) {
        let t = (min(BeatDocument.tempoRange.upperBound, max(BeatDocument.tempoRange.lowerBound, bpm)) * 10).rounded() / 10
        change(String(localized: "템포 바꾸기"), gesture: g) { $0.tempo = t }
    }

    func setSwing(_ s: Double) { change(String(localized: "스윙 바꾸기")) { $0.swing = s } }

    /// A new key moves the chords with it (the same progression, a step up or down); major/minor only changes
    /// which chords the picker offers first.
    func setKey(root: Int, minor: Bool) {
        let key = BeatKey(root: root, mode: minor ? "minor" : "major")
        let delta = root - doc.key.root
        change(String(localized: "키 바꾸기")) { d in
            d.key = key
            guard delta != 0 else { return }
            for i in d.sections.indices {
                d.sections[i].chords = d.sections[i].chords.map { s in
                    guard let s, s != Chord.noChord, let c = Chord(s) else { return s }
                    return Chord(root: c.root + delta, quality: c.quality).symbol(flats: key.prefersFlats)
                }
            }
        }
    }

    func setKeysRhythm(_ r: String) { change(String(localized: "건반 리듬 바꾸기")) { $0.keys.rhythm = r } }
    func setBassRhythm(_ r: String) { change(String(localized: "베이스 리듬 바꾸기")) { $0.bass.rhythm = r } }
    func setHumanize(_ on: Bool) { change(String(localized: "사람 손맛 바꾸기")) { $0.humanize = on } }

    func setTrackSound(_ track: String, _ sound: String) {
        guard let t = doc.tracks.firstIndex(where: { $0.id == track }) else { return }
        change(String(localized: "소리 바꾸기")) { $0.tracks[t].sound = sound }
        audition(doc.tracks[t])
    }

    func setGain(_ row: String, _ db: Double, gesture g: Int?) {
        change(String(localized: "음량 바꾸기"), gesture: g) { d in
            switch row {
            case "keys": d.keys.gain_db = db
            case "bass": d.bass.gain_db = db
            default: if let t = d.tracks.firstIndex(where: { $0.id == row }) { d.tracks[t].gain_db = db }
            }
        }
    }

    // MARK: listening

    func togglePlay() {
        if playing {
            player.pause()
            playing = false
            playWhenReady = false
        } else {
            playing = true
            if installed == nil { playWhenReady = true; return }   // the first build is still on its way
            applyLoop()
            player.play()
        }
    }

    /// 처음으로: the beat's start (the selected section's, while it loops).
    func goToStart() {
        player.mixer.seek(looping ? (start(of: selectedSectionID) ?? 0) : 0)
        tick()
    }

    /// Play from a section's start (clicking it while playing).
    func jump(toSection id: String) {
        selectedSectionID = id
        guard let f = start(of: id), let (s, d) = installed else { return }
        player.mixer.seek(f, loop: .some(loopRange(s, d)))
    }

    /// Where a section starts in the snapshot playing (found by id: a section just added isn't in it yet).
    private func start(of id: String) -> Int? {
        guard let (s, d) = installed, let i = d.sectionIndex(id), i < s.sectionStarts.count else { return nil }
        return s.sectionStarts[i]
    }

    func toggleLoop() {
        looping.toggle()
        applyLoop()
    }

    func select(_ id: String) {
        selectedSectionID = id
        if looping { applyLoop() }
    }

    private func loopRange(_ s: BeatSnapshot, _ d: BeatDocument) -> Range<Int>? {
        guard looping, let i = d.sectionIndex(selectedSectionID), i + 1 < s.sectionStarts.count else { return nil }
        return s.sectionStarts[i]..<s.sectionStarts[i + 1]
    }

    private func applyLoop() {
        guard let (s, d) = installed else { return }
        player.mixer.setLoop(loopRange(s, d))
    }

    func toggleSolo(_ row: String) {
        if solo.contains(row) { solo.remove(row) } else { solo.insert(row) }
        applySolo()
    }

    private func applySolo() {
        guard !solo.isEmpty else { player.mixer.setHeardRows(nil); return }
        var rows = Set<Int>()
        for (i, t) in doc.tracks.enumerated() where solo.contains(t.id) { rows.insert(i) }
        if solo.contains("keys") { rows.insert(doc.tracks.count) }
        if solo.contains("bass") { rows.insert(doc.tracks.count + 1) }
        player.mixer.setHeardRows(rows)
    }

    /// A chord as the keys and the bass play it (picking one in the chord lane), at their level in the beat
    /// (the mixer adds the master gain, as for the beat's own notes).
    func audition(_ c: Chord) {
        let held = BeatVoices.frames(0.9)
        let keys = BeatVoices.keysGain * Self.db(doc.keys.gain_db), bass = BeatVoices.bassGain * Self.db(doc.bass.gain_db)
        for m in c.voicing { player.audition(BeatVoices.ep(midi: m, held: held, vel: 0.85), gain: keys) }
        player.audition(BeatVoices.bass(midi: c.bassNote, held: held), gain: bass)
    }

    /// A row's sound at its level in the beat (clicking its name, or picking a sound for it).
    func audition(_ track: BeatTrack) {
        player.audition(BeatVoices.drum(track.sound), gain: BeatVoices.drumGain(track.sound) * Self.db(track.gain_db))
    }

    private static func db(_ d: Double) -> Float { Float(pow(10, d / 20)) }

    // MARK: build, save, clock

    private func rebuild() {
        pendingBuild = doc
        guard !building else { return }
        building = true
        nextBuild()
    }

    private func nextBuild() {
        guard let d = pendingBuild else { building = false; return }
        pendingBuild = nil
        let scheduler = scheduler
        buildQueue.async { [weak self] in
            let snap = scheduler.build(d)
            DispatchQueue.main.async {
                guard let self else { return }
                guard !self.closed else { return }
                if self.pendingBuild == nil { self.install(snap, d) }   // a newer beat is coming: skip this one
                self.nextBuild()
            }
        }
    }

    private func install(_ snap: BeatSnapshot, _ d: BeatDocument) {
        let before = installed
        installed = (snap, d)
        var remap: ((Int) -> Int)?
        var retimed = false
        if let b = before {
            if Self.timeBaseChanged(b, (snap, d)) {
                remap = Self.remap(from: b, to: (snap, d))
            } else {
                retimed = b.doc.swing != d.swing || b.doc.humanize != d.humanize || b.doc.seed != d.seed
            }
        }
        player.mixer.install(snap, remap: remap, loop: .some(loopRange(snap, d)), retimed: retimed)
        applySolo()
        if playWhenReady {
            playWhenReady = false
            player.play()
        }
    }

    /// Whether the play head has to move with an edit: tempo or swing, section lengths, or their order (two
    /// sections of the same length swapped keep every boundary, Codex).
    nonisolated static func timeBaseChanged(_ a: (snap: BeatSnapshot, doc: BeatDocument), _ b: (snap: BeatSnapshot, doc: BeatDocument)) -> Bool {
        a.snap.stepFrames != b.snap.stepFrames || a.snap.sectionStarts != b.snap.sectionStarts
            || a.doc.sections.map(\.id) != b.doc.sections.map(\.id)
    }

    /// The same musical place in a changed beat: the same section (by id) and the same step into it.
    nonisolated static func remap(from a: (snap: BeatSnapshot, doc: BeatDocument), to b: (snap: BeatSnapshot, doc: BeatDocument)) -> (Int) -> Int {
        { frame in
            let starts = a.snap.sectionStarts
            guard let i = starts.lastIndex(where: { $0 <= frame }), i < a.doc.sections.count else {
                return Int((Double(frame) / a.snap.stepFrames * b.snap.stepFrames).rounded())
            }
            let steps = Double(frame - starts[i]) / a.snap.stepFrames
            guard let j = b.doc.sectionIndex(a.doc.sections[i].id) else { return b.snap.sectionStarts[min(i, b.snap.sectionStarts.count - 1)] }
            let maxSteps = Double(b.doc.sections[j].bars * 16)
            return b.snap.sectionStarts[j] + Int((min(steps, maxSteps) * b.snap.stepFrames).rounded())
        }
    }

    private func scheduleSave() {
        guard !unreadable else { return }
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    private func save() {
        guard !unreadable else { return }
        if !files.write(doc, "beat.json") {
            status = String(localized: "beat.json을 저장하지 못했어요. 편집은 남아 있고 다음 편집 때 다시 저장해요")
        }
    }

    func flush() {
        saveWork?.cancel()
        saveWork = nil
        save()
    }

    private func tick() {
        if player.mixer.takeEnded() { playing = false }
        guard let s = installed?.snap else { return }
        // playing, the speakers are behind the frame being rendered; stopped, the place is where it stopped
        var f = player.mixer.renderFrame - (playing ? Int(player.latency * BeatMixer.sampleRate) : 0)
        if playing, let l = player.mixer.isLooping, f < l.lowerBound { f += l.count }
        f = max(0, f)
        let step = Int(Double(f) / s.stepFrames)
        let bar = step / 16, st = step % 16
        if bar != clock.bar { clock.bar = bar }
        if st != clock.step { clock.step = st }
        clock.seconds = Double(f) / BeatMixer.sampleRate
        reclaimCount += 1
        if reclaimCount >= 30 {
            reclaimCount = 0
            let freed = player.mixer.reclaim()
            withExtendedLifetime(freed) {}   // released here, on the main thread
        }
    }

    // MARK: export

    /// 비트 저장: the beat as heard, a 48 kHz 24-bit WAV in bases/, named by the beat's content, with a copy of
    /// the beat it was made from (beat-<hash>.json). The same beat gives the same name and the same samples.
    func exportBase() {
        guard !exporting, !unreadable else { return }
        exporting = true
        status = String(localized: "비트 파일 만드는 중…")
        let d = doc
        let dir = root.appendingPathComponent("bases")
        let name = "beat-" + Self.hash(d)
        buildQueue.async { [weak self] in
            let snap = BeatScheduler().build(d)
            let audio = BeatMixer.renderAll(snap)
            var result: URL?
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let wav = dir.appendingPathComponent(name + ".wav")
                try WAV.write24(wav, interleaved: audio, channels: 2, sampleRate: Int(BeatMixer.sampleRate))
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try enc.encode(d).write(to: dir.appendingPathComponent(name + ".json"), options: .atomic)
                result = wav
            } catch {
                NSLog("AfterTake: beat export failed: \(error)")
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.exporting = false
                self.lastExport = result
                self.status = result == nil ? String(localized: "비트 파일을 만들지 못했어요")
                    : String(localized: "비트 파일 저장됨: \(result!.lastPathComponent)")
            }
        }
    }

    /// The beat's content (not when it was saved) and the sound's version: 12 hex digits.
    nonisolated static let rendererVersion = 1
    nonisolated static func hash(_ d: BeatDocument) -> String {
        var d = d
        d.updated = ""
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        var data = (try? enc.encode(d)) ?? Data()
        data.append(contentsOf: Array("renderer:\(rendererVersion)".utf8))
        return SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

enum WAV {
    /// 24-bit PCM, temp file then rename (the JSON that names it is written after).
    static func write24(_ url: URL, interleaved x: [Float], channels: Int, sampleRate: Int) throws {
        let frames = x.count / channels
        let dataBytes = frames * channels * 3
        var h = Data()
        func u32(_ v: Int) { var le = UInt32(v).littleEndian; h.append(Data(bytes: &le, count: 4)) }
        func u16(_ v: Int) { var le = UInt16(v).littleEndian; h.append(Data(bytes: &le, count: 2)) }
        h.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); h.append(contentsOf: Array("WAVE".utf8))
        h.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(channels); u32(sampleRate)
        u32(sampleRate * channels * 3); u16(channels * 3); u16(24)
        h.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        var body = [UInt8](repeating: 0, count: dataBytes)
        for i in 0..<(frames * channels) {
            let v = Int32((max(-1, min(1, Double(x[i]))) * 8_388_607).rounded())
            body[3 * i] = UInt8(truncatingIfNeeded: v)
            body[3 * i + 1] = UInt8(truncatingIfNeeded: v >> 8)
            body[3 * i + 2] = UInt8(truncatingIfNeeded: v >> 16)
        }
        h.append(contentsOf: body)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        try h.write(to: tmp)
        if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp) } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }
}
