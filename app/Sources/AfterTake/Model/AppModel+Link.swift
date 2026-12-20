import AfterTakeCore
import AppKit
import CryptoKit
import Foundation

private struct LinkProjectKindCheck: Decodable {
    var kind: String?
}

/// Thread-safe, mtime+size stamp cache for closed project summaries so `/api/v1/projects` avoids
/// re-decoding every closed folder's JSON files on every poll and can run off `MainActor`.
final class LinkSummaryCache: @unchecked Sendable {
    struct FileStamp: Equatable, Sendable {
        var size: UInt64
        var mtime: Double
    }

    struct FolderStamp: Equatable, Sendable {
        var project: FileStamp?
        var marks: FileStamp?
        var master: FileStamp?
        var masterAudio: FileStamp?
    }

    private struct Entry: Sendable {
        var stamp: FolderStamp
        var masterFileRel: String?
        var summary: LinkProjectSummary?
    }

    private static let maxEntries = 512
    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private var misses = 0

    var missCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return misses
    }

    static func fileStamp(at url: URL) -> FileStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return nil
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return FileStamp(size: size, mtime: mtime.timeIntervalSince1970)
    }

    func summary(for url: URL) -> LinkProjectSummary? {
        let key = url.standardizedFileURL
        let projectStamp = Self.fileStamp(at: key.appendingPathComponent("project.json"))
        let marksStamp = Self.fileStamp(at: key.appendingPathComponent("marks.json"))
        let masterStamp = Self.fileStamp(at: key.appendingPathComponent("master.json"))

        lock.lock()
        let cached = entries[key]
        lock.unlock()

        if let cached,
           cached.stamp.project == projectStamp,
           cached.stamp.marks == marksStamp,
           cached.stamp.master == masterStamp {
            let f = ProjectFiles(root: key)
            let audioStamp = cached.masterFileRel.flatMap { Self.fileStamp(at: f.url($0)) }
            if audioStamp == cached.stamp.masterAudio {
                return cached.summary
            }
        }

        let f = ProjectFiles(root: key)
        let computed: LinkProjectSummary?
        let masterFileRel: String?
        let masterAudioStamp: FileStamp?

        if let k = f.read(LinkProjectKindCheck.self, "project.json"), k.kind == "beat" {
            computed = nil
            masterFileRel = nil
            masterAudioStamp = nil
        } else if let m = f.read(ProjectMeta.self, "project.json") {
            let marksList = f.read(MarksFile.self, "marks.json")?.marks ?? []
            let resolvedCount = marksList.filter { $0.status == "resolved" }.count
            let mf = f.read(MasterFile.self, "master.json")
            masterFileRel = mf?.file
            masterAudioStamp = mf.flatMap { Self.fileStamp(at: f.url($0.file)) }
            let hasMaster = mf != nil && masterAudioStamp != nil
            let updated = marksList.compactMap(\.updated).max() ?? (hasMaster ? mf?.created : nil)
            computed = LinkProjectSummary(
                slug: url.lastPathComponent,
                title: m.title,
                kind: "song",
                duration: m.duration,
                marks_count: marksList.count,
                resolved_count: resolvedCount,
                has_master: hasMaster,
                updated: updated,
                open_on_mac: false
            )
        } else {
            computed = nil
            masterFileRel = nil
            masterAudioStamp = nil
        }

        let entry = Entry(
            stamp: FolderStamp(
                project: projectStamp,
                marks: marksStamp,
                master: masterStamp,
                masterAudio: masterAudioStamp
            ),
            masterFileRel: masterFileRel,
            summary: computed
        )
        lock.lock()
        misses += 1
        if entries.count >= Self.maxEntries, entries[key] == nil {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = entry
        lock.unlock()
        return computed
    }
}

extension AppModel {
    private final class WeakBox: @unchecked Sendable {
        weak var value: AppModel?
        init(_ value: AppModel) { self.value = value }
    }

    enum LinkStorageError: Error {
        case writeFailed
    }

    // MARK: - Link Server Lifecycle

    /// At launch: the Link server starts only when the feature is available and the user turned it on. While the
    /// iPhone app is not released (`phoneLinkAvailable` false) it returns at once: no server, no Bonjour, no address.
    func startLinkServerIfEnabled() {
        guard Self.phoneLinkAvailable else { return }
        linkAddresses = AfterTakeLinkServer.verifiedTailscaleIPv4Addresses()
        linkPairedDevices = linkDeviceStore.devices()
        guard !Self.debugRun, NSClassFromString("XCTestCase") == nil else { return }
        if linkEnabled {
            startLinkServer()
        }
    }

    /// Tailscale is up on this Mac (it has an address inside 100.64.0.0/10): the Link sheet's status pill.
    var linkTailscaleConnected: Bool { !linkAddresses.isEmpty }

    /// Addresses the Link sheet can advertise under the current LAN policy.
    /// Keeps `linkAddresses` strictly Tailscale-only while exposing private LAN IPv4 addresses when `linkAllowLAN` is on.
    var linkUsableAddresses: [(name: String, ip: String)] {
        guard linkAllowLAN else { return linkAddresses }
        var out = linkAddresses
        var seen = Set(linkAddresses.map(\.ip))
        for entry in AfterTakeLinkServer.localIPv4Addresses() {
            guard !LinkValidation.isTailscaleHost(entry.ip),
                  LinkValidation.peerAllowed(entry.ip, allowLAN: true),
                  seen.insert(entry.ip).inserted else { continue }
            out.append(entry)
        }
        return out
    }

