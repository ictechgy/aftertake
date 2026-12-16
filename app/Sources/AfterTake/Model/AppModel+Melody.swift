import Foundation

extension AppModel {
    /// 박자·마디 분석 (engine `beats`): tempo.json, read again when done. Cached by the engine unless `force`.
    func analyzeBeats(force: Bool = false) {
        guard !analyzingBeats, let f = files else { return }
        analyzingBeats = true
        status = String(localized: "박자·마디 분석 중…")
        launchEngineJob(
            kind: .beats,
            title: String(localized: "박자·마디 분석 중…"),
            args: ["beats", f.root.path] + (force ? ["--force"] : []),
            cancellable: true,
            in: f
        ) { [weak self] ok, cancelled, text in
            guard let self else { return }
            self.analyzingBeats = false
            self.reloadTempo()
            if cancelled {
                self.status = String(localized: "박자 분석을 취소했어요")
            } else if ok, let bpm = self.tempo?.bpm {
                self.status = String(format: String(localized: "박자 분석: %.0f BPM, 마디 %d개"), bpm, self.tempo?.bars?.count ?? 0)
            } else if ok {
                self.status = String(localized: "박자를 찾지 못했어요")
            } else if !Self.isUVMissing(text) {
                let summary = String(localized: "박자를 분석하지 못했어요: ") + Self.lastError(text)
                self.presentError(
                    title: String(localized: "박자를 분석하지 못했어요"),
                    summary: summary,
                    detail: text,
                    actions: [AppError.Action(label: String(localized: "다시 시도"), primary: true, kind: .retryBeats(force: force))]
                )
            }
        }
    }

    /// The vocal's notes show by default; a part that lost its notes hides the lane.
    func reloadMelody() {
        guard let f = files else { return }
        _ = f.changed("melody.json")
        let had = melody != nil
        melody = f.read(MelodyFile.self, "melody.json")
        // first notes, or the shown part lost its notes: show the vocal (or the first part). A lane the user
        // hid stays hidden.
        var lost = false
        if let p = notePart, melody?.track(p) == nil { notePart = nil; lost = true }
        if notePart == nil, !had || lost, let first = melody?.track("vocals") ?? melody?.tracks.first {
            notePart = first.part
        }
        // a picked note the new notes no longer have is let go
        if let pk = pickedNote, !(melody?.track(pk.part)?.notes.contains { $0.pitch == pk.pitch && pk.span.contains($0.s + 0.01) } ?? false) {
            pickedNote = nil
        }
    }

    var activePickedNote: PickedNote? { pickedNote.flatMap { $0.span == selection ? $0 : nil } }

    /// A note in the 음표 lane: select its time (Suno's MIDI starts a little before the sound, so a little after
    /// the note is kept too) and move there. `mark`: make it a mark right away (a double click).
    func pickNote(_ n: MelodyTrack.Note, part: String, mark: Bool = false) {
        // within the song: a note Suno's MIDI runs past the end still gives a valid (maybe empty) span
        let start = max(0, n.s - 0.01).rounded(toPlaces: 4)
        var end = n.e + 0.04
        if duration > 0 { end = min(end, duration) }
        let span = start...max(start, end.rounded(toPlaces: 4))
        selectedMarkID = nil
        markFocused = false
        selection = span
        selectionBand = nil
        pickedNote = PickedNote(part: part, pitch: n.pitch, span: span)
        seek(span.lowerBound)
        selectionChanged()
        if mark { addMark() }
    }

    /// The mark made on this note, if any (its span covers the note, give or take a frame).
    func mark(on n: MelodyTrack.Note, part: String, among list: [Mark]? = nil) -> Mark? {
        (list ?? marks).first { $0.pitch_part == part && $0.pitch == n.pitch && $0.start <= n.s + 0.02 && n.e <= $0.end + 0.02 }
    }

    /// 음표: show this part's notes in the piano-roll lane, or hide the lane when it is already shown.
    func toggleNotes(_ part: String) {
        notePart = notePart == part ? nil : part
    }

    /// Shows `part`'s notes from `melody.json` (or hides the notes lane when `nil`).
    func selectNoteTrack(_ part: String?) {
        if let part, melody?.track(part) == nil { return }
        guard notePart != part else { return }
        notePart = part
        if let pk = pickedNote, pk.part != part { pickedNote = nil }
    }

    var noteTrack: MelodyTrack? { notePart.flatMap { melody?.track($0) } }

    /// tempo.json (engine `beats`): bar lines on the timeline. A file from another audio is still shown: the
    /// engine checks the audio hash itself when asked to analyze again.
    func reloadTempo() {
        guard let f = files else { return }
        _ = f.changed("tempo.json")
        tempo = f.read(TempoFile.self, "tempo.json")
    }
}
