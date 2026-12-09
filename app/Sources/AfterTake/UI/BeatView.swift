import AppKit
import CoreMIDI
import SwiftUI

/// 비트 화면 (2026-11-25, redone 2026-11-26 for a songwriter who doesn't use a DAW): the whole song as a timeline
/// across the top (sections as blocks as long as their bars, and under them the chords, the drums and the keys and
/// bass bar by bar, with the play line sweeping through), and below it the selected section in plain choices:
/// a named drum pattern, a chord progression, keys and bass on or off. The step grid and the feel settings are
/// folded away (드럼 직접 고치기, 세부 설정).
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
        .overlay(alignment: .bottomLeading) {
            Toast(text: beat.status)
        }
        .frame(minWidth: 960, minHeight: 620)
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
            if beat.showVibePicker || beat.detailedMode {
                beat.togglePlay()
            } else {
                beat.toggleWholePlay()
            }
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

    private var easyBody: some View {
        VStack(spacing: 0) {
            EasyBeatTopBar(model: model, beat: beat)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            ScrollView([.vertical]) {
                EasyBeatBody(model: model, beat: beat)
                    .padding(.horizontal, 24).padding(.vertical, 16)
                    .frame(maxWidth: 1120, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    private var detailedBody: some View {
        VStack(spacing: 0) {
            BeatTopBar(model: model, beat: beat)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            if !beat.proposals.isEmpty {
                BeatProposalBar(beat: beat)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                Rectangle().fill(Color(Theme.line)).frame(height: 1)
            }
            BeatTimeline(beat: beat)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            BeatEditorTabBar(beat: beat)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            ScrollView([.vertical]) {
                switch beat.editorTab {
                case .section:
                    if let s = beat.selected {
                        SectionPanel(beat: beat, section: s)
                            .padding(.horizontal, 20).padding(.vertical, 16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .pianoRoll:
                    PianoRollView(beat: beat)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .tracks:
                    BeatTracksView(beat: beat)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .mixer:
                    BeatMixerView(beat: beat)
                }
            }
        }
    }
}

private struct BeatEditorTabBar: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        let doc = beat.activeDoc
        let clipCount = doc.effectiveClips.count
        let instCount = doc.effectiveInstruments.count
        HStack(spacing: 6) {
            tabButton(.section, title: String(localized: "구간 · 패턴"), count: nil)
            tabButton(.pianoRoll, title: String(localized: "피아노 롤"), count: clipCount > 0 ? clipCount : nil)
            tabButton(.tracks, title: String(localized: "트랙 · 샘플"), count: instCount > 0 ? instCount : nil)
            tabButton(.mixer, title: String(localized: "믹서"), count: nil)
            Spacer(minLength: 8)
            if beat.editorTab == .pianoRoll, let clip = beat.selectedClip {
                Text(clip.name.isEmpty ? beat.trackName(for: clip.track_id) : clip.name)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.sub))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(Color(Theme.panel).opacity(0.65))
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
                        .background(Capsule().fill(Color(on ? Theme.groove : Theme.line)))
                }
            }
            .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color(Theme.bg) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(on ? Color(Theme.edge) : Color.clear, lineWidth: 1))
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
                Circle().fill(Color(Theme.candidate)).frame(width: 7, height: 7)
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
            .background(Color(Theme.panel))
            .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line)).frame(height: 1) }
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
                    Circle()
                        .fill(Color(previewing ? Theme.candidate : Theme.ink))
                        .frame(width: 7, height: 7)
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
                            Text(verbatim: changes.joined(separator: " · "))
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
            .background(RoundedRectangle(cornerRadius: 10).fill(previewing ? Color(Theme.candidate).opacity(0.09) : Color(Theme.panel)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(previewing ? Theme.candidate : Theme.edge),
                                                              lineWidth: previewing ? 1.5 : 1))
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
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.groove)))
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
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color(Theme.segOn) : Color.clear)
                    .shadow(color: .black.opacity(on ? 0.08 : 0), radius: 1, y: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }
}

private struct BeatModeSwitch: View {
    @ObservedObject var beat: BeatModel
    var body: some View {
        Segmented(items: [(false, String(localized: "쉽게 만들기")), (true, String(localized: "자세히 고치기"))],
                  selection: $beat.detailedMode, compact: true)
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
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(on ? Theme.groove : Theme.panel)))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(on ? Theme.ink : Theme.edge), lineWidth: on ? 1.8 : 1))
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

// MARK: easy mode (쉽게 만들기)

private struct BeatPositionLabel: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    let fontSize: CGFloat
    let color: NSColor
    var width: CGFloat? = nil

    var body: some View {
        let d = beat.activeDoc
        let clampedBar = d.totalBars > 0 ? min(max(0, clock.bar), d.totalBars - 1) : 0
        let name = d.locate(bar: clampedBar).map { d.sections[$0.section].name } ?? ""
        let secText = Fmt.time(clock.seconds).components(separatedBy: ".").first ?? "0:00"
        let text = Text(verbatim: "\(name) · \(secText)")
            .font(.system(size: fontSize))
            .foregroundStyle(Color(color))
            .monospacedDigit()
            .lineLimit(1)
        if let width {
            text.frame(width: width, alignment: .leading)
        } else {
            text.fixedSize()
        }
    }
}

private struct EasyBeatTopBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var beat: BeatModel

    var body: some View {
        HStack(spacing: 10) {
            Text(beat.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1)
                .frame(minWidth: 36, maxWidth: 130, alignment: .leading)
                .layoutPriority(-1)

            IconButton(symbol: "backward.end.fill", help: String(localized: "처음으로 (Home)")) { beat.goToStart() }
                .padding(.trailing, -4)

            Button { beat.toggleWholePlay() } label: {
                HStack(spacing: 6) {
                    PlayGlyph(playing: beat.playing)
                        .fill(Color(Theme.bg))
                        .frame(width: 10, height: 10)
                    Text(beat.playing ? String(localized: "멈추기") : String(localized: "전체 듣기"))
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(Color(Theme.bg))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.ink)))
            }
            .buttonStyle(.plain)
            .help(beat.playing ? String(localized: "일시정지 (Space)") : String(localized: "전체 듣기 (Space)"))

            BeatPositionLabel(beat: beat, clock: beat.clock, fontSize: 12.5, color: Theme.sub)

            if beat.isPreviewingProposal {
                HStack(spacing: 5) {
                    Circle().fill(Color(Theme.candidate)).frame(width: 6, height: 6)
                    Text("AI 제안 듣는 중")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(Color(Theme.candidate))
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(Theme.candidate).opacity(0.12)))
                .fixedSize()
            }

            if beat.looping {
                HStack(spacing: 6) {
                    Image(systemName: "repeat").font(.system(size: 10.5, weight: .semibold))
                    Text("\(beat.selected?.name ?? "")만 듣는 중")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    Button("전체 듣기") { beat.exitSectionLoop() }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                }
                .foregroundStyle(Color(Theme.loop))
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(Theme.loop).opacity(0.12)))
                .fixedSize()
            }

            Spacer(minLength: 6)

            Button { beat.undo() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 11, weight: .semibold))
                    Text("되돌리기")
                }
            }
            .buttonStyle(OutlineButtonStyle())
            .disabled(!beat.canUndo)
            .help(String(localized: "방금 바꾼 것을 되돌려요 (⌘Z)"))

            BeatModeSwitch(beat: beat)

            Menu {
                Button(beat.exportingMIDI ? String(localized: "MIDI 만드는 중…") : String(localized: "MIDI 내보내기")) {
                    beat.exportMIDI()
                }
                .disabled(beat.exporting || beat.exportingMIDI || beat.unreadable || beat.isPreviewingProposal)
                if let url = beat.currentExportURL ?? beat.lastExport {
                    Divider()
                    Button("만든 반주 파일 Finder에서 보기") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color(Theme.ink))
                    .frame(width: 26, height: 26)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(String(localized: "MIDI 내보내기 · 파일 보기"))

            let saveLabel = beat.exporting ? String(localized: "만드는 중…")
                : (beat.isCurrentExported ? String(localized: "반주 파일 준비됨") : String(localized: "반주 파일 만들기"))
            let saveBtn = Button(saveLabel) { beat.exportBase() }
            Group {
                if beat.isCurrentExported && !beat.exporting { saveBtn.buttonStyle(OutlineButtonStyle()) }
                else { saveBtn.buttonStyle(PrimaryButtonStyle()) }
            }
            .disabled(beat.exporting || beat.exportingMIDI || beat.unreadable || beat.isPreviewingProposal)
            .help(beat.isPreviewingProposal
                  ? String(localized: "AI 제안을 적용하거나 '내 비트'로 돌아간 뒤 만들 수 있어요")
                  : String(localized: "Suno에 넘길 반주 WAV 파일을 만들어요"))

            ConnectionStatusPill(model: model, compact: true)
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
    }
}

