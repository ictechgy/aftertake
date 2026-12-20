import AppKit
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// The stem pane's chips (solo + the row in view), the six-stem notice, and the DMG app's guards: no outside
/// binaries for its engine, the translocation check, projects outside the library, the version line.
@MainActor
final class StemChipAndReleaseTests: XCTestCase {
    private func modelWithStems() -> AppModel {
        let model = AppModel()
        model.stems = StemsFile(
            parts: [
                StemPart(part: "vocals", name: "보컬", file: "stems/vocals.wav", fix: true),
                StemPart(part: "instrumental", name: "반주", file: "stems/instrumental.wav", fix: true),
            ],
            source: .init(provider: "local-mlx", mode: "vocals", model: "kim-melband-roformer")
        )
        return model
    }

    // MARK: B-1 the chips

    func testAChipSolosItsPartOpensTheStemRowsAndAsksTheTimelineToShowItEachTime() {
        let model = modelWithStems()
        model.showDetailStage = false
        model.showStems = false
        model.toggleSoloAndFocusStem("vocals")
        XCTAssertEqual(model.soloStems, ["vocals"])
        XCTAssertTrue(model.showDetailStage)
        XCTAssertTrue(model.showStems)
        XCTAssertEqual(model.focusStemPart, "vocals")
        XCTAssertEqual(model.focusStemToken, 1)
        model.toggleSoloAndFocusStem("instrumental")                       // a second part joins the solo
        XCTAssertEqual(model.soloStems, ["vocals", "instrumental"])
        XCTAssertEqual(model.focusStemToken, 2)
        model.toggleSoloAndFocusStem("vocals")                             // pressed again: its solo off, still shown
        XCTAssertEqual(model.soloStems, ["instrumental"])
        XCTAssertEqual(model.focusStemPart, "vocals")
        XCTAssertEqual(model.focusStemToken, 3)
        model.toggleSoloAndFocusStem("drums")                              // not a part of this song: nothing
        XCTAssertEqual(model.soloStems, ["instrumental"])
        XCTAssertEqual(model.focusStemToken, 3)
    }

    func testTheRowScrollsIntoViewOnlyWhenItIsNotAlreadyThere() {
        let viewport = CGRect(x: 0, y: 52, width: 800, height: 300)       // under the pinned ruler and markers
        // in view: no scroll (the row is still lit by the caller)
        XCTAssertEqual(TimelineContentView.scrollToShow(row: CGRect(x: 0, y: 200, width: 800, height: 34), top: 180,
                                                        viewport: viewport, scrollY: 40, maxScrollY: 900), 40)
        // below the viewport: its header strip goes to the viewport's top
        XCTAssertEqual(TimelineContentView.scrollToShow(row: CGRect(x: 0, y: 600, width: 800, height: 34), top: 572,
                                                        viewport: viewport, scrollY: 40, maxScrollY: 900), 560)
        // above it (scrolled past): back up to it
        XCTAssertEqual(TimelineContentView.scrollToShow(row: CGRect(x: 0, y: -100, width: 800, height: 34), top: -128,
                                                        viewport: viewport, scrollY: 400, maxScrollY: 900), 220)
        // never past the end or above the top
        XCTAssertEqual(TimelineContentView.scrollToShow(row: CGRect(x: 0, y: 2000, width: 800, height: 34), top: 2000,
                                                        viewport: viewport, scrollY: 0, maxScrollY: 900), 900)
        XCTAssertEqual(TimelineContentView.scrollToShow(row: CGRect(x: 0, y: 10, width: 800, height: 34), top: 10,
                                                        viewport: viewport, scrollY: 20, maxScrollY: 900), 0)
        // nothing to show: unchanged
        XCTAssertEqual(TimelineContentView.scrollToShow(row: .zero, top: 0, viewport: viewport, scrollY: 77,
                                                        maxScrollY: 900), 77)
        XCTAssertEqual(TimelineContentView.stemFlashAlpha(remaining: 1.0), 1)
        XCTAssertEqual(TimelineContentView.stemFlashAlpha(remaining: 0.25), 0.5, accuracy: 0.001)
        XCTAssertEqual(TimelineContentView.stemFlashAlpha(remaining: 0), 0)
    }

