import AppKit
import CoreMIDI
import SwiftUI

/// 비트 화면 (2026-11-25; the DAW form of 2026-12-12): one control bar (BeatBar) and one timeline (BeatLanes) for
/// both modes. 쉽게 만들기 puts the selected section under the timeline (BeatSectionDock) and the three steps at
/// the right (BeatStepsPanel). 자세히 고치기 puts the editors under the timeline in tabs: the selected section in
/// plain choices (a named drum pattern, a chord progression, keys and bass on or off, the step grid folded away),
/// the piano roll, the tracks and samples, and the mixer with the selected strip's panel at the right.
struct BeatView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var beat: BeatModel
    @Environment(\.undoManager) private var undoManager
    @FocusState private var focused: Bool
    @State private var midiKeyMonitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if beat.showVibePicker {
                    BeatVibePickerView(beat: beat)
                } else if beat.detailedMode {
                    detailedBody
                } else {
                    easyBody
                }
            }
        }
        .environmentObject(model)
        .overlay(alignment: .bottomLeading) {
            Toast(text: beat.status)
        }
        .frame(minWidth: 960, minHeight: 540)
        .background(Color(Theme.bg))
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.escape) {
            guard beat.showVibePicker, !beat.vibePickerIsInitial else { return .ignored }
            beat.cancelVibePicker()
            return .handled
        }
        .onKeyPress(.space) {
            // one play key for both modes: the whole beat, or the selected section while 구간 반복 is on
            beat.togglePlay()
            return .handled
        }
        .onKeyPress(.home) {
            guard !beat.showVibePicker else { return .ignored }
            beat.goToStart()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "lLㅣ")) { _ in
            guard !beat.showVibePicker else { return .ignored }
            beat.toggleLoop()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "`₩")) { _ in
            guard !beat.proposals.isEmpty else { return .ignored }
            beat.toggleProposalAB()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "dD"), phases: .down) { press in
            guard press.modifiers.contains(.command),
                  beat.detailedMode, !beat.isPreviewingProposal,
                  let cid = beat.selectedClipID else { return .ignored }
            beat.duplicateClip(cid)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "rRㄱ"), phases: .down) { press in
            guard beat.detailedMode, !beat.showVibePicker, !beat.isPreviewingProposal, beat.compClipID == nil,
                  !press.modifiers.contains(.command), !press.modifiers.contains(.control), !press.modifiers.contains(.option),
                  let window = NSApp.keyWindow, !window.isSheet, !(window.firstResponder is NSTextView) else { return .ignored }
            beat.toggleRecording()
            beat.giveKeysBack()
            return .handled
        }
        .sheet(isPresented: Binding(get: { beat.compClipID != nil }, set: { if !$0 { beat.compClipID = nil } }),
               onDismiss: { beat.giveKeysBack() }) {
            if let id = beat.compClipID { BeatAudioCompView(beat: beat, clipID: id) }
        }
        .onAppear {
            beat.attachUndo(undoManager)
            focused = true
            if beat.detailedMode { startMIDI() }
        }
        .onDisappear { stopMIDI() }
        .onChange(of: beat.detailedMode) { _, detailed in
            if detailed { startMIDI() } else { stopMIDI() }
        }
        .onChange(of: beat.selectedInstrumentID) { _, _ in beat.refreshMIDITarget() }
        .onChange(of: beat.selectedClipID) { _, _ in beat.refreshMIDITarget() }
        .onChange(of: beat.editorTab) { _, _ in beat.refreshMIDITarget() }
        .onChange(of: beat.midiTyping) { _, enabled in if !enabled { beat.releaseMIDITyping() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            beat.releaseMIDITyping()
        }
        .onChange(of: beat.keysBack) { _, _ in
            focused = false
            if let win = NSApp.keyWindow, !(win is NSPanel), !win.isSheet {
                win.makeFirstResponder(nil)
            }
            DispatchQueue.main.async { focused = true }
        }
    }

    private func startMIDI() {
        beat.startMIDIHardware()
        beat.refreshMIDITarget()
        guard midiKeyMonitor == nil else { return }
        midiKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak beat] event in
            guard let beat, beat.detailedMode else { return event }
            beat.settleBeforeUndoKey(event)
            let window = NSApp.keyWindow
            let allowsTyping = window != nil && event.window === window && !(window is NSPanel) && window?.isSheet == false
                && window?.attachedSheet == nil && NSApp.modalWindow == nil && !(window?.firstResponder is NSText)
                && !(window?.firstResponder is NSTextField) && !beat.showVibePicker && beat.compClipID == nil
                && !beat.midiConfigurationOpen
            return beat.typeMIDINote(event, allowNewNotes: allowsTyping) ? nil : event
        }
    }

    private func stopMIDI() {
        if let midiKeyMonitor { NSEvent.removeMonitor(midiKeyMonitor) }
        midiKeyMonitor = nil
        beat.auWindow.close()
        beat.stopMIDIHardware()
    }

    /// 쉽게 만들기: the timeline with the selected section under it, and the three steps at the right. A narrow
    /// window narrows the side panel and the timeline's header column, and makes the section's cards lower.
    private var easyBody: some View {
        GeometryReader { geo in
            let narrow = geo.size.width < 1180
            VStack(spacing: 0) {
                BeatBar(model: model, beat: beat)
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        proposalBar
                        BeatLanes(beat: beat, easy: true, headerW: narrow ? 150 : 196)
                        if let s = beat.selected {
                            BeatSectionDock(beat: beat, section: s, compact: geo.size.width < 1240,
                                            cardHeight: geo.size.height >= 820 ? 132 : (geo.size.height >= 680 ? 100 : 66))
                        }
                    }
                    BeatStepsPanel(model: model, beat: beat)
                        .frame(width: narrow ? 300 : 344)
                }
            }
        }
    }

    /// 자세히 고치기: the timeline (as tall as its lanes, up to a third of the window), the editor tabs under it,
    /// and beside the mixer the selected strip's panel.
    private var detailedBody: some View {
        GeometryReader { geo in
            let narrow = geo.size.width < 1180
            let lanesH = BeatLanes.detailedHeight(beat.activeDoc, atMost: max(140, ((geo.size.height - 50) * 0.34).rounded()))
            VStack(spacing: 0) {
                BeatBar(model: model, beat: beat)
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        proposalBar
                        BeatLanes(beat: beat, easy: false, headerW: narrow ? 150 : 196)
                            .frame(height: lanesH)
                        Rectangle().fill(Color(Theme.line)).frame(height: 1)
                        BeatEditorTabBar(beat: beat)
                        switch beat.editorTab {
                        case .section:
                            ScrollView([.vertical]) {
                                if let s = beat.selected {
                                    SectionPanel(beat: beat, section: s)
                                        .padding(.horizontal, 20).padding(.vertical, 16)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        case .pianoRoll:
                            ScrollView([.vertical]) {
                                PianoRollView(beat: beat)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        case .tracks:
                            ScrollView([.vertical]) {
                                BeatTracksView(beat: beat)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        case .mixer:
                            BeatMixerView(beat: beat, narrow: narrow)
                        }
                    }
                    if beat.editorTab == .mixer {
                        BeatMixerInspector(beat: beat)
                            .frame(width: narrow ? 300 : 344)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var proposalBar: some View {
        if !beat.proposals.isEmpty {
            BeatProposalBar(beat: beat)
                .padding(.horizontal, 14).padding(.vertical, 8)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
        }
    }
}

private struct BeatEditorTabBar: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        let doc = beat.activeDoc
        let clipCount = doc.effectiveClips.count
        let instCount = doc.effectiveInstruments.count
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                tabButton(.section, title: String(localized: "구간과 패턴"), count: nil)
                tabButton(.pianoRoll, title: String(localized: "피아노 롤"), count: clipCount > 0 ? clipCount : nil)
                tabButton(.tracks, title: String(localized: "트랙과 샘플"), count: instCount > 0 ? instCount : nil)
                tabButton(.mixer, title: String(localized: "믹서"), count: nil)
            }
            .padding(2)
            .studioWell(radius: Theme.Radius.control)
            Spacer(minLength: 8)
            if beat.editorTab == .pianoRoll, let clip = beat.selectedClip {
                Text(clip.name.isEmpty ? beat.trackName(for: clip.track_id) : clip.name)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.sub))
            }
            if beat.editorTab == .mixer {
                HStack(spacing: 8) {
                    Toggle(isOn: $beat.showAutomation) { Text("오토메이션") }
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(Color(Theme.candidate))
                    Text("오토메이션").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color(Theme.ink))
                        .accessibilityHidden(true)
                }
                .onChange(of: beat.showAutomation) { _, _ in beat.giveKeysBack() }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .studioBar()
    }

    private func tabButton(_ tab: BeatModel.EditorTab, title: String, count: Int?) -> some View {
        let on = beat.editorTab == tab
        return Button {
            beat.editorTab = tab
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12, weight: on ? .semibold : .regular))
                if let count {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color(on ? Theme.loop : Theme.sub).opacity(0.16)))
                }
            }
            .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
            .padding(.horizontal, 11).padding(.vertical, 4)
            .background(SegmentCell(on: on))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct IncomingProjectBanner: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let inc = model.incomingProject {
            HStack(spacing: 10) {
                LED(color: Theme.candidate, on: true, size: 7)
                Text(inc.isBeat
                     ? String(localized: "새 비트가 준비됐어요: \(inc.title)")
                     : String(localized: "곡 가져오기가 끝났어요: \(inc.title)"))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("열기") { model.openIncomingProject() }
                    .buttonStyle(OutlineButtonStyle())
                Button("닫기") { model.dismissIncomingProject() }
                    .buttonStyle(TextButtonStyle(size: 12))
            }
            .padding(.horizontal, 16).padding(.vertical, 7)
            .background(alignment: .leading) { Rectangle().fill(Color(Theme.candidate)).frame(width: 3) }
            .studioBar()
        }
    }
}

