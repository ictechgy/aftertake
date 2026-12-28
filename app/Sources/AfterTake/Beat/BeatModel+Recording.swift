import Foundation

enum BeatRecordingState: Equatable { case idle, preparing, recording, saving }

struct BeatRecordingReading: Equatable {
    var countingIn = false
    var pass = 0
    var seconds = 0.0
}

/// All copied files are published under unique names. The caller either commits every
/// clip in a single edit, or removes just those copies (including on a navigation race).
struct BeatAudioBatch {
    struct Item {
        var path: String
        var duration: Double
        var name: String
        var muted = false
    }

    var items: [Item] = []
    var tempo: Double?
    var offset = 0.0
    var warning: String?
    /// The song's stems were made with research weights (#327): the beat keeps the licence, so a song bounced
    /// from it is still flagged for release.
    var weightsLicense: String?

    func discard(in root: URL) {
        for item in items { BeatAudioFiles.removeRecording(item.path, in: root) }
    }

    func inserting(into base: BeatDocument, track: String?, at bar: Double) throws -> BeatDocument {
        guard !items.isEmpty, bar.isFinite, (0...BeatDocument.maxAudioStartBar).contains(bar),
              offset.isFinite, offset >= 0, offset <= BeatDocument.maxAudioSeconds,
              track == nil || track.flatMap(base.audioTrack) != nil else { throw BeatAudioError.unreadable }
        var d = base
        if let tempo { d.tempo = tempo }
        var tracks = d.effectiveAudioTracks, clips = d.effectiveAudioClips
        guard clips.count + items.count <= BeatDocument.maxAudioClips,
              tracks.count + items.count - (track == nil ? 0 : 1) <= BeatDocument.maxAudioTracks else {
            throw BeatSongBridge.Failure.capacity
        }
        for (index, item) in items.enumerated() {
            let length = (item.duration - offset) * d.tempo / 240
            guard BeatDocument.safeAudioPath(item.path) != nil, length.isFinite, length > 0,
                  length <= BeatDocument.maxAudioBars else { throw BeatSongBridge.Failure.duration }
            let id: String
            if index == 0, let track {
                id = track
            } else {
                id = "audio-" + UUID().uuidString
                tracks.append(AudioTrack(id: id, name: item.name, color: "cyan", muted: item.muted ? true : nil))
            }
            clips.append(AudioClip(id: "clip-" + UUID().uuidString, track_id: id, name: item.name, start_bar: bar,
                                   length_bars: length, offset_s: offset > 0 ? offset : nil, file: item.path))
        }
        d.audio_tracks = tracks
        d.audio_clips = clips
        if d.stems_weights_license == nil, let weightsLicense { d.stems_weights_license = weightsLicense }
        return d
    }
}

extension BeatModel {
    var canAddAudioTrack: Bool {
        !unreadable && !isPreviewingProposal && !recordingBusy && doc.effectiveAudioTracks.count < BeatDocument.maxAudioTracks
    }

    @discardableResult
    func addAudioTrack() -> String? {
        guard canAddAudioTrack else { return nil }
        let number = doc.effectiveAudioTracks.count + 1
        let track = AudioTrack(id: "audio-" + UUID().uuidString,
                               name: String(localized: "오디오 트랙 \(number)"), color: "cyan")
        change(String(localized: "오디오 트랙 추가")) { $0.audio_tracks = $0.effectiveAudioTracks + [track] }
        return track.id
    }

    func editAudioTrack(_ id: String, name: String, gesture: Int? = nil, _ edit: (inout AudioTrack) -> Void) {
        guard !unreadable else { return }
        change(name, gesture: gesture) { d in
            if let i = d.audio_tracks?.firstIndex(where: { $0.id == id }) { edit(&d.audio_tracks![i]) }
        }
    }

    func removeAudioTrack(_ id: String) {
        guard !recordingBusy else { return }
        change(String(localized: "오디오 트랙 삭제")) {
            $0.audio_tracks?.removeAll { $0.id == id }
            $0.audio_clips?.removeAll { $0.track_id == id }
        }
        removeFromSolo(id)
    }

    func toggleRecordArm(_ id: String) {
        guard !recordingBusy, !isPreviewingProposal, !unreadable, doc.audioTrack(id) != nil else { return }
        if !armedAudioTracks.insert(id).inserted { armedAudioTracks.remove(id) }
        refreshInput()
    }

