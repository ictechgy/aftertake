import SwiftUI
import UniformTypeIdentifiers

/// One window: a top bar, the timeline, and on the right the marked spots.
/// Flow: listen → 짚기 → ask Claude (in the app, or by pasting a sentence) → listen at the spot → 고르기.
struct ContentView: View {
    @ObservedObject var model: AppModel
    @AppStorage("introSeen") private var introSeen = false
    @AppStorage("abHintSeen") private var abHintSeen = false
    @Environment(\.undoManager) private var undoManager
    @State private var isDropTargeted = false
    /// false in a narrow window, where the top bar has dropped its 고친 곡 저장…: the panel then keeps its own in
    /// sight under an open marker too
    @State private var barHasSave = true

    var body: some View {
        if model.askSide {
            SideChooser(model: model)
        } else {
            workbench
        }
    }

    private var workbench: some View {
        VStack(spacing: 0) {
            IncomingProjectBanner(model: model)
            GlobalActivityBanner(model: model)
            if model.root != nil, let err = model.activeError {
                GlobalErrorBanner(model: model, error: err)
            }
            if let beat = model.beat {
                BeatView(model: model, beat: beat)
                    .id(ObjectIdentifier(beat))
            } else {
                songBody
            }
        }
        .overlay(alignment: .bottomLeading) {
            Toast(text: model.toastText, serial: model.statusSerial)
        }
        .overlay {
            if isDropTargeted {
                DropTargetOverlay(beat: model.beat != nil)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
        .sheet(isPresented: $model.showSetupGuide) {
            SetupGuideSheet(model: model)
        }
        .sheet(isPresented: $model.showReleaseChecklist) {
            ReleaseChecklistSheet(model: model)
        }
        .sheet(isPresented: $model.showSaveSheet) {
            SaveSongSheet(model: model)
        }
        .sheet(isPresented: $model.showShortcuts) {
            ShortcutsSheet(model: model)
        }
        .sheet(isPresented: $model.showLinkSheet) {
            LinkSheet(model: model)
        }
        .sheet(isPresented: $model.showingImportStemsSheet) {
            ImportStemsSheet(model: model)
        }
        .sheet(isPresented: $model.showingCustomStemRunnersSheet) {
            CustomStemRunnersSheet(model: model)
        }
        .sheet(isPresented: $model.showNoticesSheet) {
            TermsAndNoticesSheet(model: model)
        }
        .sheet(item: $model.vocalRetakeMark) { mark in
            VocalRetakeSheet(model: model, mark: mark)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        model.resolveDrop(providers)
    }

    private var songBody: some View {
        VStack(spacing: 0) {
            // 쉽게 다듬기 | 자세히 고치기: the same song and timeline; the bar and the side panel are the side's own
            if model.songEasy {
                EasyTopBar(model: model)
            } else {
                TopBar(model: model)
                    .onPreferenceChange(BarHasSave.self) { barHasSave = $0 }
            }
            HStack(spacing: 0) {
                TimelineRepresentable(model: model)
                    .frame(minWidth: 480, minHeight: 300)
                    .overlay(alignment: .topLeading) {
                        // over the solo / mute buttons: one click hears the whole song again
                        if model.stemListening != nil, !(model.stems?.present.isEmpty ?? true) {
                            Button("솔로·뮤트 해제") { model.hearAllStems() }
                                .buttonStyle(TextButtonStyle(size: 11))
                                .help(model.stemListening ?? "")
                                .padding(.leading, 122).padding(.top, 3)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if !introSeen, !model.songEasy, model.root != nil, model.marks.isEmpty { Intro { introSeen = true } }
                    }
                Rectangle().fill(Color(Theme.line)).frame(width: 1)
                if model.songEasy {
                    EasyPanel(model: model)
                        .frame(width: Easy.paneWidth)
                } else {
                    MarksPanel(model: model, barHasSave: barHasSave)
                        .frame(width: 344)
                }
            }
        }
        .frame(minWidth: 960, minHeight: 540)
        // the second one-time bubble (design guide 3.7): under the 원본 | 고친 소리 switch, the first time a
        // fixed version exists. Drawn over the whole window so the timeline below can't cover it.
        .overlayPreferenceValue(ABSwitchAnchor.self) { anchor in
            GeometryReader { g in
                if let anchor, !abHintSeen, AppModel.showsHints, !model.candidates.isEmpty {
                    Bubble(text: String(localized: "수정본이 생겼어요. 여기서 원본과 바꿔 들어 보세요 (` 키).")) { abHintSeen = true }
                        .fixedSize()
                        .offset(x: g[anchor].minX, y: g[anchor].maxY + 8)
                }
            }
        }
        .background(Color(Theme.bg))
        .overlay { if model.root == nil { EmptyProject(model: model) } }
        .onChange(of: model.marks.count) { _, n in if n > 0 { introSeen = true } }
        .onAppear { model.undoManager = undoManager }
    }
}
