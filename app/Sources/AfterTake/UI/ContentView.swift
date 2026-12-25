import SwiftUI
import UniformTypeIdentifiers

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
    @State private var activeGuide: ContextualGuide? = nil
    @State private var activeGuideStemsInGutter = false
    @State private var activeGuideDownloadInBanner = false
    @State private var suppressGuideUntil: Date = .distantPast

    private func stemActionBinding(_ action: AppModel.PendingStemAction) -> Binding<Bool> {
        Binding(
            get: { model.pendingStemAction == action },
            set: { if !$0, model.pendingStemAction == action { model.pendingStemAction = nil } }
        )
    }

    private var fourStemNoticeText: String {
        switch model.stemFourModel {
        case "subroformer":
            return String(localized: "SubRoformer(arXiv:2611.08130 · 48 kHz 네이티브)는 MIT 가중치이지만, MUSDB18-HQ 100곡과 내부 500곡이 학습 데이터에 포함되어 있어요. 제3자 저장소(Hugging Face, 약 207 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.")
        case "scnet":
            return String(localized: "SCNet Base ONNX는 MIT 가중치(starrytong/SCNet#35)이지만 MUSDB18-HQ(교육·비상업 데이터셋)로만 학습되었어요. 제3자 저장소(Hugging Face, 약 13 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.")
        case "hybrid":
            return String(localized: "Kim + SCNet-large 하이브리드는 MIT 가중치이지만 학습 데이터에 연구용·비상업용 음원(MUSDB18·MoisesDB·MUSDB18-HQ)이 포함되어 있어요. 제3자 저장소(Hugging Face, 약 480 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.")
        default:
            return String(localized: "HTDemucs(보컬·드럼·베이스·그 밖)는 코드만 MIT이고 가중치는 연구·과학 목적 전용(#327, MUSDB18)이에요. 제3자 저장소(Hugging Face, 약 160 MB)에서 사용자 선택으로 내려받으며, 상업 음원 발매용으로는 권장하지 않습니다.")
        }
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
            Toast(text: model.toastText, serial: model.statusSerial)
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
                    withAnimation(.easeOut(duration: 0.18)) {
                        librarySpotlightStep = nil
                    }
                    libraryTourSeen = true
                }
                .transition(.opacity)
            } else if spotlightStep != nil, model.root != nil, model.beat == nil, !anySheetOpen {
                SpotlightOnboardingOverlay(step: $spotlightStep, anchors: anchors) {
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
                    anchors: anchors,
                    onDismiss: { dismissContextualGuide(guide) },
                    onDisableAll: { disableAllOnboarding() },
                    timelineSpectroRect: model.timelineSpectroRect,
                    timelineStemsGutterRect: model.timelineStemsGutterRect
                )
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
        .sheet(item: $model.vocalRetakeMark) { mark in
            VocalRetakeSheet(model: model, mark: mark)
        }
        .confirmationDialog(String(localized: "로컬 보컬 분리 (Kim · 데이터셋 안내)"), isPresented: stemActionBinding(.localVocals), titleVisibility: .visible) {
            Button("안내 확인하고 분리") {
                model.pendingStemAction = nil
                model.separateLocalStems(mode: "vocals", acceptResearchWeights: true)
            }
            Button("이용 안내 · 모델 고지 보기…") {
                model.pendingStemAction = nil
                model.showNoticesSheet = true
            }
            Button("취소", role: .cancel) { model.pendingStemAction = nil }
        } message: {
            let parts = model.stems?.present ?? []
            let provenance = stemsProvenance(model.stems?.source)
            if parts.isEmpty {
                Text("Kim MelBand RoFormer 가중치는 2026-04-22에 MIT로 재라이선스되었으나, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 약 1,400곡 학습을 밝혔어요. 모델 가중치는 제3자 저장소(Hugging Face, 약 435 MB)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 발매곡은 필요 시 DAW/상용 도구의 무손실 WAV 스템 가져오기를 사용하세요.")
            } else {
                Text("지금 쓰던 스템(\(provenance))을 이 Mac에서 나눈 보컬·반주로 바꿔요. Kim MelBand RoFormer(MIT)는 학습에 MUSDB18·MoisesDB가 포함돼 발매 전 확인이 필요해요. 모델 가중치는 제3자 저장소(Hugging Face)에서 사용자 선택으로 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 지금 스템은 보관해 두어 ‘이전 스템 되돌리기’로 되돌릴 수 있어요.")
            }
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
        .confirmationDialog(String(localized: "연구용·데이터셋 안내 확인 후 4스템 나누기"), isPresented: stemActionBinding(.localFourStems), titleVisibility: .visible) {
            Button("동의하고 나누기") {
                model.pendingStemAction = nil
                model.separateLocalStems(mode: "4stems", acceptResearchWeights: true)
            }
            Button("이용 안내 · 모델 고지 보기…") {
                model.pendingStemAction = nil
                model.showNoticesSheet = true
            }
            Button("취소", role: .cancel) { model.pendingStemAction = nil }
        } message: {
            Text(fourStemNoticeText)
        }
        .confirmationDialog(String(localized: "6스템 분리 (연구용) 안내"), isPresented: stemActionBinding(.localSixStems), titleVisibility: .visible) {
            Button("연구용으로 동의하고 나누기") {
                model.pendingStemAction = nil
                model.separateLocalStems(mode: "6stems", acceptResearchWeights: true)
            }
            Button("이용 안내 · 모델 고지 보기…") {
                model.pendingStemAction = nil
                model.showNoticesSheet = true
            }
            Button("취소", role: .cancel) { model.pendingStemAction = nil }
        } message: {
            Text(Self.sixStemNoticeText)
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
    static var sixStemNoticeText: String {
        String(localized: "보컬·드럼·베이스·기타·건반·그 밖, 6개로 나눠요. HTDemucs-6s 가중치는 연구·과학 목적 전용(facebookresearch/demucs#327)이고, 기타·건반은 Meta 내부 CC-BY-NC(비상업) 데이터로도 학습됐어요. 연구·시험용으로만 쓰고, 상업 발매곡에는 DAW나 상용 도구에서 만든 외부 무손실 WAV 스템을 가져와 쓰세요. Apple Silicon Mac(MLX)에서만 돌아가며, 처음에 제3자 저장소(Hugging Face, 약 105 MB)에서 내려받아요.")
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        model.resolveDrop(providers)
    }

    private var songBody: some View {
        VStack(spacing: 0) {
            TopBar(model: model)
            HStack(spacing: 0) {
                TimelineRepresentable(model: model)
                    .frame(minWidth: 480, minHeight: 300)
                    .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.waveform: $0] }
                Rectangle().fill(Color(Theme.line)).frame(width: 1)
                MarksPanel(model: model)
                    .frame(width: 344)
                    .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.rightPanel: $0] }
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
                model.status = String(localized: "정밀 보기를 접었어요 · 왼쪽 위 ‘정밀 보기(⌘0)’로 언제든 다시 열어요")
            }
        }
        .onChange(of: model.activePanePage) { _, page in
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
                        withAnimation(.easeOut(duration: 0.18)) { activeGuide = nil }
                    }
                }
                return
            }
            guard !guideSeenStemsDownload else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard model.localModelSplitRunning, canTriggerContextualGuide, !guideSeenStemsDownload else { return }
                activeGuideDownloadInBanner = true
                withAnimation(.easeOut(duration: 0.2)) { activeGuide = .stemsDownload }
            }
        }
        .onChange(of: model.selectedMarkID) { _, id in
            guard canTriggerContextualGuide, id != nil, model.activePanePage == nil, !guideSeenMarkerDetail else { return }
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
            if AppModel.shouldShowFirstLaunchLanguagePrompt(
                promptSeen: languagePromptSeen, libraryTourSeen: libraryTourSeen,
                spotlightTourSeen: spotlightTourSeen, hasExistingProjects: !Paths.listProjects().isEmpty,
                isDebugRun: AppModel.debugRun, isRunningTests: AppModel.underTest
            ) {
                model.showFirstLaunchLanguageSheet = true
            }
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
                librarySpotlightStep = .importSong
            }
        }
    }
}