private struct BeatProposalBar: View {
    @ObservedObject var beat: BeatModel
    @State private var confirmingStaleProposal: BeatProposal?

    var body: some View {
        if let p = beat.previewingProposal ?? beat.focusedProposal {
            let previewing = beat.isPreviewingProposal
            let stale = beat.isProposalStale(p)
            let changes = beat.proposalChanges(p)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    LED(color: Theme.candidate, on: previewing)
                    Text(beat.proposals.count > 1 ? String(localized: "AI 제안 (\(beat.proposals.count)개)") : String(localized: "AI 제안"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color(previewing ? Theme.candidate : Theme.sub))
                        .fixedSize()
                    Text(p.label)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    if stale {
                        Text("제안 뒤 비트 수정됨")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(Theme.accentText))
                            .fixedSize()
                    }
                    Spacer(minLength: 8)
                    switcher(active: p)
                    Button(stale ? String(localized: "그래도 적용") : String(localized: "적용하기")) {
                        if stale { confirmingStaleProposal = p } else { beat.applyProposal(p.id) }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    Button("버리기") { beat.dismissProposal(p.id) }
                        .buttonStyle(OutlineButtonStyle())
                }
                if !p.note.isEmpty || !changes.isEmpty {
                    HStack(spacing: 8) {
                        if !p.note.isEmpty {
                            Text(p.note)
                                .font(.system(size: 12))
                                .foregroundStyle(Color(Theme.ink))
                                .lineLimit(2)
                        }
                        if !changes.isEmpty {
                            Text(verbatim: changes.joined(separator: ", "))
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(Theme.sub))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 0)
                        if previewing {
                            Text("` 키로 비교")
                                .font(.system(size: 11))
                                .foregroundStyle(Color(Theme.candidate))
                                .fixedSize()
                        }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous)
                .fill(Color(Theme.candidate).opacity(previewing ? 0.09 : 0)))
            .studioCard(radius: Theme.Radius.tile)
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous)
                .strokeBorder(Color(Theme.candidate).opacity(previewing ? 1 : 0), lineWidth: 1.5))
            .alert(
                String(localized: "제안 뒤에 비트를 수정했어요"),
                isPresented: Binding(get: { confirmingStaleProposal != nil }, set: { if !$0 { confirmingStaleProposal = nil } }),
                presenting: confirmingStaleProposal
            ) { proposal in
                Button("그래도 적용", role: .destructive) { beat.applyProposal(proposal.id) }
                Button("취소", role: .cancel) {}
            } message: { _ in
                Text("지금 적용하면 제안 뒤에 고친 내용이 사라져요. 적용한 뒤에도 ⌘Z로 되돌릴 수 있어요.")
            }
        }
    }

    @ViewBuilder
    private func switcher(active: BeatProposal) -> some View {
        if beat.proposals.count == 1 {
            Segmented(
                items: [(false, String(localized: "내 비트")), (true, String(localized: "AI 제안"))],
                selection: Binding(
                    get: { beat.isPreviewingProposal },
                    set: { want in if want { beat.previewProposal(active.id) } else { beat.stopPreviewingProposal() } }
                ),
                compact: true,
                keys: [true: "`"]
            )
            .help(String(localized: "내 비트와 AI 제안을 바꿔 들어요 (` 키)"))
        } else {
            HStack(spacing: 2) {
                pillButton(String(localized: "내 비트"), on: !beat.isPreviewingProposal, accent: false) {
                    beat.stopPreviewingProposal()
                }
                ForEach(Array(beat.proposals.enumerated()), id: \.element.id) { idx, item in
                    let on = beat.previewingProposalID == item.id
                    pillButton("\(idx + 1). \(item.label)", on: on, accent: true) {
                        beat.previewProposal(item.id)
                    }
                    .frame(maxWidth: 130)
                }
                KeyCap(key: "`")
                    .padding(.leading, 3).padding(.trailing, 4)
            }
            .padding(2)
            .studioWell(radius: 8)
            .help(String(localized: "내 비트와 AI 제안을 바꿔 들어요 (` 키)"))
        }
    }

    private func pillButton(_ label: String, on: Bool, accent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11.5, weight: on ? .semibold : .regular))
                .foregroundStyle(Color(on ? (accent ? Theme.candidate : Theme.ink) : Theme.sub))
                .lineLimit(1)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(SegmentCell(on: on))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }
}

