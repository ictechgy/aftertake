import AfterTakeCore
import AVFoundation
import CryptoKit
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

@MainActor
final class MobilePlayClock: ObservableObject {
    @Published var time: Double = 0
}

/// Min/max columns of one sound over a span of the song.
struct WaveBins: Equatable, Sendable {
    var mins: [Float]
    var maxs: [Float]
    var count: Int { min(mins.count, maxs.count) }
    static let empty = WaveBins(mins: [], maxs: [])
}

/// The original at drawing resolution, made once from the decoded audio: one column per `blockSize` frames, per
/// channel (left, right) and mixed. Until the audio is decoded the phone has only the Mac's 1600 mixed columns.
struct SongWave: Sendable {
    let blockSize: Int
    let sampleRate: Double
    let frames: Int
    let channels: [WaveBins]
    let mono: WaveBins
    let top: Float

    var secondsPerBin: Double { Double(blockSize) / sampleRate }
}

/// A fixed version around its marker, from its decoded audio: its own sound, and what it took away from the
/// original, both over `span`.
struct FixWave: Equatable, Sendable {
    let cacheKey: String
    let span: ClosedRange<Double>
    let sound: WaveBins
    let removed: WaveBins
    let removedTop: Float
}

/// Where a marker stands. Its flag's look follows from this, never from its kind.
enum MarkPhase: Equatable {
    /// Fixed versions are waiting to be chosen among.
    case choose(Int)
    /// Asked of the AI, nothing back yet.
    case waiting
    /// Just marked.
    case fresh
    /// A fixed version was chosen.
    case chosen
    /// The original was kept.
    case keptOriginal

    var isDone: Bool { self == .chosen || self == .keptOriginal }
    var look: StudioFlag.Look {
        switch self {
        case .choose: return .choose
        case .waiting, .fresh: return .hollow
        case .chosen, .keptOriginal: return .done
        }
    }

    static func of(_ mark: Mark, candidates: [Candidate]) -> MarkPhase {
        if mark.status == "resolved" { return mark.chosen_candidate_id == "original" ? .keptOriginal : .chosen }
        let n = candidates.filter { $0.mark_id == mark.id }.count
        if n > 0 { return .choose(n) }
        return mark.requested != nil ? .waiting : .fresh
    }
}

/// What a row of the song list draws: only what this phone has kept of the song (its last opened state).
struct LibraryStrip: Equatable {
    struct Dot: Equatable {
        var position: Double   // 0...1 along the song
        var look: StudioFlag.Look
    }
    var envelope: [Float]      // 0...1, left to right; empty when the phone has no peaks yet
    var dots: [Dot]
    var toChoose: Int
    var total: Int
    var done: Int
}

@MainActor
final class MobileAppStore: ObservableObject {
    private final class PCMTransferBox: @unchecked Sendable {
        let pcm: PCM
        let peaks: LinkPeaks?
        let wave: SongWave?
        init(pcm: PCM, peaks: LinkPeaks?, wave: SongWave? = nil) {
            self.pcm = pcm
            self.peaks = peaks
            self.wave = wave
        }
    }

