import AppKit
import SwiftUI
import UniformTypeIdentifiers
@_exported import AfterTakeCore

@main
struct AfterTakeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()
    /// Sparkle 2 in a release build with a feed and a key; otherwise 업데이트 확인… opens the releases page.
    @StateObject private var updater = AppUpdater()

    init() { Self.carryOverOldSettings() }

    /// Bundle IDs the app had before `com.coden.AfterTake`, newest first, each with the flag that marks it carried
    /// over: SongStudio (`local.songstudio.app`) until 2026-11, then `local.aftertake.app` until the signed release.
    /// Source builds (`build-app.sh`) are `com.coden.AfterTake.dev` since the DMG took `com.coden.AfterTake`: a dev
    /// build takes the settings the source builds had under that ID, once. The DMG's app never copies a dev build's.
    static let legacySettingsDomains: [(domain: String, flag: String)] = [
        ("com.coden.AfterTake", "carriedOverReleaseBundleID"),
        ("local.aftertake.app", "carriedOverLocalAfterTake"),
        ("local.songstudio.app", "carriedOverSongStudio"),
    ]

    /// Copy the saved settings of the app's earlier bundle IDs (last project, hints seen, view toggles) once each, so a
    /// new bundle ID doesn't reset them. A setting already here wins; newer domains are read first; window frames stay.
    static func carryOverOldSettings() {
        guard !AppModel.debugRun else { return }
        carryOverOldSettings(into: .standard, currentBundleID: Bundle.main.bundleIdentifier) {
            UserDefaults.standard.persistentDomain(forName: $0)
        }
    }

    /// Whether a saved setting of an earlier bundle ID is carried over. Window frames never are; nor, while the iPhone
    /// app is not released, any AfterTake Link setting (on/off, 같은 Wi-Fi, the server ID, paired devices and their
    /// token hashes), so a source build's old Link server can never come back on in the release.
    nonisolated static func carriesOverSetting(_ key: String, phoneLinkAvailable: Bool = AppModel.phoneLinkAvailable) -> Bool {
        if key.hasPrefix("NSWindow Frame") { return false }
        if !phoneLinkAvailable, key.lowercased().hasPrefix("aftertakelink") { return false }
        return true
    }

    /// The carry-over itself: what `legacyDomain` returns for each earlier ID is copied into `defaults`. The IDs carried.
    @discardableResult
    static func carryOverOldSettings(into defaults: UserDefaults, currentBundleID: String?,
                                     phoneLinkAvailable: Bool = AppModel.phoneLinkAvailable,
                                     legacyDomain: (String) -> [String: Any]?) -> [String] {
        var carried: [String] = []
        for (domain, flag) in legacySettingsDomains where domain != currentBundleID && !defaults.bool(forKey: flag) {
            guard let old = legacyDomain(domain) else { continue }
            for (key, value) in old where carriesOverSetting(key, phoneLinkAvailable: phoneLinkAvailable)
                && defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
            defaults.set(true, forKey: flag)
            carried.append(domain)
        }
        return carried
    }

    var body: some Scene {
        WindowGroup("AfterTake") {
            ContentView(model: model, updater: updater)
                .navigationTitle(model.root == nil ? "AfterTake" : model.title)
                .onAppear {
                    delegate.model = model
                    model.applyAppearance()
                    if model.root == nil { model.openLastOrFirst() }
                    model.startLinkServerIfEnabled()
                }
        }
        .defaultSize(width: 1180, height: 780)
        // 설정… (⌘,): stage and listening preferences
        Settings { SettingsView(model: model, updater: updater) }
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton(updater: updater)
            }
            CommandGroup(replacing: .newItem) {
                Button("노래 파일·ZIP·폴더 가져오기…") { Panels.importSong(model) }.keyboardShortcut("i")
                Button("새 비트…") { model.requestNewBeat() }.keyboardShortcut("n")
                    .disabled(model.isImportingOrCreating)
                Button("프로젝트 열기…") { Panels.openProject(model) }.keyboardShortcut("o")
                Menu("프로젝트") {
                    ForEach(model.projectList, id: \.path) { url in
                        Button(url.lastPathComponent) { model.open(url) }
                    }
                }
                Divider()
                Button("스템 가져오기…") { Panels.importStems(model) }
                    .disabled(model.meta == nil || !model.canImportMIDI)
                Button("가사 불러오기…") { Panels.importLyrics(model) }
                    .disabled(model.meta == nil || model.beat != nil || model.isImportingOrCreating)
                Button("MIDI 가져오기…") { Panels.importMIDI(model) }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabled(model.beat == nil ? !model.canImportMIDI : model.importingMIDI)
                Button("박자·마디 분석") { model.analyzeBeats() }
                    .disabled(model.meta == nil || model.analyzingBeats)
                Divider()
                Button("Finder에서 프로젝트 폴더 보기") {
                    if let r = model.root { NSWorkspace.shared.activateFileViewerSelecting([r]) }
                }
                .disabled(model.root == nil)
            }
            CommandGroup(replacing: .saveItem) {
                Button("발매 전 점검표…") { model.showReleaseChecklist = true }
                    .disabled(model.meta == nil || model.beat != nil || model.showSaveSheet)
                Button("고친 곡 저장…") { model.showSaveSheet = true }.keyboardShortcut("s")
                    .disabled(model.meta == nil || model.beat != nil)
                Button("프로젝트 파일로 내보내기 (.aftertake)…") { Panels.exportProjectArchive(model) }
                    .disabled(!model.canExportProjectArchive)
            }
            CommandGroup(after: .toolbar) {
                // the detail stage and its timeline groups, in the order they stand at an open marker
                Toggle("정밀 보기", isOn: Binding(get: { model.showDetailStage }, set: { model.setDetailStage($0) }))
                    .keyboardShortcut("0", modifiers: [.command])
                    .disabled(model.meta == nil || model.beat != nil)
                Toggle("수정본 줄 모두 보기", isOn: Binding(get: { model.showDetailStage && !model.takesFolded }, set: { model.setTakesExpandedFromMenu($0) }))
                    .keyboardShortcut("1", modifiers: [.command])
                    .disabled(model.meta == nil || model.beat != nil || !model.canFoldTakes)
                Toggle("스펙트로그램 보기", isOn: Binding(get: { model.spectrumShown }, set: { model.setSpectrumVisible($0) }))
                    .keyboardShortcut("2", modifiers: [.command])
                    .disabled(model.meta == nil || model.beat != nil)
                Toggle("음표 보기", isOn: Binding(get: { model.showDetailStage && model.notesShown }, set: { model.setNotesVisibleFromMenu($0) }))
                    .keyboardShortcut("3", modifiers: [.command])
                    .disabled(model.meta == nil || model.beat != nil || !model.hasNotes)
                Toggle("스템 줄 보기", isOn: Binding(get: { model.showDetailStage && model.showStems }, set: { model.setStemsVisibleFromMenu($0) }))
                    .keyboardShortcut("4", modifiers: [.command])
                    .disabled(model.meta == nil || model.beat != nil || !model.hasStems)
                Toggle("음량 맞춰 비교하기", isOn: Binding(get: { model.loudnessMatch }, set: { model.loudnessMatch = $0 }))
                    .disabled(model.meta == nil)
                Divider()
                Button("곡 전체 보기") { model.zoom(.fit) }
                    .disabled(model.meta == nil || model.beat != nil)
                Button("확대") { model.zoom(.zoomIn) }
                    .disabled(model.meta == nil || model.beat != nil)
                Button("축소") { model.zoom(.zoomOut) }
                    .disabled(model.meta == nil || model.beat != nil)
                Divider()
                Picker("화면 테마", selection: $model.appearance) {
                    ForEach(AppModel.AppAppearance.allCases, id: \.self) { mode in
                        Text(mode.menuLabel).tag(mode)
                    }
                }
                Picker("언어", selection: Binding(get: { model.appLanguage }, set: { model.chooseLanguage($0) })) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(verbatim: language.nativeName).tag(language)
                    }
                }
                Divider()
                Button("곡 점검") { model.showTool(.checkup) }
                    .disabled(model.meta == nil || model.beat != nil)
                Button("스템 분리") { model.showTool(.stems) }
                    .disabled(model.meta == nil || model.beat != nil)
                Button("완성본") { model.showTool(.master) }
                    .disabled(model.meta == nil || model.beat != nil)
                Divider()
            }
            CommandMenu("가사") {
                Button("가사 불러오기…") { Panels.importLyrics(model) }
                    .disabled(model.meta == nil || model.beat != nil || model.isImportingOrCreating)
                Divider()
                Button("가사 0.01초 당기기") { model.nudgeLyrics(-0.01) }.keyboardShortcut("[", modifiers: [.command])
                    .disabled(model.meta == nil || model.lines.isEmpty)
                Button("가사 0.01초 밀기") { model.nudgeLyrics(0.01) }.keyboardShortcut("]", modifiers: [.command])
                    .disabled(model.meta == nil || model.lines.isEmpty)
                Button("가사 0.1초 당기기") { model.nudgeLyrics(-0.1) }.keyboardShortcut("[", modifiers: [.command, .shift])
                    .disabled(model.meta == nil || model.lines.isEmpty)
                Button("가사 0.1초 밀기") { model.nudgeLyrics(0.1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                    .disabled(model.meta == nil || model.lines.isEmpty)
                Button("가사 오프셋 초기화") { model.resetLyricsOffset() }
                    .disabled(model.meta == nil || model.lines.isEmpty)
            }
            CommandGroup(replacing: .help) {
                Button("사용법…") { model.showHelpSheet = true }
                    .disabled(model.meta == nil || model.beat != nil)
                Button("안내 말풍선 다시 보기") { model.replayOnboarding() }
                    .disabled(model.beat != nil)
                Divider()
                Button("단축키 보기…") { model.showShortcuts = true }.keyboardShortcut("/")
                Divider()
                Button("iPhone 연결 (AfterTake Link)…") { model.openPhoneLink() }
                Divider()
                Button("엔진 및 AI 연결 안내…") { model.showSetupGuide = true }
                Divider()
                Button("이용 안내 · 라이선스 및 모델 고지…") { model.showNoticesSheet = true }
                Divider()
                Button("릴리즈 노트…") { model.presentReleaseNotes() }
                CheckForUpdatesButton(updater: updater)
                Button("문의 · 버그 제보…") { model.showFeedbackSheet = true }
                Button("문제 제보…") { NSWorkspace.shared.open(AppLinks.issues) }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var skipFlushOnTerminate = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // a bare `swift run` binary has no bundle: make it a regular app with a Dock icon and menu bar
        NSApp.setActivationPolicy(.regular)
        // a scripted run (AFTERTAKE_SCRIPT) stays behind whatever the person is doing
        #if DEBUG || AFTERTAKE_TESTHOOKS
        let behind = ProcessInfo.processInfo.environment["AFTERTAKE_SCRIPT_BACKGROUND"] == "1"
        #else
        let behind = false
        #endif
        if !behind { NSApp.activate(ignoringOtherApps: true) }
        // After typing a memo, SwiftUI keeps the text field focused when a row or button is clicked, so 1-9,
        // Space and M would go into the memo. A click anywhere but on text hands the keys back to the timeline.
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            MainActor.assumeIsolated { Self.returnKeysToTimeline(after: e, beat: self?.model?.beat) }
            return e
        }
        // Esc while typing a memo ends typing, so ↑ ↓, Esc and 1-9 work again (a text view keeps Esc for itself).
        // Space, the arrows, Home and Esc while a button, picker or pane (not text) has the focus in the song
        // window go to the timeline, as if it had the focus (Space played the focused button before).
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            MainActor.assumeIsolated {
                if Self.escapeLeavesText(e, beat: self?.model?.beat) { return nil }
                if let timeline = Self.timelineKeyTarget(for: e, model: self?.model) {
                    timeline.keyDown(with: e)
                    return nil
                }
                return e
            }
        }
        // Debug: AFTERTAKE_SNAPSHOT=/path.png [AFTERTAKE_SNAPSHOT_DELAY=6] saves the window as an image.
        let env = ProcessInfo.processInfo.environment
        if let model {
            model.applyAppearance()
        } else {
            NSApp.appearance = AppModel.resolveNSAppearance(for: AppModel.savedAppearance)
        }
        // Debug builds: AFTERTAKE_SCRIPT=<file> plays clicks, drags and keys into the app's own windows (DebugScript)
        #if DEBUG || AFTERTAKE_TESTHOOKS
        if let script = env["AFTERTAKE_SCRIPT"], let model { DebugScript.start(path: script, model: model) }
        #endif
        // Debug and test-hook builds only (scripts/build-app.sh --test-hooks): the signed release has none of it
        #if DEBUG || AFTERTAKE_TESTHOOKS
        if let path = env["AFTERTAKE_SNAPSHOT"] {
            let delay = Double(env["AFTERTAKE_SNAPSHOT_DELAY"] ?? "6") ?? 6
            // AFTERTAKE_SNAPSHOT_SETTLE: how long before the image the settings below are applied (a marker's
            // fixed versions need a moment to load before their lanes can be drawn)
            let settle = min(delay, Double(env["AFTERTAKE_SNAPSHOT_SETTLE"] ?? "1.5") ?? 1.5)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay - settle) { [weak self] in
                guard let model = self?.model else { return }
                // AFTERTAKE_VIEW=a,b  AFTERTAKE_ACTIVE=n  AFTERTAKE_SELECT=a,b  AFTERTAKE_CURSOR=t
                let pair = { (k: String) -> (Double, Double)? in
                    let p = (env[k] ?? "").split(separator: ",").compactMap { Double($0) }
                    return p.count == 2 ? (p[0], p[1]) : nil
                }
                if let w = pair("AFTERTAKE_WINDOW"), let win = NSApp.windows.first(where: { $0.isVisible }) {   // w,h
                    win.setContentSize(NSSize(width: w.0, height: w.1))
                }
                if let v = pair("AFTERTAKE_VIEW") { model.debugView = v }
                if let s = pair("AFTERTAKE_SELECT") { model.selection = s.0...s.1 }
                if let b = pair("AFTERTAKE_BAND") { model.selectionBand = b.0...b.1 }   // Hz, with AFTERTAKE_SELECT
                if env["AFTERTAKE_SPECTRUM"] == "1" { model.setSpectrumVisible(true) }
                if let v = env["AFTERTAKE_STEMS"] { model.showStems = v != "0" }                        // 0: the stem rows folded
                if let c = env["AFTERTAKE_CURSOR"].flatMap(Double.init) { model.seek(c) }
                if let part = env["AFTERTAKE_NOTES"] { model.notePart = part.isEmpty ? nil : part }     // 음표
                if let t = env["AFTERTAKE_PICK"].flatMap(Double.init), let track = model.noteTrack,
                   let n = track.notes.first(where: { $0.s <= t && t < $0.e }) {
                    model.pickNote(n, part: track.part)                                                  // 음 고르기
                }
                if let k = env["AFTERTAKE_MARK"] { if k == "1" { model.addMark() } }
                if let id = env["AFTERTAKE_SELECT_MARK"] { model.selectMark(id, reveal: env["AFTERTAKE_REVEAL"] == "1") }   // REVEAL: zoomed onto it
                // the opened marker's fixed versions: every lane, or folded to the one compared (unsaid: folded from four)
                if let t = env["AFTERTAKE_TAKES"], t == "all" || t == "one" { model.setTakesFolded(t == "one") }
                // 1-9: the open marker's fix with that number, as its key does (it waits for one still loading);
                // 0, 11 and 12-14 are the original, the 완성본 and the codec versions
                if let a = env["AFTERTAKE_ACTIVE"].flatMap(Int.init) { (1...9).contains(a) ? model.pressDigit(a) : model.setActive(a) }
                if env["AFTERTAKE_REMOVED"] == "1" { model.toggleRemoved() }
                // 되돌리기 bar; only on a folder opened for this run (it saves the deletion)
                if let id = env["AFTERTAKE_DELETE_MARK"], env["AFTERTAKE_OPEN"] != nil { model.deleteMark(id) }
                if env["AFTERTAKE_RENDER"] == "1", let id = model.selectedMarkID { model.scheduleRender(id) }   // cards
                if env["AFTERTAKE_LOOP"] == "1" { model.looping = true }                                // 구간 반복
                if let b = model.beat {                                                                  // 비트
                    if let n = env["AFTERTAKE_BEAT_SECTION"].flatMap(Int.init), n < b.doc.sections.count {
                        b.select(b.doc.sections[n].id)
                    }
                    if env["AFTERTAKE_LOOP"] == "1" { b.toggleLoop() }
                    if env["AFTERTAKE_BEAT_DETAILED"] == "1" { b.detailedMode = true }
                    if env["AFTERTAKE_BEAT_PICKER"] == "initial" { b.showVibePicker = true }
                    else if env["AFTERTAKE_BEAT_PICKER"] == "1" { b.openVibePicker() }
                    if env["AFTERTAKE_BEAT_OPEN"] == "1" { b.detailedMode = true; b.showGrid = true; b.showMore = true }   // the folded parts
                    // 자세히 고치기's tab (section, piano, tracks, mixer), and the strip the mixer's panel shows
                    switch env["AFTERTAKE_BEAT_TAB"] {
                    case "section": b.detailedMode = true; b.editorTab = .section
                    case "piano": b.detailedMode = true; b.editorTab = .pianoRoll
                    case "tracks": b.detailedMode = true; b.editorTab = .tracks
                    case "mixer": b.detailedMode = true; b.editorTab = .mixer
                    default: break
                    }
                    if let row = env["AFTERTAKE_BEAT_MIXER_ROW"] { b.mixerRow = row }
                    if env["AFTERTAKE_BEAT_AUTOMATION"] == "1" { b.showAutomation = true }
                    if env["AFTERTAKE_BEAT_PREVIEW_PROPOSAL"] == "1", let p = b.proposals.first {
                        b.previewOnPick = false
                        b.previewProposal(p.id)
                    }
                    if env["AFTERTAKE_BEAT_EXPORT"] == "1" { b.exportBase() }
                    if env["AFTERTAKE_BEAT_BENCH"] == "1" {   // how long a whole build and an export take here
                        let d = b.doc
                        DispatchQueue.global().async {
                            let t0 = Date()
                            let s = BeatScheduler().build(d)
                            let t1 = Date()
                            _ = BeatMixer.renderAll(s)
                            let t2 = Date()
                            let line = String(format: "beat bench: build %.3fs, export render %.3fs\n",
                                              t1.timeIntervalSince(t0), t2.timeIntervalSince(t1))
                            FileHandle.standardError.write(Data(line.utf8))
                        }
                    }
                }
                if env["AFTERTAKE_BUILD_MASTER"] == "1" { model.buildMaster() }                         // 완성본 만들기
                if let r = env["AFTERTAKE_SPEED"].flatMap(Float.init) { model.speed = r }               // 재생 속도
                if let part = env["AFTERTAKE_SOLO"] { model.toggleSolo(part) }                          // 스템
                if let part = env["AFTERTAKE_MUTE"] { model.toggleMute(part) }
                if let id = env["AFTERTAKE_ACCEPT_FINDING"],
                   let f = model.checkup?.findings.first(where: { $0.id == id }) {
                    model.acceptFinding(f)                                                               // 곡 점검
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { Self.snapshot(to: path) }
        }
        #endif
    }

    @MainActor
    static func returnKeysToTimeline(after e: NSEvent, beat: BeatModel? = nil) {
        guard let win = e.window, let text = win.firstResponder as? NSTextView, text.isEditable else { return }
        var v = win.contentView?.hitTest(e.locationInWindow)
        while let view = v {
            if view is NSText || view is NSTextField { return }   // clicking into text keeps typing
            v = view.superview
        }
        if let timeline = TimelineContentView.keys, timeline.window === win {
            win.makeFirstResponder(timeline)
        } else if let beat, !(win is NSPanel), !win.isSheet {
            win.makeFirstResponder(nil)
            beat.giveKeysBack()
        }
    }

    /// Esc in an editable text view of the timeline's window hands the keys back to the timeline. Not while an
    /// input method is composing (Korean): that Esc belongs to the composition.
    @MainActor
    static func escapeLeavesText(_ e: NSEvent, beat: BeatModel? = nil) -> Bool {
        guard e.keyCode == 53, let win = e.window, let text = win.firstResponder as? NSTextView, text.isEditable,
              !text.hasMarkedText() else { return false }
        if let timeline = TimelineContentView.keys, timeline.window === win {
            return win.makeFirstResponder(timeline)
        }
        if let beat, !(win is NSPanel), !win.isSheet {
            win.makeFirstResponder(nil)
            beat.cancelTempoEdit()
            return true
        }
        return false
    }

    /// The keys the timeline takes even when another control has the focus: Space, ←, →, ↓, ↑, Home, Esc.
    static let timelineKeyCodes: Set<UInt16> = [49, 123, 124, 125, 126, 115, 53]
    /// Delete and Forward Delete are forwarded only while marker-list multi-select has items checked.
    static let deleteKeyCodes: Set<UInt16> = [51, 117]

    /// The timeline that should take this key although it is not the first responder, or nil to let the key go its
    /// usual way: only in the song window (not the beat screen or the start screen), with no sheet, alert,
    /// confirmation, modal window or spotlight tour / guide up (its ←/→ and Esc are its own), without ⌘ / ⌃ / ⌥
    /// (menu shortcuts), and never while text is being edited.
    @MainActor
    static func timelineKeyTarget(for e: NSEvent, model: AppModel?) -> TimelineContentView? {
        let isListSelectionDelete = deleteKeyCodes.contains(e.keyCode)
            && model?.selectedMarkID == nil
            && model?.activePanePage == nil
            && model?.isSelectingMarks == true
            && model?.selectedMarkIDsForDeletion.isEmpty == false
        guard e.type == .keyDown,
              timelineKeyCodes.contains(e.keyCode) || isListSelectionDelete,
              e.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let model, model.root != nil, model.beat == nil, !model.anyModalOrAlertOpen,
              !model.keyCapturingOverlayOpen,
              NSApp.modalWindow == nil,
              let win = e.window, win.attachedSheet == nil, !win.isSheet, !(win is NSPanel),
              let timeline = TimelineContentView.keys, timeline.window === win,
              win.firstResponder !== timeline, !isEditableText(win.firstResponder)
        else { return nil }
        return timeline
    }

    /// Text being typed into: an editable text view (a field editor, a memo) or an editable text or search field.
    @MainActor
    static func isEditableText(_ responder: NSResponder?) -> Bool {
        if let text = responder as? NSTextView { return text.isEditable }
        if let field = responder as? NSTextField { return field.isEditable }   // NSSearchField included
        return false
    }

    static func snapshot(to path: String) {
        guard let view = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil })?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            skipFlushOnTerminate = false
            guard let m = model else { return .terminateNow }
            if m.flush() { return .terminateNow }
            if AppModel.debugRun { return .terminateCancel }
            let audioFailureOnly = m.beat?.audioRecordingCommitFailed == true && m.beat?.pendingMIDIRecordings.isEmpty != false
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = m.beat?.audioRecordingCommitFailed == true
                ? String(localized: "오디오 녹음을 저장하지 못했어요")
                : String(localized: "편집 내용을 저장하지 못했어요")
            alert.informativeText = audioFailureOnly
                ? String(localized: "실패한 오디오 녹음은 문서 사본에 포함되지 않아요. 문서 사본만 저장하거나, 무시하고 종료할 수 있어요.")
                : m.beat?.audioRecordingCommitFailed == true
                    ? String(localized: "미반영 MIDI 녹음은 복구 사본에 함께 저장되지만, 실패한 오디오 녹음은 복구 사본에 포함되지 않아요.")
                    : String(localized: "변경 사항을 저장하지 못하고 종료하면 최근 편집을 잃을 수 있어요.")
            alert.addButton(withTitle: String(localized: "다시 저장"))
            alert.addButton(withTitle: audioFailureOnly ? String(localized: "문서 사본 저장…") : String(localized: "복구 사본 저장…"))
            alert.addButton(withTitle: String(localized: "취소"))
            alert.addButton(withTitle: String(localized: "저장하지 않고 종료"))
            let resp = alert.runModal()
            let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            switch resp.rawValue - first {
            case 0:
                return m.flush() ? .terminateNow : .terminateCancel
            case 1:
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                panel.nameFieldStringValue = m.beat != nil ? "beat.recovery.json" : "marks.recovery.json"
                if panel.runModal() == .OK, let url = panel.url {
                    let saved = m.saveRecoveryCopy(to: url)
                    if audioFailureOnly {
                        m.status = saved
                            ? String(localized: "문서 사본을 저장했어요 (실패한 오디오 녹음 제외)")
                            : String(localized: "문서 사본을 저장하지 못했어요")
                    } else {
                        m.status = saved
                            ? String(localized: "복구 사본을 저장했어요")
                            : String(localized: "복구 사본을 저장하지 못했어요")
                    }
                }
                return .terminateCancel
            case 3:
                skipFlushOnTerminate = true
                return .terminateNow
            default:
                return .terminateCancel
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            if !skipFlushOnTerminate, model?.hasUnsavedEdits == false {
                model?.flush()
            }
            model?.stopLinkServerForQuit()
            // an external runner install in flight: SIGTERM the engine, which stops uv's whole process tree, and
            // wait a moment (bounded) so no installer is left running after the app has gone
            model?.stopRunnerInstallForQuit(timeout: 1.5)
        }
    }
}

