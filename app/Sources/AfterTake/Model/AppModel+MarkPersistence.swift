import Foundation

extension AppModel {
    /// What marks.json holds: the marks and the receipts for AI marks (every write has both, or a deleted AI
    /// mark would come back).
    private var marksFile: MarksFile { MarksFile(marks: marks, taken_ai_marks: takenAIMarks.isEmpty ? nil : takenAIMarks) }

    func saveMarks() {
        marksWork?.cancel()
        marksDirty = true
        guard !marksUnreadable else { return }
        let snapshot = marksFile
        let target = files   // the project these marks belong to, even if another one is opened meanwhile
        let w = DispatchWorkItem { [weak self] in
            if let self, self.files === target {
                // it stopped reading meanwhile, or broke since the last check: saving stops instead of writing over it
                guard !self.marksUnreadable else { return }
                if !self.writeMarks(), !self.marksUnreadable {
                    self.status = String(localized: "marks.json을 저장하지 못했어요")
                }
                return
            }
            // the project was left without its flush (not a path the app takes): its marks as they were then, and
            // never over a file that does not read or is a newer app's
            guard let target, !target.exists("marks.json") || Self.readMarks(target) != nil else { return }
            target.write(snapshot, "marks.json")
        }
        marksWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    /// marks.json now, not after the debounce: the engine is about to read it, or the project is being left. False
    /// when nothing was written (saving stopped: the file there does not read).
    @discardableResult func writeMarksNow() -> Bool { writeMarks() }

    /// marks.json as this app may use it: nil when it is missing, does not decode, or was written by a newer app
    /// (`schema_version` above this app's: writing it back would drop what this app does not know).
    private static func readMarks(_ f: ProjectFiles) -> MarksFile? {
        guard let file = f.read(MarksFile.self, "marks.json"), file.schema_version <= schemaVersion else { return nil }
        return file
    }

    func readMarks(_ f: ProjectFiles) -> MarksFile? { Self.readMarks(f) }

    @discardableResult func writeMarks() -> Bool {
        marksWork?.cancel()
        guard let f = files, !marksUnreadable else { return false }
        // The file as it is this moment, read once: the 0.5 s check may not have seen its latest change (the engine,
        // the phone through another window, a hand edit). One that does not read stops saving, as that check would.
        if f.exists("marks.json") {
            guard let onDisk = readMarks(f) else {
                reloadMarks()
                return false
            }
            if onDisk.marks != marksOnDisk {
                // changed there since this app last read or wrote it: both sides' changes are kept, the same three
                // ways as after saving stopped (what the file added or changed stays, with this app's own edits)
                marks = Self.mergeAfterStop(base: marksOnDisk, mine: marks, file: onDisk.marks)
                marksOnDisk = onDisk.marks
                applyBand()
            }
            // a receipt is never taken back, on either side
            takenAIMarks.merge(onDisk.taken_ai_marks ?? [:]) { mine, _ in mine }
        }
        guard f.write(marksFile, "marks.json") else { return false }   // still dirty: the next save tries again
        marksOnDisk = marks
        marksDirty = false
        linkServer?.broadcastChange(slug: f.root.lastPathComponent)
        return true
    }

    /// marks.json broke after the last 0.5 s check (a hand edit, another build): a write landing before the next check
    /// would go over it unseen, so saving stops now, as that check would stop it (the marks stay, the warning shows).
    func marksBrokeUnseen() -> Bool {
        guard let f = files, f.exists("marks.json"), readMarks(f) == nil else { return false }
        reloadMarks()
        return true
    }

    /// Before an engine run that reads marks.json: write it, or say why the run does not start. With saving stopped
    /// the engine would work from the file's old marks and cards, not the ones on screen.
    func marksWritten() -> Bool {
        if writeMarks() { return true }
        status = marksUnreadable
            ? String(localized: "marks.json을 읽지 못해 저장을 멈췄어요")
            : String(localized: "marks.json을 저장하지 못했어요")
        return false
    }
}
