import Foundation

extension AppModel {
    /// Only the engine assigns the ID, number and file. A simultaneous render or an iPhone
    /// edit must never make us audition the last row by accident, or change the user's choice.
    func registerVocalRetake(_ session: SongVocalRetake, wav: URL, autoplay: Bool = true,
                             completion: @escaping (String?) -> Void) {
        let mark = session.mark
        let stagedMix = "recordings/" + wav.lastPathComponent
        guard let f = files, f.root == session.project, meta == session.meta,
              f.read(ProjectMeta.self, "project.json") == session.meta,
              SongVocalRetake.Split(f.read(StemsFile.self, "stems.json"), audioHash: meta?.audio_sha256) == session.split,
              marks.contains(where: { $0.id == mark.id && $0.start == mark.start && $0.end == mark.end }) else {
            BeatAudioFiles.removeRecording(stagedMix, in: session.root)
            completion(String(localized: "녹음한 마커가 바뀌었어요. 구간을 다시 확인해 주세요."))
            return
        }
        guard marksWritten() else {
            BeatAudioFiles.removeRecording(stagedMix, in: session.root)
            completion(status)
            return
        }
        var args = ["add-candidate", f.root.path, wav.path, "--label", String(localized: "직접 부른 목소리"),
                    "--mark", mark.id, "--offset", String(session.window.offset), "--no-align", "--xfade-ms", "0",
                    "--retake-range", String(mark.start), String(mark.end)]
        if let gen = session.split.generation {
            args += ["--stem-generation", gen]
        }
        args.append("--json")
        launchEngineJob(kind: .retake, title: String(localized: "수정본 만드는 중…"),
                        args: args, cancellable: false, in: f) { [weak self] ok, _, text in
            // Hold the private staging directory until after the subprocess stopped reading.
            defer { BeatAudioFiles.removeRecording(stagedMix, in: session.root) }
            guard let self else { return }
            self.reloadCandidates()   // refreshes player slots and broadcasts the Link change
            guard ok, let item = Self.engineResult(Candidate.self, text),
                  let added = self.candidates.first(where: { $0.id == item.id && $0.mark_id == mark.id }) else {
                completion(ok ? String(localized: "수정본을 읽지 못했어요") : Self.lastError(text))
                return
            }
            self.selectMark(mark.id, hearChoice: false)
            if self.bandSolo { self.toggleBandSolo() }
            self.hearAllStems()
            self.hearingRemoved = false
            self.looping = true
            self.hearSoon(added, at: mark.id, autoplay: autoplay)
            completion(nil)
        }
    }
}
