import AppKit
import Foundation

/// The app's language: macOS's choice (`.system`) or one of the four the app is translated into. Saved under
/// `appLanguage` and mirrored into this app's own `AppleLanguages` (the per-app language macOS itself reads at launch),
/// so it takes effect the next time the app starts. It is never switched mid-session: `String(localized:)`, AppKit
/// views, the menus and Sparkle would stay in the old language.
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case ko
    case en
    case ja
    case zhHans = "zh-Hans"

    var id: String { rawValue }

    static let defaultsKey = "appLanguage"
    static let appleLanguagesKey = "AppleLanguages"
    /// The bundle's localizations, in the order the pickers list them.
    static let supportedCodes = ["ko", "en", "ja", "zh-Hans"]
    static let explicitCases: [AppLanguage] = [.ko, .en, .ja, .zhHans]
    /// CFBundleDevelopmentRegion: what macOS shows when none of the preferred languages is one of ours.
    static let fallbackCode = "en"

    init?(code: String) {
        guard let supported = Self.supportedCode(for: code), let lang = AppLanguage(rawValue: supported) else { return nil }
        self = lang
    }

    /// Each language in its own script, whatever language the app is showing; only "follow the system" is translated.
    var nativeName: String {
        switch self {
        case .system: return String(localized: "시스템 설정 따르기")
        case .ko: return "한국어"
        case .en: return "English"
        case .ja: return "日本語"
        case .zhHans: return "简体中文"
        }
    }

    /// `ko-KR` -> `ko`, `en-GB` -> `en`, `ja_JP` -> `ja`, `zh-Hans-CN` / `zh-CN` / `zh` -> `zh-Hans`; traditional
    /// Chinese and every other language -> nil (the app has no such translation). A named script says more than the
    /// region: `zh-Hans-HK` is Simplified Chinese. The Windows app answers the same (`AppLanguages.OfSystem`):
    /// contract/cases/language-resolution.json.
    static func supportedCode(for identifier: String) -> String? {
        let id = identifier.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "-").lowercased()
        let parts = id.split(separator: "-").map(String.init)
        guard let first = parts.first else { return nil }
        switch first {
        case "ko": return "ko"
        case "en": return "en"
        case "ja": return "ja"
        case "zh":
            let rest = Set(parts.dropFirst())
            if rest.contains("hans") { return "zh-Hans" }
            return rest.isDisjoint(with: ["hant", "tw", "hk", "mo", "cht"]) ? "zh-Hans" : nil
        default: return nil
        }
    }

    /// The language `Bundle.main` is showing, from its `preferredLocalizations` (`zh-Hans-CN` -> `zh-Hans`). Korean
    /// when there is none (the source text is Korean), English for anything else.
    static func resolvedBundleLanguage(preferredLocalizations: [String]) -> String {
        guard let first = preferredLocalizations.first else { return "ko" }
        return supportedCode(for: first) ?? fallbackCode
    }

    /// The language macOS gives the app when it follows the system: the first preferred language the app has, else
    /// the development region (English), as `Bundle.preferredLocalizations` decides it.
    static func systemResolvedCode(preferredLanguages: [String]) -> String {
        for language in preferredLanguages {
            if let code = supportedCode(for: language) { return code }
        }
        return fallbackCode
    }

    /// The language the engine should write its messages in (`AFTERTAKE_LANG`): the chosen one, or the bundle's.
    static func effectiveCode(saved: AppLanguage, bundlePreferred: String) -> String {
        if saved != .system { return saved.rawValue }
        return resolvedBundleLanguage(preferredLocalizations: [bundlePreferred])
    }

    /// Whether `target` shows a different language from the one this run of the app is showing, so it needs the app
    /// opened again. `.system` is what macOS's own preferred languages give.
    static func needsRelaunch(target: AppLanguage, currentBundleCode: String, systemPreferredLanguages: [String]) -> Bool {
        let targetCode = target == .system
            ? systemResolvedCode(preferredLanguages: systemPreferredLanguages)
            : target.rawValue
        let current = supportedCode(for: currentBundleCode) ?? currentBundleCode
        return targetCode != current
    }

    /// The saved choice. With none, a per-app language set in System Settings (this app's own `AppleLanguages`, not
    /// the system-wide list) counts as that language, so the picker shows what the app is really using.
    static func load(from defaults: UserDefaults, perAppLanguages: [String]?) -> AppLanguage {
        if let raw = defaults.string(forKey: defaultsKey) { return AppLanguage(rawValue: raw) ?? .system }
        if let first = perAppLanguages?.first, let lang = AppLanguage(code: first) { return lang }
        return .system
    }

    /// This app's own `AppleLanguages` (its persistent domain only: `UserDefaults.standard` would also answer with the
    /// system-wide list).
    static func perAppLanguages(in defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier) -> [String]? {
        guard let domain else { return nil }
        return defaults.persistentDomain(forName: domain)?[appleLanguagesKey] as? [String]
    }

    /// macOS's own preferred languages (the global list, not this app's override).
    static var systemPreferredLanguages: [String] {
        if let global = CFPreferencesCopyAppValue(appleLanguagesKey as CFString, kCFPreferencesAnyApplication) as? [String],
           !global.isEmpty {
            return global
        }
        return Locale.preferredLanguages
    }

    /// The language this run of the app shows (fixed for the process).
    static let active: String = resolvedBundleLanguage(preferredLocalizations: Bundle.main.preferredLocalizations)

    /// Saves the choice and this app's `AppleLanguages`: removed for `.system` (macOS's list applies again), one
    /// language otherwise.
    static func save(_ language: AppLanguage, to defaults: UserDefaults) {
        defaults.set(language.rawValue, forKey: defaultsKey)
        if language == .system {
            defaults.removeObject(forKey: appleLanguagesKey)
        } else {
            defaults.set([language.rawValue], forKey: appleLanguagesKey)
        }
    }
}

