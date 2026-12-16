import AfterTakeCore
import Darwin
import Foundation
import Network

// MARK: - HTTP Server + Bonjour + SSE

/// Local HTTP + Bonjour + Server-Sent Events server for Mac <-> iOS AfterTake Link synchronization.
///
/// Network policy: Tailscale and this Mac only, unless `allowLAN` is set. Without it the listeners are bound to
/// 127.0.0.1 and to this Mac's Tailscale addresses (nothing listens on the Wi-Fi address), a connection from any
/// other address is answered 403 before a byte of it is read, and a pairing link is only made for a Tailscale
/// address. With it one listener takes every interface and private-network peers are served too: plain HTTP on
/// the local network, which is why it is a setting the user turns on.
public final class AfterTakeLinkServer: @unchecked Sendable {
    public typealias ProjectsProvider = @Sendable () async -> [LinkProjectSummary]
    public typealias StateProvider = @Sendable (_ slug: String) async -> LinkProjectState?
    public typealias ProjectDirProvider = @Sendable (_ slug: String) async -> URL?
    public typealias OpsHandler = @Sendable (_ slug: String, _ request: LinkOpBatchRequest) async throws -> LinkOpBatchResponse?

    struct ActiveConn {
        let conn: NWConnection
        let remoteKey: String
        var deadlineTimer: DispatchSourceTimer?
        var isSSE = false
    }

    let requestedPort: UInt16
    public let serverID: String
    public let serverName: String
    let appVersion: String
    private let enableBonjour: Bool
    /// Serve private-network (same Wi-Fi) peers too. Off: Tailscale and this Mac only.
    public let allowLAN: Bool
    public let deviceStore: LinkDeviceStore
    let projectsProvider: ProjectsProvider
    let stateProvider: StateProvider
    let projectDirProvider: ProjectDirProvider
    let opsHandler: OpsHandler
    let onClientsChanged: (@Sendable (Int) -> Void)?
    let onDevicesChanged: (@Sendable ([LinkPairedDevice]) -> Void)?
    let onPINChanged: (@Sendable (String) -> Void)?
    private let onPairingChanged: (@Sendable (Bool) -> Void)?
    private let onStopped: (@Sendable () -> Void)?

    let queue = DispatchQueue(label: "aftertake.link.server", qos: .userInitiated)
    let fileIOQueue = DispatchQueue(label: "aftertake.link.fileio", qos: .userInitiated, attributes: .concurrent)
    let transcodeQueue = DispatchQueue(label: "aftertake.link.transcode", qos: .utility, attributes: .concurrent)
    let transcodeSemaphore = DispatchSemaphore(value: 2)
    let alacCacheDir: URL

    /// Every interface with `allowLAN`; 127.0.0.1 without it (the Tailscale addresses are in `tailnetListeners`).
    var listener: NWListener?
    /// Without `allowLAN`: one listener per Tailscale address of this Mac, on the port `listener` got.
    var tailnetListeners: [String: NWListener] = [:]
    var tailnetReady: Set<String> = []
    var tailnetStarting = 0
    /// Tests only: the address a connection is taken to come from (a loopback socket cannot come from anywhere
    /// else). Set before `start()`.
    var peerAddressForTesting: (@Sendable (NWEndpoint) -> String?)?
    var listenerGeneration: Int = 0
    var startContinuation: CheckedContinuation<Int, Error>?
    var activeConnections: [ObjectIdentifier: ActiveConn] = [:]
    var sseClients: [ObjectIdentifier: NWConnection] = [:]
    var heartbeatTimer: DispatchSourceTimer?
    var broadcastTimer: DispatchWorkItem?
    var pendingBroadcastSlug: String?
    var hasPendingBroadcast = false
    var inFlightTranscodes: [String: [CheckedContinuation<URL, Never>]] = [:]

    var _actualPort: Int = 0
    var _currentPIN: String
    private var _pairingOpenUntil: Date?
    private(set) var _sessionGeneration: Int = 0
    var pairFailuresByIP: [String: [Date]] = [:]
    var globalPairFailures: [Date] = []
    var consecutiveGlobalFailures: Int = 0

