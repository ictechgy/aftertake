import Foundation
import XCTest
@testable import AfterTake
#if canImport(Sparkle)
import Sparkle
#endif

/// Sparkle 2 starts only in a release build that carries an https appcast feed and a real 32-byte EdDSA key; every
/// other build (a source `.dev` build, a debug or screenshot run, a test run, a placeholder key) falls back to the
/// releases page and never talks to a feed.
final class SparkleUpdaterTests: XCTestCase {
    /// Base64 of bytes 1...32: well-formed, not a placeholder (a test value, not anyone's key).
    private let key = "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA="
    private let feed = "https://github.com/ictechgy/aftertake/releases/latest/download/appcast.xml"

    private func configured(_ info: [String: Any]?, id: String? = "com.coden.AfterTake", debug: Bool = false,
                            tests: Bool = false, env: [String: String] = [:]) -> Bool {
        AppUpdater.isConfigured(infoDictionary: info, bundleIdentifier: id, isDebugRun: debug,
                                isRunningTests: tests, environment: env)
    }

    func testAReleaseBundleWithFeedAndKeyStartsSparkle() {
        XCTAssertTrue(configured(["SUFeedURL": feed, "SUPublicEDKey": key]))
        XCTAssertTrue(configured(["SUFeedURL": " \(feed) ", "SUPublicEDKey": "\(key)\n"]), "plist whitespace")
    }

    func testTestsDebugRunsAndMissingKeysNeverStartIt() {
        let info: [String: Any] = ["SUFeedURL": feed, "SUPublicEDKey": key]
        XCTAssertFalse(configured(info, tests: true))
        XCTAssertFalse(configured(info, debug: true))
        XCTAssertFalse(configured(nil))
        XCTAssertFalse(configured([:]))
        XCTAssertFalse(configured(["SUFeedURL": feed]))
        XCTAssertFalse(configured(["SUPublicEDKey": key]))
        XCTAssertFalse(configured(info, id: nil))
        XCTAssertFalse(configured(info, id: "  "))
    }

    func testOnlyAnHTTPSFeedIsAccepted() {
        for bad in ["http://example.com/appcast.xml", "file:///tmp/appcast.xml", "", "appcast.xml",
                    "https://", "$(SPARKLE_FEED_URL)", "ftp://example.com/appcast.xml"] {
            XCTAssertFalse(configured(["SUFeedURL": bad, "SUPublicEDKey": key]), bad)
        }
        XCTAssertFalse(configured(["SUFeedURL": 42, "SUPublicEDKey": key]), "not a string")
    }

    func testTheKeyMustBeBase64ForExactly32BytesAndNotAPlaceholder() {
        let bad = [
            "",
            "PLACEHOLDER",
            "$(SPARKLE_PUBLIC_KEY)",
            "pfIShU4dEXqPd5ObYNfDBiQWcXozk7estwzTnF9BamQ=",                // Sparkle's documentation example
            String(repeating: "A", count: 43) + "=",                     // 32 zero bytes
            "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHw==",               // 31 bytes
            "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyAh",               // 33 bytes
            "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHy-=",               // URL-safe alphabet
            "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA",                // unpadded
        ]
        for k in bad {
            XCTAssertFalse(AppUpdater.isValidPublicEDKey(k), k)
            XCTAssertFalse(configured(["SUFeedURL": feed, "SUPublicEDKey": k]), k)
        }
        XCTAssertTrue(AppUpdater.isValidPublicEDKey(key))
        XCTAssertFalse(configured(["SUFeedURL": feed, "SUPublicEDKey": 7]), "not a string")
    }

    func testSourceBuildsStayOffUnlessAllowedForTesting() {
        let info: [String: Any] = ["SUFeedURL": feed, "SUPublicEDKey": key]
        XCTAssertFalse(configured(info, id: "com.coden.AfterTake.dev"))
        XCTAssertFalse(configured(info, id: "com.coden.AfterTake.DEV"))
        XCTAssertFalse(configured(info, id: "com.coden.AfterTake.dev", env: ["AFTERTAKE_SPARKLE_ALLOW_DEV": "true"]))
        XCTAssertTrue(configured(info, id: "com.coden.AfterTake.dev", env: ["AFTERTAKE_SPARKLE_ALLOW_DEV": "1"]))
        XCTAssertTrue(configured(info, id: "com.coden.AfterTake.developer"), "only the .dev suffix is a source build")
    }