// MARK: first-time vibe picker

private struct BeatVibePickerView: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        let currentID = beat.previewingVibeID ?? beat.currentVibe?.id
        VStack(spacing: 24) {
            if !beat.proposals.isEmpty {
                BeatProposalBar(beat: beat)
                    .frame(maxWidth: 820)
            }
            Spacer(minLength: 12)
            VStack(spacing: 6) {
                Text(beat.vibePickerIsInitial
                     ? String(localized: "어떤 느낌의 노래를 만들까요?")
                     : String(localized: "다른 스타일 소리 들어 보기"))
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                Text(beat.vibePickerIsInitial
                     ? String(localized: "카드를 누르면 후렴 소리를 바로 들려줘요. 나중에 언제든 바꿀 수 있어요.")
                     : String(localized: "카드를 눌러 후렴 소리를 미리 들어 보세요. 적용을 누르기 전까지 지금 비트는 바뀌지 않아요."))
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color(Theme.sub))
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 12)], spacing: 12) {
                ForEach(BeatVibe.all) { vibe in
                    let on = currentID == vibe.id
                    let hearing = on && beat.playing
                    Button {
                        beat.previewVibe(vibe)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Image(systemName: hearing ? "speaker.wave.2.fill" : "play.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Color(hearing ? Theme.loop : Theme.ink))
                                Text(vibe.name)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Color(Theme.ink))
                                Spacer()
                                if hearing {
                                    Text("듣는 중")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Color(Theme.loop))
                                }
                            }
                            Text(vibe.hint)
                                .font(.system(size: 12.5))
                                .foregroundStyle(Color(Theme.sub))
                        }
                        .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 14)
                        .studioTile(on: on, radius: 12, tint: Theme.ink)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? [.isSelected] : [])
                }
            }
            .frame(maxWidth: 820)

            HStack(spacing: 12) {
                if beat.vibePickerIsInitial {
                    Button("빈 비트에서 시작하기") { beat.startFromVibePicker(empty: true) }
                        .buttonStyle(TextButtonStyle(size: 12.5))
                    Spacer()
                    Button("이 느낌으로 시작하기") { beat.applyPickedVibe(keepStructure: false) }
                        .buttonStyle(PrimaryButtonStyle())
                } else {
                    Button("돌아가기") { beat.cancelVibePicker() }
                        .buttonStyle(OutlineButtonStyle())
                        .help(String(localized: "바꾸지 않고 원래 비트로 돌아가요 (Esc)"))
                    Spacer()
                    Button("새 구성으로 바꾸기") { beat.applyPickedVibe(keepStructure: false) }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(currentID == nil)
                        .help(String(localized: "구간 구성까지 이 스타일의 기본 구성으로 바꿔요 (⌘Z로 되돌릴 수 있어요)"))
                    Button("지금 구성에 스타일 적용") { beat.applyPickedVibe(keepStructure: true) }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(currentID == nil)
                        .help(String(localized: "만든 구간 순서와 길이는 남기고 스타일과 사운드만 바꿔요 (⌘Z로 되돌릴 수 있어요)"))
                }
            }
            .frame(maxWidth: 820)
            Spacer(minLength: 12)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: the selected section

