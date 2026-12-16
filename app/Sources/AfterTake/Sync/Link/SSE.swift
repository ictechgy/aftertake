import AfterTakeCore
import Foundation
import Network

extension AfterTakeLinkServer {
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

    // MARK: - SSE

    func upgradeToSSE(_ conn: NWConnection, sessionGen: Int) {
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

    func sendSSEFrameToAllLocked(_ frame: Data) {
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
}
