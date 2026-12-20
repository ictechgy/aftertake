import AfterTakeCore
import Foundation

struct ProjectListSummary: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case song
        case beat
    }

    enum Status: Equatable, Sendable {
        case waiting(Int)
        case allDone(Int)
        case inProgress(Int)
        case fresh
        case beat
        case unreadable
    }

    let url: URL
    let title: String
    let kind: Kind
    let status: Status
    /// When the project last changed: the newest of its files the app and the engine write (project, marks, candidates,
    /// app, beat, session), else the folder's own time. The start screen's 최신순 sorts by it.
    let lastModified: Date

    func with(lastModified date: Date) -> ProjectListSummary {
        ProjectListSummary(url: url, title: title, kind: kind, status: status, lastModified: date)
    }
}

/// Thread-safe, size+mtime stamp cache for visible start-screen rows so 2-second refreshes
/// skip JSON decoding for unchanged folders and never invent 0 counts on unreadable files.
final class ProjectListSummaryCache: @unchecked Sendable {
    struct FileStamp: Equatable, Sendable {
        var size: UInt64
        var mtime: Double
    }

    struct FolderStamp: Equatable, Sendable {
        var project: FileStamp?
        var marks: FileStamp?
        var candidates: FileStamp?
        var app: FileStamp?
        var beat: FileStamp?
        var session: FileStamp?
        /// 완성본, stem and lyric work done by the engine also counts as a change to the project.
        var master: FileStamp?
        var stems: FileStamp?
        var lyrics: FileStamp?

        /// The newest of the files' modification times, nil when none of them is there.
        var latest: Date? {
            [project, marks, candidates, app, beat, session, master, stems, lyrics].compactMap { $0?.mtime }.max()
                .map { Date(timeIntervalSince1970: $0) }
        }
    }

    private struct Entry: Sendable {
        var stamp: FolderStamp
        var summary: ProjectListSummary
    }

    private struct KindProbe: Decodable {
        var kind: String?
        var title: String?
    }

    private static let maxEntries = 256
    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private var misses = 0

    var missCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return misses
    }

    func invalidate(_ url: URL) {
        let key = url.standardizedFileURL
        lock.lock()
        entries.removeValue(forKey: key)
        lock.unlock()
    }

    static func fileStamp(at url: URL) -> FileStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return nil
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return FileStamp(size: size, mtime: mtime.timeIntervalSince1970)
    }

    static func folderStamp(at key: URL) -> FolderStamp {
        FolderStamp(
            project: fileStamp(at: key.appendingPathComponent("project.json")),
            marks: fileStamp(at: key.appendingPathComponent("marks.json")),
            candidates: fileStamp(at: key.appendingPathComponent("candidates.json")),
            app: fileStamp(at: key.appendingPathComponent("app.json")),
            beat: fileStamp(at: key.appendingPathComponent("beat.json")),
            session: fileStamp(at: key.appendingPathComponent("session.json")),
            master: fileStamp(at: key.appendingPathComponent("master.json")),
            stems: fileStamp(at: key.appendingPathComponent("stems.json")),
            lyrics: fileStamp(at: key.appendingPathComponent("lyrics.json"))
        )
    }

    /// When a project folder last changed (`ProjectListSummary.lastModified`), read from the disk: for a row whose
    /// summary has not loaded yet.
    static func lastModified(of url: URL) -> Date {
        let key = url.standardizedFileURL
        return lastModified(folderStamp(at: key), folder: key)
    }

    private static func lastModified(_ stamp: FolderStamp, folder: URL) -> Date {
        stamp.latest ?? fileStamp(at: folder).map { Date(timeIntervalSince1970: $0.mtime) } ?? .distantPast
    }

    func summary(for url: URL) -> ProjectListSummary {
        let key = url.standardizedFileURL
        let stamp = Self.folderStamp(at: key)
        let modified = Self.lastModified(stamp, folder: key)

        lock.lock()
        let cached = entries[key]
        lock.unlock()

        if let cached, cached.stamp == stamp {
            return cached.summary.lastModified == modified ? cached.summary : cached.summary.with(lastModified: modified)
        }

        let computed = Self.computeSummary(for: key).with(lastModified: modified)

        lock.lock()
        misses += 1
        if entries.count >= Self.maxEntries, entries[key] == nil {
            entries.removeAll()
        }
        entries[key] = Entry(stamp: stamp, summary: computed)
        lock.unlock()

        return computed
    }

    private static func computeSummary(for url: URL) -> ProjectListSummary {
        let fallbackTitle = url.lastPathComponent
        let f = ProjectFiles(root: url)
        guard let probe = f.read(KindProbe.self, "project.json") else {
            return ProjectListSummary(url: url, title: fallbackTitle, kind: .song, status: .unreadable, lastModified: .distantPast)
        }
        if probe.kind == "beat" {
            let title = probe.title.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackTitle
            return ProjectListSummary(url: url, title: title, kind: .beat, status: .beat, lastModified: .distantPast)
        }
        guard let meta = f.read(ProjectMeta.self, "project.json") else {
            return ProjectListSummary(url: url, title: fallbackTitle, kind: .song, status: .unreadable, lastModified: .distantPast)
        }
        let title = meta.title.isEmpty ? fallbackTitle : meta.title

        let marks: [Mark]
        if f.exists("marks.json") {
            guard let decoded = f.read(MarksFile.self, "marks.json") else {
                return ProjectListSummary(url: url, title: title, kind: .song, status: .unreadable, lastModified: .distantPast)
            }
            marks = decoded.marks
        } else {
            marks = []
        }

        let candidates: [Candidate]
        if f.exists("candidates.json") {
            guard let decoded = f.read(CandidatesFile.self, "candidates.json") else {
                return ProjectListSummary(url: url, title: title, kind: .song, status: .unreadable, lastModified: .distantPast)
            }
            candidates = decoded.candidates
        } else {
            candidates = []
        }

        let archived = Set(f.read(AppSettingsFile.self, "app.json")?.archived_candidates ?? [])
        let candidateIDs = Set(candidates.map(\.id))

        var waiting = 0
        var done = 0
        for m in marks {
            if m.status == "resolved" {
                if m.chosen_candidate_id == "original" || (m.chosen_candidate_id.map { candidateIDs.contains($0) } ?? false) {
                    done += 1
                } else {
                    waiting += 1
                }
            } else if candidates.contains(where: { $0.mark_id == m.id && !archived.contains($0.id) }) {
                waiting += 1
            }
        }

        let status: ProjectListSummary.Status
        if waiting > 0 {
            status = .waiting(waiting)
        } else if !marks.isEmpty, done == marks.count {
            status = .allDone(done)
        } else if !marks.isEmpty {
            status = .inProgress(marks.count)
        } else {
            status = .fresh
        }
        return ProjectListSummary(url: url, title: title, kind: .song, status: status, lastModified: .distantPast)
    }
}
