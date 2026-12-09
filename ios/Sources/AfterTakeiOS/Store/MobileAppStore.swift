import AfterTakeCore
import AVFoundation
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

@MainActor
final class MobilePlayClock: ObservableObject {
    @Published var time: Double = 0
}

@MainActor
final class MobileAppStore: ObservableObject {
    private final class PCMTransferBox: @unchecked Sendable {
        let pcm: PCM
        let peaks: LinkPeaks?
        init(pcm: PCM, peaks: LinkPeaks?) {
            self.pcm = pcm
            self.peaks = peaks
        }
    }

    private final class PCMGainBox: @unchecked Sendable {
        let p0: PCM
        let p1: PCM
        init(p0: PCM, p1: PCM) {
            self.p0 = p0
            self.p1 = p1
        }
    }

    // MARK: - Discovery & Connection State

    let browser = BonjourBrowser()
    let clock = MobilePlayClock()

    @Published private(set) var isPaired = false
    @Published private(set) var isOnline = false
    @Published var pairedServerID: String = ""
    @Published var pairedHost: String = ""
    @Published var pairedPort: Int = 48120
    @Published var pairedServerName: String = ""
    @Published var isPairing = false
    @Published var pairingError: String?
    @Published var showPairingSheet = false
    @Published var pendingPairingPayload: LinkPairingPayload?

    // MARK: - Library & Sync State

    @Published private(set) var projects: [LinkProjectSummary] = []
    @Published private(set) var isLoadingProjects = false
    @Published private(set) var activeSlug: String?
    @Published private(set) var projectState: LinkProjectState?
    @Published private(set) var localPeaks: LinkPeaks?
    @Published private(set) var pendingOpsBySlug: [String: [LinkOp]] = [:]
    @Published private(set) var isSyncingOps = false
    @Published var toastMessage: String?

    // MARK: - Audio & Editing State

    @Published var selectedAssetID: String = "original"
    @Published var comparisonAssetID: String?
    @Published var hearDifference: Bool = false { didSet { applyActiveTap() } }
    @Published private(set) var loadingAssetIDs: Set<String> = []
    @Published private(set) var loadedAssetIDs: Set<String> = []
    @Published private(set) var isPlaying = false
    @Published var looping = false {
        didSet {
            applyLoop()
            updateNowPlayingInfo()
        }
    }
    @Published var selectedMarkID: String? {
        didSet {
            applyLoudnessGains()
        }
    }
    @Published var speed: Float = 1 {
        didSet {
            player?.rate = speed
            updateNowPlayingInfo()
        }
    }
    @Published var loudnessMatch = true { didSet { applyLoudnessGains() } }

    var referenceLabel: String {
        if let cmp = comparisonAssetID, cmp.hasPrefix("codec:"),
           projectState?.assets.contains(where: { $0.asset_id == "master" }) == true {
            return "완성본"
        }
        return "원본"
    }

    var currentTime: Double {
        get { clock.time }
        set { clock.time = newValue }
    }

    static let speeds: [Float] = [0.5, 0.75, 1.0]

    private let client = LinkClient()
    private let defaults = UserDefaults.standard
    private let appSupportRoot: URL
    private let cacheRoot: URL
    private let deviceID: String

    private var sessionGeneration = 0
    private var loadGeneration = 0
    private var stateSlug: String?
    private var isFlushingAll = false
    private var pendingFlushRescan = false
    private var isRecoveringBonjour = false
    private var lastSceneActive = true
    private var wasPlayingBeforeInterruption = false

    private var sseTask: Task<Void, Never>?
    private var cursorTimer: Timer?
    private var toastTask: Task<Void, Never>?

    private var player: Player?
    private var slot0AssetID: String?
    private var slot0CacheKey: String?
    private var slot1AssetID: String?
    private var slot1CacheKey: String?
    private var inFlightLoads: [Int: (cacheKey: String, token: UUID)] = [:]
    private var slotLoadTasks: [Int: Task<Void, Never>] = [:]
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    private static let serverIDKey = "afterTakeLink.serverID"
    private static let hostKey = "afterTakeLink.host"
    private static let portKey = "afterTakeLink.port"
    private static let serverNameKey = "afterTakeLink.serverName"

    init() {
        let baseSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let baseCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.appSupportRoot = baseSupport.appendingPathComponent("AfterTakeLink", isDirectory: true)
        self.cacheRoot = baseCache.appendingPathComponent("AfterTakeLink", isDirectory: true)
        self.deviceID = KeychainTokenStore.loadOrCreateDeviceID()

        try? FileManager.default.createDirectory(at: appSupportRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)

        self.pairedHost = defaults.string(forKey: Self.hostKey) ?? ""
        let storedPort = defaults.integer(forKey: Self.portKey)
        self.pairedPort = storedPort > 0 ? storedPort : 48120
        self.pairedServerName = defaults.string(forKey: Self.serverNameKey) ?? ""
        let savedID = defaults.string(forKey: Self.serverIDKey) ?? ""
        self.pairedServerID = savedID.isEmpty ? (pairedHost.isEmpty ? "" : "legacy-\(pairedHost)") : savedID

        self.isPaired = !pairedServerID.isEmpty && !pairedHost.isEmpty
            && (KeychainTokenStore.loadToken(forServerID: pairedServerID) != nil)

        restoreServerLocalState()
        installAudioSessionNotifications()
        installRemoteCommands()

        if isPaired {
            startSSE()
            Task {
                await refreshProjects()
                await flushAllPendingOps()
            }
        }
    }

    deinit {
        sseTask?.cancel()
        cursorTimer?.invalidate()
        for (_, t) in slotLoadTasks { t.cancel() }
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = routeChangeObserver { NotificationCenter.default.removeObserver(obs) }
    }

    // MARK: - Server-Scoped Directories

    private var activeServerScope: String {
        Self.safeFilename(pairedServerID.isEmpty ? "default" : pairedServerID)
    }

    private var serverSupportDir: URL {
        appSupportRoot.appendingPathComponent(activeServerScope, isDirectory: true)
    }

    private var serverCacheDir: URL {
        cacheRoot.appendingPathComponent(activeServerScope, isDirectory: true)
    }