    /// Under XCTest the real updater never starts, whatever the test bundle's Info.plist says: 업데이트 확인… is the
    /// releases page, always available.
    @MainActor
    func testTheAppsUpdaterStaysOffUnderTests() {
        let updater = AppUpdater()
        XCTAssertFalse(updater.isConfigured)
        XCTAssertTrue(updater.canCheckForUpdates)
        let forced = AppUpdater(bundle: .main, isDebugRun: false, isRunningTests: true,
                                environment: ["AFTERTAKE_SPARKLE_ALLOW_DEV": "1"])
        XCTAssertFalse(forced.isConfigured)
    }

    /// The build script writes these keys only together with a valid key; the app's own check agrees with it.
    func testBuildScriptAndAppAgreeOnTheKeyShape() throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/build-app.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        for needle in ["AFTERTAKE_SPARKLE_FEED_URL", "AFTERTAKE_SPARKLE_PUBLIC_KEY", "SUFeedURL", "SUPublicEDKey",
                       "SUEnableSystemProfile", "SUScheduledCheckInterval", "@executable_path/../Frameworks"] {
            XCTAssertTrue(text.contains(needle), needle)
        }
    }

    func testFormattedVersionLabelAddsVPrefixOnlyWhenNeeded() {
        XCTAssertEqual(AppUpdater.formattedVersionLabel("0.2.0"), "v0.2.0")
        XCTAssertEqual(AppUpdater.formattedVersionLabel(" 0.2.0\n"), "v0.2.0")
        XCTAssertEqual(AppUpdater.formattedVersionLabel("v0.2.0"), "v0.2.0")
        XCTAssertEqual(AppUpdater.formattedVersionLabel("V1.0"), "V1.0")
        XCTAssertEqual(AppUpdater.formattedVersionLabel("   "), "")
    }

    @MainActor
    func testGentleUpdateBadgeStateTransitions() {
        let updater = AppUpdater()
        XCTAssertNil(updater.availableUpdate)
        XCTAssertNil(updater.visibleUpdateBadge)

        updater.noteScheduledUpdateFound(displayVersion: "0.2.0", buildVersion: "5")
        XCTAssertEqual(updater.availableUpdate, .init(displayVersion: "0.2.0", buildVersion: "5"))
        XCTAssertEqual(updater.visibleUpdateBadge, .init(displayVersion: "0.2.0", buildVersion: "5"))

        updater.noteScheduledUpdateFound(displayVersion: "  ", buildVersion: "6")
        XCTAssertEqual(updater.availableUpdate, .init(displayVersion: "6", buildVersion: "6"))

        updater.noteScheduledUpdateFound(displayVersion: "0.2.0", buildVersion: "5")
        updater.dismissUpdateBadge()
        XCTAssertNil(updater.visibleUpdateBadge)

        // Same display version and build stays dismissed; a newer build of the same version re-shows the badge.
        updater.noteScheduledUpdateFound(displayVersion: "0.2.0", buildVersion: "5")
        XCTAssertNil(updater.visibleUpdateBadge)

        updater.noteScheduledUpdateFound(displayVersion: "0.2.0", buildVersion: "6")
        XCTAssertEqual(updater.visibleUpdateBadge, .init(displayVersion: "0.2.0", buildVersion: "6"))

        updater.noteScheduledUpdateFound(displayVersion: "0.3.0", buildVersion: "7")
        XCTAssertEqual(updater.visibleUpdateBadge, .init(displayVersion: "0.3.0", buildVersion: "7"))

        updater.clearAvailableUpdate()
        XCTAssertNil(updater.availableUpdate)
        XCTAssertNil(updater.visibleUpdateBadge)
    }

    #if canImport(Sparkle)
    @MainActor
    func testUserDriverDelegateEnablesGentleScheduledReminders() {
        let delegate = AppUpdater.UserDriverDelegate()
        XCTAssertTrue(delegate.supportsGentleScheduledUpdateReminders)
        XCTAssertFalse(delegate.standardUserDriverShouldHandleShowingScheduledUpdate(
            SUAppcastItem.empty(),
            andInImmediateFocus: true
        ))
    }
    #endif
}