private struct SectionPanel: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection
    @State private var soundFonts: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Text(section.name).font(.system(size: 18, weight: .semibold))
                Stepper(value: Binding(get: { section.bars }, set: { beat.setSectionBars($0) }), in: 1...BeatDocument.maxSectionBars) {
                    Text("\(section.bars)마디").font(.system(size: 12.5)).foregroundStyle(Color(Theme.ink))
                }
                .fixedSize()
                .disabled(beat.isPreviewingProposal)
                Button { beat.playFromSection(section.id) } label: {
                    Label("여기서부터 듣기", systemImage: "play.fill").font(.system(size: 12))
                }
                .buttonStyle(OutlineButtonStyle())
                Spacer(minLength: 12)
                let i = beat.activeDoc.sectionIndex(section.id) ?? 0
                let count = beat.activeDoc.sections.count
                HStack(spacing: 12) {
                    Button("복제") { beat.duplicateSection(section.id) }
                        .help(String(localized: "바로 뒤에 같은 구간을 하나 더 만들어요. 따로 고칠 수 있어요"))
                    Button("앞으로") { beat.moveSection(section.id, by: -1) }.disabled(i == 0)
                    Button("뒤로") { beat.moveSection(section.id, by: 1) }.disabled(i == count - 1)
                    Button("삭제", role: .destructive) { beat.deleteSection(section.id) }.disabled(count < 2)
                }
                .buttonStyle(TextButtonStyle(size: 12))
                .disabled(beat.isPreviewingProposal)
            }
            Text("▶로 들어 보세요. 위의 구간을 누르면 그 구간을 고쳐요.")
                .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                .padding(.top, -12)

            drums
            chords
            parts
            more
            saveNote
        }
    }

    // MARK: drums

    private var drums: some View {
        let current = DrumPreset.matching(section.pattern)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                heading(String(localized: "드럼"))
                if current?.card != true {
                    Text(current?.name ?? String(localized: "직접 고친 패턴"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                }
                Text("고르면 이 구간을 반복해서 들려줘요").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 118, maximum: 160), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(DrumPreset.cards) { p in
                    Button { beat.setPattern(p) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name).font(.system(size: 12.5, weight: .semibold))
                            Text(p.hint).font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                            PatternThumb(pattern: p.pattern, tracks: beat.activeDoc.tracks)
                                .frame(height: 16).padding(.top, 3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .studioTile(on: current?.id == p.id, radius: 8, tint: Theme.ink)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(current?.id == p.id ? [.isSelected] : [])
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .disabled(beat.isPreviewingProposal)
            .opacity(beat.isPreviewingProposal ? 0.65 : 1)
            Button {
                withAnimation(.easeOut(duration: 0.15)) { beat.showGrid.toggle() }
            } label: {
                Label(beat.showGrid ? String(localized: "드럼 직접 고치기 닫기") : String(localized: "드럼 직접 고치기"),
                      systemImage: beat.showGrid ? "chevron.down" : "chevron.right")
                    .font(.system(size: 12))
            }
            .buttonStyle(TextButtonStyle(size: 12))
            if beat.showGrid {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text("되풀이 길이").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        Segmented(items: [(1, String(localized: "1마디")), (2, String(localized: "2마디")), (4, String(localized: "4마디"))],
                                  selection: Binding(get: { section.pattern.bars }, set: { beat.setPatternBars($0) }), compact: true)
                            .disabled(beat.isPreviewingProposal)
                        Text("칸을 누르면 켜고 끄고, 끌면 칠하고, 위아래로 세기를 바꿔요. ⌥+클릭하면 롤·미세 타이밍·확률을 조절해요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    DrumGrid(beat: beat, section: section)
                    DrumFillsBar(beat: beat, section: section)
                }
                .padding(12)
                .studioCard()
            }
        }
    }

    // MARK: chords

    private var chords: some View {
        let offered = ChordProgression.offered(beat.activeDoc.key)
        let now = section.chords
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                heading(String(localized: "코드"))
                Text("진행을 고르면 이 구간에서 되풀이돼요. 아래에서 한 마디씩 바꿀 수도 있어요").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(offered) { p in
                    let syms = p.symbols(beat.activeDoc.key)
                    let on = syms == now
                    Button { beat.setProgression(p) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(p.name).font(.system(size: 12, weight: .semibold))
                                Text(verbatim: p.numerals).font(.system(size: 10)).foregroundStyle(Color(Theme.sub))
                            }
                            Text(verbatim: syms.compactMap { $0 }.joined(separator: "  "))
                                .font(.system(size: 11, design: .rounded)).foregroundStyle(Color(Theme.ink))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .studioTile(on: on, radius: 8, tint: Theme.ink)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            ChordCycle(beat: beat, section: section)
        }
        .disabled(beat.isPreviewingProposal)
        .opacity(beat.isPreviewingProposal ? 0.65 : 1)
    }

    // MARK: keys and bass

    private var parts: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(String(localized: "악기"))
            HStack(spacing: 22) {
                partSwitch("keys", String(localized: "건반"), String(localized: "코드를 쳐요"))
                partSwitch("bass", String(localized: "베이스"), String(localized: "코드의 바닥음을 쳐요"))
            }
        }
        .disabled(beat.isPreviewingProposal)
        .opacity(beat.isPreviewingProposal ? 0.65 : 1)
    }

    private func partSwitch(_ row: String, _ name: String, _ hint: String) -> some View {
        Toggle(isOn: Binding(get: { !section.mute.contains(row) }, set: { beat.setPart(row, on: $0) })) {
            VStack(alignment: .leading, spacing: 0) {
                Text(name).font(.system(size: 12.5))
                Text(hint).font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .help(String(localized: "이 구간에서만 켜고 꺼요"))
    }

    // MARK: the whole beat's feel and levels

    /// 곡 전체 설정: these are the whole beat's (beat.json has one swing, one keys and one bass part), so they say
    /// so rather than sit among this section's choices (Grok, Codex).
    private var more: some View {
        let d = beat.activeDoc
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { beat.showMore.toggle() }
            } label: {
                Label(String(localized: "곡 전체 설정"), systemImage: beat.showMore ? "chevron.down" : "chevron.right")
                    .font(.system(size: 12))
            }
            .buttonStyle(TextButtonStyle(size: 12))
            if beat.showMore {
                VStack(alignment: .leading, spacing: 12) {
                    Text("모든 구간에 똑같이 적용돼요").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    settingRow(String(localized: "튀는 느낌"), String(localized: "스윙: 박 사이 음을 뒤로 밀어 통통 튀게 해요")) {
                        Segmented(items: [(0.5, String(localized: "곧게")), (0.57, String(localized: "약간")), (0.64, String(localized: "많이"))],
                                  selection: Binding(get: { Self.swingPreset(d.swing) }, set: { beat.setSwing($0) }), compact: true)
                    }
                    settingRow(String(localized: "사람이 친 느낌"), String(localized: "칸마다 아주 조금씩 앞뒤로, 세기도 조금씩 달라요")) {
                        Toggle("", isOn: Binding(get: { d.humanize }, set: { beat.setHumanize($0) }))
                            .toggleStyle(.switch).controlSize(.small).labelsHidden()
                    }
                    settingRow(String(localized: "공간감"), String(localized: "스네어와 건반에 얇은 스튜디오 울림을 더해요")) {
                        RoomSlider(beat: beat, amount: d.effectiveRoom)
                    }
                    settingRow(String(localized: "건반 치는 방식"), nil) {
                        Segmented(items: [("hold", String(localized: "길게 누르기")), ("comp", String(localized: "통통 끊어 치기")),
                                          ("stabs", String(localized: "짧게 찍기")), ("half", String(localized: "반 마디마다"))],
                                  selection: Binding(get: { d.keys.rhythm }, set: { beat.setKeysRhythm($0) }), compact: true)
                    }
                    settingRow(String(localized: "베이스 치는 방식"), nil) {
                        Segmented(items: [("kick", String(localized: "킥과 같이")), ("root", String(localized: "마디마다 한 번")),
                                          ("half", String(localized: "반 마디마다")), ("eighth", String(localized: "잘게"))],
                                  selection: Binding(get: { d.bass.rhythm }, set: { beat.setBassRhythm($0) }), compact: true)
                    }
                    instrumentPicker(String(localized: "건반 음색"), sound: d.keys.sound, builtIns: BeatVoices.keysSounds,
                                     select: beat.setKeysSound)
                    instrumentPicker(String(localized: "베이스 음색"), sound: d.bass.sound, builtIns: BeatVoices.bassSounds,
                                     select: beat.setBassSound)
                    Button("SoundFont 폴더 열기") { beat.openSoundFontsFolder() }
                        .buttonStyle(TextButtonStyle(size: 12))
                    settingRow(String(localized: "건반 크기"), nil) { LevelSlider(beat: beat, row: "keys", gain: d.keys.gain_db) }
                    settingRow(String(localized: "베이스 크기"), nil) { LevelSlider(beat: beat, row: "bass", gain: d.bass.gain_db) }
                }
                .padding(12)
                .studioCard()
                .disabled(beat.isPreviewingProposal)
                .opacity(beat.isPreviewingProposal ? 0.65 : 1)
                .onAppear { soundFonts = BeatSoundBank.availableSoundFonts() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    soundFonts = BeatSoundBank.availableSoundFonts()
                }
            }
        }
    }

    private func instrumentPicker(_ title: String, sound: String, builtIns: [String],
                                  select: @escaping (String) -> Void) -> some View {
        let current = BeatSoundBank.SoundFontID(sound)
        var sounds = builtIns + soundFonts.map { name in
            current?.filename == name && current?.preset == 0 ? sound : "sf2:\(name)"
        }
        if !sounds.contains(sound) { sounds.append(sound) }
        return settingRow(title, nil) {
            Picker(title, selection: Binding(get: { sound }, set: select)) {
                ForEach(sounds, id: \.self) { id in Text(BeatVoices.soundName(id)).tag(id) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
        }
    }

    private func settingRow<C: View>(_ name: String, _ hint: String?, @ViewBuilder _ control: () -> C) -> some View {
        HStack(spacing: 10) {
            Text(name).font(.system(size: 12.5)).frame(width: 104, alignment: .leading)
            control()
            if let hint { Text(hint).font(.system(size: 11)).foregroundStyle(Color(Theme.sub)) }
        }
    }

    static func swingPreset(_ s: Double) -> Double { [0.5, 0.57, 0.64].min { abs($0 - s) < abs($1 - s) }! }

    // MARK: what the beat is for

    private var saveNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("곡 만들기").font(.system(size: 12.5, weight: .semibold))
                Text("다 되면 위의 반주 파일 만들기를 누르고, AI에게 \"이 비트로 곡 뽑아 줘\"라고 말해 주세요. Suno가 이 비트의 빠르기와 구성으로 노래를 새로 연주해요.")
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if let url = beat.currentExportURL ?? beat.lastExport {
                    Text(verbatim: url.lastPathComponent).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(Theme.sub)).lineLimit(1).truncationMode(.middle)
                    if beat.isCurrentExported {
                        Button("AI에 보낼 말 복사") { beat.copyAIPrompt() }
                            .buttonStyle(OutlineButtonStyle())
                            .disabled(beat.isPreviewingProposal)
                            .help(beat.isPreviewingProposal
                                  ? String(localized: "AI 제안을 적용하거나 '내 비트'로 돌아간 뒤 복사할 수 있어요")
                                  : String(localized: "Suno에 붙여 넣을 안내 문구를 복사해요"))
                    } else {
                        Button("다시 만들고 복사") { beat.exportBase(thenCopyPrompt: true) }
                            .buttonStyle(OutlineButtonStyle())
                            .disabled(beat.exporting || beat.exportingMIDI || beat.unreadable || beat.isPreviewingProposal)
                    }
                    Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                }
                Button("AI와 같이 고치기 복사") { beat.copyAICollabPrompt() }
                    .buttonStyle(TextButtonStyle(size: 11.5))
                    .help(String(localized: "AI 채팅창에 붙여넣으면 지금 비트를 보고 수정안을 제안해 줘요"))
            }
            if (beat.currentExportURL ?? beat.lastExport) != nil && !beat.isCurrentExported {
                Text("지금 비트와 달라요. 반주 파일 만들기를 다시 누르면 바뀌어요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.ink))
            }
        }
        .frame(maxWidth: 860, alignment: .leading)
    }

    private func heading(_ s: String) -> some View {
        Text(s).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
    }
}

