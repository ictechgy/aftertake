import Foundation

extension AfterTakeLinkServer {
    // MARK: - Asset Streaming & App-Owned ALAC Cache

    static let alacCacheBudgetBytes: Int64 = 512 * 1024 * 1024

    static func pruneALACCache(in cacheDir: URL,
                               maxBytes: Int64 = alacCacheBudgetBytes,
                               keepURL: URL? = nil,
                               staleTempAge: TimeInterval = 600) {
        let fm = FileManager.default
        guard let rootAttrs = try? fm.attributesOfItem(atPath: cacheDir.path),
              (rootAttrs[.type] as? FileAttributeType) == .typeDirectory else {
            return
        }
        guard let items = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: []
        ) else {
            return
        }
        let now = Date()
        let keepPath = keepURL?.standardizedFileURL.path
        var totalBytes: Int64 = 0
        var evictable: [(url: URL, size: Int64, mtime: Date)] = []

        for item in items {
            guard let rv = try? item.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  rv.isSymbolicLink != true,
                  rv.isRegularFile == true else {
                continue
            }
            let name = item.lastPathComponent
            let mtime = rv.contentModificationDate ?? Date.distantPast
            let size = Int64(rv.fileSize ?? 0)
            if name.hasPrefix(".") && name.hasSuffix(".tmp.m4a") {
                if now.timeIntervalSince(mtime) >= staleTempAge {
                    try? fm.removeItem(at: item)
                }
                continue
            }
            guard item.pathExtension.lowercased() == "m4a", !name.hasPrefix(".") else { continue }
            totalBytes += size
            if item.standardizedFileURL.path != keepPath {
                evictable.append((url: item, size: size, mtime: mtime))
            }
        }
        guard totalBytes > maxBytes else { return }
        evictable.sort { $0.mtime < $1.mtime }
        for entry in evictable where totalBytes > maxBytes {
            if (try? fm.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
            }
        }
    }

    func handleAsset(_ req: HTTPRequest, slug: String, assetID: String, on conn: LinkClientSocket) async {
        guard let projectDir = await projectDirProvider(slug) else {
            sendErrorAndClose(conn, status: 404, text: "Project not found")
            return
        }
        guard let resolved = Self.resolveWhitelistedAsset(assetID: assetID, in: projectDir) else {
            sendErrorAndClose(conn, status: 404, text: "Asset not found")
            return
        }

        let wantALAC = req.query("format")?.lowercased() == "alac"
        let serveURL: URL
        if wantALAC {
            serveURL = await alacURLIfPossible(for: resolved.url)
        } else {
            serveURL = resolved.url
        }

        guard let handle = try? FileHandle(forReadingFrom: serveURL),
              let attrs = try? FileManager.default.attributesOfItem(atPath: serveURL.path),
              let totalSize = (attrs[.size] as? NSNumber)?.int64Value,
              let mtime = attrs[.modificationDate] as? Date else {
            sendErrorAndClose(conn, status: 404, text: "Asset unreadable")
            return
        }

        let mtimeNs = Int64((mtime.timeIntervalSince1970 * 1_000_000_000).rounded())
        let etag = "\"\(totalSize)-\(mtimeNs)\""

        if let ifNoneMatch = req.headers["if-none-match"], Self.matchesETagList(ifNoneMatch, etag: etag) {
            try? handle.close()
            sendEmptyResponseAndClose(conn, status: 304, reason: "Not Modified", headers: ["ETag": etag])
            return
        }

        let contentType = Self.mimeType(for: serveURL)
        var start: Int64 = 0
        var end: Int64 = max(0, totalSize - 1)
        var status = 200
        var reason = "OK"

        let rangeAllowedByIfRange: Bool
        if let ifRange = req.headers["if-range"]?.trimmingCharacters(in: .whitespacesAndNewlines), !ifRange.isEmpty {
            rangeAllowedByIfRange = (ifRange == etag)
        } else {
            rangeAllowedByIfRange = true
        }

        if rangeAllowedByIfRange, let rangeHeader = req.headers["range"] {
            if let parsed = Self.parseByteRange(rangeHeader, totalSize: totalSize) {
                start = parsed.lowerBound
                end = parsed.upperBound
                status = 206
                reason = "Partial Content"
            } else {
                try? handle.close()
                sendResponseAndClose(conn, status: 416, reason: "Range Not Satisfiable",
                                     headers: ["Content-Range": "bytes */\(totalSize)"], body: Data())
                return
            }
        }

        let length = totalSize == 0 ? 0 : (end - start + 1)
        var headers: [String: String] = [
            "Content-Type": contentType,
            "Content-Length": "\(length)",
            "Accept-Ranges": "bytes",
            "ETag": etag,
            "Cache-Control": "private, max-age=3600",
        ]
        if status == 206 {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(totalSize)"
        }
        streamFileRangeAndClose(conn, status: status, reason: reason, headers: headers,
                               handle: handle, start: start, length: length)
    }

    private static func matchesETagList(_ header: String, etag: String) -> Bool {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "*" { return true }
        for part in trimmed.split(separator: ",") {
            var token = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.hasPrefix("W/") { token = String(token.dropFirst(2)) }
            if token == etag { return true }
        }
        return false
    }

    /// Strict whitelist mapping from `asset_id` to an existing regular file verified inside `projectDir`.
    public static func resolveWhitelistedAsset(assetID: String, in projectDir: URL) -> (url: URL, relPath: String)? {
        let f = ProjectFiles(root: projectDir)
        let relPath: String?
        if assetID == "original" {
            relPath = f.read(ProjectMeta.self, "project.json")?.audio
        } else if assetID == "master" {
            relPath = f.read(MasterFile.self, "master.json")?.file
        } else if assetID.hasPrefix("cand:") {
            let cid = String(assetID.dropFirst("cand:".count))
            relPath = f.read(CandidatesFile.self, "candidates.json")?.candidates.first { $0.id == cid }?.file
        } else if assetID.hasPrefix("codec:") {
            let preset = String(assetID.dropFirst("codec:".count))
            relPath = f.read(CodecFile.self, "codec.json")?.versions.first { $0.preset == preset }?.file
        } else {
            relPath = nil
        }

        guard let rel = relPath, !rel.isEmpty else { return nil }
        let base = projectDir.resolvingSymlinksInPath().standardizedFileURL
        let candidate = base.appendingPathComponent(rel).resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard candidate.path.hasPrefix(basePrefix) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return (candidate, rel)
    }

    /// Transcodes supported audio into an app-owned cache outside the project directory, deduplicating concurrent requests.
    private func alacURLIfPossible(for sourceURL: URL) async -> URL {
        let ext = sourceURL.pathExtension.lowercased()
        let transcodable: Set<String> = ["wav", "aiff", "aif", "caf", "flac", "mp3"]
        guard transcodable.contains(ext),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/afconvert"),
              let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let mtime = attrs[.modificationDate] as? Date else {
            return sourceURL
        }
        let mtimeNs = Int64((mtime.timeIntervalSince1970 * 1_000_000_000).rounded())
        let cacheKey = Self.sha256Hex("\(sourceURL.path)|\(size)|\(mtimeNs)")
        let cacheDir = alacCacheDir
        let destURL = cacheDir.appendingPathComponent("\(cacheKey).m4a")
        if FileManager.default.isReadableFile(atPath: destURL.path) {
            return destURL
        }

        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: sourceURL)
                    return
                }
                if FileManager.default.isReadableFile(atPath: destURL.path) {
                    continuation.resume(returning: destURL)
                    return
                }
                if self.inFlightTranscodes[cacheKey] != nil {
                    self.inFlightTranscodes[cacheKey]?.append(continuation)
                    return
                }
                self.inFlightTranscodes[cacheKey] = [continuation]
                self.transcodeQueue.async {
                    let resultURL = self.performALACTranscode(sourceURL: sourceURL, cacheDir: cacheDir,
                                                              destURL: destURL, cacheKey: cacheKey)
                    self.queue.async {
                        let waiters = self.inFlightTranscodes.removeValue(forKey: cacheKey) ?? []
                        for w in waiters { w.resume(returning: resultURL) }
                    }
                }
            }
        }
    }

    private func performALACTranscode(sourceURL: URL, cacheDir: URL, destURL: URL, cacheKey: String) -> URL {
        transcodeSemaphore.wait()
        defer { transcodeSemaphore.signal() }

        let fm = FileManager.default
        if fm.isReadableFile(atPath: destURL.path) {
            return destURL
        }
        let tmpURL = cacheDir.appendingPathComponent(".\(cacheKey).\(UUID().uuidString.prefix(8)).tmp.m4a")
        do {
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
            proc.arguments = ["-f", "m4af", "-d", "alac", sourceURL.path, tmpURL.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            let exitSem = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in exitSem.signal() }
            try proc.run()
            if exitSem.wait(timeout: .now() + 120) == .timedOut {
                proc.terminate()
                _ = exitSem.wait(timeout: .now() + 2)
                try? fm.removeItem(at: tmpURL)
                return sourceURL
            }
            if proc.terminationStatus == 0, fm.isReadableFile(atPath: tmpURL.path) {
                do {
                    try fm.moveItem(at: tmpURL, to: destURL)
                } catch {
                    try? fm.removeItem(at: tmpURL)
                }
                if fm.isReadableFile(atPath: destURL.path) {
                    Self.pruneALACCache(in: cacheDir, keepURL: destURL)
                    return destURL
                }
            } else {
                try? fm.removeItem(at: tmpURL)
            }
        } catch {
            try? fm.removeItem(at: tmpURL)
        }
        return sourceURL
    }

    private static func parseByteRange(_ header: String, totalSize: Int64) -> ClosedRange<Int64>? {
        guard totalSize > 0 else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = trimmed.dropFirst("bytes=".count)
        guard !spec.contains(",") else { return nil }
        let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        let loStr = bounds[0].trimmingCharacters(in: .whitespaces)
        let hiStr = bounds[1].trimmingCharacters(in: .whitespaces)
        if loStr.isEmpty {
            guard let suffix = Int64(hiStr), suffix > 0 else { return nil }
            let start = max(0, totalSize - suffix)
            return start...(totalSize - 1)
        }
        guard let start = Int64(loStr), start >= 0, start < totalSize else { return nil }
        if hiStr.isEmpty {
            return start...(totalSize - 1)
        }
        guard let rawEnd = Int64(hiStr), rawEnd >= start else { return nil }
        return start...min(totalSize - 1, rawEnd)
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "wav": return "audio/wav"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "flac": return "audio/flac"
        case "aac": return "audio/aac"
        case "aiff", "aif": return "audio/aiff"
        default: return "application/octet-stream"
        }
    }
}
