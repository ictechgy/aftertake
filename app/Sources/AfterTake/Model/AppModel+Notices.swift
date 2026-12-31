import Foundation

/// Which 비트 만들기 (베타) notice is up: before making a new beat (계속하기 / 취소), or on entering the beat screen (확인).
enum BeatBetaPrompt: Equatable, Sendable {
    case newBeat
    case entered
}

/// Tracks whether the one-time welcome thank-you alert should fire right after the initial Library onboarding tour.
nonisolated enum WelcomeThankYouPolicy {
    static let pendingDefaultsKey = "welcomeThankYouPending"
    static let seenDefaultsKey = "welcomeThankYouSeen"

    static func shouldArm(
        showingFirstLaunchLanguage: Bool,
        hasPriorReleaseNotesVersion: Bool,
        alreadySeen: Bool,
        isDebugRun: Bool,
        isRunningTests: Bool,
        isScriptedRun: Bool
    ) -> Bool {
        showingFirstLaunchLanguage && !hasPriorReleaseNotesVersion && !alreadySeen
            && !isDebugRun && !isRunningTests && !isScriptedRun
    }

    static func shouldPresentAfterLibraryTour(
        pending: Bool,
        alreadySeen: Bool,
        isReplay: Bool,
        isDebugRun: Bool,
        isRunningTests: Bool,
        isScriptedRun: Bool
    ) -> Bool {
        pending && !alreadySeen && !isReplay && !isDebugRun && !isRunningTests && !isScriptedRun
    }
}

/// Tracks whether the one-time speech bubble pointing to the top-right feedback button should show.
nonisolated enum FeedbackTipPolicy {
    static let seenDefaultsKey = "feedbackTipSeen"

    static func shouldShow(
        alreadySeen: Bool,
        anyModalOrAlertOpen: Bool,
        keyCapturingOverlayOpen: Bool,
        isDropTargeted: Bool,
        pendingInitialTourOrWelcome: Bool,
        isDebugRun: Bool,
        isRunningTests: Bool,
        isScriptedRun: Bool,
        skipOnboardingEnv: Bool
    ) -> Bool {
        !alreadySeen && !anyModalOrAlertOpen && !keyCapturingOverlayOpen
            && !isDropTargeted && !pendingInitialTourOrWelcome
            && !isDebugRun && !isRunningTests && !isScriptedRun && !skipOnboardingEnv
    }
}

extension AppModel {
    /// A sheet, a confirmation dialog or an alert of the main window is up: the onboarding spotlights wait, and the
    /// timeline's keys (Space, arrows) are not taken from it.
    var anyModalOrAlertOpen: Bool {
        showSetupGuide || showReleaseChecklist || showSaveSheet || showShortcuts
            || showLinkSheet || showingImportStemsSheet || showingCustomStemRunnersSheet
            || showNoticesSheet || showReleaseNotesSheet || showFeedbackSheet || showWelcomeThankYouAlert
            || showHelpSheet || vocalRetakeMark != nil
            || pendingStemAction != nil || showBeatBetaAlert || showLinkComingSoonAlert
            || showFirstLaunchLanguageSheet || showLanguageRelaunchAlert
            || pendingDeleteMarksPrompt != nil
    }

    // MARK: notices before features that are not finished (beat beta, iPhone link)

    /// 새 비트… (⌘N, the start screen's buttons): the beta notice first; the name box only after 계속하기.
    func requestNewBeat() {
        guard beatBetaNoticesEnabled else {
            Panels.newBeat(self)
            return
        }
        beatBetaPrompt = .newBeat
        showBeatBetaAlert = true
    }

    /// 계속하기 on the new-beat notice: the name box, after the alert has closed. The beat that comes of it opens
    /// without the entry notice (it was just shown).
    func continueNewBeatAfterBetaNotice() {
        beatBetaPrompt = nil
        showBeatBetaAlert = false
        beatBetaSeenThisSession = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            Panels.newBeat(self, betaAcknowledged: true)
        }
    }

    func dismissBeatBetaNotice() {
        beatBetaPrompt = nil
        showBeatBetaAlert = false
    }

    /// The beat screen opened (an existing beat, 비트 편곡, 비트로 전부 보내기, a new beat): the beta notice with 확인,
    /// once per launch, and not for the beat made right after 계속하기 on the new-beat notice. The new-beat notice
    /// itself (`requestNewBeat`) still comes every time.
    func noteBeatScreenOpened(betaNotice: Bool) {
        guard beatBetaNoticesEnabled, betaNotice, !beatBetaSeenThisSession else { return }
        beatBetaSeenThisSession = true
        beatBetaPrompt = .entered
        showBeatBetaAlert = true
    }

    /// 휴대폰 앱 연결 (the ⋯ menu, 도움말 → iPhone 연결): not offered yet, so a 준비 중 notice. LinkSheet stays for later.
    func openPhoneLink() {
        showLinkComingSoonAlert = true
    }

    func presentReleaseNotes(fromUpdate: Bool = false) {
        releaseNotesOpenedFromUpdate = fromUpdate
        showReleaseNotesSheet = true
    }

    @discardableResult
    func evaluateLaunchReleaseNotes(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        defaults: UserDefaults = .standard,
        hasExistingUserHistory: Bool,
        isShowingFirstLaunchLanguage: Bool,
        isDebugRun: Bool = AppModel.debugRun,
        isRunningTests: Bool = AppModel.underTest,
        isScriptedRun: Bool = ProcessInfo.processInfo.environment["AFTERTAKE_SCRIPT"] != nil
    ) -> ReleaseNotesCatalog.LaunchDecision {
        let current = ReleaseNotesCatalog.currentBundleVersion(infoDictionary)
        let lastSeen = defaults.string(forKey: ReleaseNotesCatalog.lastSeenDefaultsKey)
        let decision = ReleaseNotesCatalog.evaluateLaunch(
            currentVersion: current,
            lastSeenVersion: lastSeen,
            hasExistingUserHistory: hasExistingUserHistory,
            isShowingFirstLaunchLanguage: isShowingFirstLaunchLanguage,
            isDebugRun: isDebugRun,
            isRunningTests: isRunningTests,
            isScriptedRun: isScriptedRun
        )
        switch decision {
        case .none:
            break
        case .recordSilently(let version):
            defaults.set(version, forKey: ReleaseNotesCatalog.lastSeenDefaultsKey)
        case .presentAndRecord(let version):
            defaults.set(version, forKey: ReleaseNotesCatalog.lastSeenDefaultsKey)
            presentReleaseNotes(fromUpdate: true)
        }
        return decision
    }
}