    func testTheTimelineLightsAndScrollsToTheChipsRow() {
        let model = modelWithStems()
        model.showDetailStage = true
        model.showStems = true
        let view = TimelineContentView(model: model)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 260)            // short: the stem rows are below
        let L = view.layout
        XCTAssertEqual(L.stemCount, 2)
        XCTAssertGreaterThan(L.maxScrollY, 0)
        view.focusStem("instrumental")
        let after = view.layout
        XCTAssertGreaterThan(view.scrollY, 0)
        XCTAssertTrue(after.visibleDetailViewport.contains(after.stemRect(1)), "the chip's row is in view")
        XCTAssertEqual(view.flashStem?.part, "instrumental")
        // already in view: no scroll, but lit again
        let y = view.scrollY
        view.focusStem("instrumental")
        XCTAssertEqual(view.scrollY, y)
        XCTAssertEqual(view.flashStem?.part, "instrumental")
    }

    // MARK: B-2 six stems

    func testSixStemsHaveTheirOwnResearchNoticeAndBlockTheTimelineKeys() {
        let model = AppModel()
        model.pendingStemAction = .localSixStems
        XCTAssertTrue(model.anyModalOrAlertOpen)
        let notice = ContentView.sixStemNoticeText
        XCTAssertTrue(notice.contains("#327"))
        XCTAssertTrue(notice.contains("CC-BY-NC"))
        XCTAssertTrue(notice.contains("무손실 WAV"))
    }

    // MARK: A-4 the DMG app's engine and place

    func testTheBundledEngineDropsOutsideBinariesUnlessAskedForOutright() {
        let projects = URL(fileURLWithPath: "/Users/a/AfterTake/Projects")
        let base = ["PATH": "/usr/bin", "IMAGEIO_FFMPEG_EXE": "/tmp/gpl-ffmpeg", "AFTERTAKE_FFMPEG": "/tmp/ff",
                    "AFTERTAKE_STRETCH_LIB": "/tmp/libstretch.dylib"]
        let bundled = Paths.engineEnvironment(base: base, bundled: true, projectsRoot: projects)
        for key in ["IMAGEIO_FFMPEG_EXE", "AFTERTAKE_FFMPEG", "AFTERTAKE_STRETCH_LIB"] { XCTAssertNil(bundled[key], key) }
        var allowed = base
        allowed["AFTERTAKE_ALLOW_EXTERNAL_BINARIES"] = "1"
        XCTAssertEqual(Paths.engineEnvironment(base: allowed, bundled: true, projectsRoot: projects)["AFTERTAKE_FFMPEG"], "/tmp/ff")
        // a source build runs whatever the developer named
        XCTAssertEqual(Paths.engineEnvironment(base: base, bundled: false, projectsRoot: projects)["IMAGEIO_FFMPEG_EXE"],
                       "/tmp/gpl-ffmpeg")
    }

    func testAReleaseWithoutItsEngineNeverFallsBackToUV() {
        let repoEngine = URL(fileURLWithPath: "/r/engine")
        XCTAssertNil(Paths.engineCommand(engineDirectory: repoEngine, bundled: nil, uv: "/opt/uv", release: true))
        XCTAssertNotNil(Paths.engineCommand(engineDirectory: repoEngine, bundled: nil, uv: "/opt/uv", release: false))
        XCTAssertTrue(AppModel.missingStemRuntime("No module named 'mlx'", bundledRelease: true)?.contains("DMG") ?? false)
        XCTAssertFalse(AppModel.missingStemRuntime("No module named 'mlx'", bundledRelease: false)?.contains("DMG") ?? true)
    }

    func testTranslocatedAndDiskImageCopiesAreNoticed() {
        XCTAssertTrue(Paths.isTranslocated(URL(fileURLWithPath:
            "/private/var/folders/x/T/AppTranslocation/1234-5678/d/AfterTake.app")))
        XCTAssertTrue(Paths.isTranslocated(URL(fileURLWithPath: "/Volumes/AfterTake 0.1.0/AfterTake.app")))
        XCTAssertFalse(Paths.isTranslocated(URL(fileURLWithPath: "/Applications/AfterTake.app")))
        XCTAssertFalse(Paths.isTranslocated(URL(fileURLWithPath: "/Users/a/Applications/AfterTake.app")))
    }

    func testAProjectOutsideTheLibraryIsPointedOut() throws {
        let root = URL(fileURLWithPath: "/Users/a/AfterTake/Projects")
        XCTAssertFalse(Paths.isOutsideProjectsRoot(root.appendingPathComponent("song"), root: root))
        XCTAssertFalse(Paths.isOutsideProjectsRoot(root, root: root))
        XCTAssertTrue(Paths.isOutsideProjectsRoot(URL(fileURLWithPath: "/Users/a/AfterTake/Projects-old/song"), root: root))
        XCTAssertTrue(Paths.isOutsideProjectsRoot(URL(fileURLWithPath: "/Users/a/src/aftertake/projects/song"), root: root))

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        let song = tmp.appendingPathComponent("repo/projects/song", isDirectory: true)
        try FileManager.default.createDirectory(at: song, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        XCTAssertNil(EmptyProject.projectOutsideLibrary(lastProject: song.path, root: root))   // no project.json
        try Data("{}".utf8).write(to: song.appendingPathComponent("project.json"))
        XCTAssertEqual(EmptyProject.projectOutsideLibrary(lastProject: song.path, root: root)?.standardizedFileURL.path,
                       song.standardizedFileURL.path)
        XCTAssertNil(EmptyProject.projectOutsideLibrary(lastProject: song.path, root: tmp.appendingPathComponent("repo")))
        XCTAssertNil(EmptyProject.projectOutsideLibrary(lastProject: nil, root: root))
    }

    func testTheNoticesSheetShowsTheVersionAndBuild() {
        XCTAssertEqual(TermsAndNoticesSheet.versionLine(["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "2"]),
                       "v0.1.0 (build 2)")
        XCTAssertEqual(TermsAndNoticesSheet.versionLine(["CFBundleShortVersionString": "0.1.0"]), "v0.1.0")
        XCTAssertEqual(TermsAndNoticesSheet.versionLine(nil), String(localized: "개발 빌드"))
        XCTAssertEqual(TermsAndNoticesSheet.pythonNoticesFile, "engine/THIRD_PARTY_PYTHON.md")
    }

    func testTheHelpMenuLinksPointAtTheProjectsPublicPages() {
        XCTAssertEqual(AppLinks.releases.absoluteString, "https://github.com/ictechgy/aftertake/releases")
        XCTAssertEqual(AppLinks.issues.absoluteString, "https://github.com/ictechgy/aftertake/issues")
    }
}
