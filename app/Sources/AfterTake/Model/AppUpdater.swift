import AppKit
import Combine
import Foundation
import SwiftUI
#if canImport(Sparkle)
import Sparkle
#endif

/// 업데이트 확인…: Sparkle 2 (MIT) in a release build that carries an https appcast feed (`SUFeedURL`) and the
/// EdDSA public key its updates are signed with (`SUPublicEDKey`); both are written into Info.plist by
/// `scripts/build-app.sh` only when `AFTERTAKE_SPARKLE_FEED_URL` and `AFTERTAKE_SPARKLE_PUBLIC_KEY` are given.
/// Anything else (a source build, a debug or screenshot run, a test run, a missing or placeholder key) never starts
/// Sparkle: 업데이트 확인… then opens the releases page in the browser, as before. Sparkle's check sends no system
/// profile (`SUEnableSystemProfile` false); 설정 → 업데이트 turns the daily automatic check off. Scheduled
/// background checks use Sparkle's gentle reminders (`SPUStandardUserDriverDelegate`), showing a quiet
/// bottom-right badge (`UpdateAvailableBadge`) instead of popping a modal alert while the user works.
@MainActor
final class AppUpdater: ObservableObject {
    struct AvailableUpdate: Equatable, Sendable {
        let displayVersion: String
        let buildVersion: String
    }

    /// Whether the menu item and the 설정 button can start a check now (Sparkle says no while a check is running).
    @Published private(set) var canCheckForUpdates = true
    /// A scheduled update waiting for the user's attention (cleared once Sparkle takes focus or finishes the session).
    @Published private(set) var availableUpdate: AvailableUpdate?
    /// Specific update (display + build version) dismissed with × so a newer build of the same version still shows.
    @Published private(set) var dismissedUpdate: AvailableUpdate?
    /// The badge to show at the bottom-right, or nil when there is no update or this exact build was dismissed.
    var visibleUpdateBadge: AvailableUpdate? {
        guard let update = availableUpdate, dismissedUpdate != update else { return nil }
        return update
    }
    /// Sparkle's own saved setting (its user defaults); only meaningful when `isConfigured`.
    @Published var automaticallyChecksForUpdates = false {
        didSet {
            #if canImport(Sparkle)
            guard let updater = controller?.updater,
                  updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates else { return }
            updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
            #endif
        }
    }
    /// True when Sparkle was started for this run (see `isConfigured(infoDictionary:...)`).
    let isConfigured: Bool

    #if canImport(Sparkle)
    final class UserDriverDelegate: NSObject, SPUStandardUserDriverDelegate {
        weak var owner: AppUpdater?

        var supportsGentleScheduledUpdateReminders: Bool { true }

        func standardUserDriverShouldHandleShowingScheduledUpdate(
            _ update: SUAppcastItem,
            andInImmediateFocus immediateFocus: Bool
        ) -> Bool {
            false
        }

        func standardUserDriverWillHandleShowingUpdate(
            _ handleShowingUpdate: Bool,
            forUpdate update: SUAppcastItem,
            state: SPUUserUpdateState
        ) {
            guard !handleShowingUpdate else { return }
            let display = update.displayVersionString
            let build = update.versionString
            onMain { [weak self] in
                self?.owner?.noteScheduledUpdateFound(displayVersion: display, buildVersion: build)
            }
        }

        func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
            onMain { [weak self] in
                self?.owner?.clearAvailableUpdate()
            }
        }

        func standardUserDriverWillFinishUpdateSession() {
            onMain { [weak self] in
                self?.owner?.clearAvailableUpdate()
            }
        }