private struct BeatMIDIExportButton: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        Button(beat.exportingMIDI ? String(localized: "MIDI 만드는 중…") : String(localized: "MIDI 내보내기")) {
            beat.exportMIDI()
        }
        .buttonStyle(OutlineButtonStyle())
        .disabled(beat.exporting || beat.exportingMIDI || beat.exportingStems || beat.unreadable || beat.isPreviewingProposal)
    }
}

private struct BeatAddTrackMenu: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        Menu {
            Button {
                beat.addAudioTrack()
                beat.detailedMode = true
                beat.editorTab = .tracks
                beat.giveKeysBack()
            } label: { Label("오디오 트랙 추가", systemImage: "plus") }
            .disabled(!beat.canAddAudioTrack)
            Divider()
            Section("악기 트랙 추가") {
                ForEach(BeatVoices.builtInInstrumentSounds, id: \.self) { sid in
                    Button(BeatVoices.soundName(sid)) { beat.addInstrumentTrack(sound: sid, createStarterClip: true) }
                }
                Divider()
                ForEach(BeatVoices.dlsInstrumentSounds, id: \.self) { sid in
                    Button(BeatVoices.soundName(sid)) { beat.addInstrumentTrack(sound: sid, createStarterClip: true) }
                }
            }
            Section("드럼 트랙 추가") {
                ForEach(BeatVoices.drumSounds, id: \.id) { item in
                    Button(BeatVoices.drumName(item.id)) { beat.addDrumTrack(sound: item.id) }
                }
            }
        } label: {
            Label("트랙", systemImage: "plus")
                .font(.system(size: 12, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).stroke(Color(Theme.edge), lineWidth: 1))
        .disabled(beat.isPreviewingProposal)
        .help(String(localized: "멜로디 악기 트랙이나 새 드럼 줄을 추가해요"))
    }
}

private struct EasyBeatBody: View {
    @ObservedObject var model: AppModel
    @ObservedObject var beat: BeatModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !beat.proposals.isEmpty {
                BeatProposalBar(beat: beat)
            }
            guideSection
            feelBar
                .disabled(beat.isPreviewingProposal)
                .opacity(beat.isPreviewingProposal ? 0.65 : 1)
            EasyFlowMap(beat: beat)
            if let s = beat.selected {
                EasySectionCard(beat: beat, section: s)
            }
        }
    }

    private var guideSection: some View {
        let step1Done = beat.hasPlayed || beat.hasEdited || beat.isCurrentExported
        let step3Done = beat.isCurrentExported
        let step2Done = step3Done
        let needsResave = beat.lastExport != nil && !beat.isCurrentExported
        let step2Active = step1Done && !step3Done && !needsResave

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                stepLabel(1, String(localized: "느낌 고르기"), done: step1Done, active: !step1Done)
                Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(Color(Theme.sub))
                stepLabel(2, String(localized: "구간 세기 다듬기"), done: step2Done, active: step2Active)
                Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(Color(Theme.sub))
                stepLabel(3, String(localized: "반주 파일 만들고 AI에게 요청"), done: step3Done, active: needsResave)
            }

            HStack(spacing: 10) {
                Image(systemName: beat.isCurrentExported ? "checkmark.circle.fill" : "lightbulb")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(beat.isCurrentExported ? Theme.fixed : Theme.ink))
                Text(guideMessage)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let url = beat.currentExportURL ?? beat.lastExport {
                    if beat.isCurrentExported {
                        Button("AI에 보낼 말 복사") { beat.copyAIPrompt() }
                            .buttonStyle(PrimaryButtonStyle())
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
                        .buttonStyle(TextButtonStyle(size: 12))
                }
                Button("AI와 같이 고치기 복사") { beat.copyAICollabPrompt() }
                    .buttonStyle(TextButtonStyle(size: 12))
                    .help(String(localized: "AI 채팅창에 붙여넣으면 지금 비트를 보고 수정안을 제안해 줘요"))
                if !model.hasSeenMCP {
                    Button("AI 연결 방법") { model.showSetupGuide = true }
                        .buttonStyle(TextButtonStyle(size: 12))
                        .help(String(localized: "Claude Code, Codex 같은 AI 도구를 AfterTake에 연결하는 방법을 봐요"))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color(Theme.panel)))
        }
    }

    private func stepLabel(_ num: Int, _ title: String, done: Bool, active: Bool) -> some View {
        HStack(spacing: 5) {
            ZStack {
                Circle()
                    .fill(Color(done ? Theme.fixed : (active ? Theme.ink : Theme.groove)))
                    .frame(width: 18, height: 18)
                if done {
                    CheckGlyph()
                        .stroke(Color(Theme.bg), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .frame(width: 8, height: 8)
                } else {
                    Text(verbatim: "\(num)")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(Color(active ? Theme.bg : Theme.sub))
                }
            }
            Text(title)
                .font(.system(size: 12, weight: active || done ? .semibold : .regular))
                .foregroundStyle(Color(active || done ? Theme.ink : Theme.sub))
        }
    }

    private var guideMessage: String {
        if beat.lastExport != nil && !beat.isCurrentExported {
            return String(localized: "저장한 뒤에 비트가 바뀌었어요. 오른쪽 위 [반주 파일 만들기]를 한 번 더 눌러 주세요.")
        }
        if beat.isCurrentExported {
            return String(localized: "반주 파일이 준비됐어요. 오른쪽 버튼으로 말을 복사해 AI 창에 붙여 넣으세요. (Suno로 노래를 만들 땐 크레딧이 들며, AI가 먼저 확인해요)")
        }
        if beat.hasEdited {
            return String(localized: "구간을 더 넣으려면 '+ 구간 추가', 다 됐으면 오른쪽 위 [반주 파일 만들기]를 눌러 주세요.")
        }
        if beat.hasPlayed {
            return String(localized: "블록을 눌러 구간을 고르고, 아래에서 '조용히 · 보통 · 꽉 차게'로 세기를 바꿔 보세요.")
        }
        return String(localized: "먼저 위에서 [전체 듣기]를 눌러 기본 비트를 들어 보세요.")
    }

    private var feelBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                styleControl
                Divider().frame(height: 20)
                tempoControl
                Divider().frame(height: 20)
                moodControl
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 16) {
                    styleControl
                    Divider().frame(height: 20)
                    tempoControl
                    Spacer(minLength: 0)
                }
                moodControl
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.panel)))
    }

    private var styleControl: some View {
        HStack(spacing: 8) {
            Text("스타일").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(Theme.sub))
            Menu {
                ForEach(BeatVibe.all) { v in
                    Button(v.name) { beat.applyVibe(v, keepStructure: true) }
                }
                Divider()
                Button("소리 들어 보고 고르기…") { beat.openVibePicker() }
            } label: {
                Text(beat.currentVibe?.name ?? String(localized: "직접 고친 스타일"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(Theme.bg)))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(Theme.edge), lineWidth: 1))
        }
    }

    private var tempoControl: some View {
        HStack(spacing: 8) {
            Text("빠르기").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(Theme.sub))
            Segmented<BeatTempoStep?>(
                items: BeatTempoStep.allCases.map { (Optional.some($0), $0.label) },
                selection: Binding(get: { beat.currentTempoStep }, set: { if let s = $0 { beat.setTempoStep(s) } }),
                compact: true
            )
            Text(verbatim: "\(Int(beat.activeDoc.tempo.rounded())) BPM")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color(Theme.sub))
                .monospacedDigit()
            Button("두드려 맞추기") { beat.tapTempo() }
                .buttonStyle(OutlineButtonStyle())
                .help(String(localized: "박자에 맞춰 여러 번 누르면 빠르기를 맞춰 줘요"))
        }
    }

    private var moodControl: some View {
        let nowMood = beat.currentMood
        let activeSec = nowMood.flatMap { $0.primary ? nil : $0 }
        return HStack(spacing: 6) {
            Text("분위기").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(Theme.sub))
            HStack(spacing: 2) {
                ForEach(BeatMood.all.filter(\.primary)) { m in
                    let on = nowMood?.id == m.id
                    Button { beat.setMood(m) } label: {
                        Text(m.name)
                            .font(.system(size: 11.5, weight: on ? .semibold : .regular))
                            .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color(Theme.segOn) : Color.clear)
                                .shadow(color: .black.opacity(on ? 0.08 : 0), radius: 1, y: 0.5))
                    }
                    .buttonStyle(.plain)
                }
                Menu {
                    ForEach(BeatMood.all.filter { !$0.primary }) { m in
                        Button(m.name) { beat.setMood(m) }
                    }
                } label: {
                    Text(activeSec?.name ?? String(localized: "더 보기"))
                        .font(.system(size: 11.5, weight: activeSec != nil ? .semibold : .regular))
                        .foregroundStyle(Color(activeSec != nil ? Theme.ink : Theme.sub))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(activeSec != nil ? Color(Theme.segOn) : Color.clear)
                    .shadow(color: .black.opacity(activeSec != nil ? 0.08 : 0), radius: 1, y: 0.5))
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.groove)))
        }
    }
}