/// A drum pattern drawn small: one dot row per drum that plays, first bar only (what a card sounds like, at a glance).
private struct PatternThumb: View {
    let pattern: DrumPattern
    let tracks: [BeatTrack]

    var body: some View {
        Canvas { ctx, size in
            let rows = tracks.filter { pattern.hits[$0.id] != nil }
            guard !rows.isEmpty else { return }
            let h = size.height / CGFloat(max(3, rows.count))
            let w = size.width / 16
            for (r, t) in rows.enumerated() {
                for hit in pattern.hits[t.id] ?? [] where hit.step < 16 {
                    let rect = CGRect(x: CGFloat(hit.step) * w + 0.5, y: CGFloat(r) * h + 0.5, width: max(1, w - 1.5), height: max(1, h - 1))
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(Color(Theme.ink).opacity(0.25 + 0.55 * hit.vel)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The chord on each bar of the section's cycle (click to pick one), and how many bars the cycle is.
private struct ChordCycle: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection
    @State private var picking: Int?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(section.chords.enumerated()), id: \.offset) { slot, sym in
                Button { picking = slot } label: {
                    VStack(spacing: 1) {
                        Text("\(slot + 1)마디").font(.system(size: 9.5)).foregroundStyle(Color(Theme.sub))
                        Text(verbatim: label(sym))
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(sym == nil ? Theme.sub : Theme.ink))
                    }
                    .frame(minWidth: 64).padding(.vertical, 5)
                    .studioTile(on: false, radius: 7)
                }
                .buttonStyle(.plain)
                .help(String(localized: "\(slot + 1)번째 마디의 코드 바꾸기"))
                .popover(isPresented: Binding(get: { picking == slot }, set: { if !$0 { picking = nil } })) {
                    ChordPicker(key: beat.activeDoc.key, current: sym) { beat.setChord(slot, $0); picking = nil }
                }
            }
            Stepper(value: Binding(get: { section.chords.count }, set: { beat.setChordCycle($0) }), in: 1...8) {
                Text("\(section.chords.count)마디마다 되풀이").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            }
            .fixedSize()
            .padding(.leading, 8)
            .help(String(localized: "이 코드들이 구간 끝까지 되풀이돼요"))
        }
    }

    private func label(_ sym: String?) -> String {
        guard let sym else { return "—" }
        if sym == Chord.noChord { return sym }
        return Chord(sym)?.symbol(flats: beat.activeDoc.key.prefersFlats) ?? sym
    }
}

/// Solo (heard alone while listening) and 이 구간에서 빼기 for a row.
private struct RowButtons: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection
    let row: String
    var body: some View {
        let soloed = beat.solo.contains(row), muted = section.mute.contains(row)
        HStack(spacing: 2) {
            Button { beat.toggleSolo(row) } label: {
                Image(systemName: "headphones").font(.system(size: 10.5, weight: .medium))
                    .frame(width: 22, height: 20)
            }
            .buttonStyle(LEDButtonStyle(on: soloed, color: Theme.loop))
            .help(String(localized: "솔로: 들을 때 이 줄만 (저장하는 비트에는 영향 없음)"))
            Button { beat.toggleMute(row) } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2").font(.system(size: 10.5, weight: .medium))
                    .frame(width: 22, height: 20)
            }
            .buttonStyle(LEDButtonStyle(on: muted, color: Theme.caution, onInk: LEDButtonStyle.darkInk))
            .disabled(beat.isPreviewingProposal)
            .help(muted ? String(localized: "이 구간에서 다시 넣기") : String(localized: "이 구간에서 빼기"))
        }
    }
}

