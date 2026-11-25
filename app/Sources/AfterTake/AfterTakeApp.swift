import AppKit
import SwiftUI

@main
struct AfterTakeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()

    init() { Self.carryOverOldSettings() }

    /// The app was called SongStudio (bundle local.songstudio.app) until 2026-11. Copy its saved settings
    /// (last project, hints seen, view toggles) once so the rename doesn't reset them.
    static func carryOverOldSettings() {
        let d = UserDefaults.standard
        guard !AppModel.debugRun, !d.bool(forKey: "carriedOverSongStudio"),
              let old = d.persistentDomain(forName: "local.songstudio.app") else { return }
        for (key, value) in old where !key.hasPrefix("NSWindow Frame") && d.object(forKey: key) == nil {
            d.set(value, forKey: key)
        }
        d.set(true, forKey: "carriedOverSongStudio")
    }

    var body: some Scene {
        WindowGroup("AfterTake") {
            ContentView(model: model)
                .onAppear {
                    delegate.model = model
                    if model.root == nil { model.openLastOrFirst() }
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("곡 폴더 가져오기…") { Panels.importSong(model) }.keyboardShortcut("i")
                Button("새 비트…") { Panels.newBeat(model) }.keyboardShortcut("n")
                Button("프로젝트 열기…") { Panels.openProject(model) }.keyboardShortcut("o")
                Menu("프로젝트") {
                    ForEach(model.projectList, id: \.path) { url in
                        Button(url.lastPathComponent) { model.open(url) }
                    }
                }
                Divider()
                Button("Finder에서 프로젝트 폴더 보기") {
                    if let r = model.root { NSWorkspace.shared.activateFileViewerSelecting([r]) }
                }
            }
            CommandGroup(after: .toolbar) {
                Toggle("스펙트로그램 보기", isOn: Binding(get: { model.showSpectrum }, set: { model.showSpectrum = $0 }))
                    .keyboardShortcut("2", modifiers: [.command])
                Toggle("음량 맞춰 비교하기", isOn: Binding(get: { model.loudnessMatch }, set: { model.loudnessMatch = $0 }))
                Divider()
            }
            CommandMenu("가사") {
                Button("가사 0.01초 당기기") { model.nudgeLyrics(-0.01) }.keyboardShortcut("[", modifiers: [.command])
                Button("가사 0.01초 밀기") { model.nudgeLyrics(0.01) }.keyboardShortcut("]", modifiers: [.command])
                Button("가사 0.1초 당기기") { model.nudgeLyrics(-0.1) }.keyboardShortcut("[", modifiers: [.command, .shift])
                Button("가사 0.1초 밀기") { model.nudgeLyrics(0.1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                Button("가사 오프셋 초기화") { model.resetLyricsOffset() }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // a bare `swift run` binary has no bundle: make it a regular app with a Dock icon and menu bar
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // After typing a memo, SwiftUI keeps the text field focused when a row or button is clicked, so 1-9,
        // Space and M would go into the memo. A click anywhere but on text hands the keys back to the timeline.
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { e in
            Self.returnKeysToTimeline(after: e)
            return e
        }
        // Esc while typing a memo ends typing, so ↑ ↓, Esc and 1-9 work again (a text view keeps Esc for itself)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in Self.escapeLeavesText(e) ? nil : e }
        // Debug: AFTERTAKE_SNAPSHOT=/path.png [AFTERTAKE_SNAPSHOT_DELAY=6] saves the window as an image.
        let env = ProcessInfo.processInfo.environment
        if let a = env["AFTERTAKE_APPEARANCE"] {   // debug: light | dark
            NSApp.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua)
        }
        if let path = env["AFTERTAKE_SNAPSHOT"] {
            let delay = Double(env["AFTERTAKE_SNAPSHOT_DELAY"] ?? "6") ?? 6
            DispatchQueue.main.asyncAfter(deadline: .now() + delay - 1.5) { [weak self] in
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
                if env["AFTERTAKE_SPECTRUM"] == "1" { model.showSpectrum = true }
                if let c = env["AFTERTAKE_CURSOR"].flatMap(Double.init) { model.seek(c) }
                if let part = env["AFTERTAKE_NOTES"] { model.notePart = part.isEmpty ? nil : part }     // 음표
                if let t = env["AFTERTAKE_PICK"].flatMap(Double.init), let track = model.noteTrack,
                   let n = track.notes.first(where: { $0.s <= t && t < $0.e }) {
                    model.pickNote(n, part: track.part)                                                  // 음 고르기
                }
                if let k = env["AFTERTAKE_MARK"] { if k == "1" { model.addMark() } }
                if let id = env["AFTERTAKE_SELECT_MARK"] { model.selectMark(id, reveal: false) }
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
    }

    static func returnKeysToTimeline(after e: NSEvent) {
        guard let win = e.window, let text = win.firstResponder as? NSTextView, text.isEditable,
              let timeline = TimelineContentView.keys, timeline.window === win else { return }
        var v = win.contentView?.hitTest(e.locationInWindow)
        while let view = v {
            if view is NSText || view is NSTextField { return }   // clicking into text keeps typing
            v = view.superview
        }
        win.makeFirstResponder(timeline)
    }

    /// Esc in an editable text view of the timeline's window hands the keys back to the timeline. Not while an
    /// input method is composing (Korean): that Esc belongs to the composition.
    static func escapeLeavesText(_ e: NSEvent) -> Bool {
        guard e.keyCode == 53, let win = e.window, let text = win.firstResponder as? NSTextView, text.isEditable,
              !text.hasMarkedText(), let timeline = TimelineContentView.keys, timeline.window === win else { return false }
        return win.makeFirstResponder(timeline)
    }

    static func snapshot(to path: String) {
        guard let view = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil })?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { model?.flush() }
    }
}

@MainActor
enum Panels {
    static func importSong(_ model: AppModel) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.message = String(localized: "곡 폴더(song.md와 audio.wav가 있는 폴더)를 선택하세요. 사본으로 가져오며 원래 폴더는 바뀌지 않아요.")
        if let last = UserDefaults.standard.string(forKey: "lastImportParent") {
            p.directoryURL = URL(fileURLWithPath: last)
        }
        if p.runModal() == .OK, let url = p.url {
            UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "lastImportParent")
            model.importSong(url)
        }
    }

    /// 내보내기: pick the folder the export folder goes into (remembered; at first the repo's exports/ if any).
    static func exportMaster(_ model: AppModel) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = String(localized: "여기에 내보내기")
        p.message = String(localized: "이 폴더 안에 새 폴더(곡 이름-날짜)를 만들어 WAV, 가사, 만든 과정을 넣어요.")
        let repoExports = Paths.projectsRoot.deletingLastPathComponent().appendingPathComponent("exports")
        if let last = UserDefaults.standard.string(forKey: "lastExportParent"), FileManager.default.fileExists(atPath: last) {
            p.directoryURL = URL(fileURLWithPath: last)
        } else if FileManager.default.fileExists(atPath: repoExports.path) {
            p.directoryURL = repoExports
        }
        if p.runModal() == .OK, let url = p.url {
            UserDefaults.standard.set(url.path, forKey: "lastExportParent")
            model.exportMaster(to: url)
        }
    }

    /// 새 비트: a name and the beat to start from (one that plays at once; the grid is edited from there).
    static func newBeat(_ model: AppModel) {
        let a = NSAlert()
        a.messageText = String(localized: "새 비트")
        a.informativeText = String(localized: "바로 들리는 비트에서 시작해 고쳐 나가요.")
        let name = NSTextField(frame: NSRect(x: 0, y: 32, width: 260, height: 24))
        name.placeholderString = String(localized: "비트 이름")
        let pick = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        for t in BeatDocument.Template.allCases { pick.addItem(withTitle: t.title) }
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 58))
        box.addSubview(name)
        box.addSubview(pick)
        a.accessoryView = box
        a.addButton(withTitle: String(localized: "만들기"))
        a.addButton(withTitle: String(localized: "취소"))
        a.window.initialFirstResponder = name
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let title = name.stringValue.trimmingCharacters(in: .whitespaces)
        model.newBeat(title: title.isEmpty ? String(localized: "새 비트") : title,
                      template: BeatDocument.Template.allCases[max(0, pick.indexOfSelectedItem)])
    }

    static func openProject(_ model: AppModel) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.directoryURL = Paths.projectsRoot
        if p.runModal() == .OK, let url = p.url { model.open(url) }
    }
}