    func toggleTrackMonitor(_ id: String) {
        guard !recordingBusy, let track = doc.audioTrack(id) else { return }
        let enabled = track.monitor != true
        editAudioTrack(id, name: String(localized: "입력 모니터")) { $0.monitor = enabled }
        if enabled, !inputMonitor { inputMonitor = true }
    }

    func setInputChannel(_ id: String, _ channel: Int) {
        editAudioTrack(id, name: String(localized: "입력 채널")) { $0.input_channel = max(0, channel) }
    }

    private func inputSelections(recording: Bool) -> [BeatInputSelection] {
        doc.effectiveAudioTracks.compactMap { track in
            let armed = armedAudioTracks.contains(track.id)
            let monitor = track.monitor ?? armed
            guard armed || (monitor && inputMonitor) else { return nil }
            return BeatInputSelection(id: track.id, channel: track.input_channel ?? 0, records: recording && armed,
                                      monitors: monitor)
        }
    }

    func refreshInput() {
        guard !isClosed, !recordingBusy else { return }
        inputGeneration &+= 1
        let generation = inputGeneration
        let inputs = inputSelections(recording: false)
        guard !inputs.isEmpty else {
            player.removeInput(restart: playing)
            meters.publishInput([:], recording: BeatRecordingReading())
            return
        }
        Task { [weak self] in
            let allowed = await BeatRecorder.permission()
            guard let self, self.inputGeneration == generation, !self.isClosed, !self.recordingBusy else { return }
            guard allowed else {
                self.showError(String(localized: "시스템 설정에서 AfterTake의 마이크 접근을 허용해 주세요"))
                return
            }
            do {
                let format = try self.player.inputFormat()
                self.inputChannelCount = Int(format.channelCount)
                let available = inputs.filter { $0.channel < self.inputChannelCount }
                guard !available.isEmpty else { throw BeatAudioError.noInput }
                try self.player.installInput(BeatCaptureInput(selections: available, rate: format.sampleRate,
                                                              maxInputFrames: 0), format: format)
            } catch {
                self.showError(String(localized: "오디오 입력 장치를 열지 못했어요"))
            }
        }
    }

    func toggleRecording() {
        if recordingBusy { stopRecording(); return }
        guard !unreadable, !isPreviewingProposal, !showVibePicker, !bridgingSong, !importingAudio else { return }
        if !pendingMIDIRecordings.isEmpty, !retryPendingMIDIRecordings() {
            return
        }
        if midiArmedTrackID != nil {
            midiRecordWhenReady = true
            startMIDIRecordingWhenReady()
            return
        }
        guard !armedAudioTracks.isEmpty else {
            showError(String(localized: "녹음할 오디오 트랙의 R 버튼을 켜 주세요"))
            if doc.effectiveAudioTracks.isEmpty { editorTab = .tracks }
            return
        }
        recordingState = .preparing
        inputGeneration &+= 1
        let generation = inputGeneration
        Task { [weak self] in
            let allowed = await BeatRecorder.permission()
            guard let self, self.inputGeneration == generation, self.recordingState == .preparing, !self.isClosed else { return }
            guard allowed else {
                self.recordingState = .idle
                self.showError(String(localized: "시스템 설정에서 AfterTake의 마이크 접근을 허용해 주세요"))
                return
            }
            self.recordWhenReady = true
            self.startRecordingWhenReady()
        }
    }

    func startRecordingWhenReady() {
        guard recordingState == .preparing, recordWhenReady,
              let (snap, frame, loop) = recordingPlan else { return }
        recordWhenReady = false
        let barFrames = snap.stepFrames * 16
        let start = (Double(frame) / barFrames * 100_000).rounded() / 100_000
        let existing = armedAudioTracks.compactMap { recordingClip(track: $0, startBar: start) }
        let remainingClips = BeatDocument.maxAudioClips - doc.effectiveAudioClips.count
        let remainingTakes = BeatDocument.maxTakes - (existing.map { $0.takes?.count ?? 0 }.max() ?? 0)
        guard armedAudioTracks.count - existing.count <= remainingClips, remainingTakes > 0 else {
            recordingState = .idle
            showError(String(localized: "더 녹음하려면 클립이나 테이크를 지워 주세요"))
            return
        }
        do {
            let format = try player.inputFormat()
            inputChannelCount = Int(format.channelCount)
            let selections = inputSelections(recording: true).filter { $0.channel < inputChannelCount }
            guard selections.filter(\.records).count == armedAudioTracks.count else { throw BeatAudioError.noInput }
            let compensation = BeatRecorder.latencyMS(input: player.inputLatency, output: player.outputLatency,
                                                      adjustment: recordingLatencyAdjustmentMS)
            let passFrames = min(BeatAudioClipLoader.maxFrames,
                                 Int(barFrames * BeatDocument.maxAudioBars),
                                 loop?.count ?? (snap.lengthFrames - frame))
            let session = try BeatRecorder(root: root, selections: selections, rate: format.sampleRate,
                                           passFrames: passFrames, passes: loop == nil ? 1 : remainingTakes,
                                           latencyMS: compensation)
            try player.installInput(session.input, format: format)
            recorder = session
            recordAnchor = (start, loop.map { Double($0.count) / barFrames }, barFrames)
            recordingState = .recording
            startRecordingPlayback(frame: frame, loop: loop)
            updateRecordingMeters()
        } catch {
            recordingState = .idle
            showError(String(localized: "녹음을 시작하지 못했어요"))
            refreshInput()
        }
    }

