import Foundation

enum Paths {
    /// The environment for engine commands the app runs: the engine words its errors in the app's language.
    static var engineEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["AFTERTAKE_LANG"] = Bundle.main.preferredLocalizations.first ?? "ko"
        env["PYTHONUNBUFFERED"] = "1"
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
        // The built app lives in <repo>/build/AfterTake.app; a `swift run` binary in <repo>/app/.build/...
        var url = Bundle.main.bundleURL
        for _ in 0..<8 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("engine/pyproject.toml").path) {
                return url
            }
        }
        return Bundle.main.bundleURL.deletingLastPathComponent()
    }

    static var engineDir: URL { repoRoot.appendingPathComponent("engine") }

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
}
