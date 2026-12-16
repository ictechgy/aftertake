import AfterTakeCore
import Darwin
import Foundation
import Network

extension AfterTakeLinkServer {
    private static let maxConcurrentConnections = 32
    private static let maxConnectionsPerIP = 8
    private static let framingDeadlineSeconds: TimeInterval = 10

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

    func acceptLocked(_ conn: NWConnection) {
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

    func removeConnectionLocked(_ key: ObjectIdentifier) {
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
}
