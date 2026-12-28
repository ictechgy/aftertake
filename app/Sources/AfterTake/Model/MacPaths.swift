import Foundation

/// How the app starts the engine: the Python bundled inside AfterTake.app (`Contents/Resources/engine`, put there by
/// scripts/bundle-mac-engine.py for a DMG install), or `uv run` in the repo's `engine/` folder (development).
struct EngineCommand: Equatable, Sendable {
    let executableURL: URL
    /// What comes before the engine's own arguments (`-I … -m aftertake_engine.cli`, or `run --project … aftertake-engine`).
    let prefixArgs: [String]
    let isBundled: Bool
    /// What the setup guide shows: the bundled engine's folder, or uv's path.
    let displayPath: String

    func arguments(_ engineArgs: [String]) -> [String] { prefixArgs + engineArgs }

    /// `<engine>/python/bin/python3 -I -X utf8 -u -B -m aftertake_engine.cli`: the flags the bundle's own launchers pass.
    /// -I ignores PYTHON* variables, so UTF-8 mode, unbuffered output (live progress lines) and no `.pyc` writes into the
    /// signed app are asked for with flags.
    static func bundled(engineDir: URL) -> EngineCommand {
        EngineCommand(executableURL: engineDir.appendingPathComponent("python/bin/python3"),
                      prefixArgs: Paths.bundledPythonFlags + ["-m", "aftertake_engine.cli"],
                      isBundled: true, displayPath: engineDir.path)
    }

    /// `uv run --project <engine> aftertake-engine`: the repo's engine, in the virtual environment uv keeps for it.
    static func development(uv: String, engineDirectory: URL) -> EngineCommand {
        EngineCommand(executableURL: URL(fileURLWithPath: uv),
                      prefixArgs: ["run", "--project", engineDirectory.path, "aftertake-engine"],
                      isBundled: false, displayPath: uv)
    }
}

enum Paths {
    /// The flags the bundled python3 is started with (scripts/bundle-mac-engine.py PY_FLAGS, its launchers' too).
    static let bundledPythonFlags = ["-I", "-X", "utf8", "-u", "-B"]

    /// Tests point this at a made-up bundled engine folder. Without it the app looks in its own bundle, and never while
    /// XCTest runs (the test host's bundle is not the app's).
    nonisolated(unsafe) static var bundledEngineOverride: URL?

