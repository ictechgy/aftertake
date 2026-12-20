import Foundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// The standalone Mac app (2026-12-20): the engine bundled in AfterTake.app runs without uv or the repo, projects live in
/// ~/AfterTake/Projects as the engine's own default says, the AI tools register the bundled launcher, settings carry
/// over from the earlier bundle IDs once; and the start screen's sort, the iPhone link and beat beta notices.
@MainActor
final class BundledEngineTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertake-bundled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        Paths.bundledEngineOverride = nil
        try? FileManager.default.removeItem(at: temp)
    }

    /// `<app>/Contents/Resources/engine` as scripts/bundle-mac-engine.py makes it: python/bin/python3 (executable),
    /// bundle-manifest.json, the MCP launcher.
    private func fakeBundledEngine(in folder: String = "AfterTake 한글.app/Contents/Resources",
                                   extra: String = "all-ml", executable: Bool = true) throws -> URL {
        let engine = temp.appendingPathComponent(folder, isDirectory: true).appendingPathComponent("engine", isDirectory: true)
        let bin = engine.appendingPathComponent("python/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let python = bin.appendingPathComponent("python3")
        try Data("#!/bin/sh\n".utf8).write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: python.path)
        let mcp = engine.appendingPathComponent("aftertake-mcp")
        try Data("#!/bin/sh\n".utf8).write(to: mcp)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mcp.path)
        try Data(#"{"target":"darwin-arm64","ml_extra":"\#(extra)"}"#.utf8)
            .write(to: engine.appendingPathComponent("bundle-manifest.json"))
        return engine
    }

    // MARK: the engine command

    func testTheBundledEngineRunsItsOwnPythonIsolatedAndDevelopmentRunsUV() throws {
        let engine = try fakeBundledEngine()
        let repoEngine = temp.appendingPathComponent("repo/engine")
        let bundled = try XCTUnwrap(Paths.engineCommand(engineDirectory: repoEngine, bundled: engine, uv: "/opt/uv"))
        XCTAssertTrue(bundled.isBundled)
        XCTAssertEqual(bundled.executableURL.path, engine.appendingPathComponent("python/bin/python3").path)
        XCTAssertEqual(bundled.arguments(["render", "/p q", "m1"]),
                       ["-I", "-X", "utf8", "-u", "-B", "-m", "aftertake_engine.cli", "render", "/p q", "m1"])
        XCTAssertEqual(bundled.displayPath, engine.path)

        let dev = try XCTUnwrap(Paths.engineCommand(engineDirectory: repoEngine, bundled: nil, uv: "/opt/my tools/uv"))
        XCTAssertFalse(dev.isBundled)
        XCTAssertEqual(dev.executableURL.path, "/opt/my tools/uv")
        XCTAssertEqual(dev.arguments(["beat-midi", "/b"]),
                       ["run", "--project", repoEngine.path, "aftertake-engine", "beat-midi", "/b"])
        XCTAssertEqual(dev, EngineCommand.development(uv: "/opt/my tools/uv", engineDirectory: repoEngine))
        // no bundle and no uv: nothing to run (the caller says uv is missing)
        XCTAssertNil(Paths.engineCommand(engineDirectory: repoEngine, bundled: nil, uv: nil))
        XCTAssertNotNil(Paths.engineCommand(engineDirectory: repoEngine, bundled: engine, uv: nil))
    }

    func testABundledEngineIsFoundOnlyWithItsPythonAndManifestAndNeverByItselfUnderTests() throws {
        // under XCTest the test host's bundle is never taken for the app's
        XCTAssertNil(Paths.bundledEngineDir)
        XCTAssertFalse(Paths.engineBundled)
        let engine = try fakeBundledEngine()
        Paths.bundledEngineOverride = engine
        XCTAssertEqual(Paths.bundledEngineDir, engine)
        XCTAssertTrue(Paths.engineBundled)
        XCTAssertTrue(Paths.engineReady)
        XCTAssertEqual(Paths.bundledMCPPath, engine.appendingPathComponent("aftertake-mcp").path)
        XCTAssertEqual(Paths.bundledMLExtra, "all-ml")
        let model = AppModel(engineDirectory: temp.appendingPathComponent("no-engine"))
        XCTAssertTrue(model.engineBundled && model.engineReady)
        XCTAssertEqual(model.engineCommand?.isBundled, true)

        try FileManager.default.removeItem(at: engine.appendingPathComponent("bundle-manifest.json"))
        XCTAssertNil(Paths.bundledEngineDir)                                 // no manifest: not a bundle
        let notExecutable = try fakeBundledEngine(in: "Other.app/Contents/Resources", executable: false)
        Paths.bundledEngineOverride = notExecutable
        XCTAssertNil(Paths.bundledEngineDir)
        Paths.bundledEngineOverride = nil
        model.refreshEnvironmentStatus(force: true)
        XCTAssertFalse(model.engineBundled)
    }

    func testABundledExtraCoversTheOneThisMacNeeds() {
        XCTAssertTrue(Paths.bundledExtra("all-ml", covers: "ml-mlx"))
        XCTAssertTrue(Paths.bundledExtra("all-ml", covers: "ml-onnx"))
        XCTAssertTrue(Paths.bundledExtra("ml-mlx", covers: "ml-mlx"))
        XCTAssertFalse(Paths.bundledExtra("ml-onnx", covers: "ml-mlx"))
        XCTAssertFalse(Paths.bundledExtra("none", covers: "ml-mlx"))
        XCTAssertFalse(Paths.bundledExtra(nil, covers: "ml-onnx"))
    }

    // MARK: the projects folder and the engine's environment

    func testProjectsGoToTheHomeFolderWithTheBundledEngineOrNoRepo() throws {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        let repo = URL(fileURLWithPath: "/src/songstudio", isDirectory: true)
        let engine = try fakeBundledEngine()
        let expectedHome = "/Users/someone/AfterTake/Projects"
        // the engine's _os.default_projects_dir(): <home>/AfterTake/Projects
        XCTAssertEqual(Paths.projectsRoot(environment: [:], bundledEngine: engine, developmentRepo: repo, home: home).path,
                       expectedHome)
        XCTAssertEqual(Paths.projectsRoot(environment: [:], bundledEngine: nil, developmentRepo: nil, home: home).path,
                       expectedHome)
        XCTAssertEqual(Paths.projectsRoot(environment: [:], bundledEngine: nil, developmentRepo: repo, home: home).path,
                       "/src/songstudio/projects")
        XCTAssertEqual(Paths.projectsRoot(environment: ["AFTERTAKE_PROJECTS": "/elsewhere/p"], bundledEngine: engine,
                                          developmentRepo: repo, home: home).path, "/elsewhere/p")
        XCTAssertEqual(Paths.projectsRoot(environment: ["AFTERTAKE_PROJECTS": ""], bundledEngine: engine,
                                          developmentRepo: repo, home: home).path, expectedHome)   // empty: unset
        // the test run itself sits in the repo: <repo>/projects, as before
        XCTAssertEqual(Paths.developmentRepoRoot.map { Paths.projectsRoot(environment: [:], bundledEngine: nil,
                                                                          developmentRepo: $0, home: home) },
                       Paths.developmentRepoRoot?.appendingPathComponent("projects"))
    }

    func testTheBundledEngineGetsTheAppsProjectsFolderAndNothingThatPointsPythonElsewhere() {
        let base = ["PATH": "/usr/bin", "PYTHONPATH": "/x", "PYTHONHOME": "/y", "VIRTUAL_ENV": "/v", "HOME": "/Users/a"]
        let projects = URL(fileURLWithPath: "/Users/a/AfterTake/Projects")
        let bundled = Paths.engineEnvironment(base: base, bundled: true, projectsRoot: projects)
        XCTAssertNil(bundled["PYTHONPATH"])
        XCTAssertNil(bundled["PYTHONHOME"])
        XCTAssertNil(bundled["VIRTUAL_ENV"])
        XCTAssertEqual(bundled["PYTHONUTF8"], "1")
        XCTAssertEqual(bundled["PYTHONNOUSERSITE"], "1")
        XCTAssertEqual(bundled["AFTERTAKE_PROJECTS"], projects.path)
        XCTAssertEqual(bundled["PYTHONUNBUFFERED"], "1")
        let dev = Paths.engineEnvironment(base: base, bundled: false, projectsRoot: projects)
        XCTAssertEqual(dev["VIRTUAL_ENV"], "/v")                             // development: as before
        XCTAssertNil(dev["AFTERTAKE_PROJECTS"])
    }

    // MARK: the AI tools' MCP registration

    func testTheMCPCommandNamesTheBundledLauncherQuotedForTheShell() {
        let plain = "/Applications/AfterTake.app/Contents/Resources/engine/aftertake-mcp"
        XCTAssertEqual(SetupGuideSheet.mcpServerCommand(bundledMCP: plain, uv: "uv", enginePath: "/e"), plain)
        let spaced = "/Users/a/My Apps/AfterTake 한글.app/Contents/Resources/engine/aftertake-mcp"
        XCTAssertEqual(SetupGuideSheet.mcpServerCommand(bundledMCP: spaced, uv: "uv", enginePath: "/e"), "'\(spaced)'")
        XCTAssertEqual(SetupGuideSheet.shellQuoted("/a/it's here/x"), #"'/a/it'\''s here/x'"#)
        XCTAssertEqual(SetupGuideSheet.registerCommand(tool: .claude, server: "'\(spaced)'"),
                       "claude mcp add -s user aftertake -- '\(spaced)'")
        XCTAssertEqual(SetupGuideSheet.registerCommand(tool: .antigravity, server: plain), "agy mcp add aftertake \(plain)")
        // development: uv run in the repo's engine folder, as before
        XCTAssertEqual(SetupGuideSheet.mcpServerCommand(bundledMCP: nil, uv: "/opt/my tools/uv", enginePath: "/x/engine"),
                       #""/opt/my tools/uv" run --project /x/engine aftertake-engine mcp"#)
    }

    // MARK: settings from the earlier bundle IDs

    func testSettingsCarryOverOnceFromBothEarlierBundleIDsNewestFirst() throws {
        let suite = "aftertake-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("dark", forKey: "appAppearance")                        // already set here: kept
        let domains: [String: [String: Any]] = [
            "local.aftertake.app": ["lastProject": "/p/new", "appAppearance": "light", "NSWindow Frame main": "x",
                                    "guideSeen.aiConnect": true],
            "local.songstudio.app": ["lastProject": "/p/old", "stemQuality": "best"],
        ]
        var asked: [String] = []
        let carried = AfterTakeApp.carryOverOldSettings(into: defaults, currentBundleID: "com.coden.AfterTake") {
            asked.append($0)
            return domains[$0]
        }
        XCTAssertEqual(carried, ["local.aftertake.app", "local.songstudio.app"])
        XCTAssertEqual(asked, ["local.aftertake.app", "local.songstudio.app"])
        XCTAssertEqual(defaults.string(forKey: "lastProject"), "/p/new")     // the newer domain wins
        XCTAssertEqual(defaults.string(forKey: "appAppearance"), "dark")
        XCTAssertEqual(defaults.string(forKey: "stemQuality"), "best")
        XCTAssertTrue(defaults.bool(forKey: "guideSeen.aiConnect"))
        XCTAssertNil(defaults.object(forKey: "NSWindow Frame main"))
        XCTAssertTrue(defaults.bool(forKey: "carriedOverLocalAfterTake") && defaults.bool(forKey: "carriedOverSongStudio"))
        // once: a second launch reads nothing
        asked = []
        XCTAssertEqual(AfterTakeApp.carryOverOldSettings(into: defaults, currentBundleID: "com.coden.AfterTake") {
            asked.append($0); return domains[$0]
        }, [])
        XCTAssertEqual(asked, [])
        // built under an earlier ID, the app never copies its own domain
        let other = try XCTUnwrap(UserDefaults(suiteName: suite + "-2"))
        defer { other.removePersistentDomain(forName: suite + "-2") }
        XCTAssertEqual(AfterTakeApp.carryOverOldSettings(into: other, currentBundleID: "local.aftertake.app") { domains[$0] },
                       ["local.songstudio.app"])
    }

    func testADevBuildTakesTheSourceBuildsSettingsOnceAndTheReleaseNeverTakesADevBuilds() throws {
        let suite = "aftertake-test-dev-\(UUID().uuidString)"
        let dev = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { dev.removePersistentDomain(forName: suite) }
        let domains: [String: [String: Any]] = [
            "com.coden.AfterTake": ["lastProject": "/p/release-id"],
            "com.coden.AfterTake.dev": ["lastProject": "/p/dev"],
        ]
        XCTAssertEqual(AfterTakeApp.carryOverOldSettings(into: dev, currentBundleID: "com.coden.AfterTake.dev") { domains[$0] },
                       ["com.coden.AfterTake"])
        XCTAssertEqual(dev.string(forKey: "lastProject"), "/p/release-id")
        XCTAssertFalse(AfterTakeApp.legacySettingsDomains.contains { $0.domain == "com.coden.AfterTake.dev" })
    }

    func testCarriedOverLinkSettingsStayBehindAndTheLinkServerNeverStartsWhileThePhoneAppIsNotOut() throws {
        XCTAssertFalse(AppModel.phoneLinkAvailable)
        let suite = "aftertake-test-link-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old: [String: Any] = [
            "afterTakeLinkEnabled": true, "afterTakeLinkAllowLAN": true, "afterTakeLink.serverID": "old-server",
            "afterTakeLink.pairedDevices": Data("[]".utf8), "afterTakeLink.tokenHashes": ["a": "b"],
            "lastProject": "/p/song",
        ]
        let carried = AfterTakeApp.carryOverOldSettings(into: defaults, currentBundleID: "com.coden.AfterTake") {
            $0 == "local.aftertake.app" ? old : nil
        }
        XCTAssertEqual(carried, ["local.aftertake.app"])
        XCTAssertEqual(defaults.string(forKey: "lastProject"), "/p/song")    // the rest still carries over
        for key in ["afterTakeLinkEnabled", "afterTakeLinkAllowLAN", "afterTakeLink.serverID",
                    "afterTakeLink.pairedDevices", "afterTakeLink.tokenHashes"] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        // once the iPhone app ships, the same settings carry over as before
        let later = try XCTUnwrap(UserDefaults(suiteName: suite + "-later"))
        defer { later.removePersistentDomain(forName: suite + "-later") }
        AfterTakeApp.carryOverOldSettings(into: later, currentBundleID: "com.coden.AfterTake", phoneLinkAvailable: true) {
            $0 == "local.aftertake.app" ? old : nil
        }
        XCTAssertTrue(later.bool(forKey: "afterTakeLinkEnabled"))
        XCTAssertFalse(AfterTakeApp.carriesOverSetting("afterTakeLinkAllowLAN"))
        XCTAssertFalse(AfterTakeApp.carriesOverSetting("NSWindow Frame main", phoneLinkAvailable: true))
        XCTAssertTrue(AfterTakeApp.carriesOverSetting("lastProject"))

        // a model that still believes Link was on (carried over from a source build): nothing starts or binds
        XCTAssertFalse(AppModel.linkServerAllowed)
        let model = AppModel()
        model.linkEnabled = true
        model.linkAllowLAN = true
        model.startLinkServerIfEnabled()
        XCTAssertNil(model.linkServer)
        XCTAssertFalse(model.linkRunning)
        XCTAssertTrue(model.linkAddresses.isEmpty)
        model.startLinkServer()                                               // LinkSheet's button: refused as well
        XCTAssertNil(model.linkServer)
        XCTAssertFalse(model.linkRunning)
        model.openPhoneLink()
        XCTAssertTrue(model.showLinkComingSoonAlert)
    }

    // MARK: the start screen's sort

    private func summary(_ url: URL, _ title: String, _ modified: TimeInterval) -> ProjectListSummary {
        ProjectListSummary(url: url, title: title, kind: .song, status: .fresh,
                           lastModified: Date(timeIntervalSince1970: modified))
    }

    func testTheLibrarySortsByLastChangeOrByTitle() {
        let a = URL(fileURLWithPath: "/p/a-song"), b = URL(fileURLWithPath: "/p/b-song")
        let c = URL(fileURLWithPath: "/p/c-song"), d = URL(fileURLWithPath: "/p/d-song")
        let summaries = [a: summary(a, "Song 10", 100), b: summary(b, "Song 2", 300), c: summary(c, "Alpha", 300)]
        // d has not loaded: its date comes from the disk, its title is the folder's name
        let disk: (URL) -> Date = { $0 == d ? Date(timeIntervalSince1970: 200) : .distantPast }
        XCTAssertEqual(EmptyProject.sortedProjects([a, b, c, d], summaries: summaries, order: .recent, modified: disk),
                       [c, b, d, a])                                          // newest first; a tie by title
        XCTAssertEqual(EmptyProject.sortedProjects([a, b, c, d], summaries: summaries, order: .name, modified: disk),
                       [c, d, b, a])                                          // Alpha, d-song, Song 2, Song 10 (numbers as numbers)
        let twin = URL(fileURLWithPath: "/p/a-twin")
        let same = [a: summary(a, "Same", 1), twin: summary(twin, "Same", 1)]
        XCTAssertEqual(EmptyProject.sortedProjects([twin, a], summaries: same, order: .name), [a, twin])
        XCTAssertEqual(EmptyProject.sortedProjects([twin, a], summaries: same, order: .recent), [a, twin])
        XCTAssertEqual(LibrarySortOrder(rawValue: "recent"), .recent)
        XCTAssertEqual(LibrarySortOrder.allCases, [.recent, .name])
    }

    func testAProjectsLastChangeIsItsNewestFile() throws {
        let folder = temp.appendingPathComponent("song", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fm = FileManager.default
        for (name, time) in [("project.json", 1_000.0), ("marks.json", 3_000.0), ("session.json", 5_000.0)] {
            try Data("{}".utf8).write(to: folder.appendingPathComponent(name))
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)],
                                 ofItemAtPath: folder.appendingPathComponent(name).path)
        }
        XCTAssertEqual(ProjectListSummaryCache.lastModified(of: folder), Date(timeIntervalSince1970: 5_000))
        let beat = folder.appendingPathComponent("beat.json")
        try Data("{}".utf8).write(to: beat)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 9_000)], ofItemAtPath: beat.path)
        XCTAssertEqual(ProjectListSummaryCache.lastModified(of: folder), Date(timeIntervalSince1970: 9_000))
        XCTAssertEqual(ProjectListSummaryCache().summary(for: folder).lastModified, Date(timeIntervalSince1970: 9_000))
        // the engine's own files count too: a new 완성본, stems or lyrics move the project up the list
        for (name, time) in [("master.json", 11_000.0), ("stems.json", 12_000.0), ("lyrics.json", 13_000.0)] {
            let file = folder.appendingPathComponent(name)
            try Data("{}".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: file.path)
            XCTAssertEqual(ProjectListSummaryCache.lastModified(of: folder), Date(timeIntervalSince1970: time), name)
        }
        let empty = temp.appendingPathComponent("empty", isDirectory: true)
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 7_000)], ofItemAtPath: empty.path)
        XCTAssertEqual(ProjectListSummaryCache.lastModified(of: empty), Date(timeIntervalSince1970: 7_000))
    }

    // MARK: the iPhone link and beat beta notices

    func testThePhoneLinkShowsAComingSoonNoticeInsteadOfTheLinkSheet() {
        let model = AppModel()
        XCTAssertFalse(model.showLinkComingSoonAlert)
        model.openPhoneLink()
        XCTAssertTrue(model.showLinkComingSoonAlert)
        XCTAssertFalse(model.showLinkSheet)
    }

    func testTheBeatBetaNoticeComesBeforeANewBeatAndOnEnteringOnceNotTwice() {
        let model = AppModel()
        XCTAssertFalse(model.beatBetaNoticesEnabled)                          // XCTest: never in the way
        model.noteBeatScreenOpened(betaNotice: true)
        XCTAssertFalse(model.showBeatBetaAlert)
        model.beatBetaNoticesEnabled = true
        model.requestNewBeat()
        XCTAssertTrue(model.showBeatBetaAlert)
        XCTAssertEqual(model.beatBetaPrompt, .newBeat)
        model.dismissBeatBetaNotice()                                         // 취소
        XCTAssertFalse(model.showBeatBetaAlert)
        XCTAssertNil(model.beatBetaPrompt)
        model.noteBeatScreenOpened(betaNotice: false)                         // the beat made right after 계속하기
        XCTAssertFalse(model.showBeatBetaAlert)
        model.noteBeatScreenOpened(betaNotice: true)                          // an existing beat, 비트 편곡
        XCTAssertTrue(model.showBeatBetaAlert)
        XCTAssertEqual(model.beatBetaPrompt, .entered)
        model.dismissBeatBetaNotice()                                         // 확인
        model.noteBeatScreenOpened(betaNotice: true)                          // another existing beat, same launch
        XCTAssertFalse(model.showBeatBetaAlert)
        model.requestNewBeat()                                                // a new beat still asks first
        XCTAssertTrue(model.showBeatBetaAlert)
        XCTAssertEqual(model.beatBetaPrompt, .newBeat)
    }

    func testAcceptingTheNewBeatNoticeCountsForTheSessionAndARetryKeepsIt() {
        let model = AppModel()
        model.beatBetaNoticesEnabled = true
        model.requestNewBeat()
        model.continueNewBeatAfterBetaNotice()                                // 계속하기
        XCTAssertTrue(model.beatBetaSeenThisSession)
        model.noteBeatScreenOpened(betaNotice: true)                          // an existing beat later: no second notice
        XCTAssertFalse(model.showBeatBetaAlert)
        // 다시 시도 after a failed 새 비트 keeps 계속하기 (no entry notice for the beat it makes)
        let action = AppModel.AppError.Action(label: "다시 시도", primary: true,
                                              kind: .retryNewBeat(title: "t", template: .boomBap, showVibePicker: false,
                                                                  betaAcknowledged: true))
        guard case .retryNewBeat(_, _, _, let acknowledged) = action.kind else { return XCTFail("kind") }
        XCTAssertTrue(acknowledged)
    }
}