private struct EasyFlowMap: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("노래 흐름")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text("높이: 소리 채움 · 너비: 길이")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(Theme.sub))
                Spacer()
                Text("전체 약 \(Self.formatDuration(beat.totalSeconds))")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(Theme.sub))
                    .monospacedDigit()
            }

            GeometryReader { geo in
                let d = beat.activeDoc
                let bars = max(1, d.totalBars)
                let room = max(200, geo.size.width - 120)
                let shortest = CGFloat(max(1, d.sections.map(\.bars).min() ?? 1))
                let barW = max(12, room / CGFloat(bars), 104 / shortest)
                let widths = d.sections.map { max(104, CGFloat($0.bars) * barW - 6) }
                let playingID = beat.playingSectionID

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: true) {
                        ZStack(alignment: .topLeading) {
                            HStack(alignment: .bottom, spacing: 6) {
                                ForEach(Array(d.sections.enumerated()), id: \.element.id) { idx, s in
                                    sectionCard(s, width: widths[idx], isSelected: s.id == beat.selectedSectionID,
                                                isPlaying: s.id == playingID)
                                }
                                addSectionButton
                                    .disabled(beat.isPreviewingProposal)
                                    .opacity(beat.isPreviewingProposal ? 0.45 : 1)
                            }
                            .id("easy-flow-start")
                            EasyPlayhead(beat: beat, clock: beat.clock, widths: widths)
                        }
                        .padding(.vertical, 2)
                        .padding(.trailing, 8)
                    }
                    .onChange(of: beat.scrollToStart) { _, _ in
                        proxy.scrollTo("easy-flow-start", anchor: .leading)
                    }
                }
            }
            .frame(height: 140)
        }
    }

    private func sectionCard(_ s: BeatSection, width: CGFloat, isSelected: Bool, isPlaying: Bool) -> some View {
        let density = BeatEnergy.density(of: s)
        let energyWord = beat.energy(of: s)?.label ?? String(localized: "직접 고침")
        let barColor = isPlaying ? Color(Theme.loop).opacity(0.88)
            : (isSelected ? Color(Theme.wave).opacity(0.88) : Color(Theme.wave).opacity(0.38))

        return Button { beat.select(s.id) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    if isPlaying {
                        Circle().fill(Color(Theme.loop)).frame(width: 6, height: 6)
                        Text("듣는 중")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.loop))
                    } else if isSelected {
                        Text(beat.isPreviewingProposal ? String(localized: "고른 구간") : String(localized: "고치는 중"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                    } else {
                        Text(verbatim: " ").font(.system(size: 10.5))
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 14)

                GeometryReader { g in
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        RoundedRectangle(cornerRadius: 6)
                            .fill(barColor)
                            .frame(height: max(12, g.size.height * density))
                            .animation(.easeOut(duration: 0.2), value: density)
                    }
                }
                .frame(height: 54)

                VStack(alignment: .leading, spacing: 1) {
                    Text(s.name)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    Text("\(energyWord) · 약 \(Self.formatDuration(beat.sectionSeconds(s)))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color(Theme.sub))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(width: width, height: 128, alignment: .bottomLeading)
            .background(RoundedRectangle(cornerRadius: 10).fill(isSelected ? Color(Theme.groove).opacity(0.65) : Color(Theme.panel)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(isPlaying ? Theme.loop : (isSelected ? Theme.ink : Theme.edge)),
                                                              lineWidth: isSelected || isPlaying ? 1.8 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var addSectionButton: some View {
        Menu {
            ForEach(BeatDocument.sectionNames, id: \.self) { n in
                Button(n) { beat.addSectionEasy(n) }
            }
        } label: {
            Label("구간 추가", systemImage: "plus").font(.system(size: 12))
                .foregroundStyle(Color(Theme.ink))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .frame(width: 96, height: 128)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(Theme.edge), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .help(String(localized: "고른 구간 뒤에 새 구간을 넣어요"))
    }

    static func formatDuration(_ seconds: Double) -> String {
        let s = max(1, Int(seconds.rounded()))
        if s >= 60 {
            let m = s / 60, r = s % 60
            return r == 0 ? String(localized: "\(m)분") : String(localized: "\(m)분 \(r)초")
        }
        return String(localized: "\(s)초")
    }
}

private struct EasyPlayhead: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    let widths: [CGFloat]

    var body: some View {
        let d = beat.activeDoc
        if (beat.playing || clock.bar > 0 || clock.step > 0), let at = d.locate(bar: clock.bar),
           at.section < widths.count {
            let x0 = (0..<at.section).reduce(CGFloat(0)) { $0 + widths[$1] + 6 }
            let secBars = max(1, d.sections[at.section].bars)
            let frac = CGFloat(min(1.0, max(0.0, (Double(at.bar) + Double(clock.step) / 16.0) / Double(secBars))))
            let x = x0 + widths[at.section] * frac
            Rectangle()
                .fill(Color(Theme.loop))
                .frame(width: 2, height: 128)
                .offset(x: x - 1)
                .allowsHitTesting(false)
        }
    }
}

private struct EasySectionCard: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection
    @State private var renaming = false
    @State private var newName = ""

    var body: some View {
        let d = beat.activeDoc
        let nowEnergy = beat.energy(of: section)
        let idx = d.sectionIndex(section.id) ?? 0
        let loopPlaying = beat.playing && beat.looping
        let readOnly = beat.isPreviewingProposal

        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(readOnly ? String(localized: "\(section.name) 미리 듣는 중") : String(localized: "\(section.name) 고치는 중"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Button { beat.toggleSectionLoopPlay() } label: {
                    Label(loopPlaying ? String(localized: "멈추기") : String(localized: "이 구간만 계속 듣기"),
                          systemImage: loopPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12))
                }
                .buttonStyle(ToggleButtonStyle(on: loopPlaying))
                Spacer()
                Button("복제") { beat.duplicateSection(section.id) }
                    .buttonStyle(TextButtonStyle(size: 12))
                    .disabled(readOnly)
                    .help(String(localized: "바로 뒤에 같은 구간을 하나 더 만들어요. 따로 고칠 수 있어요"))
                Menu {
                    Button("이름 바꾸기…") { newName = section.name; renaming = true }
                    Divider()
                    Button("앞으로 옮기기") { beat.moveSection(section.id, by: -1) }.disabled(idx == 0)
                    Button("뒤로 옮기기") { beat.moveSection(section.id, by: 1) }.disabled(idx == d.sections.count - 1)
                    Divider()
                    Button("삭제", role: .destructive) { beat.deleteSection(section.id) }.disabled(d.sections.count < 2)
                } label: {
                    Text("구간 관리").font(.system(size: 12))
                        .foregroundStyle(Color(Theme.ink))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .padding(.horizontal, 9).padding(.vertical, 4)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(Theme.edge), lineWidth: 1))
                .disabled(readOnly)
                .opacity(readOnly ? 0.5 : 1)
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("소리 세기")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.sub))
                    if nowEnergy == nil {
                        Text("직접 고침")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color(Theme.sub))
                    }
                }
                .frame(width: 82, alignment: .leading)
                .padding(.top, 4)

                HStack(spacing: 10) {
                    ForEach(Array(BeatEnergy.allCases.enumerated()), id: \.element.id) { level, energy in
                        let on = nowEnergy == energy
                        Button { beat.setEnergy(energy) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 7) {
                                    EnergyMeter(level: level + 1)
                                    Text(energy.label)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(Color(Theme.ink))
                                }
                                Text(energy.hint)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(Theme.sub))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 9).fill(Color(on ? Theme.groove : Theme.bg)))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color(on ? Theme.ink : Theme.edge), lineWidth: on ? 1.6 : 1))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? [.isSelected] : [])
                    }
                }
                .disabled(readOnly)
                .opacity(readOnly ? 0.6 : 1)
            }

            HStack(spacing: 12) {
                Text("길이")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.sub))
                    .frame(width: 82, alignment: .leading)

                Button("조금 짧게") { beat.nudgeSectionLength(longer: false) }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(readOnly || section.bars <= 2)

                Text("약 \(EasyFlowMap.formatDuration(beat.sectionSeconds(section)))")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .monospacedDigit()
                    .frame(minWidth: 68, alignment: .center)

                Button("조금 길게") { beat.nudgeSectionLength(longer: true) }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(readOnly || section.bars >= BeatDocument.maxSectionBars)

                Spacer(minLength: 8)
                Text(readOnly
                     ? String(localized: "위의 [적용하기]를 누르면 내 비트에 반영돼요")
                     : (beat.lastActionNote ?? String(localized: "카드를 누르면 바로 바뀌어 들려요")))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.sub))
                    .lineLimit(1)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(Theme.panel)))
        .alert(String(localized: "구간 이름"), isPresented: $renaming) {
            TextField("", text: $newName)
            Button("바꾸기") { beat.renameSection(section.id, newName); renaming = false }
            Button("취소", role: .cancel) { renaming = false }
        }
    }
}