extension AppModel {
    /// The chosen language is not the one on screen: the app has to be opened again to show it.
    var languageRelaunchNeeded: Bool {
        AppLanguage.needsRelaunch(target: appLanguage, currentBundleCode: AppLanguage.active,
                                  systemPreferredLanguages: AppLanguage.systemPreferredLanguages)
    }

    /// Running as AfterTake.app (not `swift run`), so a new copy can be opened in the chosen language.
    static var canRelaunchFromBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// Never under XCTest, a debug or screenshot run, or a scripted run (AFTERTAKE_SCRIPT).
    static var relaunchAllowed: Bool {
        !underTest && !debugRun && ProcessInfo.processInfo.environment["AFTERTAKE_SCRIPT"] == nil
    }

    /// 언어 from the start screen or the 보기 menu: saved at once; when it needs the app opened again, 언어를 변경할까요?
    func chooseLanguage(_ language: AppLanguage) {
        appLanguage = language
        guard languageRelaunchNeeded else { return }
        if Self.relaunchAllowed, Self.canRelaunchFromBundle {
            showLanguageRelaunchAlert = true
        } else {
            status = String(localized: "앱을 다시 열면 선택한 언어가 적용돼요.")
        }
    }

    /// Why a language-change relaunch cannot start right now, or nil when it is safe to proceed.
    /// An empty string suppresses duplicate launches without replacing the current status message.
    nonisolated static func relaunchBlockReason(recordingBusy: Bool, relaunchInProgress: Bool) -> String? {
        if relaunchInProgress { return "" }
        if recordingBusy { return String(localized: "녹음이 끝난 뒤에 앱을 다시 열어 주세요.") }
        return nil
    }

    /// 지금 다시 열기: saves every edit, opens a new copy of the app (it starts in the saved language) and quits this
    /// one through the usual `applicationShouldTerminate`. Whether a new copy is on its way.
    @discardableResult
    func relaunchForLanguageChange() -> Bool {
        guard Self.relaunchAllowed else { return false }
        if let reason = Self.relaunchBlockReason(recordingBusy: beat?.recordingBusy == true,
                                                 relaunchInProgress: languageRelaunchInProgress) {
            if !reason.isEmpty { status = reason }
            return false
        }
        guard Self.canRelaunchFromBundle else {
            status = String(localized: "앱을 다시 열면 선택한 언어가 적용돼요.")
            return false
        }
        // the new copy starts while this one is still closing: it must find every edit on disk
        guard flush() else {
            status = String(localized: "편집 내용을 저장하지 못해서 앱을 다시 열지 않았어요.")
            return false
        }
        languageRelaunchInProgress = true
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { [weak self] _, error in
            DispatchQueue.main.async {
                if error == nil {
                    NSApp.terminate(nil)
                } else {
                    self?.languageRelaunchInProgress = false
                    self?.status = String(localized: "앱을 다시 열지 못했어요. 직접 다시 열면 선택한 언어가 적용돼요.")
                }
            }
        }
        return true
    }

    /// The first-launch language sheet comes up only on a genuine first launch: never seen, no tour seen, no project
    /// yet, not a debug or test run.
    nonisolated static func shouldShowFirstLaunchLanguagePrompt(promptSeen: Bool, libraryTourSeen: Bool,
                                                                spotlightTourSeen: Bool, hasExistingProjects: Bool,
                                                                isDebugRun: Bool, isRunningTests: Bool) -> Bool {
        !promptSeen && !libraryTourSeen && !spotlightTourSeen && !hasExistingProjects && !isDebugRun && !isRunningTests
    }

    /// 시작하기 on the first-launch sheet. The language macOS would pick anyway stays "follow the system" (so a later
    /// change in System Settings still applies); another one is saved as the choice. Whether the app is reopening.
    @discardableResult
    func finishFirstLaunchLanguage(_ chosen: AppLanguage) -> Bool {
        let systemCode = AppLanguage.systemResolvedCode(preferredLanguages: AppLanguage.systemPreferredLanguages)
        appLanguage = chosen == .system || chosen.rawValue == systemCode ? .system : chosen
        showFirstLaunchLanguageSheet = false
        guard languageRelaunchNeeded else { return false }
        return relaunchForLanguageChange()
    }
}