    /// A bundled engine folder: an executable `python/bin/python3` and a `bundle-manifest.json`.
    static func validBundledEngine(at engine: URL) -> URL? {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: engine.appendingPathComponent("python/bin/python3").path),
              fm.isReadableFile(atPath: engine.appendingPathComponent("bundle-manifest.json").path) else { return nil }
        return engine
    }

    /// `AfterTake.app/Contents/Resources/engine` when the app carries its own engine (a DMG install), else nil.
    static var bundledEngineDir: URL? {
        if let override = bundledEngineOverride { return validBundledEngine(at: override) }
        guard NSClassFromString("XCTestCase") == nil, let resources = Bundle.main.resourceURL else { return nil }
        return validBundledEngine(at: resources.appendingPathComponent("engine", isDirectory: true))
    }

    static var engineBundled: Bool { bundledEngineDir != nil }

    /// The command that runs the engine: the bundled Python when the app has one, else `uv run` in `engineDirectory`
    /// (nil when there is no uv either). Whether that folder holds the engine is checked by the caller (engineReady).
    /// A DMG build (`release`) never falls back to uv: without its own engine there is nothing to run (reinstall).
    static func engineCommand(engineDirectory: URL, bundled: URL? = Paths.bundledEngineDir,
                              uv: String? = Paths.uv, release: Bool = Paths.isBundledRelease) -> EngineCommand? {
        if let bundled { return .bundled(engineDir: bundled) }
        guard !release, let uv else { return nil }
        return .development(uv: uv, engineDirectory: engineDirectory)
    }

    // MARK: the DMG install

    /// Tests set this. Without it: the app's Info.plist `AfterTakeBundledRelease` (scripts/build-app.sh writes it for
    /// the DMG, AFTERTAKE_BUNDLED_RELEASE=1), never under XCTest.
    nonisolated(unsafe) static var bundledReleaseOverride: Bool?

    /// This app was built to carry its own engine (the DMG): a missing or damaged engine means reinstalling, never uv.
    static var isBundledRelease: Bool {
        if let override = bundledReleaseOverride { return override }
        guard NSClassFromString("XCTestCase") == nil else { return false }
        return (Bundle.main.object(forInfoDictionaryKey: "AfterTakeBundledRelease") as? Bool) == true
    }

    /// A DMG build whose engine (`Contents/Resources/engine`) is missing or incomplete.
    static var bundledEngineBroken: Bool { isBundledRelease && bundledEngineDir == nil }

    /// Tests set this. Without it: where the app itself is (`Bundle.main.bundleURL`), never under XCTest.
    nonisolated(unsafe) static var appBundleURLOverride: URL?

    /// Run from the disk image (`/Volumes/…`) or from App Translocation's read-only copy (`…/AppTranslocation/…`,
    /// what macOS does to an app opened where it was downloaded): the app should be in 응용 프로그램 first.
    static func isTranslocated(_ bundleURL: URL) -> Bool {
        let path = bundleURL.standardizedFileURL.path
        return path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/")
    }

    static var appIsTranslocated: Bool {
        if let override = appBundleURLOverride { return isTranslocated(override) }
        guard NSClassFromString("XCTestCase") == nil else { return false }
        return isTranslocated(Bundle.main.bundleURL)
    }

    /// A project folder outside the projects folder the library lists (a source build's `<repo>/projects`, a folder
    /// opened by hand): it still opens where it is; the app only says so and never moves it.
    static func isOutsideProjectsRoot(_ project: URL, root: URL = Paths.projectsRoot) -> Bool {
        let folder = project.standardizedFileURL.resolvingSymlinksInPath().path
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        return !(folder == base || folder.hasPrefix(base.hasSuffix("/") ? base : base + "/"))
    }

    /// The bundled engine's stdio MCP launcher (`engine/aftertake-mcp`), what the AI tools register.
    static var bundledMCPPath: String? {
        guard let engine = bundledEngineDir else { return nil }
        let path = engine.appendingPathComponent("aftertake-mcp").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// The AI extra the bundled engine carries (`bundle-manifest.json` `ml_extra`: all-ml, ml-mlx, ml-onnx, none).
    static var bundledMLExtra: String? {
        guard let engine = bundledEngineDir,
              let data = try? Data(contentsOf: engine.appendingPathComponent("bundle-manifest.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["ml_extra"] as? String
    }

    /// Whether a bundled extra covers the one this Mac needs (all-ml holds both MLX and ONNX Runtime).
    static func bundledExtra(_ bundled: String?, covers needed: String) -> Bool {
        guard let bundled else { return false }
        return bundled == "all-ml" || bundled == needed
    }

    /// The environment for engine commands the app runs: the engine words its errors in the app's language. The bundled
    /// engine also gets the projects folder the app shows, and nothing that would point its Python elsewhere.
    static var engineEnvironment: [String: String] {
        engineEnvironment(base: ProcessInfo.processInfo.environment, bundled: engineBundled, projectsRoot: projectsRoot)
    }

    /// `appLanguage` / `bundlePreferred`: the 언어 choice and the bundle's language, for `AFTERTAKE_LANG` (the engine's
    /// messages); the saved choice and `Bundle.main` unless a test passes its own.
    static func engineEnvironment(base: [String: String], bundled: Bool, projectsRoot: URL,
                                  appLanguage: AppLanguage? = nil, bundlePreferred: String? = nil) -> [String: String] {
        var env = base
        let home = NSHomeDirectory()
        let extraBins = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.cargo/bin"]
        var seen: Set<String> = []
        var dirs: [String] = []
        for entry in (env["PATH"]?.split(separator: ":").map(String.init) ?? []) + extraBins where !entry.isEmpty {
            if seen.insert(entry).inserted { dirs.append(entry) }
        }
        env["PATH"] = dirs.joined(separator: ":")
        env["AFTERTAKE_LANG"] = AppLanguage.effectiveCode(
            saved: appLanguage ?? (NSClassFromString("XCTestCase") != nil ? .system
                : AppLanguage.load(from: .standard, perAppLanguages: AppLanguage.perAppLanguages())),
            bundlePreferred: bundlePreferred ?? Bundle.main.preferredLocalizations.first ?? "ko")
        env["PYTHONUNBUFFERED"] = "1"
        if env["HF_HUB_VERBOSITY"] == nil { env["HF_HUB_VERBOSITY"] = "error" }
        if env["HF_HUB_DISABLE_PROGRESS_BARS"] == nil { env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1" }
        if env["HF_HUB_DISABLE_TELEMETRY"] == nil { env["HF_HUB_DISABLE_TELEMETRY"] = "1" }
        if bundled {
            for key in ["PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV"] { env.removeValue(forKey: key) }
            // the bundled engine runs its own ffmpeg and stretch library; another one only when asked for outright
            if env["AFTERTAKE_ALLOW_EXTERNAL_BINARIES"] != "1" {
                for key in ["IMAGEIO_FFMPEG_EXE", "AFTERTAKE_FFMPEG", "AFTERTAKE_STRETCH_LIB"] { env.removeValue(forKey: key) }
            }
            env["PYTHONUTF8"] = "1"
            env["PYTHONNOUSERSITE"] = "1"
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            env["AFTERTAKE_PROJECTS"] = projectsRoot.path
        }
        return env
    }

    /// Global MCP activity/receipt file written only by the Python MCP server (read-only here).
    static var mcpStateURL: URL {
        if let env = ProcessInfo.processInfo.environment["AFTERTAKE_MCP_STATE"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/AfterTake/mcp_seen.json")
    }

    /// `AFTERTAKE_PROJECTS`; else, with the bundled engine or no repo around the app, `~/AfterTake/Projects` (the engine's
    /// own `_os.default_projects_dir()`); else `<repo>/projects` next to the app's repo (development).
    static var projectsRoot: URL {
        projectsRoot(environment: ProcessInfo.processInfo.environment, bundledEngine: bundledEngineDir,
                     developmentRepo: developmentRepoRoot, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func projectsRoot(environment: [String: String], bundledEngine: URL?, developmentRepo: URL?,
                             home: URL) -> URL {
        if let env = environment["AFTERTAKE_PROJECTS"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        guard bundledEngine == nil, let repo = developmentRepo else {
            return home.appendingPathComponent("AfterTake", isDirectory: true)
                .appendingPathComponent("Projects", isDirectory: true)
        }
        return repo.appendingPathComponent("projects")
    }

    static var repoRoot: URL {
        developmentRepoRoot ?? Bundle.main.bundleURL.deletingLastPathComponent()
    }

    /// The repo the app was built from (a folder holding `engine/pyproject.toml`), nil when there is none around it.
    static var developmentRepoRoot: URL? {
        let fm = FileManager.default
        if let saved = UserDefaults.standard.string(forKey: "repoRoot"),
           fm.fileExists(atPath: URL(fileURLWithPath: saved).appendingPathComponent("engine/pyproject.toml").path) {
            return URL(fileURLWithPath: saved)
        }
        // The built app lives in <repo>/build/AfterTake.app; a `swift run` binary in <repo>/app/.build/...;
        // `swift test` runs inside Xcode's xctest host while the test/app bundle sits in <repo>/app/.build/...
        var anchors = [Bundle.main.bundleURL, Bundle(for: AppModel.self).bundleURL]
        #if DEBUG
        anchors.append(URL(fileURLWithPath: #filePath))
        #endif
        for anchor in anchors {
            var url = anchor
            for _ in 0..<8 {
                url.deleteLastPathComponent()
                if fm.fileExists(atPath: url.appendingPathComponent("engine/pyproject.toml").path) {
                    return url
                }
            }
        }
        return nil
    }

    static var engineDir: URL {
        if !isBundledRelease,
           let env = ProcessInfo.processInfo.environment["AFTERTAKE_ENGINE_DIR"],
           !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        return repoRoot.appendingPathComponent("engine")
    }

    /// Look in the app or test bundle first, then the source tree for SwiftPM runs.
    static func resourceFileURL(_ relativePath: String) -> URL? {
        let roots = [Bundle.main.resourceURL, Bundle(for: AppModel.self).resourceURL,
                     repoRoot.appendingPathComponent("app/Resources")]
        for root in roots {
            if let url = root?.appendingPathComponent(relativePath),
               FileManager.default.isReadableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    /// Locate a bundled or repo-root documentation file (`LICENSE`, `THIRD_PARTY_NOTICES.md`).
    static func noticeFileURL(_ name: String) -> URL? {
        for base in [Bundle.main.resourceURL, Bundle(for: AppModel.self).resourceURL, Optional(repoRoot)] {
            if let candidate = base?.appendingPathComponent(name),
               FileManager.default.isReadableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    static func loadNoticeText(_ name: String) -> String? {
        guard let url = noticeFileURL(name) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// The engine can run: the app's bundled one, or uv with the repo's `engine/` folder.
    static var engineReady: Bool {
        engineBundled
            || (!isBundledRelease && uv != nil
                && FileManager.default.fileExists(atPath: engineDir.appendingPathComponent("pyproject.toml").path))
    }

    static var uv: String? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        if let custom = env["AFTERTAKE_UV"], !custom.isEmpty {
            let expanded = (custom as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) { return expanded }
        }
        var dirs: [String] = []
        if let path = env["PATH"] {
            dirs += path.split(separator: ":").map(String.init)
        }
        let home = NSHomeDirectory()
        dirs += ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.cargo/bin"]
        for dir in dirs where !dir.isEmpty {
            let p = (dir as NSString).appendingPathComponent("uv")
            if fm.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static func listProjects() -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: projectsRoot, includingPropertiesForKeys: nil) else { return [] }
        return items.filter {
            !$0.lastPathComponent.hasPrefix(".") && fm.fileExists(atPath: $0.appendingPathComponent("project.json").path)
        }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// User-global custom stem separation runners (`AFTERTAKE_STEM_RUNNERS`, else
    /// `~/Library/Application Support/AfterTake/stem_runners.json`). Never stored in project folders.
    static var stemRunnersURL: URL {
        let env = ProcessInfo.processInfo.environment
        if let custom = env["AFTERTAKE_STEM_RUNNERS"], !custom.isEmpty {
            let expanded = (custom as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AfterTake/stem_runners.json")
    }
}
