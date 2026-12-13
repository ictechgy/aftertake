import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BeatTracksView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var beat: BeatModel
    @State private var soundFonts: [String] = []
    @State private var auInstruments: [AUPluginDescriptor] = []
    @State private var renamingInstID: String?
    @State private var renameText = ""
    @State private var dropTargetTrackID: String?

    var body: some View {
        let doc = beat.activeDoc
        VStack(alignment: .leading, spacing: 18) {
            headerBar

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("오디오 트랙").font(.system(size: 13.5, weight: .semibold))
                    Spacer()
                    Button {
                        beat.addAudioTrack()
                        beat.giveKeysBack()
                    } label: { Label("오디오 트랙 추가", systemImage: "plus") }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(!beat.canAddAudioTrack)
                }
                ForEach(doc.effectiveAudioTracks) { track in
                    BeatAudioTrackRow(beat: beat, track: track)
                }
            }

            // Custom Instrument Tracks (Piano Roll tracks)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("악기 트랙").font(.system(size: 13.5, weight: .semibold))
                    Text("\(doc.effectiveInstruments.count)개").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    Spacer()
                    Button("MIDI 가져오기…") { Panels.importMIDI(model) }
                        .buttonStyle(TextButtonStyle(size: 12))
                        .disabled(!model.canImportMIDI)
                }
                HStack(spacing: 12) {
                    ForEach(["keys", "bass"], id: \.self) { row in
                        HStack(spacing: 5) {
                            Button(beat.trackName(for: row)) {
                                beat.selectedInstrumentID = row
                                beat.refreshMIDITarget()
                                beat.auditionTrackNote(row, midi: 60)
                                beat.giveKeysBack()
                            }
                            .buttonStyle(.plain)
                            BeatMIDIArmButton(beat: beat, row: row)
                        }
                    }
                }
                if doc.effectiveInstruments.isEmpty {
                    HStack(spacing: 10) {
                        Text("리드, 플럭, 스트링, 패드 등 멜로디 트랙을 추가해 피아노 롤로 연주해 보세요.")
                            .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        Spacer(minLength: 8)
                        Menu {
                            ForEach(BeatVoices.allInstrumentSounds, id: \.self) { sid in
                                Button(BeatVoices.soundName(sid)) {
                                    beat.addInstrumentTrack(sound: sid, createStarterClip: true)
                                }
                            }
                        } label: {
                            Label("첫 악기 트랙 추가", systemImage: "plus")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .disabled(beat.isPreviewingProposal)
                    }
                    .padding(12)
                    .studioCard(radius: Theme.Radius.tile, shadow: false)
                } else {
                    VStack(spacing: 8) {
                        ForEach(doc.effectiveInstruments) { inst in
                            instrumentRow(inst)
                        }
                    }
                }
            }

            Rectangle().fill(Color(Theme.line)).frame(height: 1)

            // Drum Tracks + Custom WAV Sample Loader + Pitch/Gain/Pan
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("드럼 킷과 커스텀 샘플").font(.system(size: 13.5, weight: .semibold))
                    Text("WAV/MP3/M4A 파일을 드럼 줄 위에 끌어다 놓으면 바로 교체돼요.")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                }
                VStack(spacing: 6) {
                    ForEach(doc.tracks) { track in
                        drumRow(track, canDelete: doc.tracks.count > 1)
                    }
                }
            }

            HStack(spacing: 12) {
                Button("SoundFont(.sf2) 폴더 열기") { beat.openSoundFontsFolder() }
                    .buttonStyle(TextButtonStyle(size: 12))
                Text("넣어 둔 .sf2 파일이 악기 음색 목록에 나타나요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .onAppear { refreshSounds() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSounds()
        }
        .alert(String(localized: "악기 이름 바꾸기"),
               isPresented: Binding(get: { renamingInstID != nil }, set: { if !$0 { renamingInstID = nil } })) {
            TextField("", text: $renameText)
            Button("바꾸기") {
                if let id = renamingInstID { beat.renameInstrumentTrack(id, renameText) }
                renamingInstID = nil
            }
            Button("취소", role: .cancel) { renamingInstID = nil }
        }
    }

    private func refreshSounds() {
        soundFonts = BeatSoundBank.availableSoundFonts()
        auInstruments = BeatAUHost.components(instrument: true)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Menu {
                Section("신스 (바로 재생)") {
                    ForEach(BeatVoices.builtInInstrumentSounds, id: \.self) { sid in
                        Button(BeatVoices.soundName(sid)) { beat.addInstrumentTrack(sound: sid, createStarterClip: true) }
                    }
                }
                Section("악기 (Apple DLS)") {
                    ForEach(BeatVoices.dlsInstrumentSounds, id: \.self) { sid in
                        Button(BeatVoices.soundName(sid)) { beat.addInstrumentTrack(sound: sid, createStarterClip: true) }
                    }
                }
                if !soundFonts.isEmpty {
                    Section("SoundFont") {
                        ForEach(soundFonts, id: \.self) { sf in
                            Button(sf) { beat.addInstrumentTrack(sound: "sf2:\(sf):0", createStarterClip: true) }
                        }
                    }
                }
            } label: {
                Label("악기 트랙 추가", systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .studioTile(on: false, radius: 7)
            .disabled(beat.isPreviewingProposal)

            Menu {
                ForEach(BeatVoices.drumSounds, id: \.id) { item in
                    Button(BeatVoices.drumName(item.id)) { beat.addDrumTrack(sound: item.id) }
                }
            } label: {
                Label("드럼 트랙 추가", systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .studioTile(on: false, radius: 7)
            .disabled(beat.isPreviewingProposal)

            Spacer(minLength: 8)

            Button { beat.exportStems() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.stack.3d.down.right").font(.system(size: 11.5))
                    Text(beat.exportingStems ? String(localized: "스템 내보내는 중…") : String(localized: "트랙별 스템 WAV 내보내기"))
                }
            }
            .buttonStyle(OutlineButtonStyle())
            .disabled(beat.exporting || beat.exportingMIDI || beat.exportingStems || beat.unreadable || beat.isPreviewingProposal)
            .help(String(localized: "각 드럼, 건반, 베이스, 악기 트랙을 개별 24-bit WAV 스템 파일로 저장해요"))
        }
    }

    // MARK: instrument row

    private func instrumentRow(_ inst: InstrumentTrack) -> some View {
        let soloed = beat.solo.contains(inst.id)
        let muted = beat.mixerMuted(inst.id)
        let sounds = mergedSoundList(current: inst.sound)

        return HStack(spacing: 10) {
            LED(color: BeatColors.named(inst.color ?? "indigo"), on: !muted, size: 9)

            BeatWordToggle(title: String(localized: "솔로"), on: soloed, tint: Theme.loop, onInk: .white) {
                beat.toggleSolo(inst.id)
                beat.giveKeysBack()
            }
            .help(String(localized: "솔로 (이 트랙만 듣기)"))
            BeatWordToggle(title: String(localized: "뮤트"), on: muted) {
                beat.toggleInstrumentMute(inst.id)
                beat.giveKeysBack()
            }
            .disabled(beat.isPreviewingProposal)
            .help(muted ? String(localized: "뮤트 끄기") : String(localized: "이 트랙 뮤트"))

            HStack(spacing: 4) {
                Button {
                    beat.selectedInstrumentID = inst.id
                    beat.refreshMIDITarget()
                    beat.auditionTrackNote(inst.id, midi: 60)
                    beat.giveKeysBack()
                } label: {
                    Text(inst.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                }
                .buttonStyle(.plain)
                Button { renameText = inst.name; renamingInstID = inst.id } label: {
                    Image(systemName: "pencil").font(.system(size: 10)).foregroundStyle(Color(Theme.sub))
                }
                .buttonStyle(.plain)
                .disabled(beat.isPreviewingProposal)
            }
            .frame(width: 115, alignment: .leading)

            Menu {
                Section("악기 음색") {
                    ForEach(sounds, id: \.self) { sid in
                        Button(BeatVoices.soundName(sid)) {
                            beat.auWindow.close()
                            beat.selectedInstrumentID = inst.id
                            beat.setInstrumentSound(inst.id, sid)
                            beat.giveKeysBack()
                        }
                    }
                }
                Section("AU 악기") {
                    if auInstruments.isEmpty { Text("사용할 수 있는 AU 악기가 없어요.") }
                    ForEach(auInstruments, id: \.self) { plugin in
                        Button("\(plugin.name), \(plugin.manufacturer_name)") {
                            if inst.au_instrument?.matches(plugin) != true {
                                beat.auWindow.close()
                                beat.selectedInstrumentID = inst.id
                                beat.setAUDescriptor(plugin, at: .instrument(inst.id))
                            }
                            beat.giveKeysBack()
                        }
                    }
                }
            } label: {
                Text(inst.au_instrument?.name ?? BeatVoices.soundName(inst.sound)).lineLimit(1)
            }
            .menuStyle(.borderlessButton).controlSize(.small).frame(width: 124)
            .disabled(beat.isPreviewingProposal || beat.recordingBusy)

            if inst.au_instrument != nil {
                Button {
                    beat.auWindow.open(.instrument(inst.id), of: beat)
                } label: { Image(systemName: "macwindow") }
                .buttonStyle(.plain)
                .help(Text("플러그인 창 열기"))
                .accessibilityLabel(Text("플러그인 창 열기"))
                .disabled(beat.isPreviewingProposal || beat.recordingBusy)
            }
            BeatMIDIArmButton(beat: beat, row: inst.id)

            Stepper(value: Binding(get: { inst.octave ?? 0 }, set: { beat.setInstrumentOctave(inst.id, $0) }), in: -2...2) {
                HStack(spacing: 5) {
                    Text("옥타브").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    Text(verbatim: (inst.octave ?? 0) < 0 ? "−\(-(inst.octave ?? 0))" : "+\(inst.octave ?? 0)")
                        .font(Theme.digits(12, weight: .semibold)).foregroundStyle(Color(Theme.soft))
                }
            }
            .fixedSize()
            .disabled(beat.isPreviewingProposal)

            BeatRowSlider(beat: beat, title: String(localized: "음량"), value: inst.gain_db, range: -18...6, step: 0.5,
                          width: 72, readoutW: 50, format: { BeatFmt.db($0) + " dB" }) { v, g in
                beat.setInstrumentGain(inst.id, v, gesture: g)
            }
            .disabled(beat.isPreviewingProposal)
            BeatRowSlider(beat: beat, title: String(localized: "팬"), value: inst.pan, range: -1...1, step: 0.02,
                          width: 58, readoutW: 58, format: { BeatFmt.pan($0) }) { v, g in
                beat.setInstrumentPan(inst.id, v, gesture: g)
            }
            .disabled(beat.isPreviewingProposal)

            Spacer(minLength: 4)

            Button {
                let sb = beat.selectedIndex.map { beat.activeDoc.startBar(of: $0) } ?? 0
                beat.addClip(trackID: inst.id, startBar: sb, bars: 4)
            } label: {
                Label("클립", systemImage: "plus")
                    .font(.system(size: 11))
            }
            .buttonStyle(OutlineButtonStyle())
            .disabled(beat.isPreviewingProposal)

            Button(role: .destructive) { beat.removeInstrumentTrack(inst.id) } label: {
                Image(systemName: "trash").font(.system(size: 11)).foregroundStyle(Color(Theme.accentText))
            }
            .buttonStyle(.plain)
            .disabled(beat.isPreviewingProposal)
            .help(String(localized: "악기 트랙 삭제"))
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .studioCard(radius: Theme.Radius.tile, shadow: false)
    }

    // MARK: drum row

    private func drumRow(_ track: BeatTrack, canDelete: Bool) -> some View {
        let soloed = beat.solo.contains(track.id)
        let isDrop = dropTargetTrackID == track.id
        return HStack(spacing: 10) {
            BeatWordToggle(title: String(localized: "솔로"), on: soloed, tint: Theme.loop, onInk: .white) {
                beat.toggleSolo(track.id)
                beat.giveKeysBack()
            }
            BeatWordToggle(title: String(localized: "뮤트"), on: beat.mixerMuted(track.id)) {
                beat.toggleMixerMute(track.id)
                beat.giveKeysBack()
            }
            .disabled(beat.isPreviewingProposal)

            Button { beat.audition(track) } label: {
                Text(track.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    .frame(width: 72, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "눌러서 소리 듣기"))

            Picker("", selection: Binding(get: { track.sound }, set: { beat.setTrackSound(track.id, $0) })) {
                ForEach(BeatVoices.drumSounds, id: \.id) { s in
                    Text(BeatVoices.drumName(s.id)).tag(s.id)
                }
            }
            .labelsHidden().pickerStyle(.menu).controlSize(.small).frame(width: 96)
            .disabled(beat.isPreviewingProposal || track.sample != nil)

            if let samplePath = track.sample {
                HStack(spacing: 4) {
                    Text(verbatim: URL(fileURLWithPath: samplePath).lastPathComponent)
                        .font(.system(size: 10.5, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 115, alignment: .leading)
                    Button { beat.clearDrumSample(forTrack: track.id) } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    }
                    .buttonStyle(.plain)
                    .disabled(beat.isPreviewingProposal)
                    .help(String(localized: "커스텀 샘플 빼고 기본 드럼 소리로 되돌려요"))
                }
                .padding(.horizontal, 7).padding(.vertical, 3)
                .studioWell(radius: 6)
            } else {
                Button("샘플…") { pickSample(for: track.id) }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(beat.isPreviewingProposal)
                    .help(String(localized: "내 .wav/.mp3 원샷 샘플을 이 드럼 줄에 넣어요"))
            }

            BeatRowSlider(beat: beat, title: String(localized: "음높이"), value: track.pitch_semi ?? 0, range: -12...12, step: 0.5,
                          width: 64, readoutW: 34,
                          format: Self.semitones) { v, g in
                beat.setTrackPitch(track.id, v, gesture: g)
            }
            .help(String(localized: "음높이를 반음 단위로 옮겨요"))
            .disabled(beat.isPreviewingProposal)
            BeatRowSlider(beat: beat, title: String(localized: "음량"), value: track.gain_db, range: -18...6, step: 0.5,
                          width: 72, readoutW: 50, format: { BeatFmt.db($0) + " dB" }) { v, g in
                beat.setGain(track.id, v, gesture: g)
            }
            .disabled(beat.isPreviewingProposal)
            BeatRowSlider(beat: beat, title: String(localized: "팬"), value: track.pan, range: -1...1, step: 0.02,
                          width: 58, readoutW: 58, format: { BeatFmt.pan($0) }) { v, g in
                beat.setTrackPan(track.id, v, gesture: g)
            }
            .disabled(beat.isPreviewingProposal)

            Spacer(minLength: 4)

            if canDelete {
                Button(role: .destructive) { beat.removeDrumTrack(track.id) } label: {
                    Image(systemName: "trash").font(.system(size: 11)).foregroundStyle(Color(Theme.accentText))
                }
                .buttonStyle(.plain)
                .disabled(beat.isPreviewingProposal)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous).fill(Color(Theme.loop).opacity(isDrop ? 0.1 : 0)))
        .studioCard(radius: Theme.Radius.tile, shadow: false)
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous)
            .strokeBorder(isDrop ? Color(Theme.loop) : Color.clear, lineWidth: 1.5))
        .onDrop(of: [.fileURL], isTargeted: Binding(
            get: { dropTargetTrackID == track.id },
            set: { on in dropTargetTrackID = on ? track.id : (dropTargetTrackID == track.id ? nil : dropTargetTrackID) }
        )) { providers in
            guard !beat.isPreviewingProposal, !beat.recordingBusy else { return false }
            return model.resolveDrop(providers) { urls in
                if urls.count == 1 { beat.importDrumSample(url: urls[0], forTrack: track.id) }
                else { beat.importAudioFiles(urls, track: nil) }
            }
        }
    }

    /// "+2", "−0.5", "0": a pitch shift in semitones.
    private static func semitones(_ value: Double) -> String {
        if abs(value) < 0.05 { return "0" }
        let digits = value == value.rounded() ? 0 : 1
        return (value < 0 ? "−" : "+") + String(format: "%.*f", digits, abs(value))
    }

    private func pickSample(for trackID: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.wav, .aiff, .mp3, .mpeg4Audio, .audio]
        panel.message = String(localized: "드럼 원샷 오디오 파일을 고르세요")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        beat.importDrumSample(url: url, forTrack: trackID)
    }

    private func mergedSoundList(current: String) -> [String] {
        let sfCurrent = BeatSoundBank.SoundFontID(current)
        var list = BeatVoices.allInstrumentSounds + soundFonts.map { name in
            sfCurrent?.filename == name && sfCurrent?.preset == 0 ? current : "sf2:\(name)"
        }
        if !list.contains(current) { list.append(current) }
        return list
    }
}

struct BeatMIDIArmButton: View {
    @ObservedObject var beat: BeatModel
    let row: String

    var body: some View {
        let armed = beat.midiArmedTrackID == row
        Button { beat.toggleMIDIArm(row) } label: {
            Image(systemName: armed ? "record.circle.fill" : "record.circle")
                .foregroundStyle(Color(armed ? Theme.accent : Theme.sub))
                .shadow(color: Color(Theme.accent).opacity(armed ? 0.6 : 0), radius: armed ? 3 : 0)
        }
        .buttonStyle(.plain)
        .disabled(beat.recordingBusy || beat.isPreviewingProposal || beat.unreadable)
        .help(Text("MIDI 녹음 대기"))
        .accessibilityLabel(Text("MIDI 녹음 대기"))
        .accessibilityAddTraits(armed ? .isSelected : [])
    }
}

private struct BeatAudioTrackRow: View {
    @ObservedObject var beat: BeatModel
    let track: AudioTrack
    @State private var targeted = false
    @State private var renaming = false
    @State private var title = ""

    var body: some View {
        let locked = beat.isPreviewingProposal || beat.recordingBusy || beat.unreadable
        HStack(spacing: 10) {
            LED(color: BeatColors.named(track.color ?? "cyan"), on: true, size: 7)
            Text(track.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                .frame(minWidth: 95, alignment: .leading)
            BeatAudioTrackControls(beat: beat, track: track)
            Spacer(minLength: 4)
            Button("오디오 파일…", action: pickAudio)
                .buttonStyle(OutlineButtonStyle())
                .disabled(locked || beat.importingAudio)
            Menu {
                Button("이름 바꾸기") { title = track.name; renaming = true }
                Button("오디오 트랙 삭제", role: .destructive) {
                    beat.removeAudioTrack(track.id)
                    beat.giveKeysBack()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(Text("오디오 트랙"))
            .disabled(locked)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous).fill(Color(Theme.loop).opacity(targeted ? 0.1 : 0)))
        .studioCard(radius: Theme.Radius.tile, shadow: false)
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous)
            .strokeBorder(targeted ? Color(Theme.loop) : Color.clear, lineWidth: 1.5))
        .modifier(BeatAudioDrop(beat: beat, trackID: track.id, targeted: $targeted))
        .alert("이름 바꾸기", isPresented: $renaming) {
            TextField("", text: $title)
            Button("바꾸기") {
                beat.editAudioTrack(track.id, name: String(localized: "이름 바꾸기")) { $0.name = title }
                beat.giveKeysBack()
            }
            Button("취소", role: .cancel) { beat.giveKeysBack() }
        }
    }

    private func pickAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav, .mp3, .mpeg4Audio, .audio]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { beat.importAudioFiles(panel.urls, track: track.id) }
        beat.giveKeysBack()
    }
}

/// One setting of a track's row: its name, a flat slider and the value. One undo step per drag.
private struct BeatRowSlider: View {
    @ObservedObject var beat: BeatModel
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let width: CGFloat
    let readoutW: CGFloat
    let format: (Double) -> String
    let onChange: (Double, Int?) -> Void
    @State private var gesture: Int?

    private func finish() {
        guard gesture != nil else { return }
        gesture = nil
        beat.endGesture()
        beat.giveKeysBack()
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1).fixedSize()
            BeatFlatSlider(value: value, range: range, step: step, title: title, formatted: format(value),
                           begin: { gesture = beat.beginGesture() },
                           change: { onChange($0, gesture) },
                           end: { finish() },
                           nudge: { onChange($0, nil); beat.giveKeysBack() })
                .frame(width: width)
            Text(verbatim: format(value))
                .font(Theme.digits(11.5, weight: .semibold))
                .foregroundStyle(Color(Theme.soft))
                .lineLimit(1)
                .frame(width: readoutW, alignment: .leading)
        }
        .onDisappear { finish() }
    }
}
