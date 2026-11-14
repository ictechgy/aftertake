import Foundation

/// Reads and writes one project folder. Writes are atomic (temp file + rename) and the app only writes the files
/// it owns: marks.json, app.json, session.json.
final class ProjectFiles {
    let root: URL
    private var lastSeen: [String: FileStamp] = [:]

    struct FileStamp: Equatable { var mtime: Date; var size: Int }

    init(root: URL) { self.root = root }

    func url(_ name: String) -> URL { root.appendingPathComponent(name) }

    func read<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let data = try? Data(contentsOf: url(name)) else { return nil }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            NSLog("SongStudio: cannot decode \(name): \(error)")
            return nil
        }
    }

    func write<T: Encodable>(_ value: T, _ name: String) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(value) else { return }
        let target = url(name)
        let tmp = root.appendingPathComponent(".\(name).\(UUID().uuidString.prefix(8)).tmp")
        do {
            try data.write(to: tmp)
            _ = try FileManager.default.replaceItemAt(target, withItemAt: tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            // replaceItemAt fails when the target does not exist yet on some volumes
            if !FileManager.default.fileExists(atPath: target.path) {
                try? data.write(to: target, options: .atomic)
            } else {
                NSLog("SongStudio: write \(name) failed: \(error)")
            }
        }
        lastSeen[name] = stamp(name)
    }

    func stamp(_ name: String) -> FileStamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url(name).path),
              let m = a[.modificationDate] as? Date, let s = a[.size] as? Int else { return nil }
        return FileStamp(mtime: m, size: s)
    }

    /// True when the file changed since we last read or wrote it (and records the new stamp).
    func changed(_ name: String) -> Bool {
        let now = stamp(name)
        if now != lastSeen[name] {
            lastSeen[name] = now
            return true
        }
        return false
    }
}

enum Paths {
    /// The environment for engine commands the app runs: the engine words its errors in the app's language.
    static var engineEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["SONGSTUDIO_LANG"] = Bundle.main.preferredLocalizations.first ?? "ko"
        return env
    }

    /// `SONGSTUDIO_PROJECTS`, a saved choice, or `<repo>/projects` next to the app's repo.
    static var projectsRoot: URL {
        if let env = ProcessInfo.processInfo.environment["SONGSTUDIO_PROJECTS"] {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        return repoRoot.appendingPathComponent("projects")
    }

    static var repoRoot: URL {
        if let saved = UserDefaults.standard.string(forKey: "repoRoot") {
            return URL(fileURLWithPath: saved)
        }
        // The built app lives in <repo>/build/SongStudio.app; a `swift run` binary in <repo>/app/.build/...
        var url = Bundle.main.bundleURL
        for _ in 0..<8 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("engine/pyproject.toml").path) {
                return url
            }
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("aftertake")
    }

    static var engineDir: URL { repoRoot.appendingPathComponent("engine") }

    static var uv: String? {
        let home = NSHomeDirectory()
        for p in ["\(home)/.local/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv", "\(home)/.cargo/bin/uv"]
        where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return nil
    }

    static func listProjects() -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: projectsRoot, includingPropertiesForKeys: nil) else { return [] }
        return items.filter { fm.fileExists(atPath: $0.appendingPathComponent("project.json").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