    /// Event streams open at once (the Windows app's `MAX_STREAMS`): one more is answered 503.
    static let maxSSEConnections = 32

    public var actualPort: Int {
        queue.sync { _actualPort }
    }

    public var currentPIN: String {
        queue.sync { _currentPIN }
    }

    public var connectedClientCount: Int {
        queue.sync { sseClients.count }
    }

    public var isPairingOpen: Bool {
        queue.sync { isPairingOpenLocked() }
    }

    public init(port: UInt16 = 48120,
                serverID: String = UUID().uuidString.lowercased(),
                serverName: String = "AfterTake Mac",
                appVersion: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1.0",
                enableBonjour: Bool = false,
                allowLAN: Bool = false,
                deviceStore: LinkDeviceStore = UserDefaultsLinkDeviceStore(),
                projectsProvider: @escaping ProjectsProvider,
                stateProvider: @escaping StateProvider,
                projectDirProvider: @escaping ProjectDirProvider,
                opsHandler: @escaping OpsHandler,
                onClientsChanged: (@Sendable (Int) -> Void)? = nil,
                onDevicesChanged: (@Sendable ([LinkPairedDevice]) -> Void)? = nil,
                onPINChanged: (@Sendable (String) -> Void)? = nil,
                onPairingChanged: (@Sendable (Bool) -> Void)? = nil,
                onStopped: (@Sendable () -> Void)? = nil) {
        self.requestedPort = port
        self.serverID = serverID
        self.serverName = serverName
        self.appVersion = appVersion
        self.enableBonjour = enableBonjour
        self.allowLAN = allowLAN
        self.deviceStore = deviceStore
        self.projectsProvider = projectsProvider
        self.stateProvider = stateProvider
        self.projectDirProvider = projectDirProvider
        self.opsHandler = opsHandler
        self.onClientsChanged = onClientsChanged
        self.onDevicesChanged = onDevicesChanged
        self.onPINChanged = onPINChanged
        self.onPairingChanged = onPairingChanged
        self.onStopped = onStopped
        self._currentPIN = Self.randomPIN()

        let baseCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.alacCacheDir = baseCache.appendingPathComponent("AfterTake/mobile-alac", isDirectory: true)
    }

    deinit {
        heartbeatTimer?.cancel()
        broadcastTimer?.cancel()
        listener?.cancel()
        for (_, l) in tailnetListeners { l.cancel() }
        for (_, item) in activeConnections {
            item.deadlineTimer?.cancel()
            item.conn.cancel()
        }
        for (_, c) in sseClients { c.cancel() }
    }

    @discardableResult
    public func regeneratePIN() -> String {
        let pin = queue.sync { () -> String in
            let next = Self.randomPIN()
            _currentPIN = next
            return next
        }
        onPINChanged?(pin)
        return pin
    }

    public func openPairingWindow(seconds: TimeInterval = 300) {
        let pin = queue.sync { () -> String in
            _pairingOpenUntil = Date().addingTimeInterval(max(1, seconds))
            return _currentPIN
        }
        onPINChanged?(pin)
        onPairingChanged?(true)
    }

    public func closePairingWindow() {
        queue.async { [weak self] in
            guard let self else { return }
            self._pairingOpenUntil = nil
            self.onPairingChanged?(false)
        }
    }

    func isPairingOpenLocked() -> Bool {
        guard let until = _pairingOpenUntil else { return false }
        return Date() < until
    }

    /// Starts the TCP listener (and optional Bonjour advertisement) and returns the bound port.
    /// Whether nothing holds 127.0.0.1 on this port: a plain bind without address reuse, closed at once.
    static func loopbackPortFree(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0 || errno != EADDRINUSE
    }