/// The project's public GitHub pages. 문제 제보… only opens the browser. 업데이트 확인… (app menu and 도움말) uses
/// Sparkle 2 in a release build that carries a feed and an EdDSA key (`AppUpdater`): it checks the GitHub appcast
/// once a day unless 설정 → 업데이트 turns that off, and sends no system profile. Any other build opens `releases`.
enum AppLinks {
    static let releases = URL(string: "https://github.com/ictechgy/aftertake/releases")!
    static let issues = URL(string: "https://github.com/ictechgy/aftertake/issues")!
}

@MainActor
enum Panels {
    /// 가져오기: an audio file (.mp3/.wav/...), a Suno .zip, or a song folder; the engine's import takes any of them.
    static func importSong(_ model: AppModel) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [
            .audio, .midi, .zip, .folder, .json, .plainText,
            UTType(filenameExtension: "aftertake"),
            UTType(filenameExtension: "lrc"),
            UTType(filenameExtension: "srt"),
        ].compactMap { $0 }
        p.prompt = String(localized: "가져오기")
        p.message = String(localized: "전체 곡과 스템, MIDI를 함께 선택하거나 Suno ZIP 또는 곡 폴더를 선택하세요. 원본은 그대로 남아요.")
        if let last = UserDefaults.standard.string(forKey: "lastImportParent") {
            p.directoryURL = URL(fileURLWithPath: last)
        }
        if p.runModal() == .OK, let url = p.url {
            UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "lastImportParent")
            model.importSong(p.urls)
        }
    }

    static func importLyrics(_ model: AppModel) {
        guard model.meta != nil, model.beat == nil, !model.isImportingOrCreating else { return }
        let p = NSOpenPanel()
        p.canChooseDirectories = false
        p.canChooseFiles = true
        p.allowsMultipleSelection = false
        p.allowedContentTypes = [
            .json, .plainText,
            UTType(filenameExtension: "lrc"),
            UTType(filenameExtension: "srt"),
            UTType(filenameExtension: "md"),
        ].compactMap { $0 }
        p.prompt = String(localized: "불러오기")
        p.message = String(localized: "lyrics.json, Suno 정렬 JSON, .lrc, .srt, .txt 또는 .md 가사 파일을 선택하세요.")
        if let last = UserDefaults.standard.string(forKey: "lastImportParent") {
            p.directoryURL = URL(fileURLWithPath: last)
        }
        if p.runModal() == .OK, let url = p.url {
            UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "lastImportParent")
            model.attachLyrics(url)
        }
    }

    static func exportProjectArchive(_ model: AppModel) {
        guard let root = model.root, model.canExportProjectArchive else { return }
        let p = NSSavePanel()
        p.canCreateDirectories = true
        p.nameFieldStringValue = "\(root.lastPathComponent).aftertake"
        if let type = UTType(filenameExtension: "aftertake") {
            p.allowedContentTypes = [type]
        }
        p.prompt = String(localized: "내보내기")
        p.message = String(localized: "이 프로젝트를 다른 기기에서 바로 열 수 있는 단일 .aftertake 파일로 저장해요.")
        p.directoryURL = defaultExportParent()
        if p.runModal() == .OK, let url = p.url {
            UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "lastExportParent")
            model.exportProjectArchive(to: url)
        }
    }

    static func importStems(_ model: AppModel, sampleLocked: Bool = false) {
        model.presentImportStems(sampleLocked: sampleLocked)
    }

    static func pickStemsURLs() -> [URL]? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.audio, .midi, .zip, .folder]
        p.prompt = String(localized: "선택")
        p.message = String(localized: "스템 파일이나 폴더, Suno ZIP을 선택하세요. 지금 곡의 스템을 교체하고 함께 있는 MIDI도 가져와요.")
        return p.runModal() == .OK ? p.urls : nil
    }

    static func importMIDI(_ model: AppModel) {
        guard model.canImportMIDI else { return }
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.midi, .folder]
        p.prompt = String(localized: "가져오기")
        p.message = model.beat == nil
            ? String(localized: "MIDI 파일이나 악기별 MIDI가 든 폴더를 선택하세요.")
            : String(localized: "MIDI 파일이나 폴더를 선택하세요. 편집할 수 있는 클립과 드럼을 비트 끝에 추가해요.")
        if p.runModal() == .OK { model.importMIDI(p.urls) }
    }

    static func defaultExportParent() -> URL {
        let repoExports = Paths.projectsRoot.deletingLastPathComponent().appendingPathComponent("exports")
        if let last = UserDefaults.standard.string(forKey: "lastExportParent"), FileManager.default.fileExists(atPath: last) {
            return URL(fileURLWithPath: last)
        }
        if FileManager.default.fileExists(atPath: repoExports.path) {
            return repoExports
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    static func pickExportParent(initial: URL? = nil) -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = String(localized: "폴더 선택")
        p.message = String(localized: "완성한 곡 폴더를 어디에 저장할까요?")
        p.directoryURL = initial ?? defaultExportParent()
        guard p.runModal() == .OK, let url = p.url else { return nil }
        UserDefaults.standard.set(url.path, forKey: "lastExportParent")
        return url
    }

    /// 내보내기: pick the folder the export folder goes into (remembered; at first the repo's exports/ if any).
    /// `exportDAW` "reaper" adds a REAPER project (.rpp).
    static func exportMaster(_ model: AppModel, exportDAW: String? = nil, exportFormat: String? = nil) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = String(localized: "여기에 내보내기")
        if exportDAW == "reaper" {
            p.message = String(localized: "이 폴더 안에 새 폴더(곡 이름-날짜)를 만들어 WAV, 가사, 만든 과정과 REAPER 프로젝트(.rpp)를 넣어요.")
        } else if exportFormat == "alac" {
            p.message = String(localized: "이 폴더 안에 새 폴더(곡 이름-날짜)를 만들어 WAV와 Apple 무손실(ALAC .m4a), 가사, 만든 과정을 넣어요.")
        } else if exportFormat == "aac" {
            p.message = String(localized: "이 폴더 안에 새 폴더(곡 이름-날짜)를 만들어 WAV와 Apple AAC-256(.m4a), 가사, 만든 과정을 넣어요.")
        } else {
            p.message = String(localized: "이 폴더 안에 새 폴더(곡 이름-날짜)를 만들어 WAV, 가사, 만든 과정을 넣어요.")
        }
        p.directoryURL = defaultExportParent()
        if p.runModal() == .OK, let url = p.url {
            UserDefaults.standard.set(url.path, forKey: "lastExportParent")
            model.exportMaster(to: url, exportDAW: exportDAW, exportFormat: exportFormat)
        }
    }

    /// 새 비트: a simple name first, then the full-window Vibe Picker chooses the starting mood.
    static func newBeat(_ model: AppModel, betaAcknowledged: Bool = false) {
        let a = NSAlert()
        a.messageText = String(localized: "새 비트")
        a.informativeText = String(localized: "이름을 정하면 다음 화면에서 분위기를 들어 보고 고를 수 있어요.")
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        name.placeholderString = String(localized: "예: 새벽 산책")
        a.accessoryView = name
        a.addButton(withTitle: String(localized: "만들기"))
        a.addButton(withTitle: String(localized: "취소"))
        a.window.initialFirstResponder = name
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let title = name.stringValue.trimmingCharacters(in: .whitespaces)
        model.newBeat(title: title.isEmpty ? String(localized: "새 비트") : title,
                      template: .boomBap,
                      showVibePicker: true,
                      betaAcknowledged: betaAcknowledged)
    }

    static func openProject(_ model: AppModel) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.directoryURL = Paths.projectsRoot
        if p.runModal() == .OK, let url = p.url { model.open(url) }
    }
}