        private func onMain(_ work: @escaping @MainActor () -> Void) {
            if Thread.isMainThread {
                MainActor.assumeIsolated(work)
            } else {
                DispatchQueue.main.async {
                    work()
                }
            }
        }
    }

    private var controller: SPUStandardUpdaterController?
    private var userDriverDelegate: UserDriverDelegate?
    private var cancellables: Set<AnyCancellable> = []
    #endif

    convenience init() {
        self.init(bundle: .main, isDebugRun: AppModel.debugRun, isRunningTests: AppModel.underTest,
                  environment: ProcessInfo.processInfo.environment)
    }

    init(bundle: Bundle, isDebugRun: Bool, isRunningTests: Bool, environment: [String: String]) {
        #if canImport(Sparkle)
        let configured = Self.isConfigured(infoDictionary: bundle.infoDictionary,
                                           bundleIdentifier: bundle.bundleIdentifier,
                                           isDebugRun: isDebugRun,
                                           isRunningTests: isRunningTests,
                                           environment: environment)
        isConfigured = configured
        guard configured else { return }
        let driverDelegate = UserDriverDelegate()
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil,
                                                      userDriverDelegate: driverDelegate)
        self.userDriverDelegate = driverDelegate
        self.controller = controller
        driverDelegate.owner = self
        automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
        controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in self?.canCheckForUpdates = value }
            .store(in: &cancellables)
        controller.updater.publisher(for: \.automaticallyChecksForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self, self.automaticallyChecksForUpdates != value else { return }
                self.automaticallyChecksForUpdates = value
            }
            .store(in: &cancellables)
        controller.startUpdater()
        #else
        isConfigured = false
        #endif
    }

    /// Record a scheduled update reported by Sparkle's gentle reminder delegate. A newer version or build clears any
    /// earlier dismissal so it surfaces again.
    func noteScheduledUpdateFound(displayVersion: String, buildVersion: String) {
        let trimmedDisplay = displayVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBuild = buildVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = trimmedDisplay.isEmpty ? trimmedBuild : trimmedDisplay
        let update = AvailableUpdate(displayVersion: display, buildVersion: trimmedBuild)
        availableUpdate = update
        if dismissedUpdate != update {
            dismissedUpdate = nil
        }
    }

    /// Hide the badge for this exact update until a newer version or build is announced.
    func dismissUpdateBadge() {
        dismissedUpdate = availableUpdate
    }

    /// Clear the pending update badge once Sparkle has received attention or finished the update session.
    func clearAvailableUpdate() {
        availableUpdate = nil
    }

    /// Format a version string for display on the update badge (`"0.2.0"` → `"v0.2.0"`, `"v0.2.0"` stays as-is).
    nonisolated static func formattedVersionLabel(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") { return trimmed }
        return "v\(trimmed)"
    }

    /// The menu item and the 설정 button: Sparkle's check (with its own window) when configured, else the releases page.
    func checkForUpdates() {
        #if canImport(Sparkle)
        if let controller {
            controller.checkForUpdates(nil)
            return
        }
        #endif
        NSWorkspace.shared.open(AppLinks.releases)
    }

    /// Environment switch that lets a `.dev` source build talk to a feed (for testing the update path only).
    nonisolated static let allowDevEnvironmentKey = "AFTERTAKE_SPARKLE_ALLOW_DEV"

    /// Whether Sparkle may start: not under XCTest, not a debug/screenshot run, an https `SUFeedURL` with a host,
    /// an `SUPublicEDKey` that is Base64 for exactly 32 bytes and not a known placeholder, and a bundle ID that is not
    /// a source build's `.dev` one (unless `AFTERTAKE_SPARKLE_ALLOW_DEV=1`). Pure, so tests can walk every case.
    nonisolated static func isConfigured(infoDictionary: [String: Any]?,
                                         bundleIdentifier: String?,
                                         isDebugRun: Bool,
                                         isRunningTests: Bool,
                                         environment: [String: String] = [:]) -> Bool {
        if isRunningTests || isDebugRun { return false }
        guard let info = infoDictionary,
              let feed = info["SUFeedURL"] as? String,
              isAcceptableFeedURL(feed),
              let key = info["SUPublicEDKey"] as? String,
              isValidPublicEDKey(key) else { return false }
        guard let bundleID = bundleIdentifier?.trimmingCharacters(in: .whitespaces), !bundleID.isEmpty else {
            return false
        }
        if bundleID.lowercased().hasSuffix(".dev"), environment[allowDevEnvironmentKey] != "1" { return false }
        return true
    }

    /// An https URL with a host; anything else (http, file, an unexpanded `$(...)` build setting) is refused.
    nonisolated static func isAcceptableFeedURL(_ string: String) -> Bool {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains("$("), let url = URL(string: s),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else { return false }
        return true
    }

    /// Keys from Sparkle's documentation and obvious stand-ins; a bundle carrying one of these was never given the
    /// real key, so it must not pretend to verify updates.
    nonisolated static let placeholderPublicEDKeys: Set<String> = [
        "pfIShU4dEXqPd5ObYNfDBiQWcXozk7estwzTnF9BamQ=",
    ]

    /// Base64 (standard alphabet, padded) for exactly 32 bytes, not a documented placeholder, and not a single byte
    /// repeated (all zeros and the like).
    nonisolated static func isValidPublicEDKey(_ string: String) -> Bool {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count == 44, !placeholderPublicEDKeys.contains(s),
              s.range(of: "^[A-Za-z0-9+/]{43}=$", options: .regularExpression) != nil,
              let data = Data(base64Encoded: s), data.count == 32 else { return false }
        return Set(data).count > 1
    }
}

/// 업데이트 확인… in the app menu (after 'AfterTake에 관하여') and in 도움말; observes the updater so the item greys
/// out while Sparkle is busy.
struct CheckForUpdatesButton: View {
    @ObservedObject var updater: AppUpdater
    var body: some View {
        Button("업데이트 확인…") { updater.checkForUpdates() }
            .disabled(!updater.canCheckForUpdates)
    }
}