    private var pendingOpsURL: URL {
        serverSupportDir.appendingPathComponent("pending_ops.json")
    }

    private var projectsCacheURL: URL {
        serverSupportDir.appendingPathComponent("projects.json")
    }

    // MARK: - Pairing & SSE Lifecycle

    func handleIncomingURL(_ url: URL) {
        guard let payload = LinkPairingPayload(url: url),
              LinkValidation.isAllowedLocalHost(payload.host) else {
            return
        }
        pendingPairingPayload = payload
        showPairingSheet = true
    }

    func pair(host: String, port: Int, pin: String) async -> Bool {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPIN = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, port > 0, port <= 65535 else {
            pairingError = "Mac 주소 또는 포트를 확인해 주세요."
            return false
        }
        guard !cleanPIN.isEmpty else {
            pairingError = "Mac 화면에 표시된 6자리 PIN을 입력해 주세요."
            return false
        }

        isPairing = true
        pairingError = nil
        defer { isPairing = false }

        do {
            let resp = try await client.pair(
                host: cleanHost,
                port: port,
                pin: cleanPIN,
                deviceName: UIDevice.current.name,
                deviceID: deviceID
            )
            let newServerID = resp.server_id?.isEmpty == false ? resp.server_id! : "legacy-\(cleanHost)"
            guard KeychainTokenStore.saveToken(resp.token, forServerID: newServerID) else {
                pairingError = "기기의 키체인에 인증 토큰을 저장하지 못했어요."
                return false
            }

            let switchedServer = !pairedServerID.isEmpty && pairedServerID != newServerID
            if switchedServer {
                resetSessionForServerSwitch()
            }

            pairedServerID = newServerID
            pairedHost = cleanHost
            pairedPort = port
            pairedServerName = resp.server_name
            defaults.set(newServerID, forKey: Self.serverIDKey)
            defaults.set(cleanHost, forKey: Self.hostKey)
            defaults.set(port, forKey: Self.portKey)
            defaults.set(resp.server_name, forKey: Self.serverNameKey)
            isPaired = true
            pendingPairingPayload = nil

            restoreServerLocalState()
            startSSE()
            await refreshProjects()
            await flushAllPendingOps()
            if let slug = activeSlug {
                await loadProject(slug: slug)
            }
            showToast("\(resp.server_name)에 연결됐어요")
            return true
        } catch {
            pairingError = error.localizedDescription
            return false
        }
    }