// MARK: drum grid

private struct DrumGrid: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection

    static let cellW: CGFloat = 20, cellH: CGFloat = 26, gap: CGFloat = 2, barGap: CGFloat = 8, header: CGFloat = 176

    enum Drag { case undecided, velocity(Double), paint(Bool) }
    @State private var drag: Drag?
    @State private var dragRow = 0
    @State private var dragGesture: Int?
    /// The last step a paint drag reached: a fast drag skips cells between two events, so the span is painted.
    @State private var lastStep: Int?
    @State private var inspectedHit: (trackID: String, step: Int)?
    @State private var suppressDrag = false

    var body: some View {
        let steps = section.pattern.bars * 16
        let tracks = beat.activeDoc.tracks
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: Self.gap) {
                    ForEach(tracks) { t in rowHeader(t).frame(height: Self.cellH) }
                }
                .frame(width: Self.header, alignment: .leading)
                ScrollView(.horizontal, showsIndicators: true) {
                    ZStack(alignment: .topLeading) {
                        Canvas { ctx, _ in draw(ctx, steps: steps) }
                            .frame(width: Self.width(steps), height: Self.height(tracks.count))
                            .gesture(dragGestureRecognizer(steps: steps))
                            .allowsHitTesting(!beat.isPreviewingProposal)
                        PlayheadColumn(beat: beat, clock: beat.clock, section: section, rows: tracks.count)
                    }
                    .padding(.bottom, 8)
                }
            }
            if let target = inspectedHit,
               let hit = section.pattern.hit(target.trackID, target.step),
               let track = beat.activeDoc.track(target.trackID) {
                StepDetailBar(beat: beat, track: track, hit: hit) {
                    inspectedHit = nil
                }
            }
        }
        .accessibilityLabel(String(localized: "드럼 칸"))
    }

    private func rowHeader(_ t: BeatTrack) -> some View {
        let muted = section.mute.contains(t.id)
        return HStack(spacing: 4) {
            RowButtons(beat: beat, section: section, row: t.id)
            Button { beat.audition(t) } label: {
                Text(t.name).font(.system(size: 12.5)).foregroundStyle(Color(muted ? Theme.sub : Theme.ink))
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "눌러서 소리 듣기"))
            Menu {
                ForEach(BeatVoices.drumSounds, id: \.id) { s in
                    Button(BeatVoices.drumName(s.id)) { beat.setTrackSound(t.id, s.id) }
                }
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(beat.isPreviewingProposal)
            .help(String(localized: "이 줄의 소리 바꾸기"))
        }
        .padding(.trailing, 8)
    }

    static func x(_ step: Int) -> CGFloat { CGFloat(step) * (cellW + gap) + CGFloat(step / 16) * barGap }
    static func width(_ steps: Int) -> CGFloat { x(steps) - gap - (steps % 16 == 0 ? barGap : 0) }
    static func height(_ rows: Int) -> CGFloat { CGFloat(rows) * (cellH + gap) - gap }

    private func cell(at p: CGPoint, steps: Int) -> (row: Int, step: Int)? {
        let row = Int(p.y / (Self.cellH + Self.gap))
        guard row >= 0, row < beat.activeDoc.tracks.count else { return nil }
        for s in 0..<steps where p.x >= Self.x(s) && p.x < Self.x(s) + Self.cellW + Self.gap { return (row, s) }
        return nil
    }

    private func draw(_ ctx: GraphicsContext, steps: Int) {
        for (r, t) in beat.activeDoc.tracks.enumerated() {
            let muted = section.mute.contains(t.id)
            let y = CGFloat(r) * (Self.cellH + Self.gap)
            for s in 0..<steps {
                let rect = CGRect(x: Self.x(s), y: y, width: Self.cellW, height: Self.cellH)
                let path = Path(roundedRect: rect, cornerRadius: 4)
                // an unlit pad: a recessed bed, a shade deeper on each beat so the eye finds 1 · 2 · 3 · 4
                ctx.fill(path, with: .color(Color(Theme.well).opacity(muted ? 0.5 : 1)))
                ctx.fill(path, with: .color(Color(Theme.ink).opacity(s % 4 == 0 ? (muted ? 0.03 : 0.07) : 0)))
                ctx.stroke(Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 3.5),
                           with: .color(Color(Theme.hairline)), lineWidth: 1)
                if let h = section.pattern.hit(t.id, s) {
                    // a lit pad fills its cell from the bottom as high as it is strong (a soft ghost note is short)
                    let fill = rect.height * CGFloat(0.3 + 0.7 * h.vel)
                    let bar = CGRect(x: rect.minX, y: rect.maxY - fill, width: rect.width, height: fill)
                    let alpha = (muted ? 0.3 : 0.95) * (h.prob ?? 1.0)
                    let lit = Path(roundedRect: bar, cornerRadius: 4)
                    ctx.fill(lit, with: .linearGradient(
                        Gradient(colors: [Color(Theme.wave).opacity(alpha), Color(Theme.loop).opacity(alpha)]),
                        startPoint: CGPoint(x: bar.midX, y: bar.minY), endPoint: CGPoint(x: bar.midX, y: bar.maxY)))
                    // the lamp's top edge
                    ctx.fill(Path(roundedRect: CGRect(x: bar.minX + 2, y: bar.minY + 1, width: bar.width - 4, height: 1.5), cornerRadius: 0.75),
                             with: .color(Color.white.opacity(muted ? 0.15 : 0.45)))
                    if let rat = h.ratchet, rat > 1 {
                        ctx.draw(
                            Text(verbatim: "\(rat)")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundColor(.white),
                            at: CGPoint(x: rect.maxX - 3, y: rect.maxY - 7),
                            anchor: .trailing
                        )
                    }
                    if let prob = h.prob, prob < 0.995 {
                        // a step that does not always sound: its chance, small, at the pad's foot
                        ctx.draw(
                            Text(verbatim: "\(Int((prob * 100).rounded()))")
                                .font(.system(size: 7.5, weight: .semibold).monospacedDigit())
                                .foregroundColor(Color(Theme.ink).opacity(0.75)),
                            at: CGPoint(x: rect.minX + 2.5, y: rect.maxY - 6),
                            anchor: .leading
                        )
                    }
                    if let off = h.offset, abs(off) >= 0.01 {
                        let dotX = rect.midX + CGFloat(off) * (rect.width * 0.8)
                        ctx.fill(Path(ellipseIn: CGRect(x: dotX - 2, y: rect.minY + 3, width: 4, height: 4)),
                                 with: .color(Color(BeatColors.named("amber"))))
                    }
                    if let insp = inspectedHit, insp.trackID == t.id, insp.step == s {
                        ctx.stroke(path, with: .color(Color(Theme.ink)), lineWidth: 1.5)
                    }
                }
            }
        }
    }

    private func dragGestureRecognizer(steps: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                guard !suppressDrag else { return }
                if drag == nil {
                    guard let c = cell(at: v.startLocation, steps: steps) else { return }
                    let track = beat.activeDoc.tracks[c.row].id
                    if NSEvent.modifierFlags.contains(.option), section.pattern.hit(track, c.step) != nil {
                        inspectedHit = (track, c.step)
                        suppressDrag = true
                        return
                    }
                    dragRow = c.row
                    dragGesture = beat.beginGesture()
                    lastStep = c.step
                    if section.pattern.hit(track, c.step) != nil {
                        drag = .undecided
                        inspectedHit = (track, c.step)
                    } else {
                        drag = .paint(true)
                        beat.toggleStep(track, c.step, gesture: dragGesture, on: true)
                        inspectedHit = (track, c.step)
                    }
                }
                let track = beat.activeDoc.tracks[dragRow].id
                switch drag {
                case .undecided:
                    let dx = v.translation.width, dy = v.translation.height
                    if abs(dy) > 4, abs(dy) > abs(dx), let c = cell(at: v.startLocation, steps: steps),
                       let h = section.pattern.hit(track, c.step) {
                        drag = .velocity(h.vel)
                        beat.setVelocity(track, c.step, min(1, max(0.05, h.vel - Double(dy) / 90)), gesture: dragGesture)
                    } else if abs(dx) > 4, let c = cell(at: v.startLocation, steps: steps) {
                        drag = .paint(false)
                        beat.toggleStep(track, c.step, gesture: dragGesture, on: false)
                    }
                case .velocity(let start):
                    if let c = cell(at: v.startLocation, steps: steps) {
                        beat.setVelocity(track, c.step, min(1, max(0.05, start - Double(v.translation.height) / 90)), gesture: dragGesture)
                    }
                case .paint(let on):
                    let x = min(max(v.location.x, 0), Self.width(steps) - 1)
                    let p = CGPoint(x: x, y: CGFloat(dragRow) * (Self.cellH + Self.gap) + Self.cellH / 2)
                    if let c = cell(at: p, steps: steps) {
                        let from = lastStep ?? c.step
                        for st in min(from, c.step)...max(from, c.step) {
                            beat.toggleStep(track, st, gesture: dragGesture, on: on)
                        }
                        lastStep = c.step
                    }
                case nil: break
                }
            }
            .onEnded { v in
                if !suppressDrag, case .undecided = drag, let c = cell(at: v.startLocation, steps: steps) {
                    let tid = beat.activeDoc.tracks[dragRow].id
                    beat.toggleStep(tid, c.step, gesture: dragGesture, on: false)   // a click on a hit
                    if inspectedHit?.trackID == tid && inspectedHit?.step == c.step { inspectedHit = nil }
                }
                suppressDrag = false
                drag = nil
                dragGesture = nil
                lastStep = nil
                beat.endGesture()
                beat.giveKeysBack()
            }
    }
}