private struct EnergyMeter: View {
    let level: Int
    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...3, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color(i <= level ? Theme.ink : Theme.line))
                    .frame(width: 3, height: CGFloat(3 + i * 3))
            }
        }
        .frame(height: 12, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

// MARK: detailed mode top bar (자세히 고치기)

private struct BeatTopBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var beat: BeatModel
    @State private var tempoText = ""
    @State private var tempoDirty = false
    @State private var lastTempoCancel = 0
    @FocusState private var tempoFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            mainRow
            BeatRecordingBar(beat: beat, model: model)
        }
    }

    private var mainRow: some View {
        HStack(spacing: 10) {
            Text(beat.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1)
                .frame(minWidth: 36, maxWidth: 120, alignment: .leading)
                .layoutPriority(-1)
            IconButton(symbol: "backward.end.fill", help: String(localized: "처음으로 (Home)")) { beat.goToStart() }
                .padding(.trailing, -6)
            Button { beat.togglePlay() } label: {
                PlayGlyph(playing: beat.playing)
                    .fill(Color(Theme.bg))
                    .frame(width: 13, height: 13)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color(Theme.ink)))
            }
            .buttonStyle(.plain)
            .help(beat.playing ? String(localized: "일시정지 (Space)") : String(localized: "재생 (Space)"))
            .accessibilityLabel(beat.playing ? String(localized: "일시정지") : String(localized: "재생"))
            BeatPositionLabel(beat: beat, clock: beat.clock, fontSize: 13, color: Theme.ink, width: 96)

            HStack(spacing: 4) {
                Text("빠르기").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                Button { beat.setTempo(beat.activeDoc.tempo - 1) } label: { Image(systemName: "minus").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).help(String(localized: "1 느리게"))
                TextField("", text: $tempoText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 48)
                    .multilineTextAlignment(.center)
                    .focused($tempoFocused)
                    .onSubmit {
                        commitTempo()
                        beat.giveKeysBack()
                    }
                    .onChange(of: tempoText) { _, newValue in
                        if tempoFocused && !beat.isPreviewingProposal && newValue != Self.fmt(beat.activeDoc.tempo) {
                            tempoDirty = true
                        }
                    }
                    .onChange(of: tempoFocused) { _, focused in
                        if !focused { commitTempo() }
                    }
                    .onChange(of: beat.tempoCancel) { _, _ in
                        lastTempoCancel = beat.tempoCancel
                        tempoDirty = false
                        tempoText = Self.fmt(beat.activeDoc.tempo)
                    }
                    .onChange(of: beat.keysBack) { _, _ in
                        commitTempo()
                    }
                Button { beat.setTempo(beat.activeDoc.tempo + 1) } label: { Image(systemName: "plus").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).help(String(localized: "1 빠르게"))
                Text(verbatim: "BPM").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
            .disabled(beat.isPreviewingProposal)
            .opacity(beat.isPreviewingProposal ? 0.65 : 1)
            .help(String(localized: "1분에 몇 박인지예요. 힙합은 보통 80–95, 발라드 60–75, 댄스 115–128이에요"))
            .onAppear {
                tempoText = Self.fmt(beat.activeDoc.tempo)
                tempoDirty = false
                lastTempoCancel = beat.tempoCancel
            }
            .onDisappear { commitTempo() }
            .onChange(of: beat.activeDoc.tempo) { _, t in
                tempoText = Self.fmt(t)
                tempoDirty = false
            }

            HStack(spacing: 6) {
                Text("키").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                Menu {
                    ForEach(0..<12, id: \.self) { r in
                        Button(Chord.noteName(r, flats: BeatKey(root: r, mode: beat.activeDoc.key.mode).prefersFlats)) {
                            beat.setKey(root: r, minor: beat.activeDoc.key.isMinor)
                        }
                    }
                } label: {
                    Text(verbatim: Chord.noteName(beat.activeDoc.key.root, flats: beat.activeDoc.key.prefersFlats))
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(String(localized: "키를 바꾸면 코드도 같이 옮겨져요"))
                Segmented(items: [(false, String(localized: "장조")), (true, String(localized: "단조"))],
                          selection: Binding(get: { beat.activeDoc.key.isMinor }, set: { beat.setKey(root: beat.activeDoc.key.root, minor: $0) }),
                          compact: true)
                    .help(String(localized: "장조는 밝게, 단조는 어둡게 들려요. 바꾸면 고를 수 있는 코드 진행이 바뀌어요"))
            }
            .disabled(beat.isPreviewingProposal)
            .opacity(beat.isPreviewingProposal ? 0.65 : 1)

            Spacer(minLength: 6)

            if beat.isPreviewingProposal {
                HStack(spacing: 5) {
                    Circle().fill(Color(Theme.candidate)).frame(width: 6, height: 6)
                    Text("AI 제안 듣는 중")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(Color(Theme.candidate))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(Theme.candidate).opacity(0.12)))
                .fixedSize()
            }

            Button { beat.toggleLoop() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "repeat").font(.system(size: 11, weight: .semibold))
                    Text("이 구간만 반복")
                    KeyCap(key: "L", color: beat.looping ? Color(Theme.bg) : Color(Theme.sub))
                }
            }
            .buttonStyle(LoopButtonStyle(on: beat.looping))
            .help(String(localized: "고른 구간만 되풀이해서 들어요 (L)"))

            Button { beat.undo() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 11, weight: .semibold))
                    Text("되돌리기")
                }
            }
            .buttonStyle(OutlineButtonStyle())
            .disabled(!beat.canUndo)
            .help(String(localized: "방금 바꾼 것을 되돌려요 (⌘Z)"))

            BeatModeSwitch(beat: beat).disabled(beat.recordingBusy)
            BeatAddTrackMenu(beat: beat)
            BeatMIDIExportButton(beat: beat)
            BeatMIDIHardwareButton(beat: beat, midi: beat.midiController)

            let saveLabel = beat.exporting ? String(localized: "만드는 중…")
                : (beat.isCurrentExported ? String(localized: "반주 파일 준비됨") : String(localized: "반주 파일 만들기"))
            let saveBtn = Button(saveLabel) { beat.exportBase() }
            Group {
                if beat.isCurrentExported && !beat.exporting { saveBtn.buttonStyle(OutlineButtonStyle()) }
                else { saveBtn.buttonStyle(PrimaryButtonStyle()) }
            }
            .disabled(beat.exporting || beat.exportingMIDI || beat.exportingStems || beat.unreadable || beat.isPreviewingProposal)
            .help(beat.isPreviewingProposal
                  ? String(localized: "AI 제안을 적용하거나 '내 비트'로 돌아간 뒤 만들 수 있어요")
                  : String(localized: "Suno에 넘길 반주 WAV 파일을 만들어요"))
            ConnectionStatusPill(model: model, compact: true)
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
    }

    private func commitTempo() {
        if beat.tempoCancel != lastTempoCancel {
            lastTempoCancel = beat.tempoCancel
            tempoDirty = false
            tempoText = Self.fmt(beat.activeDoc.tempo)
            return
        }
        guard tempoDirty, !beat.isPreviewingProposal else {
            tempoDirty = false
            tempoText = Self.fmt(beat.activeDoc.tempo)
            return
        }
        tempoDirty = false
        if let v = Double(tempoText) {
            beat.setTempo(v)
        }
        tempoText = Self.fmt(beat.activeDoc.tempo)
    }

    static func fmt(_ t: Double) -> String { t == t.rounded() ? String(Int(t)) : String(format: "%.1f", t) }
}

