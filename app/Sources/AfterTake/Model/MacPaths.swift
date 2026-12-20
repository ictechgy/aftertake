import Foundation

enum Paths {
    /// The environment for engine commands the app runs: the engine words its errors in the app's language.
    static var engineEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let extraBins = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.cargo/bin"]
        var seen: Set<String> = []
        var dirs: [String] = []
        for entry in (env["PATH"]?.split(separator: ":").map(String.init) ?? []) + extraBins where !entry.isEmpty {
            if seen.insert(entry).inserted { dirs.append(entry) }
        }
        env["PATH"] = dirs.joined(separator: ":")
        env["AFTERTAKE_LANG"] = Bundle.main.preferredLocalizations.first ?? "ko"
        env["PYTHONUNBUFFERED"] = "1"
        if env["HF_HUB_VERBOSITY"] == nil { env["HF_HUB_VERBOSITY"] = "error" }
        if env["HF_HUB_DISABLE_PROGRESS_BARS"] == nil { env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1" }
        if env["HF_HUB_DISABLE_TELEMETRY"] == nil { env["HF_HUB_DISABLE_TELEMETRY"] = "1" }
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

    /// `AFTERTAKE_PROJECTS`, a saved choice, or `<repo>/projects` next to the app's repo.
    static var projectsRoot: URL {
        if let env = ProcessInfo.processInfo.environment["AFTERTAKE_PROJECTS"] {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        return repoRoot.appendingPathComponent("projects")
    }

    static var repoRoot: URL {
        if let saved = UserDefaults.standard.string(forKey: "repoRoot") {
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
                if FileManager.default.fileExists(atPath: url.appendingPathComponent("engine/pyproject.toml").path) {
                    return url
                }
            }
        }
        return Bundle.main.bundleURL.deletingLastPathComponent()
    }

    static var engineDir: URL { repoRoot.appendingPathComponent("engine") }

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

    static var engineReady: Bool {
        uv != nil && FileManager.default.fileExists(atPath: engineDir.appendingPathComponent("pyproject.toml").path)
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