    public func start() async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: NSError(domain: "AfterTakeLink", code: -1))
                    return
                }
                if self.listener != nil, self._actualPort > 0 {
                    continuation.resume(returning: self._actualPort)
                    return
                }
                if let existingCont = self.startContinuation {
                    self.startContinuation = nil
                    existingCont.resume(throwing: CancellationError())
                }
                do {
                    let params = NWParameters.tcp
                    params.allowLocalEndpointReuse = false
                    let nwPort: NWEndpoint.Port
                    if self.requestedPort == 0 {
                        nwPort = .any
                    } else if let p = NWEndpoint.Port(rawValue: self.requestedPort) {
                        nwPort = p
                    } else {
                        nwPort = .any
                    }
                    let l: NWListener
                    if self.allowLAN {
                        // a server bound to 127.0.0.1 alone (this app with the local network off) does not stop
                        // a listener on every address from taking the same port: look first
                        if self.requestedPort != 0, !Self.loopbackPortFree(self.requestedPort) {
                            throw NWError.posix(.EADDRINUSE)
                        }
                        l = try NWListener(using: params, on: nwPort)
                        // announced on the local network only when the local network is served
                        if self.enableBonjour {
                            l.service = NWListener.Service(name: self.serverName, type: "_aftertake._tcp")
                        }
                    } else {
                        // bound to this Mac alone: nothing answers on the Wi-Fi or Ethernet address. Endpoint reuse
                        // is what lets the Tailscale addresses take the same port beside it (macOS refuses the
                        // second address otherwise); the same address and port twice is still "in use", as is a
                        // port another program holds on every address, so a taken port is found as before.
                        params.allowLocalEndpointReuse = true
                        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
                        l = try NWListener(using: params)
                    }
                    self.listenerGeneration &+= 1
                    let gen = self.listenerGeneration
                    self.startContinuation = continuation
                    var becameReady = false

                    l.stateUpdateHandler = { [weak self, weak l] state in
                        guard let self, self.listenerGeneration == gen else { return }
                        switch state {
                        case .ready:
                            guard !becameReady else { return }
                            becameReady = true
                            let bound = Int(l?.port?.rawValue ?? self.requestedPort)
                            self._actualPort = bound
                            self.startHeartbeatLocked()
                            if !self.allowLAN {
                                // the Tailscale addresses, on the same port: start() answers once they are bound
                                // (or refused), so a pairing link made right after it points at a listening address
                                self.syncTailnetListenersLocked()
                                self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                                    guard let self, self.listenerGeneration == gen else { return }
                                    self.finishStartLocked()
                                }
                            }
                            self.finishStartIfSettledLocked()
                        case .waiting(let error):
                            self.cleanupListenerLocked()
                            if let cont = self.startContinuation {
                                self.startContinuation = nil
                                cont.resume(throwing: error)
                            } else if becameReady {
                                self.onClientsChanged?(0)
                                self.onStopped?()
                            }
                        case .failed(let error):
                            self.cleanupListenerLocked()
                            if let cont = self.startContinuation {
                                self.startContinuation = nil
                                cont.resume(throwing: error)
                            } else if becameReady {
                                self.onClientsChanged?(0)
                                self.onStopped?()
                            }
                        case .cancelled:
                            if let cont = self.startContinuation {
                                self.startContinuation = nil
                                cont.resume(throwing: CancellationError())
                            }
                        default:
                            break
                        }
                    }
                    l.newConnectionHandler = { [weak self] conn in
                        self?.acceptLocked(conn)
                    }
                    self.listener = l
                    l.start(queue: self.queue)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func stop() {
        let onClients = onClientsChanged
        queue.async { [weak self] in
            guard let self else { return }
            self._pairingOpenUntil = nil
            if let cont = self.startContinuation {
                self.startContinuation = nil
                cont.resume(throwing: CancellationError())
            }
            self.cleanupListenerLocked()
            onClients?(0)
        }
    }

    /// Cancels all active connections (HTTP and SSE) and invalidates in-flight auth sessions.
    public func disconnectAllClients() {
        let onClients = onClientsChanged
        queue.async { [weak self] in
            guard let self else { return }
            self._sessionGeneration &+= 1
            for (_, item) in self.activeConnections {
                item.deadlineTimer?.cancel()
                item.conn.cancel()
            }
            self.activeConnections.removeAll()
            self.sseClients.removeAll()
            onClients?(0)
        }
    }
}