private struct BeatMIDIHardwareButton: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var midi: BeatMIDIController
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: { Image(systemName: "pianokeys") }
            .buttonStyle(OutlineButtonStyle(on: showing || beat.midiLearn != nil))
            .help(Text("MIDI 기기 설정"))
            .accessibilityLabel(Text("MIDI 기기 설정"))
            .popover(isPresented: $showing, arrowEdge: .top) { configuration }
            .onChange(of: showing) { _, active in
                beat.midiConfigurationOpen = active
                if active { beat.releaseMIDITyping() } else { beat.giveKeysBack() }
            }
            .onDisappear { beat.midiConfigurationOpen = false }
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("MIDI 입력", selection: $midi.input) {
                Text("끄기").tag(BeatMIDIController.Input.off)
                Text("모든 MIDI 기기").tag(BeatMIDIController.Input.all)
                ForEach(midi.inputs) { Text($0.name).tag(BeatMIDIController.Input.endpoint($0.id)) }
                if case .endpoint(let id) = midi.input, !midi.inputs.contains(where: { $0.id == id }) {
                    Text("연결 끊김").tag(BeatMIDIController.Input.endpoint(id))
                }
            }
            Picker("MIDI 클럭 출력", selection: $midi.output) {
                Text("끄기").tag(MIDIUniqueID?.none)
                ForEach(midi.outputs) { Text($0.name).tag(Optional($0.id)) }
                if let id = midi.output, !midi.outputs.contains(where: { $0.id == id }) {
                    Text("연결 끊김").tag(Optional(id))
                }
            }
            Picker("연주할 트랙", selection: Binding(get: { beat.selectedMIDIRow }, set: { row in
                if let armed = beat.midiArmedTrackID, armed != row { beat.toggleMIDIArm(armed) }
                if beat.editorTab == .pianoRoll, beat.selectedClip?.track_id != row { beat.selectedClipID = nil }
                beat.selectedInstrumentID = row
                beat.refreshMIDITarget()
                beat.giveKeysBack()
            })) {
                ForEach(["keys", "bass"] + beat.doc.effectiveInstruments.map(\.id), id: \.self) {
                    Text(beat.trackName(for: $0)).tag($0)
                }
            }
            .disabled(beat.recordingBusy)
            HStack {
                Picker("입력 퀀타이즈", selection: $beat.midiQuantize) {
                    ForEach(BeatMIDIQuantize.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("MIDI 녹음 방식", selection: $beat.midiRecordMode) {
                    ForEach(BeatMIDIRecordMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
            }
            .disabled(beat.recordingBusy)
            Toggle("QWERTY 건반", isOn: $beat.midiTyping)
                .help(Text("Z부터 M까지 눌러 연주해요."))
            Divider()
            HStack {
                Text("MIDI Learn").font(.headline)
                Spacer()
                if beat.midiLearn != nil {
                    Button("취소") { beat.midiLearn = nil; beat.giveKeysBack() }
                }
            }
            if let active = beat.midiLearn {
                Text("MIDI 컨트롤을 움직여 주세요.")
                    .foregroundStyle(Color(Theme.accentText))
                Text("\(beat.mixerName(active.target)) · \(active.parameter.midiLabel)")
                    .foregroundStyle(.secondary)
            }
            if let mappings = beat.doc.midi_mappings, !mappings.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(mappings) { mapping in
                            HStack {
                                Text("CC \(mapping.cc)").monospacedDigit()
                                Text(mapping.channel.map { String(localized: "채널 \($0 + 1)") } ?? String(localized: "모든 채널"))
                                Text(beat.mixerName(mapping.target)).lineLimit(1)
                                Text(AutomationParameter(rawValue: mapping.param)?.midiLabel ?? mapping.param).lineLimit(1)
                                Spacer(minLength: 4)
                                Button(role: .destructive) { beat.removeMIDIMapping(mapping.id) } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                                .help(Text("MIDI 매핑 삭제"))
                                .accessibilityLabel(Text("MIDI 매핑 삭제"))
                            }
                        }
                    }
                }
                .frame(maxHeight: 180)
            } else if beat.midiLearn == nil {
                Text("믹서 조절기에서 MIDI Learn을 켜세요.").foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 405)
        .onChange(of: midi.input) { _, _ in beat.giveKeysBack() }
        .onChange(of: midi.output) { _, _ in beat.giveKeysBack() }
        .onChange(of: beat.midiTyping) { _, _ in beat.giveKeysBack() }
        .onChange(of: beat.midiQuantize) { _, _ in beat.giveKeysBack() }
        .onChange(of: beat.midiRecordMode) { _, _ in beat.giveKeysBack() }
    }
}

private extension AutomationParameter {
    var midiLabel: String {
        switch self {
        case .gain_db: String(localized: "음량")
        case .pan: String(localized: "팬")
        case .room_send: String(localized: "룸 센드")
        case .delay_send: String(localized: "딜레이 센드")
        case .eq_low_db: String(localized: "저음")
        case .eq_mid_db: String(localized: "중음")
        case .eq_high_db: String(localized: "고음")
        case .hp_hz: String(localized: "하이패스 주파수")
        }
    }
}

// MARK: timeline

/// The whole song, left to right: a bar ruler (click to listen from there), the sections as blocks as long as
/// their bars (click to pick one, drag its right edge to make it longer or shorter), and lanes for what plays.
private struct BeatTimeline: View {
    @ObservedObject var beat: BeatModel
    @State private var renaming: String?
    @State private var newName = ""
    /// While a block's edge is dragged: its id, its bars when the drag began, and the undo gesture.
    @State private var resizing: (id: String, from: Int, gesture: Int)?

    static let rulerH: CGFloat = 22, blockH: CGFloat = 44, chordH: CGFloat = 26, drumH: CGFloat = 24, partH: CGFloat = 16, instH: CGFloat = 26
    static let audioH: CGFloat = 34
    static let laneGap: CGFloat = 5
    static func height(instrumentCount: Int) -> CGFloat {
        rulerH + blockH + chordH + drumH + partH * 2 + laneGap * 5 + 16 + CGFloat(instrumentCount) * (instH + laneGap)
    }

    var body: some View {
        let instCount = beat.activeDoc.effectiveInstruments.count
        let audioCount = beat.activeDoc.effectiveAudioTracks.count
        let contentH = Self.height(instrumentCount: instCount) + CGFloat(audioCount) * (Self.audioH + Self.laneGap)
        let visibleH = min(contentH, 295)
        let gutterW: CGFloat = audioCount > 0 ? 148 : (instCount > 0 ? 104 : 64)
        GeometryReader { geo in
            let d = beat.activeDoc
            let bars = max(1, d.arrangementBars)
            let room = geo.size.width - gutterW - 130
            let shortest = CGFloat(max(1, d.sections.map(\.bars).min() ?? 1))
            let barW = max(16, room / CGFloat(bars), 72 / shortest)
            let rowContent = HStack(alignment: .top, spacing: 0) {
                gutterLabels(d.effectiveInstruments, audio: d.effectiveAudioTracks)
                    .frame(width: gutterW)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(alignment: .top, spacing: 10) {
                            ZStack(alignment: .topLeading) {
                                lanes(barW: barW)
                                TimelinePlayhead(beat: beat, clock: beat.clock, barW: barW, height: contentH - 16)
                            }
                            .id("timeline-start")
                            .frame(width: CGFloat(bars) * barW, alignment: .leading)
                            .coordinateSpace(name: "timeline")
                            addButton
                                .disabled(beat.isPreviewingProposal)
                                .opacity(beat.isPreviewingProposal ? 0.45 : 1)
                                .padding(.top, Self.rulerH + Self.laneGap)
                        }
                        .padding(.trailing, 16)
                    }
                    .onChange(of: beat.scrollToStart) { _, _ in
                        proxy.scrollTo("timeline-start", anchor: .leading)
                    }
                }
            }
            .padding(.top, 8)
            .frame(height: contentH)