private struct StepDetailBar: View {
    @ObservedObject var beat: BeatModel
    let track: BeatTrack
    let hit: StepHit
    let close: () -> Void
    @State private var offGesture: Int?
    @State private var probGesture: Int?

    var body: some View {
        HStack(spacing: 12) {
            Text("\(track.name), \(hit.step + 1)칸")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
            ratchetControls
            offsetControl
            probControl
            Spacer(minLength: 4)
            Button { close() } label: {
                Image(systemName: "xmark").font(.system(size: 10)).foregroundStyle(Color(Theme.sub))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .studioWell(radius: Theme.Radius.control)
        .disabled(beat.isPreviewingProposal)
    }

    private var ratchetControls: some View {
        let cur = hit.ratchet ?? 1
        return HStack(spacing: 4) {
            Text("롤").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            ForEach([1, 2, 3, 4, 6, 8], id: \.self) { r in
                let on = cur == r
                Button {
                    beat.setStepParams(track.id, hit.step, offset: hit.offset, ratchet: r == 1 ? nil : r, prob: hit.prob)
                } label: {
                    Text(verbatim: "\(r)×")
                        .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                }
                .buttonStyle(LEDButtonStyle(on: on, color: Theme.loop, radius: 4))
            }
        }
    }

    private var offsetControl: some View {
        let cur = hit.offset ?? 0
        return HStack(spacing: 4) {
            Text("타이밍").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            Slider(value: Binding(get: { cur }, set: { v in
                if offGesture == nil { offGesture = beat.beginGesture() }
                beat.setStepParams(track.id, hit.step, offset: v, ratchet: hit.ratchet, prob: hit.prob, gesture: offGesture)
            }), in: -0.45...0.45) { editing in
                if !editing { offGesture = nil; beat.endGesture() }
            }
            .frame(width: 72)
            Text(verbatim: abs(cur) < 0.01 ? "0%" : String(format: "%+.0f%%", cur * 100))
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(Color(Theme.sub)).frame(width: 34)
        }
    }

    private var probControl: some View {
        let cur = hit.prob ?? 1.0
        return HStack(spacing: 4) {
            Text("확률").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            Slider(value: Binding(get: { cur }, set: { v in
                if probGesture == nil { probGesture = beat.beginGesture() }
                beat.setStepParams(track.id, hit.step, offset: hit.offset, ratchet: hit.ratchet, prob: v, gesture: probGesture)
            }), in: 0.1...1.0) { editing in
                if !editing { probGesture = nil; beat.endGesture() }
            }
            .frame(width: 68)
            Text(verbatim: "\(Int((cur * 100).rounded()))%")
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(Color(Theme.sub)).frame(width: 32)
        }
    }
}

private struct DrumFillsBar: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(DrumFillPreset.all) { preset in
                    if section.bars > 1 {
                        Menu(preset.name) {
                            Button(String(localized: "마지막 마디 (\(section.bars)마디)")) {
                                beat.addFill(preset: preset, inSection: section.id, atBar: section.bars - 1)
                            }
                            Divider()
                            ForEach(0..<section.bars, id: \.self) { b in
                                Button(String(localized: "\(b + 1)번째 마디")) {
                                    beat.addFill(preset: preset, inSection: section.id, atBar: b)
                                }
                            }
                        }
                    } else {
                        Button(preset.name) {
                            beat.addFill(preset: preset, inSection: section.id, atBar: 0)
                        }
                    }
                }
            } label: {
                Label("필인 넣기", systemImage: "sparkles")
                    .font(.system(size: 11.5))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 4)
            .studioTile(on: false, radius: 6)
            .disabled(beat.isPreviewingProposal)

