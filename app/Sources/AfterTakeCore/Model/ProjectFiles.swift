import Foundation

/// Reads and writes one project folder. Writes are atomic (temp file + rename).
public final class ProjectFiles {
    public let root: URL
    private var lastSeen: [String: FileStamp] = [:]

    public struct FileStamp: Equatable {
        public var mtime: Date
        public var size: Int

        public init(mtime: Date, size: Int) {
            self.mtime = mtime
            self.size = size
        }
    }

    public init(root: URL) { self.root = root }

    public func url(_ name: String) -> URL { root.appendingPathComponent(name) }

    /// Whether the file is there (read() gives nil both for a missing file and one that does not decode).
    public func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }

    public func read<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let data = try? Data(contentsOf: url(name)) else { return nil }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            NSLog("AfterTake: cannot decode \(name): \(error)")
            return nil
        }
    }

    /// Whether it was written (most callers carry on either way; the beat says so).
    @discardableResult
    public func write<T: Encodable>(_ value: T, _ name: String) -> Bool {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(value) else { return false }
        let target = url(name)
        let tmp = root.appendingPathComponent(".\(name).\(UUID().uuidString.prefix(8)).tmp")
        do {
            try data.write(to: tmp)
            _ = try FileManager.default.replaceItemAt(target, withItemAt: tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            // replaceItemAt fails when the target does not exist yet on some volumes
            if !FileManager.default.fileExists(atPath: target.path), (try? data.write(to: target, options: .atomic)) != nil {
                lastSeen[name] = stamp(name)
                return true
            }
            NSLog("AfterTake: write \(name) failed: \(error)")
            lastSeen[name] = stamp(name)   // as before: the file on disk is what the next check compares against
            return false
        }
        lastSeen[name] = stamp(name)
        return true
    }

    public func stamp(_ name: String) -> FileStamp? { Self.stamp(at: url(name)) }

    public static func stamp(at url: URL) -> FileStamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let m = a[.modificationDate] as? Date, let s = a[.size] as? Int else { return nil }
        return FileStamp(mtime: m, size: s)
    }

    /// True when the file changed since we last read or wrote it (and records the new stamp).
    public func changed(_ name: String) -> Bool {
        let now = stamp(name)
        if now != lastSeen[name] {
            lastSeen[name] = now
            return true
        }
        return false
    }
}
