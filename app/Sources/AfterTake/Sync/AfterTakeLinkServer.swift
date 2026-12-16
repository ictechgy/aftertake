import AfterTakeCore
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Darwin
import Foundation
import Network
import Security
import os

// MARK: - Device Token Store

public protocol LinkDeviceStore: Sendable {
    func devices() -> [LinkPairedDevice]
    func saveDevice(_ device: LinkPairedDevice, tokenHash: String)
    func device(forTokenHash tokenHash: String) -> LinkPairedDevice?
    func revokeDevice(id: String)
    func revokeAll()
}

/// Persists paired iOS device metadata and SHA-256 token hashes in UserDefaults (never raw tokens).
public final class UserDefaultsLinkDeviceStore: LinkDeviceStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let devicesKey: String
    private let hashesKey: String
    private let lock = OSAllocatedUnfairLock()

    public init(defaults: UserDefaults = .standard,
                devicesKey: String = "afterTakeLink.pairedDevices",
                hashesKey: String = "afterTakeLink.tokenHashes") {
        self.defaults = defaults
        self.devicesKey = devicesKey
        self.hashesKey = hashesKey
    }

    public func devices() -> [LinkPairedDevice] {
        lock.withLock {
            loadDevicesLocked()
        }
    }

    public func saveDevice(_ device: LinkPairedDevice, tokenHash: String) {
        lock.withLock {
            var list = loadDevicesLocked()
            list.removeAll { $0.id == device.id }
            list.append(device)
            if let data = try? JSONEncoder().encode(list) {
                defaults.set(data, forKey: devicesKey)
            }
            var map = loadHashMapLocked()
            map = map.filter { $0.value != device.id }
            map[tokenHash] = device.id
            defaults.set(map, forKey: hashesKey)
        }
    }

    public func device(forTokenHash tokenHash: String) -> LinkPairedDevice? {
        lock.withLock {
            let map = loadHashMapLocked()
            guard let id = AfterTakeLinkServer.constantTimeLookup(tokenHash, in: map) else { return nil }
            return loadDevicesLocked().first { $0.id == id }
        }
    }

    public func revokeDevice(id: String) {
        lock.withLock {
            var list = loadDevicesLocked()
            list.removeAll { $0.id == id }
            if let data = try? JSONEncoder().encode(list) {
                defaults.set(data, forKey: devicesKey)
            }
            var map = loadHashMapLocked()
            map = map.filter { $0.value != id }
            defaults.set(map, forKey: hashesKey)
        }
    }

    public func revokeAll() {
        lock.withLock {
            defaults.removeObject(forKey: devicesKey)
            defaults.removeObject(forKey: hashesKey)
        }
    }

    private func loadDevicesLocked() -> [LinkPairedDevice] {
        guard let data = defaults.data(forKey: devicesKey),
              let list = try? JSONDecoder().decode([LinkPairedDevice].self, from: data) else {
            return []
        }
        return list
    }

    private func loadHashMapLocked() -> [String: String] {
        defaults.dictionary(forKey: hashesKey) as? [String: String] ?? [:]
    }
}

/// Thread-safe in-memory device store used by unit tests.
public final class InMemoryLinkDeviceStore: LinkDeviceStore, @unchecked Sendable {
    private struct State {
        var devices: [LinkPairedDevice] = []
        var tokenHashes: [String: String] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func devices() -> [LinkPairedDevice] {
        state.withLock { $0.devices }
    }

    public func saveDevice(_ device: LinkPairedDevice, tokenHash: String) {
        state.withLock { s in
            s.devices.removeAll { $0.id == device.id }
            s.devices.append(device)
            s.tokenHashes = s.tokenHashes.filter { $0.value != device.id }
            s.tokenHashes[tokenHash] = device.id
        }
    }

    public func device(forTokenHash tokenHash: String) -> LinkPairedDevice? {
        state.withLock { s in
            guard let id = AfterTakeLinkServer.constantTimeLookup(tokenHash, in: s.tokenHashes) else { return nil }
            return s.devices.first { $0.id == id }
        }
    }

    public func revokeDevice(id: String) {
        state.withLock { s in
            s.devices.removeAll { $0.id == id }
            s.tokenHashes = s.tokenHashes.filter { $0.value != id }
        }
    }

    public func revokeAll() {
        state.withLock { s in
            s.devices.removeAll()
            s.tokenHashes.removeAll()
        }
    }
}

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

    private struct ActiveConn {
        let conn: NWConnection
        let remoteKey: String
        var deadlineTimer: DispatchSourceTimer?
        var isSSE = false
    }

    private struct HTTPRequest {
        var method: String
        var rawTarget: String
        var path: String
        var queryItems: [URLQueryItem]
        var headers: [String: String]
        var body: Data
        var remoteKey: String

        func query(_ name: String) -> String? {
            queryItems.first { $0.name == name }?.value
        }

        func bearerToken() -> String? {
            guard let auth = headers["authorization"] else { return nil }
            let parts = auth.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            if parts.count == 2, parts[0].lowercased() == "bearer" {
                return String(parts[1])
            }
            return nil
        }