            if !section.effectiveFills.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(section.effectiveFills) { fill in
                            HStack(spacing: 5) {
                                Text("\(fill.start_bar + 1)마디, \(fill.name.isEmpty ? String(localized: "필인") : fill.name)")
                                    .font(.system(size: 11))
                                Button { beat.removeFill(fill.id, inSection: section.id) } label: {
                                    Image(systemName: "xmark").font(.system(size: 9)).foregroundStyle(Color(Theme.sub))
                                }
                                .buttonStyle(.plain)
                                .disabled(beat.isPreviewingProposal)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color(Theme.caution).opacity(0.13)))
                            .overlay(Capsule().strokeBorder(Color(Theme.caution).opacity(0.45), lineWidth: 1))
                        }
                    }
                }
            } else {
                Text("구간 끝 마디에 스네어 롤이나 브레이크 필인을 넣을 수 있어요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
        }
    }
}

/// The step being heard, drawn over the grid (its own view, so the grid doesn't redraw 60 times a second).
private struct PlayheadColumn: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    let section: BeatSection
    let rows: Int

    var body: some View {
        let i = beat.activeDoc.sectionIndex(section.id) ?? 0
        let start = beat.activeDoc.startBar(of: i)
        if beat.playing, clock.bar >= start, clock.bar < start + section.bars {
            let step = ((clock.bar - start) % max(1, section.pattern.bars)) * 16 + clock.step
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color(Theme.loop), lineWidth: 2)
                .frame(width: DrumGrid.cellW + 2, height: DrumGrid.height(rows) + 4)
                .offset(x: DrumGrid.x(step) - 1, y: -2)
                .allowsHitTesting(false)
        }
    }
}

// MARK: chord picker

private struct ChordPicker: View {
    let key: BeatKey
    let current: String?
    let pick: (String?) -> Void
    @State private var otherRoot = 0
    @State private var otherQuality = "maj7"

    var body: some View {
        let rows = Chord.diatonic(key)
        let numerals = key.isMinor ? ["i", "ii°", "III", "iv", "v", "VI", "VII"] : ["I", "ii", "iii", "IV", "V", "vi", "vii°"]
        VStack(alignment: .leading, spacing: 12) {
            Text("이 키의 코드").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(Theme.sub))
            HStack(alignment: .top, spacing: 6) {
                ForEach(0..<rows.count, id: \.self) { d in
                    VStack(spacing: 4) {
                        Text(verbatim: numerals[d]).font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        ForEach(rows[d], id: \.quality) { c in
                            let sym = c.symbol(flats: key.prefersFlats)
                            Button { pick(sym) } label: {
                                Text(verbatim: sym).font(.system(size: 12, weight: .medium))
                                    .frame(width: 62).padding(.vertical, 4)
                                    .studioTile(on: isCurrent(c), radius: 6, tint: Theme.ink, flat: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            Divider()
            HStack(spacing: 8) {
                Text("다른 코드").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                Picker("", selection: $otherRoot) {
                    ForEach(0..<12, id: \.self) { Text(verbatim: Chord.noteName($0, flats: key.prefersFlats)).tag($0) }
                }
                .labelsHidden().frame(width: 64)
                Picker("", selection: $otherQuality) {
                    ForEach(Chord.qualities.map(\.0), id: \.self) { Text(verbatim: $0.isEmpty ? "maj" : $0).tag($0) }
                }
                .labelsHidden().frame(width: 80)
                Button("넣기") { pick(Chord(root: otherRoot, quality: otherQuality).symbol(flats: key.prefersFlats)) }
                    .buttonStyle(OutlineButtonStyle())
            }
            HStack(spacing: 14) {
                Button("앞 코드 그대로") { pick(nil) }.buttonStyle(TextButtonStyle(size: 12))
                    .help(String(localized: "이 마디는 앞 마디의 코드를 이어서 쳐요"))
                Button("쉬기 (N.C.)") { pick(Chord.noChord) }.buttonStyle(TextButtonStyle(size: 12))
                    .help(String(localized: "이 마디는 건반과 베이스가 쉬어요"))
            }
        }
        .padding(16)
        .onAppear {
            if let s = current, let c = Chord(s) { otherRoot = c.root; otherQuality = c.quality } else { otherRoot = key.root }
        }
    }

    private func isCurrent(_ c: Chord) -> Bool { current.flatMap(Chord.init) == c }
}

// MARK: keys and bass details

/// A part's level (the whole beat's), one undo step per drag.
private struct LevelSlider: View {
    @ObservedObject var beat: BeatModel
    let row: String
    let gain: Double
    @State private var gesture: Int?

    var body: some View {
        HStack(spacing: 6) {
            Slider(value: Binding(get: { gain }, set: { v in
                if gesture == nil { gesture = beat.beginGesture() }
                beat.setGain(row, (v * 2).rounded() / 2, gesture: gesture)
            }), in: -12...6) { editing in if !editing { gesture = nil; beat.endGesture() } }
                .frame(width: 140)
            Text(verbatim: gain == 0 ? String(localized: "기본") : String(format: "%+.1f dB", gain))
                .font(Theme.digits(11)).foregroundStyle(Color(Theme.sub)).frame(width: 58, alignment: .leading)
        }
    }
}

private struct RoomSlider: View {
    @ObservedObject var beat: BeatModel
    let amount: Double
    @State private var gesture: Int?

    var body: some View {
        HStack(spacing: 6) {
            Slider(value: Binding(get: { amount }, set: { v in
                if gesture == nil { gesture = beat.beginGesture() }
                beat.setRoom(v, gesture: gesture)
            }), in: 0...1) { editing in if !editing { gesture = nil; beat.endGesture() } }
                .frame(width: 140)
            Text(verbatim: amount <= 0.005 ? String(localized: "없음") : "\(Int((amount * 100).rounded()))%")
                .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color(Theme.sub)).frame(width: 48, alignment: .leading)
        }
    }
}
