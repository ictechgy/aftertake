import AfterTakeCore
import Foundation
import Network

extension AfterTakeLinkServer {
    private static let maxPairFailuresPerIP = 5
    private static let maxPairFailuresGlobal = 10
    private static let pairWindowSeconds: TimeInterval = 60
    private static let maxTrackedIPs = 128

    // MARK: - Routing

    func handleRequest(_ req: HTTPRequest, sessionGen: Int, on conn: NWConnection) async {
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
}