    func updateRecordingMeters() {
        var reading = BeatRecordingReading()
        if let take = midiTake {
            reading.countingIn = player.mixer.countingIn
            let frames = player.mixer.midiRecordFrame() ?? 0
            let passFrames = max(1, Int(take.stepFrames * Double(take.limitBars * 16)))
            reading.pass = take.looping ? frames / passFrames + 1 : 1
            let into = take.looping ? frames % passFrames : frames
            reading.seconds = floor(Double(into) / BeatMixer.sampleRate * 10) / 10
        } else if let recorder, recordingState == .recording {
            let frames = recorder.recordedFrames
            reading.countingIn = player.mixer.countingIn
            reading.pass = min(recorder.passes, frames / recorder.passFrames + 1)
            let into = frames >= recorder.passFrames * recorder.passes ? recorder.passFrames : frames % recorder.passFrames
            reading.seconds = floor(Double(into) / BeatMixer.sampleRate * 10) / 10
            if recorder.full || recorder.hasFault { stopRecording() }
        }
        meters.publishInput(player.capture?.peaks ?? [:], recording: reading)
    }

    @discardableResult
    func stopRecording(synchronously: Bool = false) -> Bool {
        if midiTake != nil || midiRecordWhenReady {
            return stopMIDIRecording()
        }
        guard let recorder else {
            if recordingState == .preparing {
                recordingState = .idle
                recordWhenReady = false
                inputGeneration &+= 1
            }
            return !hasPendingRecordingFailure
        }
        if recordingState != .saving {
            stopRecordingPlayback()
            player.removeInput(restart: !synchronously)
            recordingState = .saving
        } else if !synchronously { return true }
        if synchronously {
            return completeRecording(recorder, result: Result { try recorder.finish() }, refreshMonitor: false)
        } else {
            recorder.finishAsync { [weak self] result in
                DispatchQueue.main.async { self?.completeRecording(recorder, result: result, refreshMonitor: true) }
            }
            return true
        }
    }

    @discardableResult
    private func completeRecording(_ session: BeatRecorder, result: Result<BeatRecorder.Result, Error>, refreshMonitor: Bool) -> Bool {
        guard recorder === session else { return !hasPendingRecordingFailure }
        let anchor = recordAnchor
        recordAnchor = nil
        recorder = nil
        recordingState = .idle
        var committed = true
        if let anchor, case .success(let captured) = result, captured.longestPassFrames > 0 {
            committed = commitRecording(captured, start: anchor.startBar, loopBars: anchor.loopBars, barFrames: anchor.barFrames)
            if !committed { audioRecordingCommitFailed = true }
            if let fault = captured.fault {
                NSLog("AfterTake: recording interrupted after saving takes: \(fault)")
                showError(String(localized: "녹음이 중단됐어요. 저장된 테이크는 남겨 두었어요"))
            }
        } else if case .failure(let error) = result {
            audioRecordingCommitFailed = true
            committed = false
            NSLog("AfterTake: recording failed: \(error)")
            showError(String(localized: "녹음을 저장하지 못했어요"))
        }
        if refreshMonitor { refreshInput() }
        return committed && !hasPendingRecordingFailure
    }

    private func recordingClip(track: String, startBar: Double) -> AudioClip? {
        doc.effectiveAudioClips.first { $0.track_id == track && $0.takes?.isEmpty == false && abs($0.start_bar - startBar) < 0.001 }
    }