            if contentH > visibleH {
                ScrollView(.vertical, showsIndicators: true) { rowContent }
            } else {
                rowContent
            }
        }
        .frame(height: visibleH)
        .alert(String(localized: "구간 이름"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("", text: $newName)
            Button("바꾸기") { if let id = renaming { beat.renameSection(id, newName) }; renaming = nil }
            Button("취소", role: .cancel) { renaming = nil }
        }
    }

    private func gutterLabels(_ instruments: [InstrumentTrack], audio: [AudioTrack]) -> some View {
        VStack(alignment: .leading, spacing: Self.laneGap) {
            label(String(localized: "마디"), Self.rulerH)
            label(String(localized: "구간"), Self.blockH)
            label(String(localized: "코드"), Self.chordH)
            label(String(localized: "드럼"), Self.drumH)
            label(String(localized: "건반"), Self.partH)
            label(String(localized: "베이스"), Self.partH)
            ForEach(instruments) { inst in
                InstrumentGutterRow(beat: beat, inst: inst, height: Self.instH)
            }
            ForEach(audio) { track in
                HStack(spacing: 4) {
                    Text(track.name).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 0)
                    BeatAudioTrackControls(beat: beat, track: track, compact: true)
                }
                .padding(.trailing, 5)
                .frame(height: Self.audioH)
            }
        }
        .padding(.leading, 16)
    }

    private func label(_ s: String, _ h: CGFloat) -> some View {
        Text(s).font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).frame(height: h)
    }

    private func lanes(barW: CGFloat) -> some View {
        let doc = beat.activeDoc
        let chords = BeatTimelineBarChords.barChords(doc)
        return VStack(alignment: .leading, spacing: Self.laneGap) {
            ruler(bars: doc.arrangementBars, barW: barW)
            HStack(spacing: 0) { ForEach(doc.sections) { s in block(s, barW: barW) } }
            chordLane(doc, chords: chords, barW: barW)
            HStack(spacing: 0) { ForEach(doc.sections) { s in drumCell(s, barW: barW) } }
            partLane(doc: doc, row: "keys", chords: chords, barW: barW)
            partLane(doc: doc, row: "bass", chords: chords, barW: barW)
            ForEach(doc.effectiveInstruments) { inst in
                InstrumentTimelineLane(beat: beat, inst: inst, totalBars: doc.totalBars, barW: barW, height: Self.instH)
            }
            ForEach(doc.effectiveAudioTracks) { track in
                BeatAudioTimelineLane(beat: beat, track: track, barWidth: barW, bars: doc.arrangementBars, height: Self.audioH)
            }
        }
    }

    // the ruler: a number every 4 bars (every bar when there is room); click or drag to listen from there
    private func ruler(bars: Int, barW: CGFloat) -> some View {
        Canvas { ctx, size in
            let every = barW >= 34 ? 1 : 4
            for b in 0...bars {
                let x = CGFloat(b) * barW
                let major = b % 4 == 0
                ctx.fill(Path(CGRect(x: x, y: size.height - (major ? 8 : 4), width: 1, height: major ? 8 : 4)),
                         with: .color(Color(Theme.edge).opacity(major ? 0.8 : 0.4)))
                if b < bars, b % every == 0 {
                    ctx.draw(Text(verbatim: "\(b + 1)").font(.system(size: 10, design: .monospaced)).foregroundColor(Color(Theme.sub)),
                             at: CGPoint(x: x + 3, y: 7), anchor: .leading)
                }
            }
        }
        .frame(width: CGFloat(bars) * barW, height: Self.rulerH)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in beat.seek(bar: Int(max(0, v.location.x) / barW)) }
            .onEnded { _ in beat.giveKeysBack() })
        .help(String(localized: "누르면 재생 위치가 그 마디로 가요"))
    }

    private func block(_ s: BeatSection, barW: CGFloat) -> some View {
        let on = s.id == beat.selectedSectionID
        let i = beat.activeDoc.sectionIndex(s.id) ?? 0
        let count = beat.activeDoc.sections.count
        let w = CGFloat(s.bars) * barW
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 7)
                .fill(Color(on ? Theme.groove : Theme.panel))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(on ? Theme.ink : Theme.line), lineWidth: on ? 1.5 : 1))
            VStack(alignment: .leading, spacing: 1) {
                Text(s.name).font(.system(size: 12.5, weight: on ? .semibold : .medium)).lineLimit(1)
                Text("\(s.bars)마디").font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
            }
            .foregroundStyle(Color(Theme.ink))
            .padding(.horizontal, 7).padding(.vertical, 5)
            .frame(width: w, alignment: .leading)
            .clipped()
            if on, w >= 70, !beat.isPreviewingProposal {
                Menu {
                    Button("이름 바꾸기…") { newName = s.name; renaming = s.id }
                    Button("복제") { beat.duplicateSection(s.id) }
                    Divider()
                    Button("앞으로 옮기기") { beat.moveSection(s.id, by: -1) }.disabled(i == 0)
                    Button("뒤로 옮기기") { beat.moveSection(s.id, by: 1) }.disabled(i == count - 1)
                    Divider()
                    Button("삭제", role: .destructive) { beat.deleteSection(s.id) }.disabled(count < 2)
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 11, weight: .semibold))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "이름 바꾸기, 복제, 옮기기, 삭제"))
                .frame(width: w - 8, alignment: .topTrailing)
                .padding(.top, 4)
            }
        }
        .frame(width: max(1, w - 2), height: Self.blockH)
        .padding(.trailing, 2)
        .contentShape(Rectangle())
        .onTapGesture { beat.select(s.id) }
        .overlay(alignment: .trailing) { if !beat.isPreviewingProposal { edgeHandle(s, barW: barW, selected: on) } }
        .contextMenu {
            if !beat.isPreviewingProposal {
                Button("이름 바꾸기…") { newName = s.name; renaming = s.id }
                Button("복제") { beat.duplicateSection(s.id) }
                Divider()
                Button("삭제", role: .destructive) { beat.deleteSection(s.id) }.disabled(count < 2)
            }
        }
        .help(String(localized: "누르면 아래에서 이 구간을 고쳐요. 오른쪽 끝을 끌면 길이가 바뀌어요"))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    /// The right edge of a block: drag to change its bars (one undo step per drag, the new count shown while dragging).
    private func edgeHandle(_ s: BeatSection, barW: CGFloat, selected: Bool) -> some View {
        let dragging = resizing?.id == s.id
        return Rectangle()
            .fill(Color.clear)
            .frame(width: 10, height: Self.blockH)
            .overlay(alignment: .center) {
                Capsule().fill(Color(Theme.ink).opacity(dragging ? 0.8 : (selected ? 0.35 : 0)))
                    .frame(width: 3, height: 18)
            }
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("timeline"))
                .onChanged { v in
                    if resizing?.id != s.id { resizing = (s.id, s.bars, beat.beginGesture()); beat.select(s.id) }
                    guard let r = resizing else { return }
                    let n = max(1, r.from + Int((v.translation.width / barW).rounded()))
                    beat.setBars(s.id, n, gesture: r.gesture)
                }
                .onEnded { _ in resizing = nil; beat.endGesture(); beat.giveKeysBack() })
            .overlay(alignment: .top) {
                if dragging, let r = resizing {
                    Text(verbatim: "\(r.from) → \(s.bars)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(Theme.bg))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color(Theme.ink)))
                        .fixedSize()
                        .offset(y: -20)
                }
            }
    }

    /// The chord heard on each bar of the whole beat: a hold (nil) carries the one before, N.C. rests (as the
    /// scheduler and get_beat read it).
    static func barChords(_ doc: BeatDocument) -> [String] {
        var out: [String] = []
        var held: String?
        for s in doc.sections {
            let cycle = s.chords.isEmpty ? [nil] : s.chords
            for b in 0..<s.bars {
                let c = cycle[b % cycle.count]
                if c == Chord.noChord { held = nil } else if let c { held = c }
                out.append(held ?? Chord.noChord)
            }
        }
        return out
    }

    private func chordLane(_ doc: BeatDocument, chords: [String], barW: CGFloat) -> some View {
        Canvas { ctx, size in
            var b = 0
            for s in doc.sections {
                for j in 0..<s.bars {
                    let x = CGFloat(b) * barW
                    let c = chords[b]
                    let changed = b == 0 || j == 0 || chords[b - 1] != c
                    // where the section's chords start over: a full-height line, so a 4-chord cycle in 16 bars shows
                    // as four repeats (Grok)
                    let restart = j % max(1, s.chords.count) == 0
                    ctx.fill(Path(CGRect(x: x, y: restart ? 0 : 6, width: restart ? 1.5 : 1, height: restart ? size.height : size.height - 12)),
                             with: .color(Color(restart ? Theme.edge : Theme.line)))
                    if changed, c != Chord.noChord {
                        let name = Chord(c)?.symbol(flats: doc.key.prefersFlats) ?? c
                        var cell = ctx
                        cell.clip(to: Path(CGRect(x: x + 2, y: 0, width: barW - 4, height: size.height)))
                        // the name as large as fits the bar, then shorter (maj → M), never cut off mid-name
                        let room = barW - 7
                        var shown = cell.resolve(Text(verbatim: name).font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                                    .foregroundColor(Color(Theme.ink)))
                        for (n, size) in [(name, 10.0), (name.replacingOccurrences(of: "maj", with: "M"), 10.0),
                                          (name.replacingOccurrences(of: "maj", with: "M"), 9.0)]
                        where shown.measure(in: CGSize(width: 500, height: 40)).width > room {
                            shown = cell.resolve(Text(verbatim: n).font(.system(size: size, weight: .semibold, design: .rounded))
                                                    .foregroundColor(Color(Theme.ink)))
                        }
                        cell.draw(shown, at: CGPoint(x: x + 4, y: size.height / 2), anchor: .leading)
                    }
                    b += 1
                }
            }
        }
        .frame(width: CGFloat(doc.totalBars) * barW, height: Self.chordH)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color(Theme.panel)))
        .allowsHitTesting(false)
    }

    private func drumCell(_ s: BeatSection, barW: CGFloat) -> some View {
        let name = DrumPreset.matching(s.pattern)?.name ?? String(localized: "직접 고친 패턴")
        let silent = s.pattern.hits.isEmpty && s.effectiveFills.isEmpty
        let every = s.pattern.bars
        let label = silent || every >= s.bars ? name : String(localized: "\(name) · \(every)마디씩 반복")
        return Text(label)
            .font(.system(size: 11))
            .foregroundStyle(Color(silent ? Theme.sub : Theme.ink))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(width: max(1, CGFloat(s.bars) * barW - 2), height: Self.drumH, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(silent ? Theme.bg : Theme.lyricBar)))
            .overlay(alignment: .leading) {
                Canvas { ctx, size in
                    if !s.pattern.hits.isEmpty {
                        for r in stride(from: every, to: s.bars, by: every) {
                            ctx.fill(Path(CGRect(x: CGFloat(r) * barW - 1, y: size.height - 6, width: 1.5, height: 6)),
                                     with: .color(Color(Theme.edge)))
                        }
                    }
                    for fill in s.effectiveFills {
                        let fx = CGFloat(fill.start_bar) * barW + 1
                        let fw = max(4, CGFloat(fill.bars) * barW - 3)
                        ctx.fill(Path(roundedRect: CGRect(x: fx, y: 2, width: fw, height: 3.5), cornerRadius: 1.5),
                                 with: .color(Color(BeatColors.named("amber"))))
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(Theme.line), lineWidth: silent ? 1 : 0))
            .padding(.trailing, 2)
            .contentShape(Rectangle())
            .onTapGesture { beat.select(s.id) }
    }

    private func partLane(doc: BeatDocument, row: String, chords: [String], barW: CGFloat) -> some View {
        let clips = doc.effectiveClips.filter { $0.track_id == row }
        return ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                ForEach(doc.sections) { s in
                    partCell(s, row: row, chords: chords, barW: barW)
                }
            }
            ForEach(clips) { clip in
                let x = CGFloat(clip.start_bar) * barW
                let w = max(8, CGFloat(clip.bars) * barW - 2)
                let col = row == "keys" ? Theme.wave : Theme.candidate
                let sel = beat.selectedClipID == clip.id && beat.editorTab == .pianoRoll
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(col).opacity(clip.muted == true ? 0.25 : 0.95))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color(sel ? Theme.ink : col), lineWidth: sel ? 1.5 : 1))
                    .overlay {
                        Text(verbatim: "MIDI")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color.white)
                            .opacity(w >= 28 ? 0.9 : 0)
                    }
                    .frame(width: w, height: Self.partH - 2)
                    .offset(x: x)
                    .onTapGesture {
                        beat.selectedClipID = clip.id
                        beat.editorTab = .pianoRoll
                    }
                    .contextMenu {
                        if !beat.isPreviewingProposal {
                            Button("피아노 롤에서 열기") {
                                beat.selectedClipID = clip.id
                                beat.editorTab = .pianoRoll
                            }
                            Button("복제") { beat.duplicateClip(clip.id) }
                            Button(clip.muted == true ? "뮤트 끄기" : "뮤트") { beat.toggleClipMute(clip.id) }
                            Button("삭제 (자동 반주로 돌아감)", role: .destructive) { beat.deleteClip(clip.id) }
                        }
                    }
            }
        }
        .frame(width: CGFloat(doc.totalBars) * barW, height: Self.partH, alignment: .leading)
    }

    /// Keys or bass in a section: a filled bar over the bars where it plays (not muted, a chord sounding).
    private func partCell(_ s: BeatSection, row: String, chords: [String], barW: CGFloat) -> some View {
        let start = beat.activeDoc.startBar(of: beat.activeDoc.sectionIndex(s.id) ?? 0)
        let muted = s.mute.contains(row)
        return Canvas { ctx, size in
            guard !muted else { return }
            for j in 0..<s.bars where start + j < chords.count && chords[start + j] != Chord.noChord {
                ctx.fill(Path(roundedRect: CGRect(x: CGFloat(j) * barW, y: 3, width: barW, height: size.height - 6), cornerRadius: 2),
                         with: .color(Color(row == "keys" ? Theme.wave : Theme.candidate).opacity(0.65)))
            }
        }
        .frame(width: max(1, CGFloat(s.bars) * barW - 2), height: Self.partH)
        .padding(.trailing, 2)
        .contentShape(Rectangle())
        .onTapGesture { beat.select(s.id) }
        .contextMenu {
            if !beat.isPreviewingProposal {
                Button("'\(s.name)' 코드를 피아노 롤 클립으로 풀기") {
                    beat.convertChordsToMidiClip(part: row, sectionID: s.id)
                }
                Button("새 빈 MIDI 클립 넣기") {
                    beat.addClip(trackID: row, startBar: start, bars: min(4, s.bars))
                }
            }
        }
        .help(muted ? String(localized: "이 구간에서는 꺼져 있어요") : String(localized: "색이 있는 마디에서 연주해요. 오른쪽 클릭으로 피아노 롤 편집 가능"))
    }

    private var addButton: some View {
        Menu {
            ForEach(BeatDocument.sectionNames, id: \.self) { n in Button(n) { beat.addSection(n) } }
        } label: {
            Label("구간 추가", systemImage: "plus").font(.system(size: 12.5))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 12)
        .frame(height: Self.blockH)
        .background(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(Theme.edge), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .help(String(localized: "고른 구간 뒤에 새 구간을 넣어요"))
    }
}

