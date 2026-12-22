import Foundation
import XCTest
@testable import AfterTake

/// 언어: the choice is saved with this app's AppleLanguages (never mid-session), the engine's AFTERTAKE_LANG follows
/// it, and the first-launch sheet comes up only on a genuine first launch. Every test uses its own UserDefaults suite:
/// UserDefaults.standard is never written.
final class LanguageTests: XCTestCase {
    private var suiteName = ""

    private func suite() -> UserDefaults {
        suiteName = "aftertake-language-tests-\(UUID().uuidString)"
        let name = suiteName
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testSavingSyncsAppleLanguagesAndSystemRemovesIt() {
        let d = suite()
        func ownAppleLanguages() -> [String]? { d.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String] }
        AppLanguage.save(.ja, to: d)
        XCTAssertEqual(d.string(forKey: "appLanguage"), "ja")
        XCTAssertEqual(ownAppleLanguages(), ["ja"])
        XCTAssertEqual(AppLanguage.load(from: d, perAppLanguages: nil), .ja)
        AppLanguage.save(.zhHans, to: d)
        XCTAssertEqual(ownAppleLanguages(), ["zh-Hans"])
        XCTAssertEqual(AppLanguage.load(from: d, perAppLanguages: nil), .zhHans)
        AppLanguage.save(.system, to: d)
        XCTAssertEqual(d.string(forKey: "appLanguage"), "system")
        XCTAssertNil(ownAppleLanguages(), "the app's own override is gone: macOS's list applies again")
        XCTAssertEqual(AppLanguage.load(from: d, perAppLanguages: nil), .system)
    }

    func testLoadingWithoutAChoice() {
        let d = suite()
        XCTAssertEqual(AppLanguage.load(from: d, perAppLanguages: nil), .system)
        // a per-app language set in System Settings counts as that language
        XCTAssertEqual(AppLanguage.load(from: d, perAppLanguages: ["ja-JP"]), .ja)
        XCTAssertEqual(AppLanguage.load(from: d, perAppLanguages: ["fr-FR"]), .system)
        d.set("klingon", forKey: "appLanguage")
        XCTAssertEqual(AppLanguage.load(from: d, perAppLanguages: ["ja"]), .system, "a saved choice wins, even unreadable")
    }

    func testNativeNamesStayInTheirOwnScript() {
        XCTAssertEqual(AppLanguage.ko.nativeName, "한국어")
        XCTAssertEqual(AppLanguage.en.nativeName, "English")
        XCTAssertEqual(AppLanguage.ja.nativeName, "日本語")
        XCTAssertEqual(AppLanguage.zhHans.nativeName, "简体中文")
        XCTAssertEqual(AppLanguage.allCases.map(\.rawValue), ["system", "ko", "en", "ja", "zh-Hans"])
        XCTAssertEqual(AppLanguage(code: "zh-Hans-CN"), .zhHans)
        XCTAssertNil(AppLanguage(code: "zh-Hant-TW"))
    }