        func contentTypeMediaType() -> String? {
            guard let ct = headers["content-type"] else { return nil }
            return ct.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    private enum ParseResult {
        case incomplete
        case complete(HTTPRequest)
        case error(status: Int, text: String)
    }

    private let requestedPort: UInt16
    public let serverID: String
    public let serverName: String
    private let appVersion: String
    private let enableBonjour: Bool
    /// Serve private-network (same Wi-Fi) peers too. Off: Tailscale and this Mac only.
    public let allowLAN: Bool
    public let deviceStore: LinkDeviceStore
    private let projectsProvider: ProjectsProvider
    private let stateProvider: StateProvider
    private let projectDirProvider: ProjectDirProvider
    private let opsHandler: OpsHandler
    private let onClientsChanged: (@Sendable (Int) -> Void)?
    private let onDevicesChanged: (@Sendable ([LinkPairedDevice]) -> Void)?
    private let onPINChanged: (@Sendable (String) -> Void)?
    private let onPairingChanged: (@Sendable (Bool) -> Void)?
    private let onStopped: (@Sendable () -> Void)?

    private let queue = DispatchQueue(label: "aftertake.link.server", qos: .userInitiated)
    private let fileIOQueue = DispatchQueue(label: "aftertake.link.fileio", qos: .userInitiated, attributes: .concurrent)
    private let transcodeQueue = DispatchQueue(label: "aftertake.link.transcode", qos: .utility, attributes: .concurrent)
    private let transcodeSemaphore = DispatchSemaphore(value: 2)
    private let alacCacheDir: URL

    /// Every interface with `allowLAN`; 127.0.0.1 without it (the Tailscale addresses are in `tailnetListeners`).
    private var listener: NWListener?
    /// Without `allowLAN`: one listener per Tailscale address of this Mac, on the port `listener` got.
    private var tailnetListeners: [String: NWListener] = [:]
    private var tailnetReady: Set<String> = []
    private var tailnetStarting = 0
    /// Tests only: the address a connection is taken to come from (a loopback socket cannot come from anywhere
    /// else). Set before `start()`.
    var peerAddressForTesting: (@Sendable (NWEndpoint) -> String?)?
    private var listenerGeneration: Int = 0
    private var startContinuation: CheckedContinuation<Int, Error>?
    private var activeConnections: [ObjectIdentifier: ActiveConn] = [:]
    private var sseClients: [ObjectIdentifier: NWConnection] = [:]
    private var heartbeatTimer: DispatchSourceTimer?
    private var broadcastTimer: DispatchWorkItem?
    private var pendingBroadcastSlug: String?
    private var hasPendingBroadcast = false
    private var inFlightTranscodes: [String: [CheckedContinuation<URL, Never>]] = [:]

    private var _actualPort: Int = 0
    private var _currentPIN: String
    private var _pairingOpenUntil: Date?
    private var _sessionGeneration: Int = 0
    private var pairFailuresByIP: [String: [Date]] = [:]
    private var globalPairFailures: [Date] = []
    private var consecutiveGlobalFailures: Int = 0

    private static let maxHeaderBytes = 32 * 1024
    private static let maxBodyBytes = 2 * 1024 * 1024
    private static let streamChunkSize = 256 * 1024
    private static let maxConcurrentConnections = 32
    /// Event streams open at once (the Windows app's `MAX_STREAMS`): one more is answered 503.
    static let maxSSEConnections = 32
    private static let maxConnectionsPerIP = 8
    private static let framingDeadlineSeconds: TimeInterval = 10
    private static let maxPairFailuresPerIP = 5
    private static let maxPairFailuresGlobal = 10
    private static let pairWindowSeconds: TimeInterval = 60
    private static let maxTrackedIPs = 128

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

    private func isPairingOpenLocked() -> Bool {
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

    /// Coalesces rapid change events over a 250ms window before notifying connected iOS clients.
    public func broadcastChange(slug: String?) {
        queue.async { [weak self] in
            guard let self, !self.sseClients.isEmpty else { return }
            if !self.hasPendingBroadcast {
                self.hasPendingBroadcast = true
                self.pendingBroadcastSlug = slug
            } else if self.pendingBroadcastSlug != slug {
                self.pendingBroadcastSlug = nil
            }
            guard self.broadcastTimer == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let mergedSlug = self.pendingBroadcastSlug
                self.broadcastTimer = nil
                self.hasPendingBroadcast = false
                self.pendingBroadcastSlug = nil
                guard !self.sseClients.isEmpty else { return }
                let evt = LinkEvent(event: "changed", slug: mergedSlug)
                guard let payload = try? JSONEncoder().encode(evt),
                      let json = String(data: payload, encoding: .utf8) else { return }
                self.sendSSEFrameToAllLocked(Data("event: changed\ndata: \(json)\n\n".utf8))
            }
            self.broadcastTimer = item
            self.queue.asyncAfter(deadline: .now() + 0.25, execute: item)
        }
    }

    /// What the QR says. nil when there is no address to offer: without `allowLAN` only a Tailscale address is
    /// offered, so with Tailscale off there is no link at all (never a Wi-Fi address this server would refuse).
    public func pairingPayload(host: String? = nil) -> LinkPairingPayload? {
        let port = actualPort
        guard port > 0 else { return nil }
        let chosenHost = Self.advertisedHost(requested: host, allowLAN: allowLAN,
                                             tailscale: Self.tailscaleIPv4Addresses().map(\.ip),
                                             local: Self.localIPv4Addresses().map(\.ip))
        guard let chosenHost, !chosenHost.isEmpty else { return nil }
        return LinkPairingPayload(host: chosenHost, port: port, pin: currentPIN, name: serverName)
    }

    /// The pairing link (`aftertake-link://pair?…`), under the same rule as `pairingPayload`.
    public func pairingURI(host: String? = nil) -> String? {
        pairingPayload(host: host)?.urlString
    }

    /// The address a pairing link carries. One asked for is taken only if this server serves it: a Tailscale
    /// address, or with `allowLAN` any private one. With none asked for: the first Tailscale address, and only
    /// with `allowLAN` the first private address of this Mac.
    public static func advertisedHost(requested: String?, allowLAN: Bool,
                                      tailscale: [String], local: [String]) -> String? {
        if let requested {
            let host = requested.trimmingCharacters(in: .whitespacesAndNewlines)
            guard LinkValidation.isAllowedLocalHost(host), allowLAN || LinkValidation.isTailscaleHost(host) else {
                return nil
            }
            return host
        }
        if let first = tailscale.first(where: { LinkValidation.isTailscaleHost($0) }) { return first }
        guard allowLAN else { return nil }
        return local.first { !LinkValidation.isTailscaleHost($0) && LinkValidation.peerAllowed($0, allowLAN: true) }
    }

    /// Tailscale came up, went down or changed its address: the listeners follow (also checked every 20 s). With
    /// `allowLAN` the one listener already takes every address.
    public func refreshNetworkBindings() {
        queue.async { [weak self] in
            guard let self, !self.allowLAN, self.listener != nil, self._actualPort > 0 else { return }
            self.syncTailnetListenersLocked()
        }
    }

    /// The Tailscale addresses this server is listening on now (empty with `allowLAN`: it listens on every one).
    public var boundTailscaleHosts: [String] {
        queue.sync { tailnetReady.sorted() }
    }

    // MARK: - Network Interfaces & QR Code

    /// The Mac's Tailscale IPv4 addresses (100.64.0.0/10), `utun*` interfaces first. Empty when Tailscale is off.
    public static func tailscaleIPv4Addresses() -> [(name: String, ip: String)] {
        let found = localIPv4Addresses().filter { entry in
            let octets = entry.ip.split(separator: ".").compactMap { UInt8($0) }
            return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
        }
        // a stable partition: localIPv4Addresses already sorts by name and address
        return found.filter { $0.name.hasPrefix("utun") } + found.filter { !$0.name.hasPrefix("utun") }
    }

    public static func localIPv4Addresses() -> [(name: String, ip: String)] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(first) }