/// The play line over the whole timeline (its own view, so the lanes don't redraw 60 times a second).
private struct TimelinePlayhead: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    let barW: CGFloat
    let height: CGFloat

    var body: some View {
        let x = (CGFloat(clock.bar) + CGFloat(clock.step) / 16) * barW
        Rectangle()
            .fill(Color(Theme.loop))
            .frame(width: 2, height: height)
            .offset(x: x - 1)
            .opacity(beat.playing || clock.bar > 0 || clock.step > 0 ? 1 : 0)
            .allowsHitTesting(false)
    }
}

private struct InstrumentGutterRow: View {
    @ObservedObject var beat: BeatModel
    let inst: InstrumentTrack
    let height: CGFloat

    var body: some View {
        let soloed = beat.solo.contains(inst.id)
        let muted = inst.muted == true
        HStack(spacing: 3) {
            Circle().fill(Color(BeatColors.named(inst.color ?? "indigo"))).frame(width: 6, height: 6)
            Text(inst.name)
                .font(.system(size: 10.5, weight: beat.selectedInstrumentID == inst.id ? .semibold : .regular))
                .foregroundStyle(Color(muted ? Theme.sub : Theme.ink))
                .lineLimit(1)
            Spacer(minLength: 1)
            Button { beat.toggleSolo(inst.id) } label: {
                Text(verbatim: "S")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Color(soloed ? Theme.loop : Theme.sub))
            }
            .buttonStyle(.plain)
            Button { beat.toggleInstrumentMute(inst.id) } label: {
                Text(verbatim: "M")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Color(muted ? Theme.accentText : Theme.sub))
            }
            .buttonStyle(.plain)
            .disabled(beat.isPreviewingProposal)
        }
        .padding(.trailing, 6)
        .frame(height: height)
        .contentShape(Rectangle())
        .onTapGesture {
            beat.selectedInstrumentID = inst.id
            if let first = beat.activeDoc.effectiveClips.first(where: { $0.track_id == inst.id }) {
                beat.selectedClipID = first.id
                beat.editorTab = .pianoRoll
            } else {
                beat.editorTab = .tracks
            }
        }
    }
}

private struct InstrumentTimelineLane: View {
    @ObservedObject var beat: BeatModel
    let inst: InstrumentTrack
    let totalBars: Int
    let barW: CGFloat
    let height: CGFloat

    var body: some View {
        let clips = beat.activeDoc.effectiveClips.filter { $0.track_id == inst.id }
        let color = BeatColors.named(inst.color ?? "indigo")
        ZStack(alignment: .leading) {
            Canvas { ctx, size in
                for b in 0..<totalBars where b % 4 == 0 {
                    ctx.fill(Path(CGRect(x: CGFloat(b) * barW, y: 0, width: 1, height: size.height)),
                             with: .color(Color(Theme.line)))
                }
            }
            .frame(width: CGFloat(totalBars) * barW, height: height)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(Theme.panel).opacity(0.6)))
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { loc in
                guard !beat.isPreviewingProposal else { return }
                let bar = max(0, min(totalBars - 1, Int(loc.x / barW)))
                beat.addClip(trackID: inst.id, startBar: bar, bars: min(4, max(1, totalBars - bar)))
            }
            .help(String(localized: "두 번 누르면 새 MIDI 클립을 만들어요"))

            ForEach(clips) { clip in
                MidiClipTimelineBlock(beat: beat, clip: clip, totalBars: totalBars, color: color, barW: barW, height: height)
            }
        }
        .frame(width: CGFloat(totalBars) * barW, height: height, alignment: .leading)
    }
}