    @discardableResult
    func commitRecording(_ result: BeatRecorder.Result, start: Double, loopBars: Double?, barFrames: Double) -> Bool {
        let length = min(BeatDocument.maxAudioBars, loopBars ?? Double(result.longestPassFrames) / barFrames)
        let passSeconds = length * barFrames / BeatMixer.sampleRate
        let tracks = doc.effectiveAudioTracks
        var clips = doc.effectiveAudioClips
        var dropped = false
        for track in tracks {
            guard let takes = result.takes[track.id], !takes.isEmpty else { continue }
            let active = takes.last(where: { $0.duration_s + BeatDocument.minAudioSeconds >= passSeconds }) ?? takes.last!
            if let old = recordingClip(track: track.id, startBar: start),
               let index = clips.firstIndex(where: { $0.id == old.id }) {
                clips[index].takes = Array(((old.takes ?? []) + takes).prefix(BeatDocument.maxTakes))
                clips[index].active_take_id = active.id
                if loopBars == nil { clips[index].length_bars = max(old.length_bars, length) }
                selectedAudioClipID = old.id
            } else if clips.count < BeatDocument.maxAudioClips {
                let clip = AudioClip(id: "clip-" + UUID().uuidString, track_id: track.id, name: track.name,
                                     start_bar: start, length_bars: length, takes: takes, active_take_id: active.id)
                clips.append(clip)
                selectedAudioClipID = clip.id
            } else {
                dropped = true
            }
        }
        if dropped {
            showError(BeatSongBridge.message(for: BeatSongBridge.Failure.capacity))
            if clips != doc.effectiveAudioClips {
                change(String(localized: "녹음 추가")) { $0.audio_clips = clips }
            }
            return false
        }
        change(String(localized: "녹음 추가")) { $0.audio_clips = clips }
        return true
    }

    func importAudioFiles(_ urls: [URL], track: String?, at bar: Double? = nil) {
        guard !urls.isEmpty else { return }
        guard urls.count <= BeatDocument.maxAudioTracks - doc.effectiveAudioTracks.count + (track == nil ? 0 : 1),
              urls.count <= BeatDocument.maxAudioClips - doc.effectiveAudioClips.count else {
            showError(BeatSongBridge.message(for: BeatSongBridge.Failure.capacity))
            return
        }
        let root = root
        importAudio(track: track, at: bar ?? (urls.count > 1 ? 0 : Double(clock.bar))) {
            var batch = BeatAudioBatch()
            do {
                for url in urls {
                    let file = try BeatAudioClipLoader.importFile(url, into: root)
                    batch.items.append(.init(path: file.path, duration: file.duration,
                                             name: url.deletingPathExtension().lastPathComponent))
                }
                return batch
            } catch {
                batch.discard(in: root)
                throw error
            }
        }
    }

    func importAudio(track: String?, at bar: Double, load: @escaping () throws -> BeatAudioBatch) {
        guard !importingAudio, !unreadable, !recordingBusy, !isPreviewingProposal, !isClosed else { return }
        importingAudio = true
        status = String(localized: "오디오 가져오는 중…")
        let root = root, base = doc
        buildQueue.async { [weak self] in
            let result = Result { try load() }
            DispatchQueue.main.async {
                self?.importingAudio = false
                do {
                    let batch = try result.get()
                    var committed = false
                    defer { if !committed { batch.discard(in: root) } }
                    guard let self, !self.isClosed else { return }
                    guard !self.recordingBusy, !self.isPreviewingProposal, self.doc == base else {
                        throw BeatSongBridge.Failure.changed
                    }
                    let next = try batch.inserting(into: base, track: track, at: bar)
                    guard self.applyAudioImport(next) else { return }
                    committed = true
                    self.status = batch.warning ?? String(localized: "오디오 가져오기")
                } catch {
                    self?.showError(BeatSongBridge.message(for: error))
                }
            }
        }
    }

    private func applyAudioImport(_ next: BeatDocument) -> Bool {
        let first = next.effectiveAudioClips[doc.effectiveAudioClips.count]
        change(String(localized: "오디오 가져오기")) { $0 = next }
        guard doc.audioClip(first.id) != nil else { return false }
        selectedAudioClipID = first.id
        return true
    }

    @discardableResult
    func insertImportedAudio(path: String, duration: Double, name: String, track: String?, at bar: Double) -> Bool {
        let batch = BeatAudioBatch(items: [.init(path: path, duration: duration, name: name)])
        guard !unreadable, !recordingBusy, !isPreviewingProposal,
              let next = try? batch.inserting(into: doc, track: track, at: bar) else { return false }
        return applyAudioImport(next)
    }

