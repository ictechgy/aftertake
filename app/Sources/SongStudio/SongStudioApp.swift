import AppKit
import SwiftUI

@main
struct SongStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("SongStudio") {
            ContentView(model: model)
                .onAppear {
                    delegate.model = model
                    if model.root == nil { model.openLastOrFirst() }
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("곡 폴더 가져오기…") { Panels.importSong(model) }.keyboardShortcut("i")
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
        // Debug: SONGSTUDIO_SNAPSHOT=/path.png [SONGSTUDIO_SNAPSHOT_DELAY=6] saves the window as an image.
        let env = ProcessInfo.processInfo.environment
        if let a = env["SONGSTUDIO_APPEARANCE"] {   // debug: light | dark
            NSApp.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua)
        }
        if let path = env["SONGSTUDIO_SNAPSHOT"] {
            let delay = Double(env["SONGSTUDIO_SNAPSHOT_DELAY"] ?? "6") ?? 6
            DispatchQueue.main.asyncAfter(deadline: .now() + delay - 1.5) { [weak self] in
                guard let model = self?.model else { return }
                // SONGSTUDIO_VIEW=a,b  SONGSTUDIO_ACTIVE=slot  SONGSTUDIO_SELECT=a,b  SONGSTUDIO_CURSOR=t
                let pair = { (k: String) -> (Double, Double)? in
                    let p = (env[k] ?? "").split(separator: ",").compactMap { Double($0) }
                    return p.count == 2 ? (p[0], p[1]) : nil
                }
                if let w = pair("SONGSTUDIO_WINDOW"), let win = NSApp.windows.first(where: { $0.isVisible }) {   // w,h
                    win.setContentSize(NSSize(width: w.0, height: w.1))
                }
                if let v = pair("SONGSTUDIO_VIEW") { model.debugView = v }
                if let a = env["SONGSTUDIO_ACTIVE"].flatMap(Int.init) { model.setActive(a) }
                if env["SONGSTUDIO_REMOVED"] == "1" { model.toggleRemoved() }
                if let s = pair("SONGSTUDIO_SELECT") { model.selection = s.0...s.1 }
                if let b = pair("SONGSTUDIO_BAND") { model.selectionBand = b.0...b.1 }   // Hz, with SONGSTUDIO_SELECT
                if env["SONGSTUDIO_SPECTRUM"] == "1" { model.showSpectrum = true }
                if let c = env["SONGSTUDIO_CURSOR"].flatMap(Double.init) { model.seek(c) }
                if let part = env["SONGSTUDIO_NOTES"] { model.notePart = part.isEmpty ? nil : part }     // 음표
                if let t = env["SONGSTUDIO_PICK"].flatMap(Double.init), let track = model.noteTrack,
                   let n = track.notes.first(where: { $0.s <= t && t < $0.e }) {
                    model.pickNote(n, part: track.part)                                                  // 음 고르기
                }
                if let k = env["SONGSTUDIO_MARK"] { if k == "1" { model.addMark() } }
                if let id = env["SONGSTUDIO_SELECT_MARK"] { model.selectMark(id, reveal: false) }
                if env["SONGSTUDIO_RENDER"] == "1", let id = model.selectedMarkID { model.scheduleRender(id) }   // cards
                if env["SONGSTUDIO_LOOP"] == "1" { model.looping = true }                                // 구간 반복
                if let r = env["SONGSTUDIO_SPEED"].flatMap(Float.init) { model.speed = r }               // 재생 속도
                if let part = env["SONGSTUDIO_SOLO"] { model.toggleSolo(part) }                          // 스템
                if let part = env["SONGSTUDIO_MUTE"] { model.toggleMute(part) }
                if let id = env["SONGSTUDIO_ACCEPT_FINDING"],
                   let f = model.checkup?.findings.first(where: { $0.id == id }) {
                    model.acceptFinding(f)                                                               // 곡 점검
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { Self.snapshot(to: path) }
        }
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

    static func openProject(_ model: AppModel) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.directoryURL = Paths.projectsRoot
        if p.runModal() == .OK, let url = p.url { model.open(url) }
    }
}