    func updateConnectionEndpoint(host: String, port: Int) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, port > 0, port <= 65535 else { return }
        pairedHost = cleanHost
        pairedPort = port
        defaults.set(cleanHost, forKey: Self.hostKey)
        defaults.set(port, forKey: Self.portKey)
        startSSE()
        Task {
            await refreshProjects()
            await flushAllPendingOps()
            if let slug = activeSlug {
                await loadProject(slug: slug)
            }
        }
    }

    func unpair() {
        let oldID = pairedServerID
        sseTask?.cancel()
        sseTask = nil
        if !oldID.isEmpty {
            KeychainTokenStore.deleteToken(forServerID: oldID)
        }
        resetSessionForServerSwitch()
        pairedServerID = ""
        pairedServerName = ""
        defaults.removeObject(forKey: Self.serverIDKey)
        defaults.removeObject(forKey: Self.serverNameKey)
        isPaired = false
        isOnline = false
        showToast("Mac 연결을 해제했어요")
    }

    private func resetSessionForServerSwitch() {
        sessionGeneration &+= 1
        loadGeneration &+= 1
        teardownPlayer()
        activeSlug = nil
        stateSlug = nil
        projectState = nil
        localPeaks = nil
        projects = []
        pendingOpsBySlug = [:]
        selectedMarkID = nil
        selectedAssetID = "original"
        comparisonAssetID = nil
        hearDifference = false
    }

    func handleScenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            lastSceneActive = true
            if isPlaying {
                currentTime = player?.currentTime ?? currentTime
                startCursorTimer()
            }
            guard isPaired else { return }
            if sseTask == nil {
                startSSE()
            }
            Task {
                await refreshProjects()
                await flushAllPendingOps()
                if let slug = activeSlug {
                    await refreshActiveProjectStateOnly(forSlug: slug)
                }
            }
        case .background:
            lastSceneActive = false
            cursorTimer?.invalidate()
            cursorTimer = nil
            updateNowPlayingInfo()
        default:
            break
        }
    }

    private func startSSE() {
        sseTask?.cancel()
        guard isPaired, !pairedServerID.isEmpty,
              let token = KeychainTokenStore.loadToken(forServerID: pairedServerID) else {
            isOnline = false
            return
        }
        let sGen = sessionGeneration
        let host = pairedHost
        let port = pairedPort
        sseTask = client.streamEvents(
            host: host,
            port: port,
            token: token,
            onStateChange: { [weak self] connected in
                await MainActor.run {
                    guard let self, self.sessionGeneration == sGen else { return }
                    self.isOnline = connected
                }
            },
            onUnauthorized: { [weak self] in
                await MainActor.run {
                    guard let self, self.sessionGeneration == sGen else { return }
                    self.handleUnauthorizedError()
                }
            },
            onConnectionFailure: { [weak self] failures in
                await MainActor.run {
                    guard let self, self.sessionGeneration == sGen, failures >= 2 else { return }
                    self.attemptBonjourRecovery()
                }
            },
            onEvent: { [weak self] event in
                await MainActor.run {
                    guard let self, self.sessionGeneration == sGen else { return }
                    self.handleSSEEvent(event)
                }
            }
        )
    }

    private func attemptBonjourRecovery() {
        guard !isRecoveringBonjour, !pairedServerName.isEmpty else { return }
        isRecoveringBonjour = true
        let targetName = pairedServerName
        let sGen = sessionGeneration
        Task {
            let resolved = await BonjourBrowser.resolveHost(named: targetName, timeout: 4.0)
            await MainActor.run {
                self.isRecoveringBonjour = false
                guard self.sessionGeneration == sGen, let resolved else { return }
                if resolved.host != self.pairedHost || resolved.port != self.pairedPort {
                    self.updateConnectionEndpoint(host: resolved.host, port: resolved.port)
                }
            }
        }
    }

    private func handleSSEEvent(_ evt: LinkEvent) {
        switch evt.event {
        case "hello":
            Task {
                await refreshProjects()
                await flushAllPendingOps()
                if let active = activeSlug {
                    await refreshActiveProjectStateOnly(forSlug: active)
                }
            }
        case "changed":
            let slugMissingFromList = evt.slug.map { s in !projects.contains(where: { $0.slug == s }) } ?? true
            Task {
                if slugMissingFromList {
                    await refreshProjects()
                }
                if let active = activeSlug, evt.slug == nil || evt.slug == active {
                    await flushPendingOps(for: active)
                    await refreshActiveProjectStateOnly(forSlug: active)
                }
            }
        default:
            break
        }
    }

    // MARK: - Projects & State

    func refreshProjects() async {
        guard isPaired, let token = KeychainTokenStore.loadToken(forServerID: pairedServerID) else { return }
        let sGen = sessionGeneration
        isLoadingProjects = true
        defer { isLoadingProjects = false }
        do {
            let list = try await client.fetchProjects(host: pairedHost, port: pairedPort, token: token)
            guard sessionGeneration == sGen else { return }
            projects = list
            isOnline = true
            writeCachedProjects(list)
        } catch LinkClientError.unauthorized {
            if sessionGeneration == sGen { handleUnauthorizedError() }
        } catch {
            // Keep restored/existing list offline
        }
    }

    func loadProject(slug: String) async {
        let switchedSong = activeSlug != slug
        let sGen = sessionGeneration
        loadGeneration &+= 1
        let lGen = loadGeneration
        activeSlug = slug

        if switchedSong {
            teardownPlayer()
            stateSlug = nil
            projectState = nil
            localPeaks = nil
            selectedMarkID = nil
            selectedAssetID = "original"
            comparisonAssetID = nil
            hearDifference = false
            currentTime = 0
            looping = false
        }

        if let cached = readCachedState(slug: slug), sessionGeneration == sGen, loadGeneration == lGen {
            let rebased = rebasedState(cached, slug: slug)
            applyProjectState(rebased, slug: slug)
        }

        guard isPaired, let token = KeychainTokenStore.loadToken(forServerID: pairedServerID) else { return }
        do {
            await flushPendingOps(for: slug)
            guard sessionGeneration == sGen, activeSlug == slug, loadGeneration == lGen else { return }
            let remote = try await client.fetchState(host: pairedHost, port: pairedPort, token: token, slug: slug)
            guard sessionGeneration == sGen, activeSlug == slug, loadGeneration == lGen else { return }
            isOnline = true
            writeCachedState(remote, slug: slug)
            let rebased = rebasedState(remote, slug: slug)
            applyProjectState(rebased, slug: slug)
        } catch LinkClientError.unauthorized {
            if sessionGeneration == sGen { handleUnauthorizedError() }
        } catch {
            if sessionGeneration == sGen, activeSlug == slug, loadGeneration == lGen, projectState == nil {
                showToast("곡 정보를 불러오지 못했어요")
            }
        }
    }

    private func refreshActiveProjectStateOnly(forSlug slug: String) async {
        guard activeSlug == slug, isPaired,
              let token = KeychainTokenStore.loadToken(forServerID: pairedServerID) else { return }
        let sGen = sessionGeneration
        let lGen = loadGeneration
        do {
            let remote = try await client.fetchState(host: pairedHost, port: pairedPort, token: token, slug: slug)
            guard sessionGeneration == sGen, activeSlug == slug, loadGeneration == lGen else { return }
            isOnline = true
            writeCachedState(remote, slug: slug)
            let rebased = rebasedState(remote, slug: slug)
            applyProjectState(rebased, slug: slug)
        } catch LinkClientError.unauthorized {
            if sessionGeneration == sGen { handleUnauthorizedError() }
        } catch {
            // Ignore transient refresh failure
        }
    }

    private func rebasedState(_ state: LinkProjectState, slug: String) -> LinkProjectState {
        guard let ops = pendingOpsBySlug[slug], !ops.isEmpty else { return state }
        var copy = state
        for op in ops {
            applyOp(op, to: &copy)
        }
        return copy
    }

    private func applyProjectState(_ state: LinkProjectState, slug: String) {
        guard state.project.sample_rate > 0, state.project.channels > 0, state.project.channels <= 2 else {
            showToast("지원하지 않는 오디오 형식이에요")
            return
        }

        stateSlug = slug
        projectState = state
        if let peaks = state.peaks, peaks.mins.count == peaks.maxs.count {
            localPeaks = peaks
        }
        if let sel = selectedMarkID, !state.marks.contains(where: { $0.id == sel }) {
            selectedMarkID = nil
            if looping { looping = false }
        }
        if player == nil {
            let p = Player(sampleRate: Double(state.project.sample_rate), channels: state.project.channels)
            p.rate = speed
            player = p
        }

        if comparisonAssetID == nil {
            if state.assets.contains(where: { $0.asset_id == "master" }) {
                comparisonAssetID = "master"
            } else if let mID = selectedMarkID,
                      let m = state.marks.first(where: { $0.id == mID }),
                      let cid = m.chosen_candidate_id,
                      state.assets.contains(where: { $0.asset_id == "cand:\(cid)" }) {
                comparisonAssetID = "cand:\(cid)"
            } else if let firstCand = state.assets.first(where: { $0.kind == "candidate" }) {
                comparisonAssetID = firstCand.asset_id
            }
        } else if let cmp = comparisonAssetID, !state.assets.contains(where: { $0.asset_id == cmp }) {
            let replacement = state.assets.first(where: { $0.asset_id == "master" })?.asset_id
            comparisonAssetID = replacement
            if selectedAssetID == cmp {
                selectedAssetID = "original"
                hearDifference = false
                applyActiveTap()
            }
            if replacement == nil {
                clearSlot(1)
            }
        }

        // Prune stale disk audio files that are no longer referenced by any current asset
        pruneStaleAudioFiles(slug: slug, validAssets: state.assets)

        // Slot 0 holds Master when comparing a codec preview (if available), otherwise Original
        let wantSlot0ID: String
        if let cmp = comparisonAssetID, cmp.hasPrefix("codec:"),
           state.assets.contains(where: { $0.asset_id == "master" }) {
            wantSlot0ID = "master"
        } else {
            wantSlot0ID = "original"
        }
        if let slot0Asset = state.assets.first(where: { $0.asset_id == wantSlot0ID }) {
            ensureAssetLoaded(slot0Asset, intoSlot: 0, state: state, slug: slug, switchToWhenReady: false)
        }
        if let cmpID = comparisonAssetID,
           let cmpAsset = state.assets.first(where: { $0.asset_id == cmpID }) {
            ensureAssetLoaded(cmpAsset, intoSlot: 1, state: state, slug: slug, switchToWhenReady: selectedAssetID == cmpID)
        }
        updateNowPlayingInfo()
    }

    // MARK: - 2-Slot Memory-Budgeted Audio Engine

    private func teardownPlayer() {
        cursorTimer?.invalidate()
        cursorTimer = nil
        for (_, t) in slotLoadTasks { t.cancel() }
        slotLoadTasks.removeAll()
        inFlightLoads.removeAll()
        player?.pause()
        player?.setSource(0, nil)
        player?.setSource(1, nil)
        player = nil
        slot0AssetID = nil
        slot0CacheKey = nil
        slot1AssetID = nil
        slot1CacheKey = nil
        loadedAssetIDs.removeAll()
        loadingAssetIDs.removeAll()
        isPlaying = false
        wasPlayingBeforeInterruption = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func clearSlot(_ slot: Int) {
        slotLoadTasks[slot]?.cancel()
        slotLoadTasks.removeValue(forKey: slot)
        inFlightLoads.removeValue(forKey: slot)
        player?.setSource(slot, nil)
        if slot == 0 {
            if let old = slot0AssetID { loadedAssetIDs.remove(old) }
            slot0AssetID = nil
            slot0CacheKey = nil
        } else {
            if let old = slot1AssetID { loadedAssetIDs.remove(old) }
            slot1AssetID = nil
            slot1CacheKey = nil
        }
    }

    func selectSource(assetID: String) {
        selectedAssetID = assetID
        guard let state = projectState, let slug = stateSlug else { return }

        if assetID == "original" {
            hearDifference = false
            // If slot 0 was temporarily holding master for codec A/B, restore original
            if slot0AssetID != "original", let orig = state.assets.first(where: { $0.asset_id == "original" }) {
                ensureAssetLoaded(orig, intoSlot: 0, state: state, slug: slug, switchToWhenReady: false)
            }
            applyActiveTap()
            return
        }

        comparisonAssetID = assetID
        guard let asset = state.assets.first(where: { $0.asset_id == assetID }) else { return }

        let needRefID = (assetID.hasPrefix("codec:") && state.assets.contains(where: { $0.asset_id == "master" }))
            ? "master" : "original"
        if let refAsset = state.assets.first(where: { $0.asset_id == needRefID }) {
            ensureAssetLoaded(refAsset, intoSlot: 0, state: state, slug: slug, switchToWhenReady: false)
        }

        if slot1AssetID == assetID, slot1CacheKey == asset.cache_key, loadedAssetIDs.contains(assetID) {
            applyActiveTap()
        } else {
            // While reloading slot 1, route active tap to slot 0 safely instead of leaving output silent
            if slot1AssetID != assetID || slot1CacheKey != asset.cache_key {
                _ = player?.setActive(0)
            }
            ensureAssetLoaded(asset, intoSlot: 1, state: state, slug: slug, switchToWhenReady: true)
        }
    }

    private func applyActiveTap() {
        guard let player else { return }
        if selectedAssetID == "original" {
            _ = player.setActive(0)
        } else if let cmp = comparisonAssetID, slot1AssetID == cmp, loadedAssetIDs.contains(cmp) {
            let tap = hearDifference ? Player.removed(1) : 1
            if !player.setActive(tap) {
                _ = player.setActive(0)
            }
        } else {
            _ = player.setActive(0)
        }
    }

    private func ensureAssetLoaded(_ asset: LinkAsset, intoSlot slot: Int, state: LinkProjectState,
                                   slug: String, switchToWhenReady: Bool) {
        let loadedID = (slot == 0) ? slot0AssetID : slot1AssetID
        let loadedKey = (slot == 0) ? slot0CacheKey : slot1CacheKey
        if loadedID == asset.asset_id, loadedKey == asset.cache_key, loadedAssetIDs.contains(asset.asset_id) {
            if switchToWhenReady { applyActiveTap() }
            return
        }
        if let activeLoad = inFlightLoads[slot], activeLoad.cacheKey == asset.cache_key {
            return
        }

        slotLoadTasks[slot]?.cancel()
        if slot == 0 && (slot0AssetID != asset.asset_id || slot0CacheKey != asset.cache_key) {
            if let old = slot0AssetID { loadedAssetIDs.remove(old) }
            slot0AssetID = nil
            slot0CacheKey = nil
            player?.setSource(0, nil)
        } else if slot == 1 && (slot1AssetID != asset.asset_id || slot1CacheKey != asset.cache_key) {
            if let old = slot1AssetID { loadedAssetIDs.remove(old) }
            slot1AssetID = nil
            slot1CacheKey = nil
            player?.setSource(1, nil)
        }

        let loadToken = UUID()
        inFlightLoads[slot] = (asset.cache_key, loadToken)
        loadingAssetIDs.insert(asset.asset_id)

        let sGen = sessionGeneration
        let lGen = loadGeneration
        let dir = slugCacheDir(slug)
        let localFileURL = existingCachedAssetURL(for: asset, in: dir)
        let preferALAC = asset.format != "f32" && asset.format != "m4a"
        let host = pairedHost
        let port = pairedPort
        let token = isPaired ? KeychainTokenStore.loadToken(forServerID: pairedServerID) : nil
        let sampleRate = Double(asset.sample_rate ?? state.project.sample_rate)
        let channels = asset.channels ?? state.project.channels
        let targetSampleRate = Double(state.project.sample_rate)
        let decodeCacheDir = dir.appendingPathComponent("pcm_cache", isDirectory: true)
        let client = self.client

        slotLoadTasks[slot] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.inFlightLoads[slot]?.token == loadToken {
                    self.inFlightLoads.removeValue(forKey: slot)
                    self.loadingAssetIDs.remove(asset.asset_id)
                }
            }
            do {
                let fileToLoad: URL
                if let cached = localFileURL {
                    fileToLoad = cached
                } else if let token {
                    let safeName = Self.safeFilename(asset.cache_key)
                    let destBase = dir.appendingPathComponent("audio_\(safeName).\(asset.format)")
                    fileToLoad = try await client.downloadAsset(
                        host: host,
                        port: port,
                        token: token,
                        slug: slug,
                        assetID: asset.asset_id,
                        preferALAC: preferALAC,
                        destinationBaseURL: destBase
                    )
                } else {
                    return
                }
                if Task.isCancelled || self.sessionGeneration != sGen || self.loadGeneration != lGen { return }

                let needPeaks = (asset.asset_id == "original" && state.peaks == nil)
                let isRawFloat = (asset.format == "f32" || fileToLoad.pathExtension.lowercased() == "f32")
                let box: PCMTransferBox = try await Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let pcm: PCM
                    if isRawFloat {
                        pcm = try PCM.map(fileToLoad, channels: channels, sampleRate: sampleRate)
                    } else {
                        pcm = try PCM.load(fileToLoad, cacheDir: decodeCacheDir)
                    }
                    try Task.checkCancellation()
                    let peaks = needPeaks ? LinkPeaks.downsample(Peaks(pcm), sampleRate: pcm.sampleRate) : nil
                    return PCMTransferBox(pcm: pcm, peaks: peaks)
                }.value

                guard !Task.isCancelled,
                      self.sessionGeneration == sGen,
                      self.loadGeneration == lGen,
                      self.activeSlug == slug,
                      self.inFlightLoads[slot]?.token == loadToken else {
                    return
                }
                guard abs(box.pcm.sampleRate - targetSampleRate) <= 1.0 else {
                    self.showToast("샘플레이트가 곡과 달라 재생할 수 없어요")
                    return
                }

                self.player?.setSource(slot, box.pcm)
                if slot == 0 {
                    self.slot0AssetID = asset.asset_id
                    self.slot0CacheKey = asset.cache_key
                } else {
                    self.slot1AssetID = asset.asset_id
                    self.slot1CacheKey = asset.cache_key
                }
                self.loadedAssetIDs.insert(asset.asset_id)
                if let peaks = box.peaks {
                    self.localPeaks = peaks
                }
                self.applyLoudnessGains()
                if switchToWhenReady || (slot == 1 && self.selectedAssetID == asset.asset_id) {
                    self.applyActiveTap()
                } else if slot == 0 && self.selectedAssetID == "original" {
                    self.applyActiveTap()
                }
            } catch is CancellationError {
                return
            } catch LinkClientError.unauthorized {
                if self.sessionGeneration == sGen {
                    self.handleUnauthorizedError()
                }
            } catch {
                if !Task.isCancelled && self.sessionGeneration == sGen && self.activeSlug == slug {
                    self.showToast("오디오를 불러오지 못했어요")
                }
            }
        }
    }

    // MARK: - Transport Controls

    func togglePlay() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            cursorTimer?.invalidate()
            cursorTimer = nil
            currentTime = player.currentTime
        } else {
            player.play()
            isPlaying = true
            if lastSceneActive {
                startCursorTimer()
            }
        }
        updateNowPlayingInfo()
    }

    func seek(to time: Double) {
        let maxDur = projectState?.project.duration ?? 0
        let clamped = max(0, maxDur > 0 ? min(maxDur, time) : time)
        currentTime = clamped
        player?.seek(clamped)
        updateNowPlayingInfo()
    }

    func jump(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func stepSpeed() {
        guard let i = Self.speeds.firstIndex(of: speed) else {
            speed = 1.0
            return
        }
        speed = Self.speeds[(i + 1) % Self.speeds.count]
    }

    func selectMark(_ mark: Mark, seekToStart: Bool = true, loop: Bool = true) {
        selectedMarkID = mark.id
        let lead = seekToStart ? (mark.isPoint ? max(0, mark.start - 1.5) : mark.start) : currentTime
        let range: ClosedRange<Double>? = (loop && !mark.isPoint) ? (mark.start...mark.end) : nil
        if seekToStart {
            currentTime = lead
            player?.seek(lead, loop: range)
        }
        self.looping = (range != nil)
        updateComparisonForSelectedMark(mark)
        updateNowPlayingInfo()
    }

    private func updateComparisonForSelectedMark(_ mark: Mark) {
        guard let state = projectState else { return }
        let markCands = state.candidates.filter { $0.mark_id == mark.id }
        if let chosen = mark.chosen_candidate_id,
           let asset = state.assets.first(where: { $0.asset_id == "cand:\(chosen)" }) {
            selectSource(assetID: asset.asset_id)
        } else if let latest = markCands.last,
                  let asset = state.assets.first(where: { $0.asset_id == "cand:\(latest.id)" }),
                  let slug = stateSlug {
            comparisonAssetID = asset.asset_id
            ensureAssetLoaded(asset, intoSlot: 1, state: state, slug: slug, switchToWhenReady: false)
        }
    }

    private func applyLoop() {
        guard let player else { return }
        guard looping,
              let id = selectedMarkID,
              let m = projectState?.marks.first(where: { $0.id == id }),
              !m.isPoint else {
            player.setLoop(nil)
            return
        }
        player.setLoop(m.start...m.end)
    }

    private func applyLoudnessGains() {
        guard let player else { return }
        guard loudnessMatch,
              let p0 = player.source(0),
              let p1 = player.source(1) else {
            player.setGain(0, 1)
            player.setGain(1, 1)
            return
        }
        let frames = min(p0.frames, p1.frames)
        guard frames > 0 else { return }
        let maxWindow = Int(15.0 * p0.sampleRate)
        let rangeStart: Int
        let rangeEnd: Int
        if let id = selectedMarkID,
           let m = projectState?.marks.first(where: { $0.id == id }),
           !m.isPoint {
            let lo = max(0, Int(m.start * p0.sampleRate))
            let hi = min(frames, Int(m.end * p0.sampleRate))
            rangeStart = lo
            rangeEnd = min(hi, lo + maxWindow)
        } else {
            let center = frames / 2
            let half = min(center, maxWindow / 2)
            rangeStart = max(0, center - half)
            rangeEnd = min(frames, rangeStart + maxWindow)
        }
        let step = max(1, frames / 100)
        let a = rangeEnd > rangeStart ? rangeStart : 0
        let b = min(frames, rangeEnd > rangeStart ? max(a + step, rangeEnd) : maxWindow)
        let box = PCMGainBox(p0: p0, p1: p1)
        let expectedSlot0 = slot0CacheKey
        let expectedSlot1 = slot1CacheKey
        let sGen = sessionGeneration

        Task.detached(priority: .utility) { [weak self] in
            let r0 = box.p0.rms(a, b)
            let r1 = box.p1.rms(a, b)
            let gain1: Float = (r0 > 1e-6 && r1 > 1e-6) ? Float(min(4.0, max(0.25, r0 / r1))) : 1.0
            await MainActor.run {
                guard let self,
                      self.sessionGeneration == sGen,
                      self.loudnessMatch,
                      self.slot0CacheKey == expectedSlot0,
                      self.slot1CacheKey == expectedSlot1 else { return }
                self.player?.setGain(0, 1)
                self.player?.setGain(1, gain1)
            }
        }
    }

    private func startCursorTimer() {
        cursorTimer?.invalidate()
        cursorTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                if !player.isPlaying {
                    self.isPlaying = false
                    self.cursorTimer?.invalidate()
                    self.cursorTimer = nil
                    self.currentTime = player.currentTime
                    self.updateNowPlayingInfo()
                    return
                }
                self.currentTime = player.currentTime
            }
        }
    }

    // MARK: - Mobile Mutations + Offline Outbox

    /// One-tap marker creation during playback with playback-rate-scaled reaction compensation.
    func quickMarkHere(kind: MarkKind = .noise, note: String = "") {
        guard let slug = activeSlug, stateSlug == slug, projectState != nil else { return }
        let livePos = player?.isPlaying == true ? (player?.currentTime ?? currentTime) : currentTime
        let compensated = max(0, livePos - (isPlaying ? 0.25 * Double(speed) : 0))
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        let id = "m" + String(UUID().uuidString.prefix(6)).lowercased()
        let op = LinkOp(
            type: .addMark,
            mark_id: id,
            start: compensated.rounded(toPlaces: 3),
            end: compensated.rounded(toPlaces: 3),
            kind: kind,
            note: note,
            amount: .normal
        )
        enqueueAndApply(op, slug: slug)
        selectedMarkID = id
        showToast("\(Fmt.time(compensated))에 마커 추가됨")
    }

    func markLyricRange(start: Double, end: Double, kind: MarkKind = .noise, note: String = "") {
        guard let slug = activeSlug, stateSlug == slug, projectState != nil else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        let id = "m" + String(UUID().uuidString.prefix(6)).lowercased()
        let lo = max(0, min(start, end))
        let hi = max(lo, max(start, end))
        let op = LinkOp(
            type: .addMark,
            mark_id: id,
            start: lo.rounded(toPlaces: 3),
            end: hi.rounded(toPlaces: 3),
            kind: kind,
            note: note,
            amount: .normal
        )
        enqueueAndApply(op, slug: slug)
        selectedMarkID = id
        showToast("가사 구간 마커 추가됨")
    }

    func updateMark(_ id: String, start: Double? = nil, end: Double? = nil,
                    kind: MarkKind? = nil, note: String? = nil, amount: MarkAmount? = nil) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        enqueueAndApply(LinkOp(type: .updateMark, mark_id: id, start: start, end: end,
                               kind: kind, note: note, amount: amount), slug: slug)
    }

    func deleteMark(_ id: String) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        if selectedMarkID == id {
            selectedMarkID = nil
            looping = false
        }
        enqueueAndApply(LinkOp(type: .deleteMark, mark_id: id), slug: slug)
    }

    func chooseCandidate(markID: String, candidateID: String?) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        let op = LinkOp(
            type: .chooseCandidate,
            mark_id: markID,
            candidate_id: candidateID,
            keep_original: candidateID == nil
        )
        enqueueAndApply(op, slug: slug)
    }

    func reopenMark(_ id: String) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        enqueueAndApply(LinkOp(type: .reopenMark, mark_id: id), slug: slug)
    }

    func toggleRequestAI(_ id: String, requested: Bool) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        enqueueAndApply(LinkOp(type: .requestAI, mark_id: id, requested: requested), slug: slug)
    }

    func triggerMaster() {
        guard let slug = activeSlug, stateSlug == slug else { return }
        enqueueAndApply(LinkOp(type: .triggerMaster), slug: slug)
        showToast("Mac에 완성본 생성을 요청했어요")
    }

    func triggerRender(markID: String) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        enqueueAndApply(LinkOp(type: .triggerRender, mark_id: markID), slug: slug)
        showToast("Mac에 이펙트 수정본 생성을 요청했어요")
    }

    private func enqueueAndApply(_ op: LinkOp, slug: String) {
        var nextMap = pendingOpsBySlug
        nextMap[slug, default: []].append(op)
        guard savePendingOpsToDisk(nextMap) else {
            showToast("기기에 변경을 저장하지 못했어요")
            return
        }
        pendingOpsBySlug = nextMap
        if stateSlug == slug, var state = projectState {
            applyOp(op, to: &state)
            projectState = state
            writeCachedState(state, slug: slug)
            if looping && selectedMarkID == op.mark_id {
                applyLoop()
            }
        }
        Task {
            await flushPendingOps(for: slug)
        }
    }

    private func applyOp(_ op: LinkOp, to state: inout LinkProjectState) {
        let maxDur = state.project.duration > 0 ? state.project.duration : Double.greatestFiniteMagnitude
        switch op.type {
        case .addMark:
            let s = max(0, min(maxDur, op.start ?? 0))
            let e = max(s, min(maxDur, op.end ?? s))
            let id = op.mark_id ?? ("m" + String(UUID().uuidString.prefix(6)).lowercased())
            let anchor = LinkAnchorHelper.anchor(for: s, in: state.lyrics, offset: state.lyrics_offset)
            let m = Mark(
                id: id,
                start: s,
                end: e,
                kind: op.kind ?? .noise,
                note: op.note ?? "",
                amount: op.amount ?? .normal,
                keep: ["melody", "timing"],
                anchor: anchor,
                status: "open",
                chosen_candidate_id: nil,
                created: ISO.now(),
                updated: ISO.now(),
                source: "ios"
            )
            if !state.marks.contains(where: { $0.id == id }) {
                state.marks.append(m)
                state.marks.sort { $0.start < $1.start }
            }
        case .updateMark:
            guard let id = op.mark_id, let idx = state.marks.firstIndex(where: { $0.id == id }) else { break }
            if let s = op.start { state.marks[idx].start = max(0, min(maxDur, s)) }
            if let e = op.end { state.marks[idx].end = max(state.marks[idx].start, min(maxDur, e)) }
            if let k = op.kind { state.marks[idx].kind = k }
            if let n = op.note { state.marks[idx].note = n }
            if let a = op.amount { state.marks[idx].amount = a }
            state.marks[idx].anchor = LinkAnchorHelper.anchor(for: state.marks[idx].start, in: state.lyrics, offset: state.lyrics_offset)
            state.marks.sort { $0.start < $1.start }
        case .deleteMark:
            if let id = op.mark_id {
                state.marks.removeAll { $0.id == id }
            }
        case .chooseCandidate:
            if let id = op.mark_id, let idx = state.marks.firstIndex(where: { $0.id == id }) {
                state.marks[idx].status = "resolved"
                state.marks[idx].chosen_candidate_id = op.keep_original == true ? "original" : op.candidate_id
            }
        case .reopenMark:
            if let id = op.mark_id, let idx = state.marks.firstIndex(where: { $0.id == id }) {
                state.marks[idx].status = "open"
                state.marks[idx].chosen_candidate_id = nil
            }
        case .requestAI:
            if let id = op.mark_id, let idx = state.marks.firstIndex(where: { $0.id == id }) {
                state.marks[idx].requested = (op.requested == false) ? nil : ISO.now()
            }
        case .triggerRender, .triggerMaster:
            break
        }
    }

    func flushAllPendingOps() async {
        guard !isFlushingAll else { return }
        isFlushingAll = true
        defer { isFlushingAll = false }
        let slugs = Array(pendingOpsBySlug.keys).sorted()
        for slug in slugs where !(pendingOpsBySlug[slug]?.isEmpty ?? true) {
            await flushPendingOps(for: slug)
        }
    }

    func flushPendingOps(for slug: String) async {
        guard isPaired, !pairedServerID.isEmpty,
              let token = KeychainTokenStore.loadToken(forServerID: pairedServerID),
              !(pendingOpsBySlug[slug]?.isEmpty ?? true) else { return }
        if isSyncingOps {
            pendingFlushRescan = true
            return
        }

        let sGen = sessionGeneration
        isSyncingOps = true
        defer {
            isSyncingOps = false
            if pendingFlushRescan, sessionGeneration == sGen {
                pendingFlushRescan = false
                Task { await self.flushAllPendingOps() }
            }
        }

        while sessionGeneration == sGen,
              let currentQueue = pendingOpsBySlug[slug], !currentQueue.isEmpty {
            let chunk = Array(currentQueue.prefix(50))
            do {
                let resp = try await client.sendOps(
                    host: pairedHost,
                    port: pairedPort,
                    token: token,
                    slug: slug,
                    request: LinkOpBatchRequest(client_id: deviceID, ops: chunk)
                )
                guard sessionGeneration == sGen else { return }

                // Remap provisional mark IDs if Mac merged/returned a different canonical mark_id
                let sentOpsByID = Dictionary(uniqueKeysWithValues: chunk.map { ($0.op_id, $0) })
                var idRemaps: [String: String] = [:]
                for r in resp.receipts where (r.status == "applied" || r.status == "duplicate") {
                    if let sent = sentOpsByID[r.op_id],
                       sent.type == .addMark,
                       let prov = sent.mark_id,
                       let canon = r.mark_id,
                       prov != canon {
                        idRemaps[prov] = canon
                    }
                }
                if !idRemaps.isEmpty, let sel = selectedMarkID, let mapped = idRemaps[sel] {
                    selectedMarkID = mapped
                }

                let handledIDs = Set(resp.receipts.compactMap { r in
                    (r.status == "applied" || r.status == "duplicate" || r.status == "rejected") ? r.op_id : nil
                })
                if resp.receipts.contains(where: { $0.status == "rejected" && $0.reason == "project_not_open" }) {
                    showToast("Mac에서 이 곡을 열어야 실행할 수 있어요")
                } else if resp.receipts.contains(where: { $0.status == "rejected" && $0.reason == "marks_unreadable" }) {
                    showToast("Mac의 marks.json을 읽을 수 없어 변경을 건너뛰었어요")
                } else if resp.receipts.contains(where: { $0.status == "rejected" }) {
                    showToast("일부 변경이 Mac에서 거부되어 건너뛰었어요")
                }

                var updatedQueue = pendingOpsBySlug[slug] ?? []
                updatedQueue.removeAll { handledIDs.contains($0.op_id) }
                if !idRemaps.isEmpty {
                    updatedQueue = updatedQueue.map { op in
                        var copy = op
                        if let mid = copy.mark_id, let mapped = idRemaps[mid] {
                            copy.mark_id = mapped
                        }
                        return copy
                    }
                }
                var nextMap = pendingOpsBySlug
                if updatedQueue.isEmpty {
                    nextMap.removeValue(forKey: slug)
                } else {
                    nextMap[slug] = updatedQueue
                }
                if savePendingOpsToDisk(nextMap) {
                    pendingOpsBySlug = nextMap
                }
                isOnline = true
                if updatedQueue.isEmpty {
                    break
                }
            } catch LinkClientError.unauthorized {
                if sessionGeneration == sGen { handleUnauthorizedError() }
                return
            } catch LinkClientError.notFound, LinkClientError.badRequest {
                var nextMap = pendingOpsBySlug
                nextMap.removeValue(forKey: slug)
                if savePendingOpsToDisk(nextMap) {
                    pendingOpsBySlug = nextMap
                }
                showToast("Mac에서 곡 또는 요청 형식을 찾을 수 없어 대기 작업을 비웠어요")
                return
            } catch {
                // Keep queued ops for transient network or HTTP 500 write errors
                return
            }
        }

        if sessionGeneration == sGen, activeSlug == slug {
            await refreshActiveProjectStateOnly(forSlug: slug)
        }
    }

    // MARK: - Helpers (Storage, Pruning, Remote Commands, Now Playing)

    private func handleUnauthorizedError() {
        if !pairedServerID.isEmpty {
            KeychainTokenStore.deleteToken(forServerID: pairedServerID)
        }
        isPaired = false
        isOnline = false
        sseTask?.cancel()
        sseTask = nil
        pairingError = "Mac에서 연결이 해제되었어요. 다시 페어링해 주세요."
        showPairingSheet = true
    }

    private func slugCacheDir(_ slug: String) -> URL {
        serverCacheDir.appendingPathComponent(Self.safeFilename(slug), isDirectory: true)
    }

    private func slugSupportDir(_ slug: String) -> URL {
        serverSupportDir.appendingPathComponent(Self.safeFilename(slug), isDirectory: true)
    }

    private func existingCachedAssetURL(for asset: LinkAsset, in dir: URL) -> URL? {
        let base = "audio_\(Self.safeFilename(asset.cache_key))"
        let candidates = [asset.format, "m4a", "wav", "f32", "mp3", "flac", "aiff"]
        for ext in candidates {
            let url = dir.appendingPathComponent("\(base).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    private func pruneStaleAudioFiles(slug: String, validAssets: [LinkAsset]) {
        let dir = slugCacheDir(slug)
        let validKeys = Set(validAssets.map { Self.safeFilename($0.cache_key) })
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(atPath: dir.path) {
            for item in items where item.hasPrefix("audio_") {
                let nameWithoutPrefix = String(item.dropFirst("audio_".count))
                let stem = (nameWithoutPrefix as NSString).deletingPathExtension
                if !validKeys.contains(stem) {
                    try? fm.removeItem(at: dir.appendingPathComponent(item))
                }
            }
        }
        let pcmDir = dir.appendingPathComponent("pcm_cache", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(atPath: pcmDir.path) {
            for item in items where item.hasPrefix("audio_") && item.hasSuffix(".f32") {
                let body = String(item.dropFirst("audio_".count))
                let keyPart = body.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
                if !validKeys.contains(keyPart) {
                    try? fm.removeItem(at: pcmDir.appendingPathComponent(item))
                }
            }
        }
    }

    private func restoreServerLocalState() {
        pendingOpsBySlug = [:]
        projects = []
        guard !pairedServerID.isEmpty else { return }
        if let opsData = try? Data(contentsOf: pendingOpsURL),
           let dict = try? JSONDecoder().decode([String: [LinkOp]].self, from: opsData) {
            pendingOpsBySlug = dict
        }
        if let projData = try? Data(contentsOf: projectsCacheURL),
           let list = try? JSONDecoder().decode([LinkProjectSummary].self, from: projData) {
            projects = list
        }
    }

    private func writeCachedProjects(_ list: [LinkProjectSummary]) {
        guard !pairedServerID.isEmpty else { return }
        try? FileManager.default.createDirectory(at: serverSupportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: projectsCacheURL, options: .atomic)
        }
    }

    private func readCachedState(slug: String) -> LinkProjectState? {
        let url = slugSupportDir(slug).appendingPathComponent("state.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LinkProjectState.self, from: data)
    }

    private func writeCachedState(_ state: LinkProjectState, slug: String) {
        let dir = slugSupportDir(slug)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("state.json")
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func savePendingOpsToDisk(_ dict: [String: [LinkOp]]) -> Bool {
        guard !pairedServerID.isEmpty else { return false }
        do {
            try FileManager.default.createDirectory(at: serverSupportDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(dict)
            try data.write(to: pendingOpsURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func safeFilename(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    }

    private func showToast(_ text: String) {
        toastMessage = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if !Task.isCancelled, toastMessage == text {
                toastMessage = nil
            }
        }
    }

    private func installAudioSessionNotifications() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                return
            }
            let optRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let opts = AVAudioSession.InterruptionOptions(rawValue: optRaw)
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch type {
                case .began:
                    self.wasPlayingBeforeInterruption = self.isPlaying
                    self.player?.pause()
                    self.isPlaying = false
                    self.cursorTimer?.invalidate()
                    self.cursorTimer = nil
                    self.currentTime = self.player?.currentTime ?? self.currentTime
                    self.updateNowPlayingInfo()
                case .ended:
                    if self.wasPlayingBeforeInterruption, opts.contains(.shouldResume) {
                        self.wasPlayingBeforeInterruption = false
                        self.togglePlay()
                    } else {
                        self.wasPlayingBeforeInterruption = false
                    }
                @unknown default:
                    break
                }
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw),
                  reason == .oldDeviceUnavailable else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.player?.pause()
                self.isPlaying = false
                self.cursorTimer?.invalidate()
                self.cursorTimer = nil
                self.currentTime = self.player?.currentTime ?? self.currentTime
                self.updateNowPlayingInfo()
            }
        }
    }

    private func installRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isPlaying else { return }
                self.togglePlay()
            }
            return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.togglePlay()
            }
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.togglePlay()
            }
            return .success
        }
        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [5]
        cc.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 5
            Task { @MainActor [weak self] in
                self?.jump(by: interval)
            }
            return .success
        }
        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [5]
        cc.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 5
            Task { @MainActor [weak self] in
                self?.jump(by: -interval)
            }
            return .success
        }
        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let pos = posEvent.positionTime
            Task { @MainActor [weak self] in
                self?.seek(to: pos)
            }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let state = projectState else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: state.project.title,
            MPMediaItemPropertyArtist: pairedServerName.isEmpty ? "AfterTake" : "AfterTake · \(pairedServerName)",
            MPMediaItemPropertyPlaybackDuration: state.project.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(speed) : 0.0,
        ]
        if selectedAssetID == "master" {
            info[MPMediaItemPropertyAlbumTitle] = "완성본"
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