    func editAudioClip(_ id: String, action: String, gesture: Int? = nil, _ edit: (inout AudioClip) -> Void) {
        guard !unreadable, !isPreviewingProposal else { return }
        change(action, gesture: gesture) { d in
            if let i = d.audio_clips?.firstIndex(where: { $0.id == id }) { edit(&d.audio_clips![i]) }
        }
    }

    func deleteAudioClip(_ id: String) {
        change(String(localized: "오디오 클립 삭제")) { $0.audio_clips?.removeAll { $0.id == id } }
    }

    func selectTake(clip id: String, take: AudioTake) {
        editAudioClip(id, action: String(localized: "테이크 선택")) { $0.active_take_id = take.id }
        guard var clip = doc.audioClip(id), !playing else { return }
        clip.comp = nil
        let root = root, barSeconds = 240 / doc.tempo
        let auditionClip = clip
        buildQueue.async { [weak self] in
            guard let voice = try? BeatAudioClipLoader.shared.flatten(auditionClip, secondsPerBar: barSeconds, in: root) else { return }
            DispatchQueue.main.async {
                guard let self, !self.isClosed, !self.playing, self.doc.audioClip(id)?.active_take_id == take.id else { return }
                self.player.audition(voice, gain: 1)
            }
        }
    }

    func deleteTake(clip id: String, take: String) {
        editAudioClip(id, action: String(localized: "테이크 삭제")) { clip in
            clip.takes?.removeAll { $0.id == take }
            clip.comp?.removeAll { $0.take_id == take }
            if clip.active_take_id == take { clip.active_take_id = clip.takes?.last?.id }
        }
    }

    func swipeComp(clip id: String, take: AudioTake, fileStart: Double, fileEnd: Double) {
        guard let next = doc.audioClip(id)?.swiping(take, fileStart: fileStart, fileEnd: fileEnd) else { return }
        editAudioClip(id, action: String(localized: "컴프 구간 편집")) { $0.comp = next }
    }

    func mergeComp(_ id: String) {
        guard !recordingBusy, !isPreviewingProposal, !importingAudio, let clip = doc.audioClip(id) else { return }
        let root = root, secondsPerBar = 240 / doc.tempo
        importingAudio = true
        buildQueue.async { [weak self] in
            let result = Result {
                guard let voice = try BeatAudioClipLoader.shared.flatten(clip, secondsPerBar: secondsPerBar, in: root) else {
                    throw BeatAudioError.unreadable
                }
                return try BeatAudioFiles.writeComp(voice, in: root)
            }
            DispatchQueue.main.async {
                self?.importingAudio = false
                switch result {
                case .success(let path):
                    guard let self, !self.isClosed, !self.recordingBusy, !self.isPreviewingProposal,
                          self.doc.audioClip(id) == clip else {
                        BeatAudioFiles.removeRecording(path, in: root)
                        return
                    }
                    self.editAudioClip(id, action: String(localized: "컴프 확정(병합)")) {
                        $0.file = path
                        $0.takes = nil
                        $0.active_take_id = nil
                        $0.comp = nil
                        $0.offset_s = nil
                        $0.gain_db = nil
                        $0.fade_in_ms = 0
                        $0.fade_out_ms = 0
                    }
                    self.compClipID = nil
                case .failure:
                    self?.showError(String(localized: "컴프를 병합하지 못했어요"))
                }
            }
        }
    }
}

extension AudioClip {
    /// Swipe positions are in file time. Store ranges on the shared, latency-corrected timeline.
    func swiping(_ take: AudioTake, fileStart: Double, fileEnd: Double) -> [CompSegment]? {
        let a = max(0, max(0, min(fileStart, fileEnd)) - take.latencySeconds)
        let b = min(take.duration_s, max(fileStart, fileEnd)) - take.latencySeconds
        guard b - a >= 0.005 else { return nil }
        var next: [CompSegment] = []
        for var old in comp ?? [] {
            if old.end_s <= a || old.start_s >= b { next.append(old); continue }
            if old.start_s < a {
                var left = old
                left.end_s = a
                next.append(left)
            }
            if old.end_s > b {
                old.id = "comp-" + UUID().uuidString
                old.start_s = b
                next.append(old)
            }
        }
        guard next.count < BeatDocument.maxCompSegments else { return nil }
        next.append(CompSegment(id: "comp-" + UUID().uuidString, take_id: take.id, start_s: a, end_s: b))
        return next.sorted { $0.start_s < $1.start_s }
    }
}