        var result: [(name: String, ip: String, priority: Int)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let addr = cur.pointee
            defer { ptr = addr.ifa_next }
            let flags = Int32(addr.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = addr.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let err = getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuffer, socklen_t(hostBuffer.count),
                                  nil, 0, NI_NUMERICHOST)
            guard err == 0 else { continue }
            let ip = String(cString: hostBuffer)
            if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") { continue }
            let name = String(cString: addr.ifa_name)
            let prio: Int
            if name == "en0" { prio = 0 }
            else if name.hasPrefix("en") { prio = 1 }
            else if name.hasPrefix("bridge") { prio = 2 }
            else if name.hasPrefix("utun") { prio = 3 }
            else { prio = 4 }
            result.append((name, ip, prio))
        }
        result.sort { ($0.priority, $0.name, $0.ip) < ($1.priority, $1.name, $1.ip) }
        var seen: Set<String> = []
        return result.compactMap { item in
            guard seen.insert("\(item.name):\(item.ip)").inserted else { return nil }
            return (item.name, item.ip)
        }
    }

    public static func qrCodeImage(from text: String, size: CGFloat = 220) -> NSImage? {
        let data = Data(text.utf8)
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = max(1, floor(size / max(extent.width, extent.height)))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: NSSize(width: extent.width * scale, height: extent.height * scale))
        img.addRepresentation(rep)
        return img
    }

    // MARK: - Listener & Connection Handling (queue only)

    private func cleanupListenerLocked() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        broadcastTimer?.cancel()
        broadcastTimer = nil
        hasPendingBroadcast = false
        pendingBroadcastSlug = nil
        listenerGeneration &+= 1
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for (_, l) in tailnetListeners {
            l.stateUpdateHandler = nil
            l.newConnectionHandler = nil
            l.cancel()
        }
        tailnetListeners.removeAll()
        tailnetReady.removeAll()
        tailnetStarting = 0
        _actualPort = 0
        for (_, item) in activeConnections {
            item.deadlineTimer?.cancel()
            item.conn.cancel()
        }
        activeConnections.removeAll()
        sseClients.removeAll()
    }

    private func startHeartbeatLocked() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if !self.allowLAN { self.syncTailnetListenersLocked() }
            guard !self.sseClients.isEmpty else { return }
            self.sendSSEFrameToAllLocked(Data(": keepalive\n\n".utf8))
        }
        timer.resume()
        heartbeatTimer = timer
    }

    /// start() answers: the port is bound and, without `allowLAN`, every Tailscale address has settled.
    private func finishStartIfSettledLocked() {
        guard _actualPort > 0, allowLAN || tailnetStarting == 0 else { return }
        finishStartLocked()
    }

    private func finishStartLocked() {
        guard _actualPort > 0, let cont = startContinuation else { return }
        startContinuation = nil
        cont.resume(returning: _actualPort)
    }

    /// One listener per Tailscale address of this Mac, on the port already bound; one whose address is gone is
    /// closed. An address that cannot be bound (the port is taken there) is tried again at the next check.
    private func syncTailnetListenersLocked() {
        guard !allowLAN, listener != nil, _actualPort > 0,
              let port = NWEndpoint.Port(rawValue: UInt16(clamping: _actualPort)) else { return }
        let wanted = Set(Self.tailscaleIPv4Addresses().map(\.ip))
        for (ip, l) in tailnetListeners where !wanted.contains(ip) {
            l.stateUpdateHandler = nil
            l.newConnectionHandler = nil
            l.cancel()
            tailnetListeners.removeValue(forKey: ip)
            tailnetReady.remove(ip)
        }
        let gen = listenerGeneration
        for ip in wanted.sorted() where tailnetListeners[ip] == nil {
            guard let address = IPv4Address(ip) else { continue }
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true   // beside the 127.0.0.1 listener on this port (see start())
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: port)
            guard let l = try? NWListener(using: params) else { continue }
            tailnetListeners[ip] = l
            tailnetStarting += 1
            var settled = false
            l.stateUpdateHandler = { [weak self, weak l] state in
                guard let self, let l, self.listenerGeneration == gen, self.tailnetListeners[ip] === l else { return }
                let settle = {
                    guard !settled else { return }
                    settled = true
                    self.tailnetStarting = max(0, self.tailnetStarting - 1)
                    self.finishStartIfSettledLocked()
                }
                switch state {
                case .ready:
                    self.tailnetReady.insert(ip)
                    settle()
                case .waiting, .failed, .cancelled:
                    l.stateUpdateHandler = nil
                    l.newConnectionHandler = nil
                    l.cancel()
                    self.tailnetListeners.removeValue(forKey: ip)
                    self.tailnetReady.remove(ip)
                    settle()
                default:
                    break
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.acceptLocked(conn)
            }
            l.start(queue: queue)
        }
    }

    /// The address a connection comes from, as text (`peerAddressForTesting` in tests).
    private func peerAddressLocked(_ endpoint: NWEndpoint) -> String? {
        if let fake = peerAddressForTesting { return fake(endpoint) }
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): return Self.numericAddress(a.rawValue)
        case .ipv6(let a): return Self.numericAddress(a.rawValue)
        case .name(let name, _): return name
        @unknown default: return nil
        }
    }

    /// 4 or 16 address bytes as numbers and dots or colons, with no interface suffix.
    static func numericAddress(_ raw: Data) -> String? {
        let family: Int32 = raw.count == 4 ? AF_INET : (raw.count == 16 ? AF_INET6 : -1)
        guard family != -1 else { return nil }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let ok = raw.withUnsafeBytes { inet_ntop(family, $0.baseAddress, &text, socklen_t(text.count)) != nil }
        return ok ? String(cString: text) : nil
    }

    private func acceptLocked(_ conn: NWConnection) {
        // Who is connecting comes first, from the socket itself and not from anything the request says: a peer
        // outside the policy is told 403 and closed before a byte of its request is read.
        let peer = peerAddressLocked(conn.endpoint)
        guard let peer, LinkValidation.peerAllowed(peer, allowLAN: allowLAN) else {
            conn.start(queue: queue)
            let body = Data("{\"error\":\"Peer not permitted\"}".utf8)
            var packet = Self.formatHeaderBlock(status: 403, reason: "Forbidden",
                                                headers: ["Content-Type": "application/json; charset=utf-8",
                                                          "Content-Length": "\(body.count)", "Connection": "close"])
            packet.append(body)
            conn.send(content: packet, contentContext: .finalMessage, isComplete: true,
                      completion: .contentProcessed { _ in conn.cancel() })
            queue.asyncAfter(deadline: .now() + 1) { conn.cancel() }   // a peer that never reads is not waited for
            return
        }
        let remoteKey = Self.remoteIdentifier(conn.endpoint)
        let nonSSECount = activeConnections.values.filter { !$0.isSSE }.count
        let perIPCount = activeConnections.values.filter { !$0.isSSE && $0.remoteKey == remoteKey }.count
        if nonSSECount >= Self.maxConcurrentConnections || perIPCount >= Self.maxConnectionsPerIP {
            conn.start(queue: queue)
            let packet = Self.formatHeaderBlock(status: 503, reason: "Service Unavailable",
                                                headers: ["Content-Length": "0", "Connection": "close"])
            conn.send(content: packet, contentContext: .finalMessage, isComplete: true,
                      completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let key = ObjectIdentifier(conn)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.framingDeadlineSeconds)
        timer.setEventHandler { [weak self] in
            guard let self, let entry = self.activeConnections[key], !entry.isSSE else { return }
            entry.conn.cancel()
            self.removeConnectionLocked(key)
        }
        timer.resume()

        activeConnections[key] = ActiveConn(conn: conn, remoteKey: remoteKey, deadlineTimer: timer, isSSE: false)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.removeConnectionLocked(key)
            default:
                break
            }
        }
        conn.start(queue: queue)
        readHTTPRequestLocked(conn, key: key, remoteKey: remoteKey, buffer: Data())
    }

    private func cancelDeadlineLocked(_ key: ObjectIdentifier) {
        activeConnections[key]?.deadlineTimer?.cancel()
        activeConnections[key]?.deadlineTimer = nil
    }

    private func removeConnectionLocked(_ key: ObjectIdentifier) {
        if let entry = activeConnections.removeValue(forKey: key) {
            entry.deadlineTimer?.cancel()
        }
        if sseClients.removeValue(forKey: key) != nil {
            onClientsChanged?(sseClients.count)
        }
    }

    private func readHTTPRequestLocked(_ conn: NWConnection, key: ObjectIdentifier,
                                       remoteKey: String, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                conn.cancel()
                self.removeConnectionLocked(key)
                return
            }
            var next = buffer
            if let data { next.append(data) }
            switch Self.parseHTTP(from: next, remoteKey: remoteKey) {
            case .incomplete:
                if isComplete {
                    self.cancelDeadlineLocked(key)
                    self.sendErrorAndClose(conn, status: 400, text: "Incomplete request")
                } else {
                    self.readHTTPRequestLocked(conn, key: key, remoteKey: remoteKey, buffer: next)
                }
            case .error(let status, let text):
                self.cancelDeadlineLocked(key)
                self.sendErrorAndClose(conn, status: status, text: text)
            case .complete(let request):
                self.cancelDeadlineLocked(key)
                let gen = self._sessionGeneration
                Task {
                    await self.handleRequest(request, sessionGen: gen, on: conn)
                }
            }
        }
    }

    private static func remoteIdentifier(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            return "\(host)"
        default:
            return "unknown"
        }
    }

    private static func parseHTTP(from buffer: Data, remoteKey: String) -> ParseResult {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerEnd = buffer.range(of: delimiter) else {
            if buffer.count > maxHeaderBytes {
                return .error(status: 431, text: "Request Header Fields Too Large")
            }
            return .incomplete
        }
        if headerEnd.lowerBound > maxHeaderBytes {
            return .error(status: 431, text: "Request Header Fields Too Large")
        }
        let headerData = buffer.subdata(in: 0..<headerEnd.lowerBound)
        guard let headerStr = String(data: headerData, encoding: .utf8) else {
            return .error(status: 400, text: "Invalid header encoding")
        }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .error(status: 400, text: "Empty request line")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, parts[1].hasPrefix("/") else {
            return .error(status: 400, text: "Malformed request line")
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let version = String(parts[2]).uppercased()
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            return .error(status: 400, text: "Unsupported HTTP version")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .error(status: 400, text: "Malformed header line")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty, !name.contains(" ") else {
                return .error(status: 400, text: "Malformed header name")
            }
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length", headers["content-length"] != nil {
                return .error(status: 400, text: "Duplicate Content-Length")
            }
            if name == "host", headers["host"] != nil {
                return .error(status: 400, text: "Duplicate Host")
            }
            headers[name] = val
        }
        if headers["transfer-encoding"] != nil {
            return .error(status: 400, text: "Transfer-Encoding not supported")
        }
        var contentLength = 0
        if let lenStr = headers["content-length"] {
            guard !lenStr.isEmpty, lenStr.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let n = Int(lenStr), n >= 0 else {
                return .error(status: 400, text: "Invalid Content-Length")
            }
            if n > maxBodyBytes {
                return .error(status: 413, text: "Payload Too Large")
            }
            contentLength = n
        }
        // HTTP/1.1 names its host, once: the rebinding check in handleRequest has nothing to check otherwise
        if version == "HTTP/1.1", (headers["host"] ?? "").isEmpty {
            return .error(status: 400, text: "Missing Host")
        }
        let bodyStart = headerEnd.upperBound
        let available = buffer.count - bodyStart
        if available < contentLength {
            return .incomplete
        }
        let body = contentLength > 0 ? buffer.subdata(in: bodyStart..<(bodyStart + contentLength)) : Data()

        let comps = URLComponents(string: "http://localhost" + rawTarget)
        let path: String
        let queryItems: [URLQueryItem]
        if let comps {
            path = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawTarget
            queryItems = comps.queryItems ?? []
        } else {
            return .error(status: 400, text: "Malformed request target")
        }
        return .complete(HTTPRequest(method: method, rawTarget: rawTarget, path: path,
                                      queryItems: queryItems, headers: headers, body: body, remoteKey: remoteKey))
    }

    private static func extractHostWithoutPort(_ headerValue: String) -> String {
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") {
            if let close = trimmed.firstIndex(of: "]") {
                return String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            }
            return ""
        }
        if let colon = trimmed.firstIndex(of: ":") {
            return String(trimmed[..<colon])
        }
        return trimmed
    }

    // MARK: - Routing

    private func handleRequest(_ req: HTTPRequest, sessionGen: Int, on conn: NWConnection) async {
        // Host header check against DNS rebinding
        if let hostHeader = req.headers["host"] {
            let bareHost = Self.extractHostWithoutPort(hostHeader)
            guard LinkValidation.isAllowedLocalHost(bareHost) else {
                sendErrorAndClose(conn, status: 403, text: "Host not permitted")
                return
            }
        }

        if req.method == "POST" {
            guard req.contentTypeMediaType() == "application/json" else {
                sendErrorAndClose(conn, status: 415, text: "Unsupported Media Type")
                return
            }
        }

        let rawSegments = req.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var segments: [String] = []
        for s in rawSegments {
            guard let decoded = s.removingPercentEncoding else {
                sendErrorAndClose(conn, status: 400, text: "Invalid percent-encoding")
                return
            }
            segments.append(decoded)
        }

        // Unauthenticated routes: ONLY /api/v1/info and /api/v1/pair
        if req.method == "GET", segments == ["api", "v1", "info"] {
            let info = LinkServerInfo(server_id: serverID, server_name: serverName, app_version: appVersion,
                                      port: actualPort > 0 ? actualPort : Int(requestedPort),
                                      requires_pairing: true)
            sendJSONAndClose(conn, status: 200, value: info)
            return
        }

        if req.method == "POST", segments == ["api", "v1", "pair"] {
            await handlePair(req, on: conn)
            return
        }

        // Every other route requires valid Authorization: Bearer token AND non-revoked generation
        guard let token = req.bearerToken(), !token.isEmpty,
              let _ = deviceStore.device(forTokenHash: Self.sha256Hex(token)),
              queue.sync(execute: { _sessionGeneration == sessionGen }) else {
            sendErrorAndClose(conn, status: 401, text: "Unauthorized",
                              extraHeaders: ["WWW-Authenticate": "Bearer realm=\"AfterTakeLink\""])
            return
        }

        // SSE event stream
        if req.method == "GET", segments == ["api", "v1", "events"] {
            upgradeToSSE(conn, sessionGen: sessionGen)
            return
        }

        // Projects list
        if req.method == "GET", segments == ["api", "v1", "projects"] {
            let list = await projectsProvider()
            sendJSONAndClose(conn, status: 200, value: list)
            return
        }

        // Project-scoped routes: /api/v1/projects/<slug>/...
        guard segments.count >= 4,
              segments[0] == "api",
              segments[1] == "v1",
              segments[2] == "projects" else {
            sendErrorAndClose(conn, status: 404, text: "Not Found")
            return
        }
        let slug = segments[3]
        guard Self.isSafeSlug(slug) else {
            sendErrorAndClose(conn, status: 400, text: "Invalid project slug")
            return
        }

        if req.method == "GET", segments.count == 5, segments[4] == "state" {
            guard let state = await stateProvider(slug) else {
                sendErrorAndClose(conn, status: 404, text: "Project not found")
                return
            }
            sendJSONAndClose(conn, status: 200, value: state)
            return
        }

        if req.method == "POST", segments.count == 5, segments[4] == "ops" {
            guard let batch = try? JSONDecoder().decode(LinkOpBatchRequest.self, from: req.body) else {
                sendErrorAndClose(conn, status: 400, text: "Invalid ops JSON")
                return
            }
            do {
                guard let response = try await opsHandler(slug, batch) else {
                    sendErrorAndClose(conn, status: 404, text: "Project not found")
                    return
                }
                sendJSONAndClose(conn, status: 200, value: response)
            } catch {
                sendErrorAndClose(conn, status: 500, text: "Failed to persist ops")
            }
            return
        }

        if req.method == "GET", segments.count == 6, segments[4] == "assets" {
            await handleAsset(req, slug: slug, assetID: segments[5], on: conn)
            return
        }

        sendErrorAndClose(conn, status: 404, text: "Not Found")
    }

    private func handlePair(_ req: HTTPRequest, on conn: NWConnection) async {
        enum PairCheck {
            case pairingClosed
            case rateLimited
            case wrongPIN(rotatedPIN: String?)
            case ok(newPIN: String)
        }
        guard let body = try? JSONDecoder().decode(LinkPairRequest.self, from: req.body) else {
            sendErrorAndClose(conn, status: 400, text: "Invalid pairing payload")
            return
        }
        let cleanPIN = body.pin.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanID = body.device_id.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = body.device_name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = String((rawName.isEmpty ? "iPhone" : rawName).prefix(64))
        guard !cleanID.isEmpty, cleanID.count <= 128 else {
            sendErrorAndClose(conn, status: 400, text: "Invalid device_id")
            return
        }

        let check: PairCheck = queue.sync {
            guard isPairingOpenLocked() else { return .pairingClosed }

            let now = Date()
            let cutoff = now.addingTimeInterval(-Self.pairWindowSeconds)
            globalPairFailures.removeAll { $0 < cutoff }
            for k in Array(pairFailuresByIP.keys) {
                pairFailuresByIP[k]?.removeAll { $0 < cutoff }
                if pairFailuresByIP[k]?.isEmpty == true {
                    pairFailuresByIP.removeValue(forKey: k)
                }
            }
            while pairFailuresByIP.count >= Self.maxTrackedIPs, let victim = pairFailuresByIP.keys.first {
                pairFailuresByIP.removeValue(forKey: victim)
            }

            let ipCount = pairFailuresByIP[req.remoteKey]?.count ?? 0
            if ipCount >= Self.maxPairFailuresPerIP || globalPairFailures.count >= Self.maxPairFailuresGlobal {
                return .rateLimited
            }

            if cleanPIN.isEmpty || !Self.constantTimeEquals(cleanPIN, _currentPIN) {
                pairFailuresByIP[req.remoteKey, default: []].append(now)
                globalPairFailures.append(now)
                consecutiveGlobalFailures += 1
                var rotated: String?
                if consecutiveGlobalFailures >= Self.maxPairFailuresPerIP {
                    consecutiveGlobalFailures = 0
                    let next = Self.randomPIN()
                    _currentPIN = next
                    rotated = next
                }
                return .wrongPIN(rotatedPIN: rotated)
            }

            pairFailuresByIP.removeValue(forKey: req.remoteKey)
            globalPairFailures.removeAll()
            consecutiveGlobalFailures = 0
            // Rotate PIN immediately upon successful pairing so a paired link/PIN cannot be replayed later
            let nextPIN = Self.randomPIN()
            _currentPIN = nextPIN
            return .ok(newPIN: nextPIN)
        }

        switch check {
        case .pairingClosed:
            sendErrorAndClose(conn, status: 403, text: "Pairing window closed")
        case .rateLimited:
            sendErrorAndClose(conn, status: 429, text: "Too Many Requests",
                              extraHeaders: ["Retry-After": "60"])
        case .wrongPIN(let rotatedPIN):
            if let rotatedPIN { onPINChanged?(rotatedPIN) }
            sendErrorAndClose(conn, status: 403, text: "Invalid PIN")
        case .ok(let newPIN):
            onPINChanged?(newPIN)
            let token = Self.randomTokenHex(byteCount: 32)
            let tokenHash = Self.sha256Hex(token)
            let device = LinkPairedDevice(
                id: cleanID,
                name: cleanName,
                paired_at: ISO.now()
            )
            deviceStore.saveDevice(device, tokenHash: tokenHash)
            onDevicesChanged?(deviceStore.devices())
            let resp = LinkPairResponse(token: token, device_id: device.id,
                                        server_id: serverID, server_name: serverName)
            sendJSONAndClose(conn, status: 200, value: resp)
        }
    }

    // MARK: - Asset Streaming & App-Owned ALAC Cache

    private func handleAsset(_ req: HTTPRequest, slug: String, assetID: String, on conn: NWConnection) async {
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

    // MARK: - SSE

    private func upgradeToSSE(_ conn: NWConnection, sessionGen: Int) {
        let helloEvt = LinkEvent(event: "hello")
        let helloData = (try? JSONEncoder().encode(helloEvt)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: text/event-stream; charset=utf-8\r\n"
            + "Cache-Control: no-cache\r\n"
            + "Connection: keep-alive\r\n"
            + "\r\n"
            + "event: hello\ndata: \(helloData)\n\n"
        queue.async { [weak self] in
            guard let self else { return }
            guard self._sessionGeneration == sessionGen else {
                conn.cancel()
                return
            }
            guard self.sseClients.count < Self.maxSSEConnections else {
                self.sendErrorAndClose(conn, status: 503, text: "Service Unavailable")
                return
            }
            let key = ObjectIdentifier(conn)
            self.activeConnections[key]?.isSSE = true
            self.sseClients[key] = conn
            self.onClientsChanged?(self.sseClients.count)
            conn.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil {
                    self.queue.async {
                        conn.cancel()
                        self.removeConnectionLocked(key)
                    }
                }
            })
            self.watchSSEDisconnectLocked(conn, key: key)
        }
    }

    private func watchSSEDisconnectLocked(_ conn: NWConnection, key: ObjectIdentifier) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                conn.cancel()
                self.removeConnectionLocked(key)
                return
            }
            self.watchSSEDisconnectLocked(conn, key: key)
        }
    }

    private func sendSSEFrameToAllLocked(_ frame: Data) {
        for (key, conn) in sseClients {
            conn.send(content: frame, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil {
                    self.queue.async {
                        conn.cancel()
                        self.removeConnectionLocked(key)
                    }
                }
            })
        }
    }

    // MARK: - Response Senders

    private func sendJSONAndClose<T: Encodable>(_ conn: NWConnection, status: Int, value: T) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? enc.encode(value) else {
            sendErrorAndClose(conn, status: 500, text: "Encoding error")
            return
        }
        sendResponseAndClose(conn, status: status, reason: Self.reasonPhrase(status),
                             headers: ["Content-Type": "application/json; charset=utf-8"], body: data)
    }

    private func sendErrorAndClose(_ conn: NWConnection, status: Int, text: String, extraHeaders: [String: String] = [:]) {
        struct ErrorPayload: Encodable { let error: String }
        let data = (try? JSONEncoder().encode(ErrorPayload(error: text))) ?? Data("{\"error\":\"error\"}".utf8)
        var headers = ["Content-Type": "application/json; charset=utf-8"]
        for (k, v) in extraHeaders { headers[k] = v }
        sendResponseAndClose(conn, status: status, reason: Self.reasonPhrase(status), headers: headers, body: data)
    }

    private func sendEmptyResponseAndClose(_ conn: NWConnection, status: Int, reason: String, headers: [String: String]) {
        var allHeaders = headers
        allHeaders["Connection"] = "close"
        let headerBytes = Self.formatHeaderBlock(status: status, reason: reason, headers: allHeaders)
        queue.async { [weak self] in
            let key = ObjectIdentifier(conn)
            conn.send(content: headerBytes, contentContext: .defaultMessage, isComplete: true,
                      completion: .contentProcessed { [weak self] _ in
                conn.cancel()
                self?.removeConnectionLocked(key)
            })
        }
    }

    private func sendResponseAndClose(_ conn: NWConnection, status: Int, reason: String,
                                      headers: [String: String], body: Data) {
        var allHeaders = headers
        allHeaders["Content-Length"] = "\(body.count)"
        allHeaders["Connection"] = "close"
        let headerBytes = Self.formatHeaderBlock(status: status, reason: reason, headers: allHeaders)
        var packet = headerBytes
        packet.append(body)
        queue.async { [weak self] in
            let key = ObjectIdentifier(conn)
            conn.send(content: packet, contentContext: .defaultMessage, isComplete: true,
                      completion: .contentProcessed { [weak self] _ in
                conn.cancel()
                self?.removeConnectionLocked(key)
            })
        }
    }

    private func streamFileRangeAndClose(_ conn: NWConnection, status: Int, reason: String,
                                         headers: [String: String], handle: FileHandle, start: Int64, length: Int64) {
        var allHeaders = headers
        allHeaders["Connection"] = "close"
        let headerBytes = Self.formatHeaderBlock(status: status, reason: reason, headers: allHeaders)
        do {
            try handle.seek(toOffset: UInt64(max(0, start)))
        } catch {
            try? handle.close()
            sendErrorAndClose(conn, status: 500, text: "Seek error")
            return
        }
        queue.async { [weak self] in
            guard let self else {
                try? handle.close()
                return
            }
            let key = ObjectIdentifier(conn)
            conn.send(content: headerBytes, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else {
                    try? handle.close()
                    conn.cancel()
                    self?.queue.async { self?.removeConnectionLocked(key) }
                    return
                }
                self.fileIOQueue.async {
                    self.sendNextFileChunk(conn, key: key, handle: handle, remaining: length)
                }
            })
        }
    }

    private func sendNextFileChunk(_ conn: NWConnection, key: ObjectIdentifier, handle: FileHandle, remaining: Int64) {
        if remaining <= 0 {
            try? handle.close()
            queue.async { [weak self] in
                conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    conn.cancel()
                    self?.removeConnectionLocked(key)
                })
            }
            return
        }
        let toRead = Int(min(Int64(Self.streamChunkSize), remaining))
        let chunk = (try? handle.read(upToCount: toRead)) ?? Data()
        if chunk.isEmpty {
            try? handle.close()
            queue.async {
                conn.cancel()
                self.removeConnectionLocked(key)
            }
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        let isFinal = nextRemaining <= 0
        conn.send(content: chunk, contentContext: isFinal ? .finalMessage : .defaultMessage,
                  isComplete: isFinal, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if error != nil || isFinal {
                try? handle.close()
                self.queue.async {
                    conn.cancel()
                    self.removeConnectionLocked(key)
                }
            } else {
                self.fileIOQueue.async {
                    self.sendNextFileChunk(conn, key: key, handle: handle, remaining: nextRemaining)
                }
            }
        })
    }

    private static func formatHeaderBlock(status: Int, reason: String, headers: [String: String]) -> Data {
        var s = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers {
            s += "\(k): \(v)\r\n"
        }
        s += "\r\n"
        return Data(s.utf8)
    }

    private static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 413: return "Payload Too Large"
        case 415: return "Unsupported Media Type"
        case 416: return "Range Not Satisfiable"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 503: return "Service Unavailable"
        default: return "Internal Server Error"
        }
    }

    // MARK: - Crypto & Input Validation Helpers

    private static func isSafeSlug(_ slug: String) -> Bool {
        !slug.isEmpty && slug != "." && slug != ".." && !slug.hasPrefix(".")
            && !slug.contains("/") && !slug.contains("\\") && !slug.contains("\0")
    }

    public static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let da = Array(SHA256.hash(data: Data(a.utf8)))
        let db = Array(SHA256.hash(data: Data(b.utf8)))
        var diff: UInt8 = 0
        for i in 0..<da.count {
            diff |= da[i] ^ db[i]
        }
        return diff == 0 && a.utf8.count == b.utf8.count
    }

    fileprivate static func constantTimeLookup(_ targetHash: String, in map: [String: String]) -> String? {
        var matchedValue: String?
        for (storedHash, value) in map {
            if constantTimeEquals(targetHash, storedHash) {
                matchedValue = value
            }
        }
        return matchedValue
    }

    private static func randomPIN() -> String {
        var num: UInt32 = 0
        if SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt32>.size, &num) != errSecSuccess {
            num = UInt32.random(in: 0...UInt32.max)
        }
        return String(format: "%06d", Int(num % 1_000_000))
    }

    private static func randomTokenHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        if SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) != errSecSuccess {
            for i in 0..<byteCount { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
