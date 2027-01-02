import SwiftUI
import UniformTypeIdentifiers

/// Observes beat status inside ContentView's shared bottom toast stack so beat and global toasts never overlap.
private struct BeatToastHost: View {
    @ObservedObject var beat: BeatModel
    var body: some View {
        Toast(text: beat.status)
    }
}

/// One window: a top bar, the timeline, and on the right the marked spots.
/// Flow: listen → 짚기 → ask Claude (in the app, or by pasting a sentence) → listen at the spot → 고르기.
struct ContentView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: AppUpdater = AppUpdater()
    @AppStorage("introSeen") private var introSeen = false
    @AppStorage("abHintSeen") private var abHintSeen = false
    @AppStorage("saveHintSeen") private var saveHintSeen = false
    @AppStorage("onboardingSkipped") private var onboardingSkipped = false
    @AppStorage("spotlightTourSeen") private var spotlightTourSeen = false
    @AppStorage("libraryTourSeen") private var libraryTourSeen = false
    @AppStorage("languagePromptSeen") private var languagePromptSeen = false
    @AppStorage(WelcomeThankYouPolicy.pendingDefaultsKey) private var welcomeThankYouPending = false
    @AppStorage(WelcomeThankYouPolicy.seenDefaultsKey) private var welcomeThankYouSeen = false
    @AppStorage(FeedbackTipPolicy.seenDefaultsKey) private var feedbackTipSeen = false
    @AppStorage("guideSeen.detailToggle") private var guideSeenDetailToggle = false
    @AppStorage("guideSeen.stems") private var guideSeenStems = false
    @AppStorage("guideSeen.stemsDownload") private var guideSeenStemsDownload = false
    @AppStorage("guideSeen.aiConnect") private var guideSeenAIConnect = false
    @AppStorage("guideSeen.markerDetail") private var guideSeenMarkerDetail = false
    @AppStorage("guideSeen.checkupTab") private var guideSeenCheckupTab = false
    @AppStorage("guideSeen.masterTab") private var guideSeenMasterTab = false
    @AppStorage("guideSeen.spectrogram") private var guideSeenSpectrogram = false
    @Environment(\.undoManager) private var undoManager
    @State private var isDropTargeted = false
    @State private var spotlightStep: SpotlightStep? = nil
    @State private var librarySpotlightStep: LibrarySpotlightStep? = nil
    @State private var isReplayingLibraryTour = false
    @State private var activeGuide: ContextualGuide? = nil
    @State private var activeGuideStemsInGutter = false
    @State private var activeGuideDownloadInBanner = false
    @State private var activeGuideDownloadInStage = false
    @State private var suppressGuideUntil: Date = .distantPast

    static func stemsDownloadTargetsStageButton(activePanePage: PanePage?) -> Bool {
        activePanePage != .stems
    }

    private func stemActionBinding(_ action: AppModel.PendingStemAction) -> Binding<Bool> {
        Binding(
            get: { model.pendingStemAction == action },
            set: { if !$0, model.pendingStemAction == action { model.pendingStemAction = nil } }
        )
    }

    private var localStemConsentBinding: Binding<AppModel.PendingStemAction?> {
        Binding(
            get: {
                switch model.pendingStemAction {
                case .localVocals, .localFourStems, .localSixStems:
                    return model.pendingStemAction
                case .restoreBackup, nil:
                    return nil
                }
            },
            set: { newValue in
                if newValue == nil, model.pendingStemAction != .restoreBackup {
                    model.pendingStemAction = nil
                }
            }
        )
    }

    private var anySheetOpen: Bool { model.anyModalOrAlertOpen }

    /// A tour or guide that takes ←/→ and Esc for itself is up: the timeline must not take those keys from it.
    private var keyCapturingOverlay: Bool {
        librarySpotlightStep != nil || spotlightStep != nil || activeGuide != nil
    }

    private var canShowOnboarding: Bool {
        AppModel.showsHints && !onboardingSkipped && !anySheetOpen && model.root != nil
            && model.activeError == nil && !model.marksUnreadable && model.activePanePage == nil
            && spotlightStep == nil && activeGuide == nil
    }

    private var canTriggerContextualGuide: Bool {
        AppModel.showsHints && NSClassFromString("XCTestCase") == nil && !onboardingSkipped
            && Date() >= suppressGuideUntil && spotlightStep == nil && activeGuide == nil
            && !anySheetOpen && model.root != nil && model.beat == nil
            && model.activeError == nil && !model.marksUnreadable
    }

    var body: some View {
        workbench
    }

    private var workbench: some View {
        VStack(spacing: 0) {
            if Paths.appIsTranslocated {
                TranslocationBanner()
            }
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
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) {
                if let beat = model.beat {
                    BeatToastHost(beat: beat)
                }
                Toast(text: model.toastText, serial: model.statusSerial)
            }
        }
        .overlay {
            CheckupHUD(model: model)
        }
        .overlay(alignment: .bottomTrailing) {
            if let update = updater.visibleUpdateBadge, !keyCapturingOverlay {
                UpdateAvailableBadge(
                    version: AppUpdater.formattedVersionLabel(update.displayVersion),
                    onUpdate: { updater.checkForUpdates() },
                    onDismiss: { updater.dismissUpdateBadge() }
                )
                .padding(14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: updater.visibleUpdateBadge)
        .overlay {
            if isDropTargeted {
                DropTargetOverlay(beat: model.beat != nil)
            }
        }
        .overlayPreferenceValue(SpotlightAnchorKey.self) { anchors in
            if librarySpotlightStep != nil, model.root == nil, model.beat == nil, !anySheetOpen {
                LibrarySpotlightOverlay(step: $librarySpotlightStep, anchors: anchors) {
                    let wasReplay = isReplayingLibraryTour
                    isReplayingLibraryTour = false
                    withAnimation(.easeOut(duration: 0.18)) {
                        librarySpotlightStep = nil
                    }
                    libraryTourSeen = true
                    let isScripted = ProcessInfo.processInfo.environment["AFTERTAKE_SCRIPT"] != nil
                    if WelcomeThankYouPolicy.shouldPresentAfterLibraryTour(
                        pending: welcomeThankYouPending,
                        alreadySeen: welcomeThankYouSeen,
                        isReplay: wasReplay,
                        isDebugRun: AppModel.debugRun,
                        isRunningTests: AppModel.underTest,
                        isScriptedRun: isScripted
                    ) {
                        welcomeThankYouPending = false
                        welcomeThankYouSeen = true
                        model.showWelcomeThankYouAlert = true
                    }
                }
                .transition(.opacity)
            } else if spotlightStep != nil, model.root != nil, model.beat == nil, !anySheetOpen {
                SpotlightOnboardingOverlay(step: $spotlightStep, anchors: anchors,
                                           timelineWaveRect: model.timelineWaveRect) {
                    withAnimation(.easeOut(duration: 0.18)) {
                        spotlightStep = nil
                    }
                    spotlightTourSeen = true
                    introSeen = true
                    abHintSeen = true
                    saveHintSeen = true
                }
                .transition(.opacity)
            } else if let guide = activeGuide, model.root != nil, model.beat == nil, !anySheetOpen {
                ContextualSpotlightOverlay(
                    guide: guide,
                    stemsInGutter: activeGuideStemsInGutter,
                    downloadInBanner: activeGuideDownloadInBanner,
                    downloadInStageButton: activeGuideDownloadInStage,
                    anchors: anchors,
                    onDismiss: { dismissContextualGuide(guide) },
                    onDisableAll: { disableAllOnboarding() },
                    timelineSpectroRect: model.timelineSpectroRect,
                    timelineStemsGutterRect: model.timelineStemsGutterRect
                )
                .transition(.opacity)
            } else if let anchor = anchors[.feedbackButton],
                      !(model.splittingStems && model.activePanePage != .stems),
                      FeedbackTipPolicy.shouldShow(
                          alreadySeen: feedbackTipSeen,
                          anyModalOrAlertOpen: anySheetOpen,
                          keyCapturingOverlayOpen: keyCapturingOverlay,
                          isDropTargeted: isDropTargeted,
                          pendingInitialTourOrWelcome: welcomeThankYouPending
                              || (!libraryTourSeen && !onboardingSkipped && model.root == nil && model.beat == nil),
                          isDebugRun: AppModel.debugRun,
                          isRunningTests: AppModel.underTest,
                          isScriptedRun: ProcessInfo.processInfo.environment["AFTERTAKE_SCRIPT"] != nil,
                          skipOnboardingEnv: ProcessInfo.processInfo.environment["AFTERTAKE_SKIP_ONBOARDING"] == "1"
                      ) {
                GeometryReader { geo in
                    FeedbackTipCallout(
                        targetRect: geo[anchor],
                        containerSize: geo.size,
                        dismiss: {
                            withAnimation(.easeOut(duration: 0.16)) {
                                feedbackTipSeen = true
                            }
                        }
                    )
                }
                .transition(.opacity)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
        .onChange(of: keyCapturingOverlay, initial: true) { _, open in
            if model.keyCapturingOverlayOpen != open { model.keyCapturingOverlayOpen = open }
        }
        .sheet(isPresented: $model.showFirstLaunchLanguageSheet) {
            FirstLaunchLanguageSheet(model: model) { chosen in
                languagePromptSeen = true
                // the same language: no reopening, the tour starts now; another: the app opens again in it
                if !model.finishFirstLaunchLanguage(chosen) {
                    maybeStartSpotlightTour()
                    maybeStartLibraryTour()
                }
            }
        }
        .alert(String(localized: "언어를 변경할까요?"), isPresented: $model.showLanguageRelaunchAlert) {
            Button(String(localized: "지금 다시 열기")) { model.relaunchForLanguageChange() }
            Button(String(localized: "나중에"), role: .cancel) {}
        } message: {
            Text("선택한 언어를 적용하려면 앱을 다시 열어야 해요. 저장하지 않은 편집은 먼저 저장해요.")
        }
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
        .alert(String(localized: "휴대폰 앱 연결 준비 중"), isPresented: $model.showLinkComingSoonAlert) {
            Button(String(localized: "확인"), role: .cancel) {}
        } message: {
            Text("iPhone 앱(AfterTake Link) 연결 기능은 현재 준비 중이에요. 정식 출시 후 이용하실 수 있어요.")
        }
        .alert(String(localized: "비트 만들기 (베타)"), isPresented: $model.showBeatBetaAlert,
               presenting: model.beatBetaPrompt) { prompt in
            switch prompt {
            case .newBeat:
                Button(String(localized: "계속하기")) { model.continueNewBeatAfterBetaNotice() }
                Button(String(localized: "취소"), role: .cancel) { model.dismissBeatBetaNotice() }
            case .entered:
                Button(String(localized: "확인"), role: .cancel) { model.dismissBeatBetaNotice() }
            }
        } message: { _ in
            Text("비트 만들기 기능은 현재 베타 모드여서 일부 기능이 완벽하지 않을 수 있어요.")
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
        .sheet(isPresented: $model.showReleaseNotesSheet, onDismiss: {
            model.releaseNotesOpenedFromUpdate = false
            maybeStartSpotlightTour()
            maybeStartLibraryTour()
        }) {
            ReleaseNotesSheet(model: model, openedFromUpdate: model.releaseNotesOpenedFromUpdate)
        }
        .sheet(isPresented: $model.showFeedbackSheet) {
            FeedbackSheet(model: model)
        }
        .onChange(of: model.showFeedbackSheet) { _, open in
            if open && !feedbackTipSeen { feedbackTipSeen = true }
        }
        .alert(String(localized: "AfterTake를 사용해 주셔서 감사합니다"), isPresented: $model.showWelcomeThankYouAlert) {
            Button(String(localized: "시작하기"), role: .cancel) {}
        } message: {
            Text("첫 설정을 마쳤어요. 노래 파일을 불러오거나 창에 끌어다 놓아 바로 시작해 보세요. 사용 중 불편한 점이나 의견은 화면 오른쪽 위 ‘문의 · 버그 제보’ 버튼으로 언제든 알려 주세요.")
        }
        .sheet(item: $model.vocalRetakeMark) { mark in
            VocalRetakeSheet(model: model, mark: mark)
        }
        .sheet(item: localStemConsentBinding) { action in
            StemSeparationConsentSheet(
                model: model,
                action: action,
                onConfirm: {
                    let mode = StemConsentSpec.spec(for: action, fourStemModel: model.stemFourModel)?.engineMode ?? "vocals"
                    model.pendingStemAction = nil
                    model.separateLocalStems(mode: mode, acceptResearchWeights: true)
                },
                onOpenNotices: {
                    model.pendingStemAction = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        model.showNoticesSheet = true
                    }
                },
                onCancel: { model.pendingStemAction = nil }
            )
        }
        .confirmationDialog(String(localized: "이전 스템으로 되돌리기"), isPresented: stemActionBinding(.restoreBackup), titleVisibility: .visible) {
            Button("이전 스템으로 되돌리기") {
                model.pendingStemAction = nil
                model.restorePreviousStems()
            }
            Button("취소", role: .cancel) { model.pendingStemAction = nil }
        } message: {
            let provenance = stemsProvenance(model.stems?.source)
            Text("지금 스템(\(provenance))을 지우고 보관해 둔 \(model.stems?.backup.map(backupLabel) ?? "")으로 되돌려요. 원곡, 마커, 이미 만든 수정본은 그대로 남아요.")
        }
        .alert(
            model.pendingDeleteMarksPrompt.map { prompt in
                if let n = prompt.singleNumber {
                    return String(localized: "마커 \(n)번을 삭제할까요?")
                }
                return String(localized: "선택한 마커 \(prompt.count)개를 삭제할까요?")
            } ?? "",
            isPresented: Binding(
                get: { model.pendingDeleteMarksPrompt != nil },
                set: { if !$0 { model.cancelPendingDeleteMarks() } }
            ),
            presenting: model.pendingDeleteMarksPrompt
        ) { prompt in
            Button(
                prompt.count > 1
                    ? String(localized: "마커 \(prompt.count)개 삭제")
                    : String(localized: "마커 삭제"),
                role: .destructive
            ) {
                model.confirmPendingDeleteMarks()
            }
            Button(String(localized: "취소"), role: .cancel) {
                model.cancelPendingDeleteMarks()
            }
        } message: { prompt in
            if let title = prompt.singleTitle, prompt.count == 1 {
                Text("‘\(title)’ 마커를 삭제해요. 삭제한 뒤에도 ‘되돌리기’나 ⌘Z로 복구할 수 있어요.")
            } else {
                Text("선택한 마커 \(prompt.count)개를 한 번에 삭제해요. 삭제한 뒤에도 ‘되돌리기’나 ⌘Z로 한꺼번에 복구할 수 있어요.")
            }
        }
    }

    /// 6스템 분리 (연구용): what the user agrees to before HTDemucs-6s is downloaded.
    static var sixStemNoticeText: String { StemConsentSpec.sixStemDetailNotice }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        model.resolveDrop(providers)
    }

    private var songBody: some View {
        VStack(spacing: 0) {
            TopBar(model: model)
            HStack(spacing: 0) {
                WorkbenchRail(model: model)
                TimelineRepresentable(model: model)
                    .frame(minWidth: 420, minHeight: 300)
                    .overlay(alignment: .bottomTrailing) {
                        StemsActivityHUD(model: model)
                            .padding(14)
                    }
                    .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.waveform: $0] }
                InspectorSplitter(model: model)
                MarksPanel(model: model)
                    .frame(width: model.rightPanelWidth)
                    .transformAnchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { value, anchor in
                        value[.rightPanel] = anchor
                    }
            }
        }
        .frame(minWidth: 960, minHeight: 540)
        // Step 2: anchored to the open marker's listen card (works whether TopBar A/B is shown or hidden).
        .overlayPreferenceValue(CompareCardAnchor.self) { anchor in
            GeometryReader { g in
                let hasShownFix = model.selectedMark.map { !model.shownCandidates(for: $0.id).isEmpty } ?? false
                if let anchor, canShowOnboarding, introSeen, !abHintSeen, hasShownFix {
                    let rect = g[anchor]
                    let x = max(12, min(g.size.width - 280, rect.minX - 276 > 12 ? rect.minX - 276 : rect.minX))
                    let y = max(64, min(g.size.height - 236, rect.minY))
                    CoachBubble(
                        text: String(localized: "원본과 수정본을 번갈아 눌러 들어 보세요. 마음에 드는 쪽을 아래에서 고르세요."),
                        lottieName: "onboarding-compare",
                        dismiss: { abHintSeen = true },
                        skipAll: { onboardingSkipped = true }
                    )
                    .offset(x: x, y: y)
                }
            }
        }
        // Step 3: anchored under the TopBar save button after the first decision.
        .overlayPreferenceValue(SaveButtonAnchor.self) { anchor in
            GeometryReader { g in
                let hasDecision = model.marks.contains { $0.status == "resolved" }
                if let anchor, canShowOnboarding, abHintSeen, !saveHintSeen, hasDecision {
                    let rect = g[anchor]
                    let x = max(12, min(g.size.width - 280, rect.maxX - 268))
                    CoachBubble(
                        text: String(localized: "고르기만 해서는 파일이 바뀌지 않아요. 다 고른 뒤 여기서 저장하면 새 파일이 만들어져요."),
                        lottieName: "onboarding-save",
                        dismiss: { saveHintSeen = true },
                        skipAll: { onboardingSkipped = true }
                    )
                    .offset(x: x, y: rect.maxY + 8)
                }
            }
        }
        .background(Color(Theme.bg))
        .disabled(model.root == nil)
        .accessibilityHidden(model.root == nil)
        .overlay { if model.root == nil { EmptyProject(model: model) } }
        .onChange(of: model.root) { _, _ in
            suppressGuideUntil = Date().addingTimeInterval(0.6)
            activeGuide = nil
            spotlightStep = nil
            librarySpotlightStep = nil
            if !model.marks.isEmpty { introSeen = true }
            if model.marks.contains(where: { $0.status == "resolved" }) {
                introSeen = true
                abHintSeen = true
                saveHintSeen = true
            }
            maybeStartSpotlightTour()
            maybeStartLibraryTour()
        }
        .onChange(of: model.showDetailStage) { _, isOpen in
            if canTriggerContextualGuide && !guideSeenDetailToggle {
                withAnimation(.easeOut(duration: 0.2)) {
                    activeGuide = isOpen ? .detailOpened : .detailClosed
                }
            } else if !isOpen && Date() >= suppressGuideUntil && model.root != nil && model.beat == nil {
                model.status = String(localized: "정밀 보기를 접었어요 · 왼쪽 레일 ‘정밀(⌘0)’로 언제든 다시 열어요")
            }
        }
        .onChange(of: model.activePanePage) { _, page in
            if activeGuide == .stemsDownload {
                activeGuideDownloadInStage = Self.stemsDownloadTargetsStageButton(activePanePage: page)
            }
            guard canTriggerContextualGuide else { return }
            switch page {
            case .checkup where !guideSeenCheckupTab:
                withAnimation(.easeOut(duration: 0.2)) { activeGuide = .checkupTab }
            case .master where !guideSeenMasterTab:
                withAnimation(.easeOut(duration: 0.2)) { activeGuide = .masterTab }
            case .stems:
                // the download guide waits for a local AI split to start (below): opening the panel downloads nothing
                if !(model.stems?.present.isEmpty ?? true), !guideSeenStems {
                    activeGuideStemsInGutter = false
                    withAnimation(.easeOut(duration: 0.2)) { activeGuide = .stems }
                }
            default:
                break
            }
        }
        .onChange(of: model.localModelSplitRunning) { _, running in
            // only a local AI split downloads a model (not 이전 스템 되돌리기 or a custom runner)
            guard running else {
                // over (done, failed or cancelled): the guide about its download goes with it; seen once it worked
                if activeGuide == .stemsDownload {
                    if !(model.stems?.present.isEmpty ?? true) {
                        dismissContextualGuide(.stemsDownload)
                    } else {
                        activeGuideDownloadInBanner = false
                        activeGuideDownloadInStage = false
                        withAnimation(.easeOut(duration: 0.18)) { activeGuide = nil }
                    }
                }
                return
            }
            guard !guideSeenStemsDownload else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard model.localModelSplitRunning, canTriggerContextualGuide, !guideSeenStemsDownload else { return }
                activeGuideDownloadInBanner = false
                activeGuideDownloadInStage = Self.stemsDownloadTargetsStageButton(activePanePage: model.activePanePage)
                withAnimation(.easeOut(duration: 0.2)) { activeGuide = .stemsDownload }
            }
        }
        .onChange(of: model.selectedMarkID) { _, id in
            guard canTriggerContextualGuide, id != nil, model.activePanePage == nil, !guideSeenMarkerDetail,
                  let mark = model.selectedMark,
                  SpotlightLayout.shouldTriggerMarkerDetailGuide(entryMode: MarkDetail.entryMode(model, mark)) else { return }
            withAnimation(.easeOut(duration: 0.2)) { activeGuide = .markerDetail }
        }
        .onChange(of: model.spectrumShown) { _, shown in
            guard shown, canTriggerContextualGuide, !guideSeenSpectrogram else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                guard model.spectrumShown, canTriggerContextualGuide, !guideSeenSpectrogram else { return }
                withAnimation(.easeOut(duration: 0.2)) { activeGuide = .spectrogram }
            }
        }
        .onChange(of: model.revealStemsToken) { _, _ in
            guard canTriggerContextualGuide, !(model.stems?.present.isEmpty ?? true), !guideSeenStems else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                guard canTriggerContextualGuide, !(model.stems?.present.isEmpty ?? true), !guideSeenStems else { return }
                activeGuideStemsInGutter = true
                withAnimation(.easeOut(duration: 0.2)) { activeGuide = .stems }
            }
        }
        .onChange(of: model.marks.count) { _, n in if n > 0 { introSeen = true } }
        .onChange(of: model.activeSlot) { _, slot in
            if slot != 0, introSeen, model.selectedMark != nil { abHintSeen = true }
        }
        .onChange(of: model.showSaveSheet) { _, open in
            if open, abHintSeen { saveHintSeen = true }
        }
        .onChange(of: model.onboardingReplayToken) { _, _ in
            libraryTourSeen = false
            guideSeenDetailToggle = false
            guideSeenStems = false
            guideSeenStemsDownload = false
            guideSeenAIConnect = false
            guideSeenMarkerDetail = false
            guideSeenCheckupTab = false
            guideSeenMasterTab = false
            guideSeenSpectrogram = false
            activeGuide = nil
            activeGuideDownloadInBanner = false
            if model.root != nil, model.beat == nil {
                onboardingSkipped = false
                model.closeTool()
                withAnimation(.easeOut(duration: 0.22)) {
                    spotlightStep = .mark
                }
            } else if model.root == nil, model.beat == nil {
                onboardingSkipped = false
                isReplayingLibraryTour = true
                withAnimation(.easeOut(duration: 0.22)) {
                    librarySpotlightStep = .importSong
                }
            } else {
                model.showHelpSheet = true
            }
        }
        .onAppear {
            suppressGuideUntil = Date().addingTimeInterval(0.6)
            model.undoManager = undoManager
            // a genuine first launch picks the language first; the tours wait for the sheet (anyModalOrAlertOpen)
            // Capture prior version before evaluateLaunchReleaseNotes records the current version.
            let hasPriorReleaseVersion = !(UserDefaults.standard
                .string(forKey: ReleaseNotesCatalog.lastSeenDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if AppModel.shouldShowFirstLaunchLanguagePrompt(
                promptSeen: languagePromptSeen, libraryTourSeen: libraryTourSeen,
                spotlightTourSeen: spotlightTourSeen, hasExistingProjects: !Paths.listProjects().isEmpty,
                isDebugRun: AppModel.debugRun, isRunningTests: AppModel.underTest
            ) {
                model.showFirstLaunchLanguageSheet = true
                let isScripted = ProcessInfo.processInfo.environment["AFTERTAKE_SCRIPT"] != nil
                if WelcomeThankYouPolicy.shouldArm(
                    showingFirstLaunchLanguage: true,
                    hasPriorReleaseNotesVersion: hasPriorReleaseVersion,
                    alreadySeen: welcomeThankYouSeen,
                    isDebugRun: AppModel.debugRun,
                    isRunningTests: AppModel.underTest,
                    isScriptedRun: isScripted
                ) {
                    welcomeThankYouPending = true
                }
            }
            model.evaluateLaunchReleaseNotes(
                hasExistingUserHistory: languagePromptSeen || libraryTourSeen || spotlightTourSeen || introSeen || !Paths.listProjects().isEmpty,
                isShowingFirstLaunchLanguage: model.showFirstLaunchLanguageSheet
            )
            maybeStartSpotlightTour()
            maybeStartLibraryTour()
        }
    }

    private func dismissContextualGuide(_ guide: ContextualGuide) {
        switch guide {
        case .detailClosed, .detailOpened: guideSeenDetailToggle = true
        case .stems: guideSeenStems = true
        case .stemsDownload: guideSeenStemsDownload = true
        case .markerDetail: guideSeenMarkerDetail = true
        case .checkupTab: guideSeenCheckupTab = true
        case .masterTab: guideSeenMasterTab = true
        case .spectrogram: guideSeenSpectrogram = true
        }
        activeGuideDownloadInBanner = false
        withAnimation(.easeOut(duration: 0.18)) {
            activeGuide = nil
        }
    }

    private func disableAllOnboarding() {
        onboardingSkipped = true
        spotlightTourSeen = true
        libraryTourSeen = true
        welcomeThankYouPending = false
        isReplayingLibraryTour = false
        guideSeenDetailToggle = true
        guideSeenStems = true
        guideSeenStemsDownload = true
        guideSeenAIConnect = true
        guideSeenMarkerDetail = true
        guideSeenCheckupTab = true
        guideSeenMasterTab = true
        guideSeenSpectrogram = true
        withAnimation(.easeOut(duration: 0.18)) {
            spotlightStep = nil
            librarySpotlightStep = nil
            activeGuide = nil
        }
    }

    private func maybeStartSpotlightTour() {
        guard AppModel.showsHints, NSClassFromString("XCTestCase") == nil,
              !spotlightTourSeen, !onboardingSkipped,
              let expectedRoot = model.root, model.beat == nil,
              !anySheetOpen, model.activeError == nil, !model.marksUnreadable,
              spotlightStep == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard !spotlightTourSeen, !onboardingSkipped,
                  model.root == expectedRoot, model.beat == nil,
                  !anySheetOpen, model.activeError == nil, !model.marksUnreadable,
                  spotlightStep == nil else { return }
            model.closeTool()
            withAnimation(.easeOut(duration: 0.22)) {
                spotlightStep = .mark
            }
        }
    }

    private func maybeStartLibraryTour() {
        guard AppModel.showsHints, NSClassFromString("XCTestCase") == nil,
              !libraryTourSeen, !onboardingSkipped,
              model.root == nil, model.beat == nil,
              !anySheetOpen, model.activeError == nil,
              librarySpotlightStep == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard !libraryTourSeen, !onboardingSkipped,
                  model.root == nil, model.beat == nil,
                  !anySheetOpen, model.activeError == nil,
                  librarySpotlightStep == nil else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                isReplayingLibraryTour = false
                librarySpotlightStep = .importSong
            }
        }
    }
}