    func testResolvedBundleLanguage() {
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: ["zh-Hans-CN"]), "zh-Hans")
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: ["zh_Hans"]), "zh-Hans")
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: ["zh-CN"]), "zh-Hans")
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: ["en-US"]), "en")
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: ["ja"]), "ja")
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: ["ko-KR", "en"]), "ko")
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: []), "ko")
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: ["fr"]), "en")
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: ["zh-Hant-TW"]), "en")
        XCTAssertEqual(AppLanguage.systemResolvedCode(preferredLanguages: ["fr-FR", "ja-JP"]), "ja")
        XCTAssertEqual(AppLanguage.systemResolvedCode(preferredLanguages: ["zh-Hant-TW", "ko-KR"]), "ko")
        XCTAssertEqual(AppLanguage.systemResolvedCode(preferredLanguages: ["fr"]), "en")
        XCTAssertEqual(AppLanguage.systemResolvedCode(preferredLanguages: []), "en")
    }

    /// contract/cases/language-resolution.json: the Windows app runs the same cases (UiLogicTests.cs), so a system
    /// language gives the same app language on both.
    func testLanguageContract() throws {
        struct Contract: Decodable {
            struct Fallback: Decodable { var unsupported: String; var none: String }
            struct One: Decodable { var id: String; var language: String? }
            struct Several: Decodable { var languages: [String]; var language: String }
            var supported: [String]
            var fallback: Fallback
            var identifiers: [One]
            var preferred_lists: [Several]
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("contract/cases/language-resolution.json")
        let contract = try JSONDecoder().decode(Contract.self, from: Data(contentsOf: url))
        XCTAssertEqual(contract.supported, AppLanguage.supportedCodes)
        XCTAssertEqual(contract.supported, AppLanguage.explicitCases.map(\.rawValue))
        XCTAssertEqual(contract.fallback.unsupported, AppLanguage.fallbackCode)
        XCTAssertGreaterThan(contract.identifiers.count, 20)
        XCTAssertGreaterThan(contract.preferred_lists.count, 3)
        for one in contract.identifiers {
            XCTAssertEqual(AppLanguage.supportedCode(for: one.id), one.language, "'\(one.id)'")
            XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: [one.id]),
                           one.language ?? contract.fallback.unsupported, "'\(one.id)'")
        }
        XCTAssertEqual(AppLanguage.resolvedBundleLanguage(preferredLocalizations: []), contract.fallback.none)
        for several in contract.preferred_lists {
            XCTAssertEqual(AppLanguage.systemResolvedCode(preferredLanguages: several.languages), several.language,
                           "\(several.languages)")
        }
    }

    func testEffectiveCodeAndRelaunch() {
        XCTAssertEqual(AppLanguage.effectiveCode(saved: .ja, bundlePreferred: "ko"), "ja")
        XCTAssertEqual(AppLanguage.effectiveCode(saved: .system, bundlePreferred: "zh-Hans"), "zh-Hans")
        XCTAssertEqual(AppLanguage.effectiveCode(saved: .system, bundlePreferred: "en-GB"), "en")
        XCTAssertFalse(AppLanguage.needsRelaunch(target: .ko, currentBundleCode: "ko", systemPreferredLanguages: ["en"]))
        XCTAssertTrue(AppLanguage.needsRelaunch(target: .en, currentBundleCode: "ko", systemPreferredLanguages: ["ko"]))
        XCTAssertFalse(AppLanguage.needsRelaunch(target: .system, currentBundleCode: "ko", systemPreferredLanguages: ["ko-KR"]))
        XCTAssertTrue(AppLanguage.needsRelaunch(target: .system, currentBundleCode: "ja",
                                                systemPreferredLanguages: ["ko-KR", "en"]))
        XCTAssertFalse(AppLanguage.needsRelaunch(target: .zhHans, currentBundleCode: "zh-Hans-CN", systemPreferredLanguages: []))
    }

    func testEngineLanguageFollowsTheChoice() {
        let projects = FileManager.default.temporaryDirectory
        XCTAssertEqual(Paths.engineEnvironment(base: [:], bundled: false, projectsRoot: projects,
                                               appLanguage: .ja, bundlePreferred: "ko")["AFTERTAKE_LANG"], "ja")
        XCTAssertEqual(Paths.engineEnvironment(base: [:], bundled: true, projectsRoot: projects,
                                               appLanguage: .system, bundlePreferred: "zh-Hans")["AFTERTAKE_LANG"], "zh-Hans")
        XCTAssertEqual(Paths.engineEnvironment(base: [:], bundled: false, projectsRoot: projects,
                                               appLanguage: .system, bundlePreferred: "en-US")["AFTERTAKE_LANG"], "en")
        // under XCTest the saved choice reads as .system: the bundle's language
        let fallback = Paths.engineEnvironment(base: [:], bundled: false, projectsRoot: projects)["AFTERTAKE_LANG"]
        XCTAssertEqual(fallback, AppLanguage.resolvedBundleLanguage(preferredLocalizations: Bundle.main.preferredLocalizations))
    }

    func testFirstLaunchPromptOnlyOnAGenuineFirstLaunch() {
        func show(seen: Bool = false, library: Bool = false, spotlight: Bool = false, projects: Bool = false,
                  debug: Bool = false, tests: Bool = false) -> Bool {
            AppModel.shouldShowFirstLaunchLanguagePrompt(promptSeen: seen, libraryTourSeen: library,
                                                         spotlightTourSeen: spotlight, hasExistingProjects: projects,
                                                         isDebugRun: debug, isRunningTests: tests)
        }
        XCTAssertTrue(show())
        XCTAssertFalse(show(seen: true))
        XCTAssertFalse(show(library: true), "someone who has used the app before")
        XCTAssertFalse(show(spotlight: true))
        XCTAssertFalse(show(projects: true))
        XCTAssertFalse(show(debug: true))
        XCTAssertFalse(show(tests: true))
    }

    @MainActor
    func testLanguageSheetAndAlertHoldTheToursAndKeys() {
        let model = AppModel()
        XCTAssertFalse(model.anyModalOrAlertOpen)
        model.showFirstLaunchLanguageSheet = true
        XCTAssertTrue(model.anyModalOrAlertOpen)
        model.showFirstLaunchLanguageSheet = false
        model.showLanguageRelaunchAlert = true
        XCTAssertTrue(model.anyModalOrAlertOpen)
        model.showLanguageRelaunchAlert = false
        XCTAssertFalse(model.anyModalOrAlertOpen)
    }

    /// Under XCTest a choice is kept on the model only: nothing is written to the real defaults, no alert comes up
    /// and the app never reopens.
    @MainActor
    func testChoosingUnderTestsWritesNothingAndNeverRelaunches() {
        let standard = UserDefaults.standard
        let before = (standard.object(forKey: "appLanguage") as? String, AppLanguage.perAppLanguages())
        let model = AppModel()
        XCTAssertEqual(model.appLanguage, .system)
        let other: AppLanguage = AppLanguage.active == "en" ? .ko : .en
        model.chooseLanguage(other)
        XCTAssertEqual(model.appLanguage, other)
        XCTAssertTrue(model.languageRelaunchNeeded)
        XCTAssertFalse(model.showLanguageRelaunchAlert, "no reopening under tests")
        XCTAssertFalse(model.relaunchForLanguageChange())
        XCTAssertEqual(standard.object(forKey: "appLanguage") as? String, before.0)
        XCTAssertEqual(AppLanguage.perAppLanguages(), before.1)
        // the language already on screen needs nothing
        model.chooseLanguage(AppLanguage(code: AppLanguage.active) ?? .ko)
        XCTAssertFalse(model.languageRelaunchNeeded)
        // the first-launch sheet: the language on screen closes it without reopening
        model.showFirstLaunchLanguageSheet = true
        XCTAssertFalse(model.finishFirstLaunchLanguage(AppLanguage(code: AppLanguage.active) ?? .ko))
        XCTAssertFalse(model.showFirstLaunchLanguageSheet)
    }

    func testRelaunchIsBlockedWhileRecordingOrAlreadyRelaunching() {
        XCTAssertNil(AppModel.relaunchBlockReason(recordingBusy: false, relaunchInProgress: false))
        let recordingMsg = AppModel.relaunchBlockReason(recordingBusy: true, relaunchInProgress: false)
        XCTAssertNotNil(recordingMsg)
        XCTAssertFalse(recordingMsg?.isEmpty ?? true)
        XCTAssertEqual(AppModel.relaunchBlockReason(recordingBusy: false, relaunchInProgress: true), "")
        XCTAssertEqual(AppModel.relaunchBlockReason(recordingBusy: true, relaunchInProgress: true), "")
    }
}