private struct MidiClipTimelineBlock: View {
    @ObservedObject var beat: BeatModel
    let clip: MidiClip
    let totalBars: Int
    let color: NSColor
    let barW: CGFloat
    let height: CGFloat

    @State private var moving: (origBar: Int, gesture: Int)?
    @State private var resizing: (origBars: Int, gesture: Int)?

    var body: some View {
        let w = max(10, CGFloat(clip.bars) * barW - 2)
        let x = CGFloat(clip.start_bar) * barW
        let selected = beat.selectedClipID == clip.id && beat.editorTab == .pianoRoll
        let muted = clip.muted == true

        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(color).opacity(muted ? 0.14 : 0.24))
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .stroke(Color(selected ? Theme.ink : color), lineWidth: selected ? 1.5 : 1))
            Canvas { ctx, size in
                let loopB = clip.effectiveLoopBars
                let loopSteps = Double(loopB * 16)
                if !clip.notes.isEmpty {
                    let lo = (clip.notes.map(\.pitch).min() ?? 48) - 2
                    let hi = max(lo + 12, (clip.notes.map(\.pitch).max() ?? 72) + 2)
                    let span = CGFloat(max(1, hi - lo))
                    let reps = max(1, (clip.bars + loopB - 1) / loopB)
                    let totalClipSteps = Double(clip.bars * 16)
                    for rep in 0..<reps {
                        let off = Double(rep * loopB * 16)
                        if rep > 0 {
                            let rx = CGFloat(rep * loopB) * barW
                            ctx.fill(Path(CGRect(x: rx, y: 2, width: 1, height: size.height - 4)),
                                     with: .color(Color(color).opacity(0.45)))
                        }
                        for nt in clip.notes where nt.step < loopSteps {
                            let st = off + nt.step
                            guard st < totalClipSteps else { continue }
                            let nx = CGFloat(st / 16.0) * barW + 1
                            let nw = max(2, CGFloat(nt.len / 16.0) * barW - 0.5)
                            let ny = (1.0 - CGFloat(nt.pitch - lo) / span) * (size.height - 6) + 2
                            ctx.fill(Path(CGRect(x: nx, y: ny, width: nw, height: 2.2)),
                                     with: .color(Color(color).opacity(muted ? 0.45 : 0.95)))
                        }
                    }
                }
            }
        }
        .frame(width: w, height: height - 2)
        .offset(x: x)
        .contentShape(Rectangle())
        .onTapGesture {
            beat.selectedInstrumentID = clip.track_id
            beat.selectedClipID = clip.id
            beat.editorTab = .pianoRoll
        }
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("timeline"))
            .onChanged { v in
                guard !beat.isPreviewingProposal else { return }
                if moving == nil { moving = (clip.start_bar, beat.beginGesture()) }
                guard let m = moving else { return }
                let deltaBars = Int((v.translation.width / barW).rounded())
                let maxB = max(0, totalBars - 1)
                beat.moveClip(clip.id, toStartBar: min(maxB, max(0, m.origBar + deltaBars)), gesture: m.gesture)
            }
            .onEnded { _ in
                moving = nil
                beat.endGesture()
                beat.giveKeysBack()
            })
        .overlay(alignment: .trailing) {
            if !beat.isPreviewingProposal {
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: 7, height: height - 2)
                    .contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("timeline"))
                        .onChanged { v in
                            if resizing == nil { resizing = (clip.bars, beat.beginGesture()) }
                            guard let r = resizing else { return }
                            let deltaBars = Int((v.translation.width / barW).rounded())
                            beat.resizeClip(clip.id, bars: max(1, r.origBars + deltaBars), gesture: r.gesture)
                        }
                        .onEnded { _ in
                            resizing = nil
                            beat.endGesture()
                            beat.giveKeysBack()
                        })
            }
        }
        .contextMenu {
            Button("피아노 롤에서 열기") {
                beat.selectedClipID = clip.id
                beat.editorTab = .pianoRoll
            }
            if !beat.isPreviewingProposal {
                Button("복제") { beat.duplicateClip(clip.id) }
                if clip.bars >= 2 {
                    Button("가운데에서 분할") { beat.splitClip(clip.id, atBar: clip.start_bar + clip.bars / 2) }
                }
                Button(muted ? "뮤트 끄기" : "뮤트") { beat.toggleClipMute(clip.id) }
                Divider()
                Button("삭제", role: .destructive) { beat.deleteClip(clip.id) }
            }
        }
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
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(current?.id == p.id ? Theme.groove : Theme.panel)))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(current?.id == p.id ? Theme.ink : Theme.edge),
                                                                          lineWidth: current?.id == p.id ? 1.5 : 1))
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
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.panel).opacity(0.6)))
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
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(on ? Theme.groove : Theme.panel)))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(on ? Theme.ink : Theme.edge), lineWidth: on ? 1.5 : 1))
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
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(Theme.panel).opacity(0.6)))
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
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color(Theme.bg)))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(Theme.edge), lineWidth: 1))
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

/// The loop toggle: filled dark blue while on, as the song screen's ↻ 구간 반복.
private struct LoopButtonStyle: ButtonStyle {
    var on: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Color(on ? Theme.bg : Theme.ink))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color(Theme.loop) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(on ? Theme.loop : Theme.edge), lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}


// MARK: drum grid and rows

/// Solo (heard alone while listening) and 이 구간에서 빼기 for a row.
private struct RowButtons: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection
    let row: String
    var body: some View {
        let soloed = beat.solo.contains(row), muted = section.mute.contains(row)
        HStack(spacing: 2) {
            Button { beat.toggleSolo(row) } label: {
                Image(systemName: "headphones").font(.system(size: 11))
                    .foregroundStyle(Color(soloed ? Theme.loop : Theme.sub))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "솔로: 들을 때 이 줄만 (저장하는 비트에는 영향 없음)"))
            Button { beat.toggleMute(row) } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2").font(.system(size: 11))
                    .foregroundStyle(Color(muted ? Theme.accentText : Theme.sub))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
                ctx.fill(path, with: .color(Color(s % 4 == 0 ? Theme.groove : Theme.line).opacity(muted ? 0.5 : 1)))
                if let h = section.pattern.hit(t.id, s) {
                    // a hit fills its cell from the bottom as high as it is strong (a soft ghost note is short)
                    let fill = rect.height * CGFloat(0.3 + 0.7 * h.vel)
                    let bar = CGRect(x: rect.minX, y: rect.maxY - fill, width: rect.width, height: fill)
                    let alpha = (muted ? 0.3 : 0.85) * (h.prob ?? 1.0)
                    ctx.fill(Path(roundedRect: bar, cornerRadius: 4), with: .color(Color(Theme.ink).opacity(alpha)))
                    if let rat = h.ratchet, rat > 1 {
                        ctx.draw(
                            Text(verbatim: "\(rat)")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundColor(Color(Theme.bg)),
                            at: CGPoint(x: rect.maxX - 3, y: rect.minY + 6),
                            anchor: .trailing
                        )
                    }
                    if let off = h.offset, abs(off) >= 0.01 {
                        let dotX = rect.midX + CGFloat(off) * (rect.width * 0.8)
                        ctx.fill(Path(ellipseIn: CGRect(x: dotX - 2, y: rect.minY + 3, width: 4, height: 4)),
                                 with: .color(Color(BeatColors.named("amber"))))
                    }
                    if let insp = inspectedHit, insp.trackID == t.id, insp.step == s {
                        ctx.stroke(path, with: .color(Color(Theme.loop)), lineWidth: 1.5)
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
            Text("\(track.name) · \(hit.step + 1)칸")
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
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(Theme.bg)))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(Theme.line), lineWidth: 1))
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
                        .foregroundStyle(Color(on ? Theme.bg : Theme.ink))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(on ? Theme.loop : Theme.groove)))
                }
                .buttonStyle(.plain)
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
            .background(RoundedRectangle(cornerRadius: 6).stroke(Color(Theme.edge), lineWidth: 1))
            .disabled(beat.isPreviewingProposal)

            if !section.effectiveFills.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(section.effectiveFills) { fill in
                            HStack(spacing: 5) {
                                Text("\(fill.start_bar + 1)마디 · \(fill.name.isEmpty ? String(localized: "필인") : fill.name)")
                                    .font(.system(size: 11))
                                Button { beat.removeFill(fill.id, inSection: section.id) } label: {
                                    Image(systemName: "xmark").font(.system(size: 9)).foregroundStyle(Color(Theme.sub))
                                }
                                .buttonStyle(.plain)
                                .disabled(beat.isPreviewingProposal)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5).fill(Color(Theme.bg)))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(BeatColors.named("amber").withAlphaComponent(0.6)), lineWidth: 1))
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
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color(isCurrent(c) ? Theme.groove : Theme.panel)))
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
                .font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).frame(width: 58, alignment: .leading)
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
