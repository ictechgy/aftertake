import Foundation

enum BeatRecordingState: Equatable { case idle, preparing, recording, saving }

struct BeatRecordingReading: Equatable {
    var countingIn = false
    var pass = 0
    var seconds = 0.0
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

    func stopRecording(synchronously: Bool = false) {
        if midiTake != nil || midiRecordWhenReady {
            stopMIDIRecording()
            return
        }
        guard let recorder else {
            if recordingState == .preparing {
                recordingState = .idle
                recordWhenReady = false
                inputGeneration &+= 1
            }
            return
        }
        if recordingState != .saving {
            stopRecordingPlayback()
            player.removeInput(restart: !synchronously)
            recordingState = .saving
        } else if !synchronously { return }
        if synchronously {
            completeRecording(recorder, result: Result { try recorder.finish() }, refreshMonitor: false)
        } else {
            recorder.finishAsync { [weak self] result in
                DispatchQueue.main.async { self?.completeRecording(recorder, result: result, refreshMonitor: true) }
            }
        }
    }

    private func completeRecording(_ session: BeatRecorder, result: Result<BeatRecorder.Result, Error>, refreshMonitor: Bool) {
        guard recorder === session else { return }
        let anchor = recordAnchor
        recordAnchor = nil
        recorder = nil
        recordingState = .idle
        if let anchor, case .success(let captured) = result, captured.longestPassFrames > 0 {
            commitRecording(captured, start: anchor.startBar, loopBars: anchor.loopBars, barFrames: anchor.barFrames)
            if let fault = captured.fault {
                NSLog("AfterTake: recording interrupted after saving takes: \(fault)")
                showError(String(localized: "녹음이 중단됐어요. 저장된 테이크는 남겨 두었어요"))
            }
        } else if case .failure(let error) = result {
            NSLog("AfterTake: recording failed: \(error)")
            showError(String(localized: "녹음을 저장하지 못했어요"))
        }
        if refreshMonitor { refreshInput() }
    }

    private func recordingClip(track: String, startBar: Double) -> AudioClip? {
        doc.effectiveAudioClips.first { $0.track_id == track && $0.takes?.isEmpty == false && abs($0.start_bar - startBar) < 0.001 }
    }

    func commitRecording(_ result: BeatRecorder.Result, start: Double, loopBars: Double?, barFrames: Double) {
        let length = min(BeatDocument.maxAudioBars, loopBars ?? Double(result.longestPassFrames) / barFrames)
        let passSeconds = length * barFrames / BeatMixer.sampleRate
        let tracks = doc.effectiveAudioTracks
        var clips = doc.effectiveAudioClips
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
            }
        }
        change(String(localized: "녹음 추가")) { $0.audio_clips = clips }
    }

    func importAudioFile(_ url: URL, track: String?, at bar: Double? = nil) {
        let root = root
        let name = url.deletingPathExtension().lastPathComponent
        importAudio(name: name, track: track, at: bar) { try BeatAudioClipLoader.importFile(url, into: root) }
    }

    func importAudio(name: String, track: String?, at bar: Double? = nil,
                     load: @escaping () throws -> (path: String, duration: Double)) {
        guard !importingAudio, !unreadable, !recordingBusy, !isPreviewingProposal,
              doc.effectiveAudioClips.count < BeatDocument.maxAudioClips,
              track.flatMap(doc.audioTrack) != nil || canAddAudioTrack else { return }
        importingAudio = true
        let start = bar ?? Double(clock.bar)
        let root = root
        buildQueue.async { [weak self] in
            let result = Result { try load() }
            DispatchQueue.main.async {
                self?.importingAudio = false
                switch result {
                case .success(let asset):
                    guard let self, !self.isClosed,
                          self.insertImportedAudio(path: asset.path, duration: asset.duration, name: name, track: track, at: start) else {
                        BeatAudioFiles.removeRecording(asset.path, in: root)
                        return
                    }
                case .failure:
                    self?.showError(String(localized: "오디오 파일을 가져오지 못했어요"))
                }
            }
        }
    }

    @discardableResult
    func insertImportedAudio(path: String, duration: Double, name: String, track: String?, at bar: Double) -> Bool {
        guard !unreadable, !recordingBusy, !isPreviewingProposal, BeatDocument.safeAudioPath(path) != nil,
              duration.isFinite, duration > 0, doc.effectiveAudioClips.count < BeatDocument.maxAudioClips else { return false }
        let new = track == nil ? AudioTrack(id: "audio-" + UUID().uuidString, name: name, color: "cyan") : nil
        guard let id = track ?? new?.id, new == nil ? doc.audioTrack(id) != nil : canAddAudioTrack else { return false }
        let clip = AudioClip(id: "clip-" + UUID().uuidString, track_id: id, name: name, start_bar: bar,
                             length_bars: min(BeatDocument.maxAudioBars, duration * doc.tempo / 240), file: path)
        change(String(localized: "오디오 가져오기")) { d in
            if let new { d.audio_tracks = d.effectiveAudioTracks + [new] }
            d.audio_clips = d.effectiveAudioClips + [clip]
        }
        selectedAudioClipID = clip.id
        return true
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
        let a = max(0, max(0, min(fileStart, fileEnd)) - take.latencySeconds)
        let b = min(take.duration_s, max(fileStart, fileEnd)) - take.latencySeconds
        guard b - a >= 0.005 else { return }
        editAudioClip(id, action: String(localized: "컴프 구간 편집")) { clip in
            var next: [CompSegment] = []
            for var old in clip.comp ?? [] {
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
            guard next.count < BeatDocument.maxCompSegments else { return }
            next.append(CompSegment(id: "comp-" + UUID().uuidString, take_id: take.id, start_s: a, end_s: b))
            clip.comp = next.sorted { $0.start_s < $1.start_s }
        }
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