    func refreshLinkNetworkInfo() {
        linkAddresses = AfterTakeLinkServer.verifiedTailscaleIPv4Addresses()
        linkPairedDevices = linkDeviceStore.devices()
        linkServer?.refreshNetworkBindings()   // Tailscale just came up: its address is listened on now
        if let s = linkServer {
            linkPIN = s.currentPIN
            linkPairingOpen = s.isPairingOpen
            linkConnectedCount = s.connectedClientCount
        } else {
            linkPairingOpen = false
        }
    }

    func openLinkPairingWindow() {
        linkServer?.openPairingWindow(seconds: 300)
        refreshLinkNetworkInfo()
    }

    func closeLinkPairingWindow() {
        linkServer?.closePairingWindow()
        linkPairingOpen = false
    }

    func startLinkServer(port: UInt16 = 48120) {
        guard Self.linkServerAllowed else { return }
        refreshLinkNetworkInfo()
        if linkServer != nil, linkRunning {
            if showLinkSheet {
                openLinkPairingWindow()
            }
            return
        }
        linkServer?.stop()
        linkServer = nil

        let box = WeakBox(self)
        // Tailscale and this Mac only, unless 같은 Wi-Fi 연결 허용 is on. Bonjour announces the server on the local
        // network, so it goes with that setting and stays off without it.
        let allowLAN = linkAllowLAN
        let makeServer: (UInt16) -> AfterTakeLinkServer = { bindPort in
            AfterTakeLinkServer(
                port: bindPort,
                serverID: self.linkServerID,
                enableBonjour: allowLAN,
                allowLAN: allowLAN,
                deviceStore: self.linkDeviceStore,
                projectsProvider: {
                    let snapshot: (urls: [URL], openRoot: URL?, openSummary: LinkProjectSummary?, cache: LinkSummaryCache)? = await MainActor.run {
                        guard let m = box.value else { return nil }
                        return (m.knownProjectURLs(), m.root?.standardizedFileURL, m.openProjectSummary(), m.linkSummaryCache)
                    }
                    guard let snapshot else { return [] }
                    return await Task.detached(priority: .userInitiated) {
                        var out: [LinkProjectSummary] = []
                        for url in snapshot.urls {
                            if let openRoot = snapshot.openRoot,
                               url.standardizedFileURL == openRoot,
                               let openSummary = snapshot.openSummary {
                                out.append(openSummary)
                            } else if let summary = snapshot.cache.summary(for: url) {
                                out.append(summary)
                            }
                        }
                        return out
                    }.value
                },
                stateProvider: { slug in
                    enum Lookup {
                        case open(LinkProjectState?)
                        case closed(URL)
                        case missing
                    }
                    let lookup: Lookup = await MainActor.run {
                        guard let m = box.value, let dir = m.linkProjectURL(for: slug) else { return .missing }
                        if dir.standardizedFileURL == m.root?.standardizedFileURL, m.meta != nil {
                            return .open(m.linkProjectState(slug: slug, inDir: dir))
                        }
                        return .closed(dir)
                    }
                    switch lookup {
                    case .open(let state):
                        return state
                    case .closed(let dir):
                        return await Task.detached(priority: .userInitiated) {
                            AppModel.readClosedLinkProjectState(inDir: dir)
                        }.value
                    case .missing:
                        return nil
                    }
                },
                projectDirProvider: { slug in
                    await MainActor.run {
                        box.value?.linkProjectURL(for: slug)
                    }
                },
                opsHandler: { slug, req in
                    try await MainActor.run {
                        try box.value?.applyMobileOps(req, forSlug: slug)
                    }
                },
                onClientsChanged: { count in
                    Task { @MainActor in
                        box.value?.linkConnectedCount = count
                    }
                },
                onDevicesChanged: { devices in
                    Task { @MainActor in
                        box.value?.linkPairedDevices = devices
                    }
                },
                onPINChanged: { newPIN in
                    Task { @MainActor in
                        box.value?.linkPIN = newPIN
                    }
                },
                onPairingChanged: { isOpen in
                    Task { @MainActor in
                        box.value?.linkPairingOpen = isOpen
                    }
                },
                onStopped: {
                    Task { @MainActor in
                        guard let m = box.value else { return }
                        m.linkRunning = false
                        m.linkConnectedCount = 0
                        m.linkPairingOpen = false
                    }
                }
            )
        }

        let server = makeServer(port)
        linkServer = server
        linkPIN = server.currentPIN
        linkPort = Int(port)
        if !Self.debugRun, NSClassFromString("XCTestCase") == nil {
            linkEnabled = true
            UserDefaults.standard.set(true, forKey: "afterTakeLinkEnabled")
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let bound = try await server.start()
                guard self.linkServer === server else { return }
                self.finishServerStart(server, boundPort: bound)
            } catch {
                guard self.linkServer === server else { return }
                // Retry on an ephemeral port if fixed port 48120 is already in use (the QR and the link carry the port)
                if port != 0 {
                    server.stop()
                    let fallback = makeServer(0)
                    self.linkServer = fallback
                    self.linkPIN = fallback.currentPIN
                    do {
                        let bound = try await fallback.start()
                        guard self.linkServer === fallback else { return }
                        self.finishServerStart(fallback, boundPort: bound)
                        return
                    } catch let retryError {
                        guard self.linkServer === fallback else { return }
                        self.handleServerStartFailure(retryError)
                        return
                    }
                }
                self.handleServerStartFailure(error)
            }
        }
    }

    private func finishServerStart(_ server: AfterTakeLinkServer, boundPort: Int) {
        linkPort = boundPort
        linkRunning = true
        linkAddresses = AfterTakeLinkServer.verifiedTailscaleIPv4Addresses()
        if showLinkSheet {
            server.openPairingWindow(seconds: 300)
            linkPairingOpen = true
        }
        status = String(localized: "iPhone 연결 준비됨 (포트 \(boundPort))")
    }

    private func handleServerStartFailure(_ error: Error) {
        linkServer = nil
        linkRunning = false
        linkConnectedCount = 0
        linkPairingOpen = false
        status = String(localized: "iPhone 연결 서버를 시작하지 못했어요: \(error.localizedDescription)")
    }

    func stopLinkServer() {
        linkServer?.stop()
        linkServer = nil
        linkRunning = false
        linkConnectedCount = 0
        linkPairingOpen = false
        linkPIN = ""
        if !Self.debugRun, NSClassFromString("XCTestCase") == nil {
            linkEnabled = false
            UserDefaults.standard.set(false, forKey: "afterTakeLinkEnabled")
        }
    }

    func stopLinkServerForQuit() {
        linkServer?.stop()
        linkServer = nil
        linkRunning = false
        linkConnectedCount = 0
        linkPairingOpen = false
    }

    func regenerateLinkPIN() {
        guard let server = linkServer else { return }
        linkPIN = server.regeneratePIN()
        server.openPairingWindow(seconds: 300)
        linkPairingOpen = true
    }

    func revokePairedDevice(id: String) {
        linkDeviceStore.revokeDevice(id: id)
        linkPairedDevices = linkDeviceStore.devices()
        linkServer?.disconnectAllClients()
        linkConnectedCount = 0
        status = String(localized: "선택한 iPhone 기기 연결을 해제했어요")
    }

    func revokePairedDevices() {
        linkDeviceStore.revokeAll()
        linkPairedDevices = []
        linkServer?.disconnectAllClients()
        linkConnectedCount = 0
        status = String(localized: "연결된 iPhone 기기를 모두 해제했어요")
    }

    /// The pairing link for the QR. nil without an address to offer: with 같은 Wi-Fi 연결 허용 off that is a
    /// Tailscale address or nothing (the server refuses any other address it is asked for).
    func linkPairingURL(host: String? = nil) -> String? {
        linkServer?.pairingURI(host: host ?? linkUsableAddresses.first?.ip)
    }

    /// 같은 Wi-Fi 연결 허용: remembered, and a running server starts again under the new rule (its listeners are
    /// bound differently). Devices stay paired; open connections close.
    func setLinkAllowLAN(_ on: Bool) {
        guard on != linkAllowLAN else { return }
        linkAllowLAN = on
        if !Self.debugRun, NSClassFromString("XCTestCase") == nil {
            UserDefaults.standard.set(on, forKey: "afterTakeLinkAllowLAN")
        }
        guard linkServer != nil else { return }
        let port = UInt16(clamping: linkPort > 0 ? linkPort : 48120)
        linkServer?.stop()
        linkServer = nil
        linkRunning = false
        linkConnectedCount = 0
        linkPairingOpen = false
        startLinkServer(port: port)
    }

    func linkQRImage(host: String? = nil) -> NSImage? {
        guard let urlString = linkPairingURL(host: host) else { return nil }
        return AfterTakeLinkServer.qrCodeImage(from: urlString, size: 220)
    }

    // MARK: - Project Directory Resolution

    private func knownProjectURLs() -> [URL] {
        var urls: [URL] = []
        var seenSlugs: Set<String> = []
        if let r = root, FileManager.default.fileExists(atPath: r.appendingPathComponent("project.json").path) {
            let slug = r.lastPathComponent
            if seenSlugs.insert(slug).inserted {
                urls.append(r)
            }
        }
        for url in Paths.listProjects() {
            let slug = url.lastPathComponent
            if seenSlugs.insert(slug).inserted {
                urls.append(url)
            }
        }
        return urls
    }

    func linkProjectURL(for slug: String) -> URL? {
        knownProjectURLs().first { $0.lastPathComponent == slug }
    }

    // MARK: - State & Summaries

    private func openProjectSummary() -> LinkProjectSummary? {
        guard let r = root, let m = meta else { return nil }
        let resolvedCount = marks.filter { $0.status == "resolved" }.count
        let updated = marks.compactMap(\.updated).max() ?? master?.created
        return LinkProjectSummary(
            slug: r.lastPathComponent,
            title: m.title,
            kind: "song",
            duration: m.duration,
            marks_count: marks.count,
            resolved_count: resolvedCount,
            has_master: master != nil,
            updated: updated,
            open_on_mac: true
        )
    }

    func linkProjectSummaries() -> [LinkProjectSummary] {
        var out: [LinkProjectSummary] = []
        for url in knownProjectURLs() {
            let isOpen = (url.standardizedFileURL == root?.standardizedFileURL)
            if isOpen, let openSummary = openProjectSummary() {
                out.append(openSummary)
                continue
            }
            if let summary = linkSummaryCache.summary(for: url) {
                out.append(summary)
            }
        }
        return out
    }

    /// The fixed versions the phone gets: the ones put away (보관) are left out, and each carries its fix number,
    /// so the phone's count per marker stays the Mac's even with some missing from the list.
    nonisolated static func linkCandidates(_ all: [Candidate], numbers: [String: Int], archived: Set<String>) -> [Candidate] {
        all.compactMap { c in
            guard !archived.contains(c.id) else { return nil }
            var c = c
            if c.storedNumber == nil, let n = numbers[c.id] { c.number = n }
            return c
        }
    }

    nonisolated static func readClosedLinkProjectState(inDir dir: URL) -> LinkProjectState? {
        let f = ProjectFiles(root: dir)
        if let k = f.read(LinkProjectKindCheck.self, "project.json"), k.kind == "beat" {
            return nil
        }
        guard let projectMeta = f.read(ProjectMeta.self, "project.json") else { return nil }
        let lyricsFile = f.read(LyricsFile.self, "lyrics.json")
        let settings = f.read(AppSettingsFile.self, "app.json")
        let lyrOffset = settings?.lyrics_offset ?? 0
        let currentMarks = f.read(MarksFile.self, "marks.json")?.marks ?? []
        let cf = f.read(CandidatesFile.self, "candidates.json")
        let currentCandidates = linkCandidates(cf?.candidates ?? [], numbers: cf?.numbers ?? [:],
                                               archived: Set(settings?.archived_candidates ?? [])).filter {
            FileManager.default.fileExists(atPath: f.url($0.file).path)
        }
        let currentMaster = f.read(MasterFile.self, "master.json").flatMap { mf in
            FileManager.default.fileExists(atPath: f.url(mf.file).path) ? mf : nil
        }
        let currentCodec: CodecFile?
        if let masterFile = currentMaster, let cf = f.read(CodecFile.self, "codec.json"),
           cf.master_file == masterFile.file, cf.recipe == CodecFile.currentRecipe,
           cf.versions.allSatisfy({ FileManager.default.fileExists(atPath: f.url($0.file).path) }) {
            currentCodec = cf
        } else {
            currentCodec = nil
        }
        let assets = buildLinkAssets(in: f, meta: projectMeta, candidates: currentCandidates,
                                     master: currentMaster, codec: currentCodec)
        let rev = computeRevision(marks: currentMarks, assets: assets,
                                  master: currentMaster, codec: currentCodec, lyricsOffset: lyrOffset)
        return LinkProjectState(
            revision: rev,
            project: projectMeta,
            lyrics: lyricsFile,
            lyrics_offset: lyrOffset,
            marks: currentMarks,
            candidates: currentCandidates,
            master: currentMaster,
            codec: currentCodec,
            assets: assets,
            peaks: nil
        )
    }

    func linkProjectState(slug: String, inDir overrideDir: URL? = nil) -> LinkProjectState? {
        guard let dir = overrideDir ?? linkProjectURL(for: slug) else { return nil }
        let isOpen = (dir.standardizedFileURL == root?.standardizedFileURL)
        guard isOpen, let projectMeta = meta else {
            return Self.readClosedLinkProjectState(inDir: dir)
        }

        let f = ProjectFiles(root: dir)
        let lyricsFile: LyricsFile? = lines.isEmpty ? nil : LyricsFile(source: nil, lines: lines)
        let lyrOffset = lyricsOffset
        let currentMarks = marks
        let fixNumbers = Dictionary(candidates.compactMap { c in number(of: c).map { (c.id, $0) } },
                                    uniquingKeysWith: { a, _ in a })
        let currentCandidates = Self.linkCandidates(candidates, numbers: fixNumbers, archived: archived)
        let currentMaster = master
        let currentCodec = codec
        let downsampledPeaks = peaks[0].map { LinkPeaks.downsample($0, sampleRate: Double(projectMeta.sample_rate)) }

        let assets = Self.buildLinkAssets(in: f, meta: projectMeta, candidates: currentCandidates,
                                          master: currentMaster, codec: currentCodec)
        let rev = Self.computeRevision(marks: currentMarks, assets: assets,
                                       master: currentMaster, codec: currentCodec, lyricsOffset: lyrOffset)

        return LinkProjectState(
            revision: rev,
            project: projectMeta,
            lyrics: lyricsFile,
            lyrics_offset: lyrOffset,
            marks: currentMarks,
            candidates: currentCandidates,
            master: currentMaster,
            codec: currentCodec,
            assets: assets,
            peaks: downsampledPeaks
        )
    }

    /// A project file as a Link asset sees it: its size, `cache_key` (path, size, modification time) and
    /// extension. A fix made again under the same id gets a new file, so a new key.
    nonisolated static func linkFileStats(in f: ProjectFiles, relPath: String) -> (size: Int, cacheKey: String, ext: String)? {
        let fileURL = f.url(relPath)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              let mtime = attrs[.modificationDate] as? Date else {
            return nil
        }
        let mtimeMs = Int64((mtime.timeIntervalSince1970 * 1000).rounded())
        let ext = fileURL.pathExtension.lowercased()
        let key = AfterTakeLinkServer.sha256Hex("\(relPath)|\(size)|\(mtimeMs)|\(ext)")
        return (size, String(key.prefix(24)), ext)
    }

    /// choose_candidate with the `cache_key` the phone heard: false when the candidate's file is another one
    /// now (made again since). No key (an older phone) passes.
    nonisolated static func linkCandidateVersionMatches(_ op: LinkOp, candidate c: Candidate, in f: ProjectFiles) -> Bool {
        guard let expected = op.expected_cache_key, !expected.isEmpty else { return true }
        return linkFileStats(in: f, relPath: c.file)?.cacheKey == expected
    }

    nonisolated static func buildLinkAssets(in f: ProjectFiles, meta: ProjectMeta, candidates: [Candidate],
                                            master: MasterFile?, codec: CodecFile?) -> [LinkAsset] {
        var assets: [LinkAsset] = []

        func fileStats(relPath: String) -> (size: Int, cacheKey: String, ext: String)? {
            linkFileStats(in: f, relPath: relPath)
        }

        if let st = fileStats(relPath: meta.audio) {
            assets.append(LinkAsset(
                asset_id: "original",
                label: String(localized: "원본"),
                kind: "original",
                format: st.ext.isEmpty ? "wav" : st.ext,
                sample_rate: meta.sample_rate,
                channels: meta.channels,
                size_bytes: st.size,
                cache_key: st.cacheKey
            ))
        }

        if let master, let st = fileStats(relPath: master.file) {
            assets.append(LinkAsset(
                asset_id: "master",
                label: String(localized: "완성본"),
                kind: "master",
                format: st.ext.isEmpty ? "wav" : st.ext,
                sample_rate: meta.sample_rate,
                channels: meta.channels,
                size_bytes: st.size,
                cache_key: st.cacheKey
            ))
        }

        for c in candidates {
            if let st = fileStats(relPath: c.file) {
                assets.append(LinkAsset(
                    asset_id: "cand:\(c.id)",
                    label: c.shownLabel,
                    mark_id: c.mark_id,
                    kind: "candidate",
                    format: st.ext.isEmpty ? "wav" : st.ext,
                    sample_rate: meta.sample_rate,
                    channels: meta.channels,
                    size_bytes: st.size,
                    cache_key: st.cacheKey
                ))
            }
        }

        if let codec {
            for v in codec.versions {
                if let st = fileStats(relPath: v.file) {
                    assets.append(LinkAsset(
                        asset_id: "codec:\(v.preset)",
                        label: v.service,
                        kind: "codec",
                        format: "f32",
                        sample_rate: Int(codec.sample_rate),
                        channels: codec.channels,
                        size_bytes: st.size,
                        cache_key: st.cacheKey
                    ))
                }
            }
        }

        return assets
    }

    nonisolated static func computeRevision(marks: [Mark], assets: [LinkAsset],
                                            master: MasterFile?, codec: CodecFile?, lyricsOffset: Double) -> String {
        struct RevPayload: Encodable {
            let marks: [Mark]
            let assetKeys: [String]
            let masterFile: String?
            let codecCreated: String?
            let lyricsOffset: Double
        }
        let payload = RevPayload(marks: marks,
                                 assetKeys: assets.map { "\($0.asset_id):\($0.cache_key)" },
                                 masterFile: master?.file, codecCreated: codec?.created,
                                 lyricsOffset: lyricsOffset)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = (try? enc.encode(payload)) ?? Data()
        let digest = SHA256.hash(data: data)
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    // MARK: - Mobile Operations (Single-Writer + Idempotent .mobile_receipts.json)

    func applyMobileOps(_ request: LinkOpBatchRequest, forSlug slug: String,
                        inDir overrideDir: URL? = nil) throws -> LinkOpBatchResponse? {
        guard let dir = overrideDir ?? linkProjectURL(for: slug) else { return nil }
        let f = ProjectFiles(root: dir)
        let isOpen = (dir.standardizedFileURL == root?.standardizedFileURL && meta != nil)

        var receiptsFile: MobileReceiptsFile
        if f.exists(".mobile_receipts.json") {
            guard let decoded = f.read(MobileReceiptsFile.self, ".mobile_receipts.json") else {
                let receiptsOut = request.ops.map {
                    LinkOpReceipt(op_id: $0.op_id, status: "rejected", mark_id: $0.mark_id, reason: "receipts_unreadable")
                }
                let state = linkProjectState(slug: slug, inDir: overrideDir)
                return LinkOpBatchResponse(receipts: receiptsOut, revision: state?.revision ?? "")
            }
            receiptsFile = decoded
        } else {
            receiptsFile = MobileReceiptsFile()
        }
        receiptsFile.repairOrder()   // a file from before the order was kept: its receipts are the oldest

        var receiptsOut: [LinkOpReceipt] = []
        var anyApplied = false
        var needsMarkFlush = false
        var engineTriggerRequested = false

        func receiptLookup(_ opID: String) -> String? {
            let scopedKey = "\(request.client_id):\(opID)"
            return receiptsFile.applied_ops[scopedKey] ?? receiptsFile.applied_ops[opID]
        }

        func recordReceipt(_ opID: String, markID: String?) {
            // past 2,000 the oldest receipts go, in the order they were recorded (never by how an id is spelled:
            // an op just applied must stay, or sending it again would apply it twice)
            receiptsFile.record(key: "\(request.client_id):\(opID)", markID: markID ?? "")
        }

        func remapOpMarkID(_ op: LinkOp, using idMap: [String: String]) -> LinkOp {
            guard op.type != .addMark, let mid = op.mark_id, let mapped = idMap[mid] else { return op }
            var copy = op
            copy.mark_id = mapped
            return copy
        }

        if isOpen {
            let maxDur = duration > 0 ? duration : Double.greatestFiniteMagnitude
            let maxNyquist = Double(meta?.sample_rate ?? 48000) / 2.0
            let rollbackMarks = marks
            let rollbackSelected = selectedMarkID
            let rollbackStale = staleChosenMarks
            var idMap: [String: String] = [:]

            for rawOp in request.ops {
                if let prior = receiptLookup(rawOp.op_id) {
                    let priorID = prior.isEmpty ? nil : prior
                    if rawOp.type == .addMark, let prov = rawOp.mark_id, let canon = priorID, prov != canon {
                        idMap[prov] = canon
                    }
                    receiptsOut.append(LinkOpReceipt(op_id: rawOp.op_id, status: "duplicate", mark_id: priorID))
                    continue
                }
                if marksUnreadable {
                    let op = remapOpMarkID(rawOp, using: idMap)
                    receiptsOut.append(LinkOpReceipt(op_id: op.op_id, status: "rejected",
                                                     mark_id: op.mark_id, reason: "marks_unreadable"))
                    continue
                }

                let op = remapOpMarkID(rawOp, using: idMap)
                let receipt = applyOpOnOpenProject(op, files: f, maxDur: maxDur, maxNyquist: maxNyquist)
                receiptsOut.append(receipt)
                if receipt.status == "applied" {
                    if rawOp.type == .addMark, let prov = rawOp.mark_id, let canon = receipt.mark_id, prov != canon {
                        idMap[prov] = canon
                    }
                    recordReceipt(op.op_id, markID: receipt.mark_id)
                    anyApplied = true
                    if op.type == .triggerRender || op.type == .triggerMaster {
                        engineTriggerRequested = true
                    } else {
                        needsMarkFlush = true
                    }
                }
            }
            if needsMarkFlush {
                guard writeMarksNow() else {
                    restoreMarksSnapshotFromMobile(rollbackMarks, selected: rollbackSelected, stale: rollbackStale)
                    throw LinkStorageError.writeFailed
                }
            }
        } else {
            guard let projMeta = f.read(ProjectMeta.self, "project.json") else { return nil }
            var marksFile: MarksFile
            if f.exists("marks.json") {
                guard let decoded = f.read(MarksFile.self, "marks.json") else {
                    let receiptsOut = request.ops.map {
                        LinkOpReceipt(op_id: $0.op_id, status: "rejected", mark_id: $0.mark_id, reason: "marks_unreadable")
                    }
                    let state = linkProjectState(slug: slug, inDir: overrideDir)
                    return LinkOpBatchResponse(receipts: receiptsOut, revision: state?.revision ?? "")
                }
                marksFile = decoded
                if decoded.schema_version > schemaVersion {
                    // written by a newer app: this one would write it back as its own version and lose what it
                    // does not know
                    let receiptsOut = request.ops.map {
                        LinkOpReceipt(op_id: $0.op_id, status: "rejected", mark_id: $0.mark_id, reason: "marks_unreadable")
                    }
                    let state = linkProjectState(slug: slug, inDir: overrideDir)
                    return LinkOpBatchResponse(receipts: receiptsOut, revision: state?.revision ?? "")
                }
            } else {
                marksFile = MarksFile(marks: [])
            }

            let lyrics = f.read(LyricsFile.self, "lyrics.json")
            let lyrOffset = f.read(AppSettingsFile.self, "app.json")?.lyrics_offset ?? 0
            let cands = (f.read(CandidatesFile.self, "candidates.json")?.candidates ?? []).filter {
                FileManager.default.fileExists(atPath: f.url($0.file).path)
            }
            let maxDur = projMeta.duration > 0 ? projMeta.duration : Double.greatestFiniteMagnitude
            let maxNyquist = Double(projMeta.sample_rate) / 2.0
            var marksModified = false
            // 보관 on a project that is not open goes into its app.json (the app's own file), not marks.json
            var settings = f.read(AppSettingsFile.self, "app.json")
            var settingsModified = false
            if settings == nil, f.exists("app.json") {
                // unreadable settings are never replaced by defaults: refuse the ops that would rewrite them
                let refused = request.ops.contains { $0.type == .archiveCandidate }
                if refused {
                    let receiptsOut = request.ops.map {
                        LinkOpReceipt(op_id: $0.op_id, status: "rejected", mark_id: $0.mark_id, reason: "settings_unreadable")
                    }
                    let state = linkProjectState(slug: slug, inDir: overrideDir)
                    return LinkOpBatchResponse(receipts: receiptsOut, revision: state?.revision ?? "")
                }
            }

            var idMap: [String: String] = [:]
            for rawOp in request.ops {
                if let prior = receiptLookup(rawOp.op_id) {
                    let priorID = prior.isEmpty ? nil : prior
                    if rawOp.type == .addMark, let prov = rawOp.mark_id, let canon = priorID, prov != canon {
                        idMap[prov] = canon
                    }
                    receiptsOut.append(LinkOpReceipt(op_id: rawOp.op_id, status: "duplicate", mark_id: priorID))
                    continue
                }
                let op = remapOpMarkID(rawOp, using: idMap)
                let receipt = applyOpOnClosedProject(op, marks: &marksFile.marks, lyrics: lyrics,
                                                     lyricsOffset: lyrOffset, candidates: cands,
                                                     maxDur: maxDur, maxNyquist: maxNyquist, files: f)
                receiptsOut.append(receipt)
                if receipt.status == "applied" {
                    if rawOp.type == .addMark, let prov = rawOp.mark_id, let canon = receipt.mark_id, prov != canon {
                        idMap[prov] = canon
                    }
                    recordReceipt(op.op_id, markID: receipt.mark_id)
                    anyApplied = true
                    if op.type == .archiveCandidate, let cid = op.candidate_id {
                        var s = settings ?? AppSettingsFile()
                        var put = s.archived_candidates ?? []
                        if !put.contains(cid) { put.append(cid) }
                        s.archived_candidates = put
                        settings = s
                        settingsModified = true
                    } else {
                        marksModified = true
                    }
                }
            }
            if marksModified {
                guard f.write(marksFile, "marks.json") else {
                    throw LinkStorageError.writeFailed
                }
            }
            if settingsModified, let settings {
                guard f.write(settings, "app.json") else {
                    throw LinkStorageError.writeFailed
                }
            }
        }

        if anyApplied {
            if !f.write(receiptsFile, ".mobile_receipts.json") {
                throw LinkStorageError.writeFailed
            }
            if needsMarkFlush || !isOpen || engineTriggerRequested {
                linkServer?.broadcastChange(slug: slug)
            }
        }

        let updatedState = linkProjectState(slug: slug, inDir: overrideDir)
        return LinkOpBatchResponse(receipts: receiptsOut, revision: updatedState?.revision ?? "")
    }

    private func validatedBand(fmin: Double?, fmax: Double?, maxNyquist: Double) -> (ok: Bool, fmin: Double?, fmax: Double?) {
        guard fmin != nil || fmax != nil else { return (true, nil, nil) }
        guard let a = fmin, let b = fmax, a.isFinite, b.isFinite, a >= 20, b > a, b <= maxNyquist else {
            return (false, nil, nil)
        }
        return (true, a.rounded(), b.rounded())
    }

    private func applyOpOnOpenProject(_ op: LinkOp, files f: ProjectFiles,
                                      maxDur: Double, maxNyquist: Double) -> LinkOpReceipt {
        switch op.type {
        case .addMark:
            guard let rawStart = op.start, rawStart.isFinite else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", reason: "invalid_start")
            }
            let rawEnd = op.end ?? rawStart
            guard rawEnd.isFinite else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", reason: "invalid_end")
            }
            let bandCheck = validatedBand(fmin: op.fmin, fmax: op.fmax, maxNyquist: maxNyquist)
            guard bandCheck.ok else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", reason: "invalid_band")
            }
            var lo = max(0, min(maxDur, min(rawStart, rawEnd)))
            var hi = max(0, min(maxDur, max(rawStart, rawEnd)))
            if hi < lo { swap(&lo, &hi) }
            let now = ISO.now()
            let cleanID: String
            if let provided = op.mark_id, LinkValidation.isValidMarkID(provided),
               !marks.contains(where: { $0.id == provided }) {
                cleanID = provided
            } else {
                cleanID = "m" + String(UUID().uuidString.prefix(6)).lowercased()
            }
            var m = Mark(
                id: cleanID,
                start: lo.rounded(toPlaces: 4),
                end: hi.rounded(toPlaces: 4),
                kind: op.kind ?? lastKind,
                note: String((op.note ?? "").prefix(2000)),
                amount: op.amount ?? .normal,
                keep: ["melody", "timing"],
                anchor: anchor(for: lo),
                status: "open",
                chosen_candidate_id: nil,
                created: now,
                updated: now,
                source: "ios"
            )
            m.fmin = bandCheck.fmin
            m.fmax = bandCheck.fmax
            let saved = addMarkFromMobile(m)
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: saved.id)

        case .updateMark:
            guard let id = op.mark_id, marks.contains(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            if op.clear_band != true {
                let bandCheck = validatedBand(fmin: op.fmin, fmax: op.fmax, maxNyquist: maxNyquist)
                guard bandCheck.ok else {
                    return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "invalid_band")
                }
            }
            updateMark(id) { m in
                if let s = op.start, s.isFinite {
                    m.start = max(0, min(maxDur, s)).rounded(toPlaces: 4)
                    if op.end == nil && m.end < m.start { m.end = m.start }
                }
                if let e = op.end, e.isFinite {
                    m.end = max(0, min(maxDur, e)).rounded(toPlaces: 4)
                }
                if let k = op.kind { m.kind = k }
                if let note = op.note { m.note = String(note.prefix(2000)) }
                if let amt = op.amount { m.amount = amt }
                if op.clear_band == true {
                    m.fmin = nil
                    m.fmax = nil
                } else if let f0 = op.fmin, let f1 = op.fmax {
                    m.fmin = f0.rounded()
                    m.fmax = f1.rounded()
                }
            }
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .deleteMark:
            guard let id = op.mark_id, marks.contains(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            deleteMark(id)
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .chooseCandidate:
            guard let id = op.mark_id, marks.contains(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            if op.keep_original == true {
                choose(nil, for: id)
                return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)
            }
            guard let cid = op.candidate_id,
                  let c = candidates.first(where: { $0.id == cid && $0.mark_id == id }),
                  FileManager.default.fileExists(atPath: f.url(c.file).path) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "candidate_not_found")
            }
            // the phone heard another version of this fix (made again since): it has to listen again
            guard Self.linkCandidateVersionMatches(op, candidate: c, in: f) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "candidate_version_changed")
            }
            choose(c, for: id)
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .reopenMark:
            guard let id = op.mark_id, marks.contains(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            reopen(id)
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .archiveCandidate:
            guard let id = op.mark_id, let m = marks.first(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            guard let cid = op.candidate_id, let c = candidates.first(where: { $0.id == cid && $0.mark_id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "candidate_not_found")
            }
            guard m.chosen_candidate_id != cid else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "candidate_chosen")
            }
            archive([c])
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .requestAI:
            guard let id = op.mark_id, marks.contains(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            if op.requested == false {
                cancelRequest(id)
            } else {
                request(id)
            }
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .triggerRender:
            guard let id = op.mark_id, let m = marks.first(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            guard renderingMarkID == nil else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "busy")
            }
            guard cards(for: m).contains(where: \.isActive) || cardCandidate(for: id) != nil else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "no_active_effects")
            }
            guard writeMarksNow() else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id,
                                     reason: marksUnreadable ? "marks_unreadable" : "save_failed")
            }
            scheduleRender(id)
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .triggerMaster:
            guard masterWork == nil, renderingMarkID == nil, renderAgain.isEmpty, renderWork.isEmpty else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", reason: "busy")
            }
            guard marksWritten() else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected",
                                     reason: marksUnreadable ? "marks_unreadable" : "save_failed")
            }
            guard buildMaster() else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", reason: "busy")
            }
            return LinkOpReceipt(op_id: op.op_id, status: "applied")
        }
    }

    private func applyOpOnClosedProject(_ op: LinkOp, marks: inout [Mark], lyrics: LyricsFile?,
                                        lyricsOffset: Double, candidates: [Candidate],
                                        maxDur: Double, maxNyquist: Double, files: ProjectFiles? = nil) -> LinkOpReceipt {
        switch op.type {
        case .addMark:
            guard let rawStart = op.start, rawStart.isFinite else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", reason: "invalid_start")
            }
            let rawEnd = op.end ?? rawStart
            guard rawEnd.isFinite else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", reason: "invalid_end")
            }
            let bandCheck = validatedBand(fmin: op.fmin, fmax: op.fmax, maxNyquist: maxNyquist)
            guard bandCheck.ok else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", reason: "invalid_band")
            }
            var lo = max(0, min(maxDur, min(rawStart, rawEnd)))
            var hi = max(0, min(maxDur, max(rawStart, rawEnd)))
            if hi < lo { swap(&lo, &hi) }
            let now = ISO.now()
            let cleanID: String
            if let provided = op.mark_id, LinkValidation.isValidMarkID(provided),
               !marks.contains(where: { $0.id == provided }) {
                cleanID = provided
            } else {
                cleanID = "m" + String(UUID().uuidString.prefix(6)).lowercased()
            }
            var m = Mark(
                id: cleanID,
                start: lo.rounded(toPlaces: 4),
                end: hi.rounded(toPlaces: 4),
                kind: op.kind ?? .noise,
                note: String((op.note ?? "").prefix(2000)),
                amount: op.amount ?? .normal,
                keep: ["melody", "timing"],
                anchor: LinkAnchorHelper.anchor(for: lo, in: lyrics, offset: lyricsOffset),
                status: "open",
                chosen_candidate_id: nil,
                created: now,
                updated: now,
                source: "ios"
            )
            m.fmin = bandCheck.fmin
            m.fmax = bandCheck.fmax
            if let same = marks.first(where: { Self.isSameSpot($0, m) }) {
                return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: same.id)
            }
            marks.append(m)
            marks.sort { $0.start < $1.start }
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: m.id)

        case .updateMark:
            guard let id = op.mark_id, let idx = marks.firstIndex(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            if op.clear_band != true {
                let bandCheck = validatedBand(fmin: op.fmin, fmax: op.fmax, maxNyquist: maxNyquist)
                guard bandCheck.ok else {
                    return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "invalid_band")
                }
            }
            var m = marks[idx]
            if let s = op.start, s.isFinite {
                m.start = max(0, min(maxDur, s)).rounded(toPlaces: 4)
                if op.end == nil && m.end < m.start { m.end = m.start }
            }
            if let e = op.end, e.isFinite {
                m.end = max(0, min(maxDur, e)).rounded(toPlaces: 4)
            }
            if m.end < m.start { swap(&m.start, &m.end) }
            if let k = op.kind { m.kind = k }
            if let note = op.note { m.note = String(note.prefix(2000)) }
            if let amt = op.amount { m.amount = amt }
            if op.clear_band == true {
                m.fmin = nil
                m.fmax = nil
            } else if let f0 = op.fmin, let f1 = op.fmax {
                m.fmin = f0.rounded()
                m.fmax = f1.rounded()
            }
            m.anchor = LinkAnchorHelper.anchor(for: m.start, in: lyrics, offset: lyricsOffset)
            m.updated = ISO.now()
            marks[idx] = m
            marks.sort { $0.start < $1.start }
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .deleteMark:
            guard let id = op.mark_id, let idx = marks.firstIndex(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            marks.remove(at: idx)
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .chooseCandidate:
            guard let id = op.mark_id, let idx = marks.firstIndex(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            if op.keep_original == true {
                marks[idx].status = "resolved"
                marks[idx].chosen_candidate_id = "original"
                marks[idx].updated = ISO.now()
                return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)
            }
            guard let cid = op.candidate_id, let c = candidates.first(where: { $0.id == cid && $0.mark_id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "candidate_not_found")
            }
            if let files, !Self.linkCandidateVersionMatches(op, candidate: c, in: files) {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "candidate_version_changed")
            }
            marks[idx].status = "resolved"
            marks[idx].chosen_candidate_id = cid
            marks[idx].updated = ISO.now()
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .reopenMark:
            guard let id = op.mark_id, let idx = marks.firstIndex(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            marks[idx].status = "open"
            marks[idx].chosen_candidate_id = nil
            marks[idx].updated = ISO.now()
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .requestAI:
            guard let id = op.mark_id, let idx = marks.firstIndex(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            marks[idx].requested = (op.requested == false) ? nil : ISO.now()
            marks[idx].updated = ISO.now()
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)

        case .archiveCandidate:
            guard let id = op.mark_id, let m = marks.first(where: { $0.id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
            }
            guard let cid = op.candidate_id, candidates.contains(where: { $0.id == cid && $0.mark_id == id }) else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "candidate_not_found")
            }
            guard m.chosen_candidate_id != cid else {
                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: id, reason: "candidate_chosen")
            }
            return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id)   // the caller keeps it in app.json

        case .triggerRender, .triggerMaster:
            return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "project_not_open")
        }
    }
}