    private final class FixWaveJob: @unchecked Sendable {
        let original: PCM
        let fixed: PCM?
        let file: URL?
        init(original: PCM, fixed: PCM?, file: URL?) {
            self.original = original
            self.fixed = fixed
            self.file = file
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

    // MARK: - Connection State (Tailscale: the saved address is used as it is, with no discovery)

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
    /// 같은 Wi-Fi 주소 허용: off unless the user turns it on. Off, only a Tailscale address (and this device itself)
    /// is connected to, and the token is never sent anywhere else: a private-network address is plain HTTP that
    /// anyone on that network can read.
    @Published var allowLAN = false {
        didSet {
            guard allowLAN != oldValue else { return }
            client.allowLAN = allowLAN
            defaults.set(allowLAN, forKey: Self.allowLANKey)
            connectionPolicyChanged()
        }
    }

    // MARK: - Library & Sync State

    @Published private(set) var projects: [LinkProjectSummary] = []
    @Published private(set) var isLoadingProjects = false
    @Published private(set) var activeSlug: String?
    @Published private(set) var projectState: LinkProjectState?
    @Published private(set) var localPeaks: LinkPeaks?
    @Published private(set) var pendingOpsBySlug: [String: [LinkOp]] = [:]
    @Published private(set) var pendingOpsRecoveryBlocked = false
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
    @Published var padShortLoop = true {
        didSet {
            applyLoop()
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

    /// The original drawn from its decoded audio (nil until it is decoded).
    @Published private(set) var songWave: SongWave?
    /// Fixed versions drawn around their markers, by asset id: only the ones whose audio this phone has.
    @Published private(set) var fixWaves: [String: FixWave] = [:]
    /// What the song list draws per song, by slug.
    @Published private(set) var strips: [String: LibraryStrip] = [:]
    /// The kind a new marker gets from 마커 추가.
    @Published var quickKind: MarkKind = .noise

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
    private var pendingOpsJournalBlocked = false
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
    private var fixWaveTask: Task<Void, Never>?
    private var stripTask: Task<Void, Never>?

    #if DEBUG
    /// A sample song from a folder on the simulator's host (`AFTERTAKE_DEMO`), for looking at the screens without a Mac.
    private(set) var isDemo = false
    private var demoStates: [String: LinkProjectState] = [:]
    private var demoFiles: [String: [String: URL]] = [:]
    private(set) var demoScreen: String?
    private(set) var demoMarkID: String?
    private var demoTime: Double?
    private var demoHear: Int?
    private var demoPosed = false
    #endif

    private static let serverIDKey = "afterTakeLink.serverID"
    private static let hostKey = "afterTakeLink.host"
    private static let portKey = "afterTakeLink.port"
    private static let serverNameKey = "afterTakeLink.serverName"
    private static let allowLANKey = "afterTakeLink.allowLAN"

    init(appSupportRoot: URL? = nil, cacheRoot: URL? = nil) {
        let baseSupport = appSupportRoot
            ?? (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory).appendingPathComponent("AfterTakeLink", isDirectory: true)
        let baseCache = cacheRoot
            ?? (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory).appendingPathComponent("AfterTakeLink", isDirectory: true)
        self.appSupportRoot = baseSupport
        self.cacheRoot = baseCache
        self.deviceID = KeychainTokenStore.loadOrCreateDeviceID()

        try? FileManager.default.createDirectory(at: baseSupport, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: baseCache, withIntermediateDirectories: true)

        self.pairedHost = defaults.string(forKey: Self.hostKey) ?? ""
        let storedPort = defaults.integer(forKey: Self.portKey)
        self.pairedPort = storedPort > 0 ? storedPort : 48120
        self.pairedServerName = defaults.string(forKey: Self.serverNameKey) ?? ""
        let savedID = defaults.string(forKey: Self.serverIDKey) ?? ""
        self.pairedServerID = savedID.isEmpty ? (pairedHost.isEmpty ? "" : "legacy-\(pairedHost)") : savedID
        let allowLANValue = defaults.bool(forKey: Self.allowLANKey)
        self.allowLAN = allowLANValue   // no didSet inside init
        self.client.allowLAN = allowLANValue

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
        #if DEBUG
        loadDemoIfAsked()
        #endif
    }

    deinit {
        sseTask?.cancel()
        cursorTimer?.invalidate()
        fixWaveTask?.cancel()
        stripTask?.cancel()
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

    private var pendingOpsJournalURL: URL {
        serverSupportDir.appendingPathComponent("pending_ops.recovery.json")
    }

    private var projectsCacheURL: URL {
        serverSupportDir.appendingPathComponent("projects.json")
    }

    // MARK: - Pairing & SSE Lifecycle

    func handleIncomingURL(_ url: URL) {
        guard let payload = LinkPairingPayload(url: url) else { return }
        guard LinkValidation.isTailscaleHost(payload.host) else {
            // A link that points somewhere else is never prefilled: say why and let the user type the address.
            pairingError = Self.notTailscaleLinkMessage
            showPairingSheet = true
            return
        }
        pairingError = nil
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
        guard LinkValidation.isAllowedLocalHost(cleanHost) else {
            pairingError = Self.badHostMessage
            return false
        }
        guard Self.hostPermitted(cleanHost, allowLAN: allowLAN) else {
            pairingError = Self.lanNotAllowedMessage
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
            } else if !Self.sameEndpoint(pairedHost, pairedPort, cleanHost, port) {
                // the same Mac at another address: answers still on their way from the old one (a 401, an op
                // batch, an event) are not this session's
                beginSessionAtNewEndpoint()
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

    /// Keeps the token and points it at a new address (the Mac's Tailscale IP changed). The token goes to the new
    /// address only after the Mac there said, without the token, that it is the paired one (`/api/v1/info`
    /// `server_id`); an address outside Tailscale is plain HTTP that anyone on the network can answer, so it always
    /// takes a new pairing with the PIN. false: nothing changed, and `pairingError` says why.
    @discardableResult
    func updateConnectionEndpoint(host: String, port: Int) async -> Bool {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, port > 0, port <= 65535 else {
            pairingError = "Mac 주소 또는 포트를 확인해 주세요."
            return false
        }
        guard LinkValidation.isAllowedLocalHost(cleanHost) else {
            pairingError = Self.badHostMessage
            return false
        }
        guard isPaired, !pairedServerID.isEmpty else {
            pairingError = "아직 연결된 Mac이 없어요. PIN으로 연결해 주세요."
            return false
        }
        if Self.sameEndpoint(pairedHost, pairedPort, cleanHost, port) {
            pairingError = nil
            return true
        }
        guard Self.tokenMayMove(to: cleanHost) else {
            pairingError = Self.repairForLANMessage
            return false
        }
        guard !pairedServerID.hasPrefix("legacy-") else {
            // paired before the Mac told its id: there is nothing to check the new address against
            pairingError = Self.repairUnknownMacMessage
            return false
        }

        let expectedID = pairedServerID
        let sGen = sessionGeneration
        isPairing = true
        defer { isPairing = false }
        let info: LinkServerInfo
        do {
            info = try await client.fetchInfo(host: cleanHost, port: port)
        } catch {
            guard sessionGeneration == sGen else { return false }
            pairingError = "그 주소에서 Mac AfterTake를 찾지 못했어요. 주소와 포트를 확인해 주세요."
            return false
        }
        // unpaired or paired again while the check was out: this answer is about a session that is over
        guard sessionGeneration == sGen, isPaired, pairedServerID == expectedID else { return false }
        guard let answeredID = info.server_id, !answeredID.isEmpty, answeredID == expectedID else {
            pairingError = Self.differentMacMessage
            return false
        }

        pairingError = nil
        beginSessionAtNewEndpoint()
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
        return true
    }

    /// The same Mac at another address: a new session. Whatever is still on its way from the old address (a 401
    /// that would unpair, an event, an op batch's answer, a download) belongs to the session before and is dropped
    /// by every `sessionGeneration` check. The queue and the song on screen stay: ops are sent again and the Mac
    /// answers "duplicate" for the ones it already has.
    private func beginSessionAtNewEndpoint() {
        sessionGeneration &+= 1
        loadGeneration &+= 1
        sseTask?.cancel()
        sseTask = nil
        isOnline = false
        // a download from the old address is dropped when it lands: forget it now so the song loads it again
        for (_, t) in slotLoadTasks { t.cancel() }
        slotLoadTasks.removeAll()
        inFlightLoads.removeAll()
        loadingAssetIDs.removeAll()
    }

    // MARK: - Connection policy (Tailscale by default, same-Wi-Fi only when allowed)

    nonisolated static func sameEndpoint(_ hostA: String, _ portA: Int, _ hostB: String, _ portB: Int) -> Bool {
        portA == portB && hostA.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == hostB.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// This device itself (the simulator talking to the Mac it runs on).
    nonisolated static func isLoopbackHost(_ rawHost: String) -> Bool {
        LinkClient.isLoopbackHost(rawHost)
    }

    /// Whether this app connects to the address: Tailscale and this device always, any other private-network
    /// address only with 같은 Wi-Fi 주소 허용 on. An internet address never.
    nonisolated static func hostPermitted(_ host: String, allowLAN: Bool) -> Bool {
        LinkClient.isHostPermitted(host, allowLAN: allowLAN)
    }

    /// Whether a token already held may be pointed at the address without a new pairing: only where the network
    /// itself says who answers (Tailscale, this device).
    nonisolated static func tokenMayMove(to host: String) -> Bool {
        LinkValidation.isTailscaleHost(host) || isLoopbackHost(host)
    }

    /// The token for the paired Mac, or nil when the saved address is one this app does not connect to now (a
    /// same-Wi-Fi address with the setting off): nothing is sent there, and the pairing sheet says why.
    private func linkToken() -> String? {
        guard !pairedServerID.isEmpty, Self.hostPermitted(pairedHost, allowLAN: allowLAN) else { return nil }
        return KeychainTokenStore.loadToken(forServerID: pairedServerID)
    }

    /// The saved Mac is at a same-Wi-Fi address and the setting is off: paired, but not connected to.
    var connectionBlockedByLANPolicy: Bool {
        isPaired && !pairedHost.isEmpty && !Self.hostPermitted(pairedHost, allowLAN: allowLAN)
    }

    private func connectionPolicyChanged() {
        guard isPaired else { return }
        if connectionBlockedByLANPolicy {
            sessionGeneration &+= 1   // answers still on their way from that address are dropped
            sseTask?.cancel()
            sseTask = nil
            isOnline = false
            return
        }
        guard sseTask == nil else { return }
        startSSE()
        Task {
            await refreshProjects()
            await flushAllPendingOps()
            if let slug = activeSlug {
                await refreshActiveProjectStateOnly(forSlug: slug)
            }
        }
    }

    static let notTailscaleLinkMessage =
        "이 연결 링크는 Tailscale 주소가 아니에요. Mac에서 Tailscale을 켠 뒤 ‘iPhone 연결’ 창을 다시 열어 QR을 스캔해 주세요."
    static let badHostMessage =
        "Mac의 Tailscale IP(100.x.y.z)를 입력해 주세요. 인터넷 주소로는 연결하지 않아요."
    static let lanNotAllowedMessage =
        "Tailscale 주소가 아니에요. 같은 Wi-Fi 주소로 연결하려면 아래 ‘같은 Wi-Fi 주소 허용’을 켜 주세요. 이 연결은 암호화되지 않아요."
    static let repairForLANMessage =
        "같은 Wi-Fi 주소로 바꿀 때는 기존 연결을 그대로 쓸 수 없어요. Mac의 PIN을 넣고 ‘연결하기’로 다시 연결해 주세요."
    static let repairUnknownMacMessage =
        "이 연결은 Mac을 확인할 정보가 없어 주소만 바꿀 수 없어요. Mac의 PIN을 넣고 ‘연결하기’로 다시 연결해 주세요."
    static let differentMacMessage =
        "그 주소의 Mac은 연결해 둔 Mac이 아니에요. 그 Mac에 연결하려면 PIN을 넣고 ‘연결하기’를 눌러 주세요."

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
        pendingOpsRecoveryBlocked = false
        pendingOpsJournalBlocked = false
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
            #if DEBUG
            if isDemo { return }
            #endif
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
              let token = linkToken() else {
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
                guard let store = self else { return }
                await MainActor.run {
                    guard store.sessionGeneration == sGen else { return }
                    store.isOnline = connected
                }
            },
            onUnauthorized: { [weak self] in
                guard let store = self else { return }
                await MainActor.run {
                    guard store.sessionGeneration == sGen else { return }
                    store.handleUnauthorizedError()
                }
            },
            // A Tailscale address does not move, so a failed stream only waits for its own retry (1, 2, 5, 10 s).
            onConnectionFailure: { _ in },
            onEvent: { [weak self] event in
                guard let store = self else { return }
                await MainActor.run {
                    guard store.sessionGeneration == sGen else { return }
                    store.handleSSEEvent(event)
                }
            }
        )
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
        guard isPaired, let token = linkToken() else { return }
        let sGen = sessionGeneration
        isLoadingProjects = true
        defer { isLoadingProjects = false }
        do {
            let list = try await client.fetchProjects(host: pairedHost, port: pairedPort, token: token)
            guard sessionGeneration == sGen else { return }
            projects = list
            isOnline = true
            writeCachedProjects(list)
            loadStrips()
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

        #if DEBUG
        if isDemo {
            if let demo = demoStates[slug] { applyProjectState(demo, slug: slug) }
            return
        }
        #endif

        if let cached = readCachedState(slug: slug), sessionGeneration == sGen, loadGeneration == lGen {
            let rebased = rebasedState(cached, slug: slug)
            applyProjectState(rebased, slug: slug)
        }

        guard isPaired, let token = linkToken() else { return }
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
              let token = linkToken() else { return }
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
        updateStrip(slug: slug, state: state)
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
        fixWaveTask?.cancel()
        fixWaveTask = nil
        songWave = nil
        fixWaves = [:]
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
        let localFileURL = localAssetURL(for: asset, slug: slug)
        let preferALAC = asset.format != "f32" && asset.format != "m4a"
        let host = pairedHost
        let port = pairedPort
        let token = isPaired ? linkToken() : nil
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
                }
                // a load that another sound replaced in this slot clears its own flag too: its row would spin for ever
                if self.inFlightLoads[slot]?.cacheKey != asset.cache_key {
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
                let needWave = asset.asset_id == "original"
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
                    try Task.checkCancellation()
                    let wave = needWave ? MobileAppStore.makeSongWave(pcm) : nil
                    return PCMTransferBox(pcm: pcm, peaks: peaks, wave: wave)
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
                    if let now = self.projectState, self.stateSlug == slug { self.updateStrip(slug: slug, state: now) }
                }
                if let wave = box.wave {
                    self.songWave = wave
                }
                self.prepareFixWaves()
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

    func setPadShortLoop(_ on: Bool) {
        padShortLoop = on
    }

    nonisolated static func loopRange(for mark: Mark, duration: Double, padShortLoop: Bool) -> ClosedRange<Double>? {
        guard !mark.isPoint else { return nil }
        let span = mark.end - mark.start
        guard padShortLoop, span < 3.0 else { return mark.start...mark.end }
        let upper = max(duration, mark.end)
        guard upper > 3.0 else { return 0...upper }
        let mid = (mark.start + mark.end) / 2.0
        var lo = mid - 1.5
        var hi = mid + 1.5
        if lo < 0 {
            lo = 0
            hi = min(upper, 3.0)
        } else if hi > upper {
            hi = upper
            lo = max(0, upper - 3.0)
        }
        return lo...hi
    }

    nonisolated static func defaultCompareCandidate(for mark: Mark, candidates: [Candidate], assets: [LinkAsset]) -> Candidate? {
        let assetIDs = Set(assets.map(\.asset_id))
        if let chosen = mark.chosen_candidate_id,
           assetIDs.contains("cand:\(chosen)"),
           let match = candidates.first(where: { $0.id == chosen }) {
            return match
        }
        let numbers = CandidatesFile(candidates: candidates).numbers
        let ordered = candidates.filter { $0.mark_id == mark.id }
            .enumerated()
            .map { (number: numbers[$0.element.id] ?? ($0.offset + 1), fix: $0.element) }
            .sorted { $0.number < $1.number }
        return ordered.first { assetIDs.contains("cand:\($0.fix.id)") }?.fix
    }

    func selectMark(_ mark: Mark, seekToStart: Bool = true, loop: Bool = true) {
        selectedMarkID = mark.id
        let duration = projectState?.project.duration ?? mark.end
        let range = loop ? Self.loopRange(for: mark, duration: duration, padShortLoop: padShortLoop) : nil
        let lead = seekToStart ? (mark.isPoint ? max(0, mark.start - 1.5) : (range?.lowerBound ?? mark.start)) : currentTime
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
        guard let target = Self.defaultCompareCandidate(for: mark, candidates: state.candidates, assets: state.assets),
              let asset = state.assets.first(where: { $0.asset_id == "cand:\(target.id)" }) else { return }
        if mark.chosen_candidate_id == target.id {
            selectSource(assetID: asset.asset_id)
        } else if let slug = stateSlug {
            comparisonAssetID = asset.asset_id
            ensureAssetLoaded(asset, intoSlot: 1, state: state, slug: slug, switchToWhenReady: false)
        }
    }

    private func applyLoop() {
        guard let player else { return }
        guard looping,
              let id = selectedMarkID,
              let m = projectState?.marks.first(where: { $0.id == id }) else {
            player.setLoop(nil)
            return
        }
        let duration = projectState?.project.duration ?? m.end
        player.setLoop(Self.loopRange(for: m, duration: duration, padShortLoop: padShortLoop))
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
            guard let store = self else { return }
            await MainActor.run {
                guard store.sessionGeneration == sGen,
                      store.loudnessMatch,
                      store.slot0CacheKey == expectedSlot0,
                      store.slot1CacheKey == expectedSlot1 else { return }
                store.player?.setGain(0, 1)
                store.player?.setGain(1, gain1)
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
        if enqueueAndApply(op, slug: slug) {
            selectedMarkID = id
            showToast("\(Fmt.time(compensated))에 마커 추가됨")
        }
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
        if enqueueAndApply(op, slug: slug) {
            selectedMarkID = id
            showToast("가사 구간 마커 추가됨")
        }
    }

    func updateMark(_ id: String, start: Double? = nil, end: Double? = nil,
                    kind: MarkKind? = nil, note: String? = nil, amount: MarkAmount? = nil) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        enqueueAndApply(LinkOp(type: .updateMark, mark_id: id, start: start, end: end,
                               kind: kind, note: note, amount: amount), slug: slug)
    }

    func deleteMark(_ id: String) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        if enqueueAndApply(LinkOp(type: .deleteMark, mark_id: id), slug: slug) {
            if selectedMarkID == id {
                selectedMarkID = nil
                looping = false
            }
        }
    }

    /// 이걸로 선택 only for the fixed version this phone actually has loaded and is playing: it is the one
    /// picked to hear, slot 1 holds it, its load finished, and what was loaded is the version the Mac lists now
    /// (its `cache_key`). While it is still loading (or failed to) the phone is playing the original.
    func isCandidateReadyToChoose(_ candidateID: String) -> Bool {
        Self.candidateReady(candidateID, selectedAssetID: selectedAssetID, slot1AssetID: slot1AssetID,
                            slot1CacheKey: slot1CacheKey, loadedAssetIDs: loadedAssetIDs,
                            assets: projectState?.assets ?? [])
    }

    nonisolated static func candidateReady(_ candidateID: String, selectedAssetID: String, slot1AssetID: String?,
                                           slot1CacheKey: String?, loadedAssetIDs: Set<String>,
                                           assets: [LinkAsset]) -> Bool {
        let assetID = "cand:\(candidateID)"
        guard selectedAssetID == assetID, slot1AssetID == assetID, loadedAssetIDs.contains(assetID),
              let key = slot1CacheKey,
              let asset = assets.first(where: { $0.asset_id == assetID }) else { return false }
        return asset.cache_key == key
    }

    /// The choose_candidate op: a fixed version carries the `cache_key` that was heard (the Mac refuses it
    /// when that fix was made again since); 원본 유지 carries none.
    nonisolated static func chooseCandidateOp(markID: String, candidateID: String?, heardCacheKey: String?) -> LinkOp {
        LinkOp(
            type: .chooseCandidate,
            mark_id: markID,
            candidate_id: candidateID,
            keep_original: candidateID == nil,
            expected_cache_key: candidateID == nil ? nil : heardCacheKey
        )
    }

    func chooseCandidate(markID: String, candidateID: String?) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        if let candidateID, !isCandidateReadyToChoose(candidateID) {
            showToast("수정본을 다 불러와 들은 뒤에 고를 수 있어요")
            return
        }
        let op = Self.chooseCandidateOp(markID: markID, candidateID: candidateID, heardCacheKey: slot1CacheKey)
        enqueueAndApply(op, slug: slug)
    }

    /// 보관: put a fixed version away. It leaves this phone's list (the Mac keeps it, folded under its list, and
    /// can take it out again). The chosen one cannot be put away. If it was the one being heard, the marker's
    /// next fixed version is heard instead, or the original when none is left.
    func archiveCandidate(markID: String, candidateID: String) {
        guard let slug = activeSlug, stateSlug == slug,
              let mark = projectState?.marks.first(where: { $0.id == markID }),
              mark.chosen_candidate_id != candidateID else { return }
        let own = fixes(for: markID)
        let next = own.first { $0.number > (own.first { $0.fix.id == candidateID }?.number ?? 0) && $0.fix.id != candidateID }
            ?? own.first { $0.fix.id != candidateID }
        guard enqueueAndApply(LinkOp(type: .archiveCandidate, mark_id: markID, candidate_id: candidateID), slug: slug) else {
            return
        }
        let wasHeard = selectedAssetID == "cand:\(candidateID)"
        let wasCompared = comparisonAssetID == "cand:\(candidateID)"
        if wasHeard || wasCompared {
            if wasHeard, let next {
                selectSource(assetID: "cand:\(next.fix.id)")
            } else {
                selectSource(assetID: "original")
                comparisonAssetID = next.map { "cand:\($0.fix.id)" }
            }
        }
        showToast("보관했어요. Mac에서 다시 꺼낼 수 있어요")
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
        if enqueueAndApply(LinkOp(type: .triggerMaster), slug: slug) {
            showToast("Mac에 완성본 생성을 요청했어요")
        }
    }

    func triggerRender(markID: String) {
        guard let slug = activeSlug, stateSlug == slug else { return }
        if enqueueAndApply(LinkOp(type: .triggerRender, mark_id: markID), slug: slug) {
            showToast("Mac에 이펙트 수정본 생성을 요청했어요")
        }
    }

    @discardableResult
    private func enqueueAndApply(_ op: LinkOp, slug: String) -> Bool {
        #if DEBUG
        if isDemo {
            guard stateSlug == slug, var state = projectState else { return false }
            applyOp(op, to: &state)
            projectState = state
            demoStates[slug] = state
            updateStrip(slug: slug, state: state)
            if looping && selectedMarkID == op.mark_id { applyLoop() }
            return true
        }
        #endif
        var nextMap = pendingOpsBySlug
        nextMap[slug, default: []].append(op)
        guard savePendingOpsToDisk(&nextMap) else {
            showToast("기기에 변경을 저장하지 못했어요")
            return false
        }
        pendingOpsBySlug = nextMap
        if stateSlug == slug, var state = projectState {
            applyOp(op, to: &state)
            projectState = state
            writeCachedState(state, slug: slug)
            updateStrip(slug: slug, state: state)
            if looping && selectedMarkID == op.mark_id {
                applyLoop()
            }
        }
        Task {
            await flushPendingOps(for: slug)
        }
        return true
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
        case .archiveCandidate:
            // numbers are kept: every listed fix gets its number stored before one is taken out
            guard let id = op.mark_id, let cid = op.candidate_id,
                  state.marks.first(where: { $0.id == id })?.chosen_candidate_id != cid else { break }
            let numbers = CandidatesFile(candidates: state.candidates).numbers
            for i in state.candidates.indices where state.candidates[i].storedNumber == nil {
                if let n = numbers[state.candidates[i].id] { state.candidates[i].number = n }
            }
            state.candidates.removeAll { $0.id == cid && $0.mark_id == id }
            state.assets.removeAll { $0.asset_id == "cand:\(cid)" }
        case .triggerRender, .triggerMaster:
            break
        }
    }

    internal static func isRetryableRejectionReason(_ reason: String?) -> Bool {
        guard let reason else { return false }
        switch reason {
        case "receipts_unreadable", "marks_unreadable", "settings_unreadable", "busy", "project_not_open", "save_failed":
            return true
        default:
            return false
        }
    }

    private func remapMarks(_ marks: inout [Mark], using idRemaps: [String: String]) {
        guard !idRemaps.isEmpty else { return }
        for (prov, canon) in idRemaps {
            if marks.contains(where: { $0.id == canon }) {
                marks.removeAll { $0.id == prov }
            } else if let idx = marks.firstIndex(where: { $0.id == prov }) {
                marks[idx].id = canon
            }
        }
    }

    func flushAllPendingOps() async {
        guard !isFlushingAll else { return }
        isFlushingAll = true
        defer { isFlushingAll = false }
        if pendingOpsRecoveryBlocked, let recovered = tryRecoverPrimaryPendingOps(merging: pendingOpsBySlug) {
            pendingOpsBySlug = recovered
        }
        let slugs = Array(pendingOpsBySlug.keys).sorted()
        for slug in slugs where !(pendingOpsBySlug[slug]?.isEmpty ?? true) {
            await flushPendingOps(for: slug)
        }
    }

    func flushPendingOps(for slug: String) async {
        guard isPaired, !pairedServerID.isEmpty,
              let token = linkToken() else { return }
        if pendingOpsRecoveryBlocked, let recovered = tryRecoverPrimaryPendingOps(merging: pendingOpsBySlug) {
            pendingOpsBySlug = recovered
        }
        guard !(pendingOpsBySlug[slug]?.isEmpty ?? true) else { return }
        if isSyncingOps {
            pendingFlushRescan = true
            return
        }

        let sGen = sessionGeneration
        isSyncingOps = true
        defer {
            isSyncingOps = false
            // also after the session changed under this flush: the one asked for meanwhile was for the new session
            if pendingFlushRescan {
                pendingFlushRescan = false
                Task { await self.flushAllPendingOps() }
            }
        }

        while sessionGeneration == sGen,
              let currentQueue = pendingOpsBySlug[slug], !currentQueue.isEmpty {
            let chunk = Array(currentQueue.prefix(50))
            let sentIDs = Set(chunk.map(\.op_id))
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
                if !idRemaps.isEmpty {
                    if let sel = selectedMarkID, let mapped = idRemaps[sel] {
                        selectedMarkID = mapped
                    }
                    if activeSlug == slug, var state = projectState {
                        remapMarks(&state.marks, using: idRemaps)
                        projectState = state
                        writeCachedState(state, slug: slug)
                        updateStrip(slug: slug, state: state)
                    } else if var cached = readCachedState(slug: slug) {
                        remapMarks(&cached.marks, using: idRemaps)
                        writeCachedState(cached, slug: slug)
                    }
                }

                // Partition receipts: retryable rejections remain queued for later flush;
                // only applied, duplicate, or permanent rejections leave the pending queue.
                let chunkReceipts = resp.receipts.filter { sentIDs.contains($0.op_id) }
                let retryableRejected = chunkReceipts.filter { $0.status == "rejected" && Self.isRetryableRejectionReason($0.reason) }
                let permanentRejected = chunkReceipts.filter { $0.status == "rejected" && !Self.isRetryableRejectionReason($0.reason) }
                let handledIDs = Set(chunkReceipts.compactMap { r -> String? in
                    if r.status == "applied" || r.status == "duplicate" { return r.op_id }
                    if r.status == "rejected", !Self.isRetryableRejectionReason(r.reason) { return r.op_id }
                    return nil
                })

                if retryableRejected.contains(where: { $0.reason == "project_not_open" }) {
                    showToast("Mac에서 이 곡을 열면 대기 중인 작업을 다시 시도해요")
                } else if retryableRejected.contains(where: { $0.reason == "busy" }) {
                    showToast("Mac에서 작업이 끝난 뒤 다시 시도해요")
                } else if !retryableRejected.isEmpty {
                    showToast("Mac 파일을 저장할 수 없어 대기열에 보관했어요")
                } else if !permanentRejected.isEmpty {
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
                isOnline = true
                // the queue on disk could not be rewritten: the same ops would go out again at once, for ever
                guard savePendingOpsToDisk(&nextMap) else {
                    showToast("기기에 변경을 저장하지 못했어요")
                    break
                }
                pendingOpsBySlug = nextMap
                // Break when nothing left, nothing made progress, or a retryable condition requires waiting.
                if updatedQueue.isEmpty || handledIDs.isEmpty || !retryableRejected.isEmpty {
                    break
                }
            } catch LinkClientError.unauthorized {
                if sessionGeneration == sGen { handleUnauthorizedError() }
                return
            } catch LinkClientError.notFound, LinkClientError.badRequest {
                // an answer from the session before (another Mac, another address) says nothing about this queue
                guard sessionGeneration == sGen else { return }
                // only the batch that was refused goes: the ops after the first 50, and the ones made while the
                // request was out, stay queued and saved
                var remaining = pendingOpsBySlug[slug] ?? []
                let before = remaining.count
                remaining.removeAll { sentIDs.contains($0.op_id) }
                let dropped = before - remaining.count
                var nextMap = pendingOpsBySlug
                nextMap[slug] = remaining.isEmpty ? nil : remaining
                guard savePendingOpsToDisk(&nextMap) else {
                    showToast("기기에 변경을 저장하지 못했어요")
                    return
                }
                pendingOpsBySlug = nextMap
                showToast(remaining.isEmpty
                    ? "Mac이 변경 \(dropped)개를 받지 않아 건너뛰었어요 (곡이 없거나 요청 형식이 달라요)"
                    : "Mac이 변경 \(dropped)개를 받지 않아 건너뛰었어요. 남은 \(remaining.count)개는 다시 보내요")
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

    // MARK: - What the screens ask (markers, fixed versions, lyrics)

    /// A marker's number: its place in time order, from 1.
    func number(of mark: Mark) -> Int {
        (projectState?.marks.firstIndex { $0.id == mark.id } ?? 0) + 1
    }

    func phase(of mark: Mark) -> MarkPhase {
        MarkPhase.of(mark, candidates: projectState?.candidates ?? [])
    }

    /// A marker's fixed versions with their numbers (counted per marker, as the Mac counts them), in that order.
    func fixes(for markID: String) -> [(number: Int, fix: Candidate)] {
        guard let state = projectState else { return [] }
        let numbers = CandidatesFile(candidates: state.candidates).numbers
        let own = state.candidates.filter { $0.mark_id == markID }
        return own.enumerated()
            .map { (number: numbers[$0.element.id] ?? ($0.offset + 1), fix: $0.element) }
            .sorted { $0.number < $1.number }
    }

    /// The next marker with fixed versions to choose among, after `markID` in time order (going round once);
    /// with no `markID`, the first one.
    func nextToChoose(after markID: String? = nil) -> Mark? {
        guard let state = projectState else { return nil }
        let marks = state.marks
        let waiting = marks.filter {
            if case .choose = MarkPhase.of($0, candidates: state.candidates) { return true }
            return false
        }
        guard !waiting.isEmpty else { return nil }
        guard let markID, let at = marks.firstIndex(where: { $0.id == markID }) else { return waiting.first }
        let later = marks[(at + 1)...].first { m in waiting.contains { $0.id == m.id } }
        let next = later ?? waiting.first
        return next?.id == markID ? nil : next
    }

    /// Where a marker is, in the words of the lyrics (the Mac's wording): "「어느새」 시작", "「어느새」 중간".
    func place(of mark: Mark) -> String {
        guard let a = mark.anchor else { return Fmt.clock(mark.start) }
        let off = a.offset
        if !mark.isPoint, mark.end >= a.word_start, mark.start <= a.word_start + 0.05 { return "「\(a.text)」에서" }
        if abs(off) < 0.15 { return off < 0 ? "「\(a.text)」 바로 앞" : "「\(a.text)」 시작" }
        if off > 0, let lines = projectState?.lyrics?.lines, a.line >= 1, a.line <= lines.count,
           a.word >= 0, a.word < lines[a.line - 1].words.count,
           mark.start < lines[a.line - 1].words[a.word].e + (projectState?.lyrics_offset ?? 0) {
            return "「\(a.text)」 중간"
        }
        return String(format: "「%@」 %.1f초 %@", a.text, abs(off), off < 0 ? "앞" : "뒤")
    }

    /// The stretch of the song a marker's screen shows: the marker in the middle with room on both sides.
    func markWindow(_ mark: Mark) -> ClosedRange<Double> {
        let duration = projectState?.project.duration ?? 0
        let span = max(2.9, (mark.end - mark.start) * 2.4)
        let mid = (mark.start + mark.end) / 2
        var lo = mid - span / 2
        var hi = mid + span / 2
        if lo < 0 { hi -= lo; lo = 0 }
        if duration > 0, hi > duration { lo = max(0, lo - (hi - duration)); hi = duration }
        return lo...max(hi, lo + 0.1)
    }

    /// The lyric line being sung at `time` (the last one that has started), with its index.
    func lyricLine(at time: Double) -> (index: Int, line: LyricLine)? {
        guard let state = projectState, let lines = state.lyrics?.lines, !lines.isEmpty else { return nil }
        let t = time - state.lyrics_offset
        guard let idx = lines.lastIndex(where: { $0.start <= t }) else { return nil }
        return (idx, lines[idx])
    }

    /// Opens a marker for listening: goes to it, loops it when it is a range, and lines up a fixed version to compare.
    func openMark(_ mark: Mark) {
        selectMark(mark, seekToStart: true, loop: true)
        prepareFixWaves()
    }

    /// Leaves a marker: the song plays on from where it is, as the original, without the loop.
    func closeMark() {
        if looping { looping = false }
        if hearDifference { hearDifference = false }
        if selectedAssetID != "original" { selectSource(assetID: "original") }
    }

    // MARK: - Drawn sound

    nonisolated static func makeSongWave(_ pcm: PCM, blockSize: Int = 256) -> SongWave {
        let frames = pcm.frames, ch = max(1, pcm.channels)
        let n = (frames + blockSize - 1) / blockSize
        var mins = [[Float]](repeating: [Float](repeating: 0, count: n), count: ch)
        var maxs = mins
        var monoMin = [Float](repeating: 0, count: n)
        var monoMax = monoMin
        var top: Float = 0
        let base = pcm.base
        let inv = 1 / Float(ch)
        for b in 0..<n {
            let a = b * blockSize, e = min(frames, a + blockSize)
            var mLo: Float = .greatestFiniteMagnitude, mHi: Float = -.greatestFiniteMagnitude
            var lo = [Float](repeating: .greatestFiniteMagnitude, count: ch)
            var hi = [Float](repeating: -.greatestFiniteMagnitude, count: ch)
            var f = a
            while f < e {
                var m: Float = 0
                for c in 0..<ch {
                    let v = base[f * ch + c]
                    m += v
                    if v < lo[c] { lo[c] = v }
                    if v > hi[c] { hi[c] = v }
                }
                m *= inv
                if m < mLo { mLo = m }
                if m > mHi { mHi = m }
                f += 1
            }
            for c in 0..<ch {
                mins[c][b] = lo[c]; maxs[c][b] = hi[c]
                top = max(top, abs(lo[c]), abs(hi[c]))
            }
            monoMin[b] = mLo; monoMax[b] = mHi
        }
        return SongWave(blockSize: blockSize, sampleRate: pcm.sampleRate, frames: frames,
                        channels: (0..<ch).map { WaveBins(mins: mins[$0], maxs: maxs[$0]) },
                        mono: WaveBins(mins: monoMin, maxs: monoMax), top: max(top, 1e-6))
    }

    nonisolated static func dominantChannelDiff(
        orig: UnsafeBufferPointer<Float>,
        fix: UnsafeBufferPointer<Float>,
        frame: Int,
        origChannels: Int,
        fixChannels: Int
    ) -> Float {
        if origChannels == fixChannels, origChannels > 1 {
            var best: Float = 0
            for c in 0..<origChannels {
                let d = orig[frame * origChannels + c] - fix[frame * fixChannels + c]
                if abs(d) > abs(best) { best = d }
            }
            return best
        }
        var o: Float = 0, x: Float = 0
        for c in 0..<origChannels { o += orig[frame * origChannels + c] }
        for c in 0..<fixChannels { x += fix[frame * fixChannels + c] }
        return o / Float(origChannels) - x / Float(fixChannels)
    }

    nonisolated static func makeFixWave(original: PCM, fixed: PCM, span: ClosedRange<Double>, bins: Int,
                                        cacheKey: String) -> FixWave {
        let sr = original.sampleRate
        let frames = min(original.frames, fixed.frames)
        let a0 = max(0, min(frames, Int(span.lowerBound * sr)))
        let a1 = max(a0, min(frames, Int(span.upperBound * sr)))
        var sMin = [Float](repeating: 0, count: bins), sMax = sMin
        var dMin = sMin, dMax = sMin
        var dTop: Float = 0
        let oc = max(1, original.channels), fc = max(1, fixed.channels)
        let ob = UnsafeBufferPointer(start: original.base, count: frames * oc)
        let fb = UnsafeBufferPointer(start: fixed.base, count: frames * fc)
        let total = Double(Int(span.upperBound * sr) - Int(span.lowerBound * sr))
        let origin = Int(span.lowerBound * sr)
        for b in 0..<bins where total > 0 {
            let fa = max(a0, origin + Int(Double(b) / Double(bins) * total))
            let fe = min(a1, origin + Int(Double(b + 1) / Double(bins) * total))
            guard fe > fa else { continue }
            var lo: Float = .greatestFiniteMagnitude, hi: Float = -.greatestFiniteMagnitude
            var dlo: Float = .greatestFiniteMagnitude, dhi: Float = -.greatestFiniteMagnitude
            var f = fa
            while f < fe {
                var x: Float = 0
                for c in 0..<fc { x += fb[f * fc + c] }
                x /= Float(fc)
                let d = dominantChannelDiff(orig: ob, fix: fb, frame: f, origChannels: oc, fixChannels: fc)
                if x < lo { lo = x }
                if x > hi { hi = x }
                if d < dlo { dlo = d }
                if d > dhi { dhi = d }
                f += 1
            }
            sMin[b] = lo; sMax[b] = hi; dMin[b] = dlo; dMax[b] = dhi
            dTop = max(dTop, abs(dlo), abs(dhi))
        }
        return FixWave(cacheKey: cacheKey, span: span, sound: WaveBins(mins: sMin, maxs: sMax),
                       removed: WaveBins(mins: dMin, maxs: dMax), removedTop: dTop)
    }

    /// Draws the open marker's fixed versions from the audio this phone already has: the one loaded for listening,
    /// and any whose file was downloaded before. A fixed version never listened to here has no file, so it stays
    /// undrawn until it is listened to. Nothing is downloaded for a drawing.
    func prepareFixWaves() {
        guard let state = projectState, let slug = stateSlug, let player,
              let markID = selectedMarkID, let mark = state.marks.first(where: { $0.id == markID }),
              slot0AssetID == "original", let original = player.source(0) else { return }
        let span = markWindow(mark)
        var jobs: [(asset: LinkAsset, job: FixWaveJob)] = []
        for asset in state.assets where asset.kind == "candidate" && asset.mark_id == markID {
            if let have = fixWaves[asset.asset_id], have.cacheKey == asset.cache_key, have.span == span { continue }
            if slot1AssetID == asset.asset_id, slot1CacheKey == asset.cache_key, let pcm = player.source(1) {
                jobs.append((asset, FixWaveJob(original: original, fixed: pcm, file: nil)))
            } else if asset.format != "f32", let file = localAssetURL(for: asset, slug: slug) {
                jobs.append((asset, FixWaveJob(original: original, fixed: nil, file: file)))
            }
        }
        guard !jobs.isEmpty else { return }
        let decodeDir = slugCacheDir(slug).appendingPathComponent("pcm_cache", isDirectory: true)
        let sGen = sessionGeneration, lGen = loadGeneration
        fixWaveTask?.cancel()
        fixWaveTask = Task { [weak self] in
            for (asset, job) in jobs {
                let key = asset.cache_key
                let wave: FixWave? = await Task.detached(priority: .utility) {
                    guard let fixed = job.fixed ?? job.file.flatMap({ try? PCM.load($0, cacheDir: decodeDir) }),
                          abs(fixed.sampleRate - job.original.sampleRate) <= 1 else { return nil }
                    return MobileAppStore.makeFixWave(original: job.original, fixed: fixed, span: span, bins: 360,
                                                      cacheKey: key)
                }.value
                guard !Task.isCancelled, let self, self.sessionGeneration == sGen, self.loadGeneration == lGen,
                      self.stateSlug == slug else { return }
                if let wave { self.fixWaves[asset.asset_id] = wave }
            }
        }
    }

    /// Where this phone keeps an asset's audio, if it has it.
    private func localAssetURL(for asset: LinkAsset, slug: String) -> URL? {
        #if DEBUG
        if isDemo { return demoFiles[slug]?[asset.asset_id] }
        #endif
        return existingCachedAssetURL(for: asset, in: slugCacheDir(slug))
    }

    // MARK: - Song list strips

    nonisolated static func makeStrip(state: LinkProjectState, peaks: LinkPeaks?) -> LibraryStrip {
        var envelope: [Float] = []
        if let p = peaks, p.mins.count == p.maxs.count, !p.mins.isEmpty {
            let columns = min(180, p.mins.count)
            let top = max(p.top, 1e-6)
            envelope.reserveCapacity(columns)
            for c in 0..<columns {
                let a = c * p.mins.count / columns, e = max(a + 1, (c + 1) * p.mins.count / columns)
                var v: Float = 0
                for i in a..<min(e, p.mins.count) { v = max(v, abs(p.mins[i]), abs(p.maxs[i])) }
                envelope.append(min(1, v / top))
            }
        }
        let duration = max(state.project.duration, 0.001)
        var dots: [LibraryStrip.Dot] = []
        var toChoose = 0, done = 0
        for m in state.marks {
            let phase = MarkPhase.of(m, candidates: state.candidates)
            if case .choose = phase { toChoose += 1 }
            if phase.isDone { done += 1 }
            dots.append(.init(position: min(1, max(0, m.start / duration)), look: phase.look))
        }
        return LibraryStrip(envelope: envelope, dots: dots, toChoose: toChoose, total: state.marks.count, done: done)
    }

    private func updateStrip(slug: String, state: LinkProjectState) {
        let peaks = state.peaks ?? (stateSlug == slug ? localPeaks : nil)
        var strip = Self.makeStrip(state: state, peaks: peaks)
        if strip.envelope.isEmpty, let old = strips[slug] { strip.envelope = old.envelope }
        if strips[slug] != strip { strips[slug] = strip }
    }

    /// Reads the songs this phone has opened before (their kept state) for the song list's strips.
    func loadStrips() {
        #if DEBUG
        if isDemo { return }
        #endif
        let missing = projects.map(\.slug).filter { strips[$0] == nil }
        guard !missing.isEmpty else { return }
        let files = missing.map { ($0, slugSupportDir($0).appendingPathComponent("state.json"), cacheOwnerToken(slug: $0)) }
        let pending = pendingOpsBySlug
        let sGen = sessionGeneration
        stripTask?.cancel()
        stripTask = Task { [weak self] in
            for (slug, url, ownerToken) in files {
                let strip: LibraryStrip? = await Task.detached(priority: .utility) {
                    let ownerURL = url.deletingLastPathComponent().appendingPathComponent(".cache_owner")
                    if let ownerData = try? Data(contentsOf: ownerURL),
                       String(data: ownerData, encoding: .utf8) != ownerToken {
                        return nil
                    }
                    guard let data = try? Data(contentsOf: url),
                          let state = try? JSONDecoder().decode(LinkProjectState.self, from: data),
                          state.project.slug == slug else { return nil }
                    return MobileAppStore.makeStrip(state: state, peaks: state.peaks)
                }.value
                guard !Task.isCancelled, let self, self.sessionGeneration == sGen else { return }
                // a song with changes still waiting to sync is drawn when it is opened (its kept state is behind)
                if let strip, self.strips[slug] == nil, pending[slug]?.isEmpty ?? true { self.strips[slug] = strip }
            }
        }
    }

    // MARK: - Demo (debug builds only)

    #if DEBUG
    /// `AFTERTAKE_DEMO=<projects folder>` fills the store from sample projects on disk, with no Mac:
    /// `AFTERTAKE_DEMO_SCREEN` = library | player | list | marker | info | pairing, `AFTERTAKE_DEMO_MARK` = a marker id,
    /// `AFTERTAKE_DEMO_TIME` = where the playhead stands, `AFTERTAKE_DEMO_HEAR` = the fixed version's number to hear.
    private func loadDemoIfAsked() {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["AFTERTAKE_DEMO"], !path.isEmpty else { return }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        sseTask?.cancel()
        sseTask = nil
        isDemo = true
        demoScreen = env["AFTERTAKE_DEMO_SCREEN"]
        demoMarkID = env["AFTERTAKE_DEMO_MARK"]
        demoTime = env["AFTERTAKE_DEMO_TIME"].flatMap(Double.init)
        demoHear = env["AFTERTAKE_DEMO_HEAR"].flatMap(Int.init)
        pendingOpsBySlug = [:]
        var list: [LinkProjectSummary] = []
        let dec = JSONDecoder()
        for name in folders.sorted() {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            guard let metaData = try? Data(contentsOf: dir.appendingPathComponent("project.json")),
                  let raw = (try? JSONSerialization.jsonObject(with: metaData)) as? [String: Any] else { continue }
            let title = raw["title"] as? String ?? name
            if raw["kind"] as? String == "beat" {
                var seconds = 0.0
                if let beatData = try? Data(contentsOf: dir.appendingPathComponent("beat.json")),
                   let beat = (try? JSONSerialization.jsonObject(with: beatData)) as? [String: Any],
                   let tempo = beat["tempo"] as? Double, tempo > 0,
                   let sections = beat["sections"] as? [[String: Any]] {
                    let bars = sections.reduce(0.0) { $0 + (($1["bars"] as? Double) ?? 0) }
                    seconds = bars * 4 * 60 / tempo
                }
                list.append(LinkProjectSummary(slug: name, title: title, kind: "beat", duration: seconds, marks_count: 0,
                                               resolved_count: 0, has_master: false, updated: nil, open_on_mac: false))
                continue
            }
            guard let meta = try? dec.decode(ProjectMeta.self, from: metaData) else { continue }
            func read<T: Decodable>(_ file: String, _ type: T.Type) -> T? {
                (try? Data(contentsOf: dir.appendingPathComponent(file))).flatMap { try? dec.decode(type, from: $0) }
            }
            let marks = (read("marks.json", MarksFile.self)?.marks ?? []).sorted { $0.start < $1.start }
            let candidates = read("candidates.json", CandidatesFile.self)?.candidates ?? []
            var files: [String: URL] = ["original": dir.appendingPathComponent(meta.audio)]
            var assets = [LinkAsset(asset_id: "original", label: "원본", kind: "original", format: "wav",
                                    sample_rate: meta.sample_rate, channels: meta.channels, cache_key: "demo-\(name)-original")]
            for c in candidates {
                let file = dir.appendingPathComponent(c.file)
                guard fm.fileExists(atPath: file.path) else { continue }
                files["cand:\(c.id)"] = file
                assets.append(LinkAsset(asset_id: "cand:\(c.id)", label: c.shownLabel, mark_id: c.mark_id, kind: "candidate",
                                        format: "wav", sample_rate: meta.sample_rate, channels: meta.channels,
                                        cache_key: "demo-\(name)-\(c.id)"))
            }
            demoFiles[name] = files
            demoStates[name] = LinkProjectState(revision: "demo", project: meta, lyrics: read("lyrics.json", LyricsFile.self),
                                                lyrics_offset: 0, marks: marks, candidates: candidates, master: nil,
                                                codec: nil, assets: assets, peaks: nil)
            list.append(LinkProjectSummary(slug: name, title: title, kind: "song", duration: meta.duration,
                                           marks_count: marks.count, resolved_count: marks.filter { $0.status == "resolved" }.count,
                                           has_master: false, updated: nil, open_on_mac: true))
        }
        projects = list
        pairedServerName = "작업실 Mac"
        isPaired = true
        isOnline = true
        strips = [:]
        for (slug, state) in demoStates { strips[slug] = Self.makeStrip(state: state, peaks: nil) }
        // the list's waveforms: decoded once in the background, as a real phone would have kept them from the Mac
        let cache = cacheRoot.appendingPathComponent("demo", isDirectory: true)
        let audio = demoFiles.compactMapValues { $0["original"] }
        Task { [weak self] in
            for (slug, file) in audio {
                let peaks: LinkPeaks? = await Task.detached(priority: .utility) {
                    (try? PCM.load(file, cacheDir: cache)).map { LinkPeaks.downsample(Peaks($0), sampleRate: $0.sampleRate) }
                }.value
                guard let self, let peaks, var state = self.demoStates[slug] else { continue }
                state.peaks = peaks
                self.demoStates[slug] = state
                self.updateStrip(slug: slug, state: self.stateSlug == slug ? (self.projectState ?? state) : state)
                if self.stateSlug == slug, self.localPeaks == nil { self.localPeaks = peaks }
            }
        }
    }

    /// Puts the open song where the screenshot wants it (once): the fixed version to hear and the playhead.
    func applyDemoPose() {
        guard isDemo, !demoPosed, let state = projectState else { return }
        demoPosed = true
        if let n = demoHear, let markID = selectedMarkID,
           let fix = fixes(for: markID).first(where: { $0.number == n })?.fix,
           state.assets.contains(where: { $0.asset_id == "cand:\(fix.id)" }) {
            selectSource(assetID: "cand:\(fix.id)")
        }
        // AFTERTAKE_DEMO_ARCHIVE=<fix number>: put that fixed version of the open marker away, as its 보관 key does
        if let n = ProcessInfo.processInfo.environment["AFTERTAKE_DEMO_ARCHIVE"].flatMap(Int.init), let markID = selectedMarkID,
           let fix = fixes(for: markID).first(where: { $0.number == n }) {
            archiveCandidate(markID: markID, candidateID: fix.fix.id)
        }
        if let t = demoTime { seek(to: t) }
    }
    #endif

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

    internal static func slugDirectoryName(serverID: String, slug: String) -> String {
        let key = "\(serverID.utf8.count):\(serverID)|\(slug.utf8.count):\(slug)"
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let prefix = String(safeFilename(slug).prefix(32))
        return prefix.isEmpty ? "p-\(hex)" : "\(prefix)-\(hex)"
    }

    private func cacheOwnerToken(slug: String) -> String {
        "\(pairedServerID.utf8.count):\(pairedServerID)|\(slug.utf8.count):\(slug)"
    }

    private func slugCacheDir(_ slug: String) -> URL {
        serverCacheDir.appendingPathComponent(Self.slugDirectoryName(serverID: pairedServerID, slug: slug), isDirectory: true)
    }

    private func slugSupportDir(_ slug: String) -> URL {
        serverSupportDir.appendingPathComponent(Self.slugDirectoryName(serverID: pairedServerID, slug: slug), isDirectory: true)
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

    private enum PendingOpsLoad {
        case missing
        case loaded([String: [LinkOp]])
        case failed
    }

    private static func isNoSuchFileError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isNoSuchFileError(underlying)
        }
        return false
    }

    private func readPendingOpsFile(at url: URL) -> PendingOpsLoad {
        do {
            let data = try Data(contentsOf: url)
            let dict = try JSONDecoder().decode([String: [LinkOp]].self, from: data)
            return .loaded(dict)
        } catch {
            if Self.isNoSuchFileError(error) {
                return .missing
            }
            return .failed
        }
    }

    private static func mergePendingOps(_ primary: [String: [LinkOp]], with secondary: [String: [LinkOp]]) -> [String: [LinkOp]] {
        var out = primary
        for (slug, extra) in secondary {
            var existing = out[slug] ?? []
            var seen = Set(existing.map(\.op_id))
            for op in extra where seen.insert(op.op_id).inserted {
                existing.append(op)
            }
            if !existing.isEmpty {
                out[slug] = existing
            }
        }
        return out
    }

    private func writePendingOpsFile(_ dict: [String: [LinkOp]], to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: serverSupportDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(dict)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func tryRecoverPrimaryPendingOps(merging pending: [String: [LinkOp]]) -> [String: [LinkOp]]? {
        guard pendingOpsRecoveryBlocked, !pairedServerID.isEmpty else { return nil }
        switch readPendingOpsFile(at: pendingOpsURL) {
        case .loaded(let primary):
            let merged = Self.mergePendingOps(primary, with: pending)
            guard writePendingOpsFile(merged, to: pendingOpsURL) else { return nil }
            pendingOpsRecoveryBlocked = false
            if !pendingOpsJournalBlocked {
                try? FileManager.default.removeItem(at: pendingOpsJournalURL)
            }
            return merged
        case .missing:
            guard writePendingOpsFile(pending, to: pendingOpsURL) else { return nil }
            pendingOpsRecoveryBlocked = false
            if !pendingOpsJournalBlocked {
                try? FileManager.default.removeItem(at: pendingOpsJournalURL)
            }
            return pending
        case .failed:
            return nil
        }
    }

    private func restoreServerLocalState() {
        pendingOpsBySlug = [:]
        pendingOpsRecoveryBlocked = false
        pendingOpsJournalBlocked = false
        projects = []
        guard !pairedServerID.isEmpty else { return }
        switch readPendingOpsFile(at: pendingOpsURL) {
        case .loaded(let dict):
            pendingOpsBySlug = dict
        case .missing:
            break
        case .failed:
            pendingOpsRecoveryBlocked = true
        }
        switch readPendingOpsFile(at: pendingOpsJournalURL) {
        case .loaded(let journal):
            pendingOpsBySlug = Self.mergePendingOps(pendingOpsBySlug, with: journal)
            if !pendingOpsRecoveryBlocked, !journal.isEmpty {
                if writePendingOpsFile(pendingOpsBySlug, to: pendingOpsURL) {
                    try? FileManager.default.removeItem(at: pendingOpsJournalURL)
                }
            }
        case .missing:
            break
        case .failed:
            pendingOpsJournalBlocked = true
        }
        if let projData = try? Data(contentsOf: projectsCacheURL),
           let list = try? JSONDecoder().decode([LinkProjectSummary].self, from: projData) {
            projects = list
        }
        strips = [:]
        loadStrips()
    }

    private func writeCachedProjects(_ list: [LinkProjectSummary]) {
        guard !pairedServerID.isEmpty else { return }
        try? FileManager.default.createDirectory(at: serverSupportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: projectsCacheURL, options: .atomic)
        }
    }

    private func readCachedState(slug: String) -> LinkProjectState? {
        let dir = slugSupportDir(slug)
        let ownerURL = dir.appendingPathComponent(".cache_owner")
        if let ownerData = try? Data(contentsOf: ownerURL),
           String(data: ownerData, encoding: .utf8) != cacheOwnerToken(slug: slug) {
            return nil
        }
        let url = dir.appendingPathComponent("state.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(LinkProjectState.self, from: data),
              decoded.project.slug == slug else { return nil }
        return decoded
    }

    private func writeCachedState(_ state: LinkProjectState, slug: String) {
        let dir = slugSupportDir(slug)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ownerURL = dir.appendingPathComponent(".cache_owner")
        try? Data(cacheOwnerToken(slug: slug).utf8).write(to: ownerURL, options: .atomic)
        let url = dir.appendingPathComponent("state.json")
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func savePendingOpsToDisk(_ dict: inout [String: [LinkOp]]) -> Bool {
        guard !pairedServerID.isEmpty else { return false }
        if pendingOpsRecoveryBlocked {
            if let recovered = tryRecoverPrimaryPendingOps(merging: dict) {
                dict = recovered
                return true
            }
            guard !pendingOpsJournalBlocked else { return false }
            return writePendingOpsFile(dict, to: pendingOpsJournalURL)
        }
        guard writePendingOpsFile(dict, to: pendingOpsURL) else { return false }
        if !pendingOpsJournalBlocked {
            try? FileManager.default.removeItem(at: pendingOpsJournalURL)
        }
        return true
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
            MPMediaItemPropertyArtist: pairedServerName.isEmpty ? "AfterTake" : "AfterTake, \(pairedServerName)",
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
