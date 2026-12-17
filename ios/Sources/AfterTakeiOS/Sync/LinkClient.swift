import AfterTakeCore
import Foundation
import Network
import Security

enum KeychainTokenStore {
    private static let service = "com.coden.AfterTakeiOS.link"
    private static let legacyAccount = "bearer_token"
    private static let deviceIDAccount = "device_id"

    private static func tokenAccount(forServerID serverID: String) -> String {
        "bearer_token.\(serverID)"
    }

    @discardableResult
    static func saveToken(_ token: String, forServerID serverID: String) -> Bool {
        let data = Data(token.utf8)
        let account = tokenAccount(forServerID: serverID)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func loadToken(forServerID serverID: String) -> String? {
        if let scoped = loadItem(account: tokenAccount(forServerID: serverID)) {
            return scoped
        }
        return loadItem(account: legacyAccount)
    }

    static func deleteToken(forServerID serverID: String) {
        deleteItem(account: tokenAccount(forServerID: serverID))
        deleteItem(account: legacyAccount)
    }

    static func loadOrCreateDeviceID() -> String {
        if let existing = loadItem(account: deviceIDAccount), !existing.isEmpty {
            return existing
        }
        let created = "ios-" + UUID().uuidString.lowercased()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: deviceIDAccount,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(created.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        _ = SecItemAdd(add as CFDictionary, nil)
        return created
    }

    private static func loadItem(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func deleteItem(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum LinkClientError: LocalizedError {
    case invalidURL
    case unauthorized
    case invalidPIN
    case pairingClosed
    case rateLimited
    case notFound
    case badRequest(String)
    case serverError(Int, String)
    case decodingError

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Mac 주소 또는 포트 형식이 올바르지 않아요."
        case .unauthorized:
            return "연결 인증이 만료되었거나 해제되었어요. 다시 페어링해 주세요."
        case .invalidPIN:
            return "PIN 번호가 일치하지 않아요."
        case .pairingClosed:
            return "Mac에서 ‘iPhone 연결’ 창을 열어야 새로 페어링할 수 있어요."
        case .rateLimited:
            return "PIN 입력 시도가 너무 많아 잠시 후 다시 시도해 주세요."
        case .notFound:
            return "요청한 곡 또는 오디오 파일을 찾지 못했어요."
        case .badRequest(let msg):
            return msg.isEmpty ? "잘못된 요청이에요." : msg
        case .serverError(let code, let msg):
            return msg.isEmpty ? "서버 오류 (\(code))" : msg
        case .decodingError:
            return "Mac에서 받은 응답을 해석하지 못했어요."
        }
    }
}

final class LinkClient: @unchecked Sendable {
    struct HTTPResponseHead: Sendable {
        let statusCode: Int
        let headers: [String: String]

        var contentLength: Int64? {
            guard let raw = headers["content-length"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  raw.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let value = Int64(raw),
                  value >= 0 else {
                return nil
            }
            return value
        }
    }

    struct ValidatedEndpoint: Sendable {
        let cleanHost: String
        let nwHost: NWEndpoint.Host
        let nwPort: NWEndpoint.Port
        let hostHeader: String
    }

    private static let maxResponseHeaderBytes = 64 * 1024
    private static let maxResponseBodyBytes = 16 * 1024 * 1024
    private static let maxErrorBodyBytes = 64 * 1024
    static let maxDownloadBytes: Int64 = 512 * 1024 * 1024

    private let policyLock = NSLock()
    private var _allowLAN = false

    var allowLAN: Bool {
        get { policyLock.withLock { _allowLAN } }
        set { policyLock.withLock { _allowLAN = newValue } }
    }

    private static let pathSegmentAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~:")
        return cs
    }()

    init() {}

    static func isLoopbackHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        return parts.count == 4 && octets.count == 4 && octets[0] == 127
    }

    static func isHostPermitted(_ cleanHost: String, allowLAN: Bool) -> Bool {
        if LinkValidation.isTailscaleHost(cleanHost) || isLoopbackHost(cleanHost) { return true }
        return allowLAN && LinkValidation.isAllowedLocalHost(cleanHost)
    }

    static func validateEndpoint(host: String, port: Int, allowLAN: Bool = false) throws -> ValidatedEndpoint {
        guard !host.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw LinkClientError.invalidURL
        }
        var cleanHost = host.trimmingCharacters(in: .whitespaces)
        if cleanHost.hasPrefix("[") && cleanHost.hasSuffix("]") && cleanHost.count >= 2 {
            cleanHost = String(cleanHost.dropFirst().dropLast())
        }
        guard !cleanHost.isEmpty,
              port > 0,
              port <= 65535,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)),
              !hasDisallowedHostCharacters(cleanHost),
              isHostPermitted(cleanHost, allowLAN: allowLAN) else {
            throw LinkClientError.invalidURL
        }
        let hostHeader = cleanHost.contains(":") ? "[\(cleanHost)]:\(port)" : "\(cleanHost):\(port)"
        return ValidatedEndpoint(cleanHost: cleanHost, nwHost: NWEndpoint.Host(cleanHost), nwPort: nwPort, hostHeader: hostHeader)
    }

    private static func hasDisallowedHostCharacters(_ host: String) -> Bool {
        host.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || scalar == "/" || scalar == "@" || scalar == "?" || scalar == "#"
        }
    }

    private static func hasLineBreak(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0 == "\r" || $0 == "\n" }
    }

    static func parseResponseHead(from buffer: Data) throws -> (head: HTTPResponseHead, bodyPrefix: Data)? {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerRange = buffer.range(of: delimiter) else {
            if buffer.count > maxResponseHeaderBytes {
                throw LinkClientError.serverError(0, "Response headers too large")
            }
            return nil
        }
        let headerByteCount = buffer.distance(from: buffer.startIndex, to: headerRange.lowerBound)
        if headerByteCount > maxResponseHeaderBytes {
            throw LinkClientError.serverError(0, "Response headers too large")
        }
        let headerData = Data(buffer[buffer.startIndex..<headerRange.lowerBound])
        guard let headerText = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            throw LinkClientError.serverError(0, "Invalid HTTP response headers")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first, !statusLine.isEmpty else {
            throw LinkClientError.serverError(0, "Missing HTTP status line")
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard statusParts.count >= 2,
              statusParts[0].uppercased().hasPrefix("HTTP/1."),
              let statusCode = Int(statusParts[1]),
              (100...599).contains(statusCode) else {
            throw LinkClientError.serverError(0, "Malformed HTTP status line")
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                throw LinkClientError.serverError(0, "Malformed HTTP header")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty, !name.contains(" ") else {
                throw LinkClientError.serverError(0, "Malformed HTTP header name")
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length", let existing = headers[name], existing != value {
                throw LinkClientError.serverError(0, "Conflicting Content-Length")
            }
            headers[name] = value
        }
        if let rawLen = headers["content-length"] {
            let trimmed = rawLen.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  Int64(trimmed) != nil else {
                throw LinkClientError.serverError(0, "Invalid Content-Length")
            }
        }
        if let te = headers["transfer-encoding"]?.lowercased(), !te.isEmpty, te != "identity" {
            throw LinkClientError.serverError(0, "Unsupported Transfer-Encoding")
        }
        let bodyPrefix = Data(buffer[headerRange.upperBound...])
        return (HTTPResponseHead(statusCode: statusCode, headers: headers), bodyPrefix)
    }

    private func encodeSegment(_ s: String) throws -> String {
        guard let enc = s.addingPercentEncoding(withAllowedCharacters: Self.pathSegmentAllowed),
              !enc.isEmpty else {
            throw LinkClientError.invalidURL
        }
        return enc
    }

    private func buildRequestData(method: String, target: String, hostHeader: String,
                                  headers: [(String, String)], body: Data? = nil,
                                  connectionHeader: String = "close") throws -> Data {
        guard !Self.hasLineBreak(method), !Self.hasLineBreak(target), !Self.hasLineBreak(hostHeader),
              target.hasPrefix("/") else {
            throw LinkClientError.invalidURL
        }
        var lines = ["\(method) \(target) HTTP/1.1", "Host: \(hostHeader)"]
        for (name, value) in headers {
            guard !Self.hasLineBreak(name), !Self.hasLineBreak(value) else {
                throw LinkClientError.invalidURL
            }
            lines.append("\(name): \(value)")
        }
        if let body {
            lines.append("Content-Length: \(body.count)")
        } else if method == "POST" {
            lines.append("Content-Length: 0")
        }
        lines.append("Connection: \(connectionHeader)")
        var packet = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body {
            packet.append(body)
        }
        return packet
    }

    private func decodeServerMessage(_ data: Data?) -> String {
        guard let data,
              let dict = try? JSONDecoder().decode([String: String].self, from: data),
              let e = dict["error"] else {
            return ""
        }
        return e
    }

    private func checkResponse(statusCode: Int, data: Data?) throws {
        if (200...299).contains(statusCode) {
            return
        }
        let msg = decodeServerMessage(data)
        switch statusCode {
        case 400:
            throw LinkClientError.badRequest(msg)
        case 401:
            throw LinkClientError.unauthorized
        case 403:
            if msg.localizedCaseInsensitiveContains("closed") {
                throw LinkClientError.pairingClosed
            }
            throw LinkClientError.invalidPIN
        case 404:
            throw LinkClientError.notFound
        case 429:
            throw LinkClientError.rateLimited
        default:
            throw LinkClientError.serverError(statusCode, msg)
        }
    }

    private static func stepTimeout(requestTimeout: TimeInterval, deadline: Date?) throws -> TimeInterval {
        guard let deadline else { return requestTimeout }
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 {
            throw URLError(.timedOut)
        }
        return min(requestTimeout, remaining)
    }

    private func readResponseHead(from conn: LinkTCPConnection,
                                  requestTimeout: TimeInterval,
                                  deadline: Date?) async throws -> (head: HTTPResponseHead, bodyPrefix: Data) {
        var buffer = Data()
        while true {
            if let parsed = try Self.parseResponseHead(from: buffer) {
                return parsed
            }
            let timeout = try Self.stepTimeout(requestTimeout: requestTimeout, deadline: deadline)
            guard let chunk = try await conn.receiveChunk(maxLength: 16 * 1024, timeout: timeout) else {
                if buffer.isEmpty {
                    throw URLError(.networkConnectionLost)
                }
                throw LinkClientError.serverError(0, "Truncated HTTP response headers")
            }
            buffer.append(chunk)
        }
    }

    private func readBufferedBody(from conn: LinkTCPConnection,
                                  head: HTTPResponseHead,
                                  prefix: Data,
                                  requestTimeout: TimeInterval,
                                  deadline: Date?,
                                  maxBytes: Int) async throws -> Data {
        if head.statusCode == 204 || head.statusCode == 304 || (100...199).contains(head.statusCode) {
            return Data()
        }
        if let expectedLen = head.contentLength {
            guard expectedLen <= Int64(maxBytes) else {
                throw LinkClientError.serverError(head.statusCode, "Response too large")
            }
            let targetCount = Int(expectedLen)
            var body = Data()
            body.reserveCapacity(targetCount)
            if !prefix.isEmpty {
                body.append(prefix.prefix(targetCount))
            }
            while body.count < targetCount {
                let remaining = targetCount - body.count
                let timeout = try Self.stepTimeout(requestTimeout: requestTimeout, deadline: deadline)
                guard let chunk = try await conn.receiveChunk(maxLength: min(65536, remaining), timeout: timeout) else {
                    throw URLError(.networkConnectionLost)
                }
                body.append(chunk.prefix(remaining))
            }
            return body
        }

        var body = Data()
        if !prefix.isEmpty {
            guard prefix.count <= maxBytes else {
                throw LinkClientError.serverError(head.statusCode, "Response too large")
            }
            body.append(prefix)
        }
        while true {
            let timeout = try Self.stepTimeout(requestTimeout: requestTimeout, deadline: deadline)
            guard let chunk = try await conn.receiveChunk(maxLength: 65536, timeout: timeout) else {
                break
            }
            guard body.count + chunk.count <= maxBytes else {
                throw LinkClientError.serverError(head.statusCode, "Response too large")
            }
            body.append(chunk)
        }
        return body
    }

    private func performRequest(host: String, port: Int, method: String, target: String,
                                headers: [(String, String)], body: Data? = nil,
                                requestTimeout: TimeInterval = 12,
                                resourceTimeout: TimeInterval = 20) async throws -> (HTTPResponseHead, Data) {
        let endpoint = try Self.validateEndpoint(host: host, port: port, allowLAN: self.allowLAN)
        let reqData = try buildRequestData(method: method, target: target, hostHeader: endpoint.hostHeader,
                                           headers: headers, body: body, connectionHeader: "close")
        let deadline = Date().addingTimeInterval(resourceTimeout)
        let conn = LinkTCPConnection(host: endpoint.nwHost, port: endpoint.nwPort, connectTimeout: requestTimeout)
        defer { conn.close() }

        let connectTimeout = try Self.stepTimeout(requestTimeout: requestTimeout, deadline: deadline)
        try await conn.connect(timeout: connectTimeout)
        let sendTimeout = try Self.stepTimeout(requestTimeout: requestTimeout, deadline: deadline)
        try await conn.send(reqData, timeout: sendTimeout)

        let (head, prefix) = try await readResponseHead(from: conn, requestTimeout: requestTimeout, deadline: deadline)
        let responseBody = try await readBufferedBody(from: conn, head: head, prefix: prefix,
                                                      requestTimeout: requestTimeout, deadline: deadline,
                                                      maxBytes: Self.maxResponseBodyBytes)
        return (head, responseBody)
    }

    private static func feedSSEChunk(_ chunk: Data, parser: inout SSEFrameParser) -> [LinkEvent] {
        guard !chunk.isEmpty else { return [] }
        let decoder = JSONDecoder()
        var events: [LinkEvent] = []
        for byte in chunk {
            if let payload = parser.feedByte(byte),
               let data = payload.data(using: .utf8),
               let evt = try? decoder.decode(LinkEvent.self, from: data) {
                events.append(evt)
            }
        }
        return events
    }

    // MARK: - API Calls

    func fetchInfo(host: String, port: Int) async throws -> LinkServerInfo {
        let (head, data) = try await performRequest(host: host, port: port, method: "GET",
                                                    target: "/api/v1/info", headers: [])
        try checkResponse(statusCode: head.statusCode, data: data)
        guard let decoded = try? JSONDecoder().decode(LinkServerInfo.self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    func pair(host: String, port: Int, pin: String, deviceName: String, deviceID: String) async throws -> LinkPairResponse {
        let body = try JSONEncoder().encode(LinkPairRequest(pin: pin, device_name: deviceName, device_id: deviceID))
        let (head, data) = try await performRequest(host: host, port: port, method: "POST",
                                                    target: "/api/v1/pair",
                                                    headers: [("Content-Type", "application/json")],
                                                    body: body)
        try checkResponse(statusCode: head.statusCode, data: data)
        guard let decoded = try? JSONDecoder().decode(LinkPairResponse.self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    func fetchProjects(host: String, port: Int, token: String) async throws -> [LinkProjectSummary] {
        let (head, data) = try await performRequest(host: host, port: port, method: "GET",
                                                    target: "/api/v1/projects",
                                                    headers: [("Authorization", "Bearer \(token)")])
        try checkResponse(statusCode: head.statusCode, data: data)
        guard let decoded = try? JSONDecoder().decode([LinkProjectSummary].self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    func fetchState(host: String, port: Int, token: String, slug: String) async throws -> LinkProjectState {
        let sSlug = try encodeSegment(slug)
        let (head, data) = try await performRequest(host: host, port: port, method: "GET",
                                                    target: "/api/v1/projects/\(sSlug)/state",
                                                    headers: [("Authorization", "Bearer \(token)")])
        try checkResponse(statusCode: head.statusCode, data: data)
        guard let decoded = try? JSONDecoder().decode(LinkProjectState.self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    func sendOps(host: String, port: Int, token: String, slug: String,
                 request body: LinkOpBatchRequest) async throws -> LinkOpBatchResponse {
        let sSlug = try encodeSegment(slug)
        let encoded = try JSONEncoder().encode(body)
        let (head, data) = try await performRequest(host: host, port: port, method: "POST",
                                                    target: "/api/v1/projects/\(sSlug)/ops",
                                                    headers: [
                                                        ("Authorization", "Bearer \(token)"),
                                                        ("Content-Type", "application/json"),
                                                    ],
                                                    body: encoded)
        try checkResponse(statusCode: head.statusCode, data: data)
        guard let decoded = try? JSONDecoder().decode(LinkOpBatchResponse.self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    /// Downloads an asset atomically to `destinationBaseURL`. Adapts extension to served representation.
    func downloadAsset(host: String, port: Int, token: String, slug: String,
                       assetID: String, preferALAC: Bool, destinationBaseURL: URL,
                       maxBytes: Int64 = LinkClient.maxDownloadBytes) async throws -> URL {
        let endpoint = try Self.validateEndpoint(host: host, port: port, allowLAN: self.allowLAN)
        let sSlug = try encodeSegment(slug)
        let sAsset = try encodeSegment(assetID)
        let query = preferALAC ? "?format=alac" : ""
        let target = "/api/v1/projects/\(sSlug)/assets/\(sAsset)\(query)"
        let reqData = try buildRequestData(method: "GET", target: target, hostHeader: endpoint.hostHeader,
                                           headers: [("Authorization", "Bearer \(token)")],
                                           connectionHeader: "close")

        let requestTimeout: TimeInterval = 150
        let deadline = Date().addingTimeInterval(300)
        let conn = LinkTCPConnection(host: endpoint.nwHost, port: endpoint.nwPort, connectTimeout: requestTimeout)
        defer { conn.close() }

        try await conn.connect(timeout: try Self.stepTimeout(requestTimeout: requestTimeout, deadline: deadline))
        try await conn.send(reqData, timeout: try Self.stepTimeout(requestTimeout: requestTimeout, deadline: deadline))

        let (head, prefix) = try await readResponseHead(from: conn, requestTimeout: requestTimeout, deadline: deadline)
        if !(200...299).contains(head.statusCode) {
            let errBody = (try? await readBufferedBody(from: conn, head: head, prefix: prefix,
                                                       requestTimeout: min(12, requestTimeout), deadline: deadline,
                                                       maxBytes: Self.maxErrorBodyBytes)) ?? Data()
            try checkResponse(statusCode: head.statusCode, data: errBody)
        }

        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("aftertake-link-dl-\(UUID().uuidString.lowercased()).tmp")
        defer { try? fm.removeItem(at: tempURL) }
        guard fm.createFile(atPath: tempURL.path, contents: nil) else {
            throw LinkClientError.serverError(0, "Failed to create temporary download file")
        }

        let expectedLen = head.contentLength
        if let expectedLen, expectedLen > maxBytes {
            throw LinkClientError.serverError(0, "Asset download exceeds maximum allowed size")
        }
        var receivedBytes: Int64 = 0
        let handle = try FileHandle(forWritingTo: tempURL)
        do {
            if !prefix.isEmpty {
                let slice: Data
                if let expectedLen {
                    let allowed = Int(min(Int64(prefix.count), max(0, expectedLen - receivedBytes)))
                    slice = Data(prefix.prefix(allowed))
                } else {
                    slice = prefix
                }
                if !slice.isEmpty {
                    if receivedBytes + Int64(slice.count) > maxBytes {
                        throw LinkClientError.serverError(0, "Asset download exceeds maximum allowed size")
                    }
                    try handle.write(contentsOf: slice)
                    receivedBytes += Int64(slice.count)
                }
            }
            while expectedLen.map({ receivedBytes < $0 }) ?? true {
                let maxChunk: Int
                if let expectedLen {
                    maxChunk = Int(min(Int64(65536), expectedLen - receivedBytes))
                    if maxChunk <= 0 { break }
                } else {
                    maxChunk = 65536
                }
                let timeout = try Self.stepTimeout(requestTimeout: requestTimeout, deadline: deadline)
                guard let chunk = try await conn.receiveChunk(maxLength: maxChunk, timeout: timeout) else {
                    break
                }
                let slice = expectedLen.map { exp in
                    Data(chunk.prefix(Int(min(Int64(chunk.count), max(0, exp - receivedBytes)))))
                } ?? chunk
                if !slice.isEmpty {
                    if receivedBytes + Int64(slice.count) > maxBytes {
                        throw LinkClientError.serverError(0, "Asset download exceeds maximum allowed size")
                    }
                    try handle.write(contentsOf: slice)
                    receivedBytes += Int64(slice.count)
                }
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        if let expectedLen, receivedBytes < expectedLen {
            throw URLError(.networkConnectionLost)
        }

        let contentType = head.headers["content-type"]?.lowercased() ?? ""
        let ext: String
        if contentType.contains("audio/mp4") { ext = "m4a" }
        else if contentType.contains("audio/wav") { ext = "wav" }
        else if contentType.contains("audio/mpeg") { ext = "mp3" }
        else if contentType.contains("audio/flac") { ext = "flac" }
        else if contentType.contains("audio/aac") { ext = "aac" }
        else if contentType.contains("audio/aiff") { ext = "aiff" }
        else { ext = destinationBaseURL.pathExtension.isEmpty ? "bin" : destinationBaseURL.pathExtension }

        let targetURL = destinationBaseURL.deletingPathExtension().appendingPathExtension(ext)
        try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: targetURL.path) {
            _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: targetURL)
        }
        return targetURL
    }

    // MARK: - SSE Event Stream (Raw-Byte Delimiter-Preserving Parser)

    func streamEvents(host: String, port: Int, token: String,
                      onStateChange: @escaping @Sendable (Bool) async -> Void,
                      onUnauthorized: @escaping @Sendable () async -> Void,
                      onConnectionFailure: @escaping @Sendable (Int) async -> Void,
                      onEvent: @escaping @Sendable (LinkEvent) async -> Void) -> Task<Void, Never> {
        Task { [self] in
            let backoffs: [UInt64] = [1, 2, 5, 10]
            var attempt = 0
            while !Task.isCancelled {
                do {
                    let endpoint = try Self.validateEndpoint(host: host, port: port, allowLAN: self.allowLAN)
                    let reqData = try self.buildRequestData(method: "GET",
                                                            target: "/api/v1/events",
                                                            hostHeader: endpoint.hostHeader,
                                                            headers: [
                                                                ("Authorization", "Bearer \(token)"),
                                                                ("Accept", "text/event-stream"),
                                                            ],
                                                            connectionHeader: "keep-alive")
                    let conn = LinkTCPConnection(host: endpoint.nwHost, port: endpoint.nwPort, connectTimeout: 12)
                    defer { conn.close() }

                    try await conn.connect(timeout: 12)
                    try await conn.send(reqData, timeout: 12)

                    let (head, prefix) = try await self.readResponseHead(from: conn, requestTimeout: 60, deadline: nil)
                    if head.statusCode == 401 {
                        await onStateChange(false)
                        await onUnauthorized()
                        return
                    }
                    guard (200...299).contains(head.statusCode) else {
                        throw LinkClientError.serverError(head.statusCode, "SSE status \(head.statusCode)")
                    }

                    var parser = SSEFrameParser()
                    let streamOpenedAt = Date()
                    await onStateChange(true)

                    for evt in Self.feedSSEChunk(prefix, parser: &parser) {
                        if Task.isCancelled { break }
                        if evt.event == "hello" || Date().timeIntervalSince(streamOpenedAt) > 10 {
                            attempt = 0
                        }
                        await onEvent(evt)
                    }

                    while !Task.isCancelled {
                        guard let chunk = try await conn.receiveChunk(maxLength: 16 * 1024, timeout: 60) else {
                            break
                        }
                        for evt in Self.feedSSEChunk(chunk, parser: &parser) {
                            if Task.isCancelled { break }
                            if evt.event == "hello" || Date().timeIntervalSince(streamOpenedAt) > 10 {
                                attempt = 0
                            }
                            await onEvent(evt)
                        }
                    }
                    await onStateChange(false)
                } catch {
                    if Task.isCancelled { break }
                    await onStateChange(false)
                    await onConnectionFailure(attempt + 1)
                }

                if Task.isCancelled { break }
                let delaySec = backoffs[min(attempt, backoffs.count - 1)]
                attempt += 1
                try? await Task.sleep(nanoseconds: delaySec * 1_000_000_000)
            }
        }
    }
}

private final class LinkTCPConnection: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.coden.AfterTakeiOS.link.tcp")
    private let conn: NWConnection
    private var isClosed = false
    private var reachedEOF = false
    private var terminalError: Error?
    private var connectCont: CheckedContinuation<Void, Error>?
    private var sendCont: CheckedContinuation<Void, Error>?
    private var receiveCont: CheckedContinuation<Data?, Error>?
    private var timeoutWork: DispatchWorkItem?

    init(host: NWEndpoint.Host, port: NWEndpoint.Port, connectTimeout: TimeInterval) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = max(1, Int(connectTimeout.rounded(.up)))
        let params = NWParameters(tls: nil, tcp: tcp)
        self.conn = NWConnection(host: host, port: port, using: params)
    }

    deinit {
        cancelTimeoutLocked()
        if !isClosed {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
    }

    func close() {
        queue.async { [weak self] in
            self?.failAndCloseLocked(CancellationError())
        }
    }

    func connect(timeout: TimeInterval) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.queue.async { [weak self] in
                    guard let self else {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    self.beginConnectLocked(cont: cont, timeout: timeout)
                }
            }
        } onCancel: {
            self.close()
        }
    }

    func send(_ data: Data, timeout: TimeInterval) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.queue.async { [weak self] in
                    guard let self else {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    self.beginSendLocked(data, cont: cont, timeout: timeout)
                }
            }
        } onCancel: {
            self.close()
        }
    }

    func receiveChunk(maxLength: Int = 65536, timeout: TimeInterval) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                self.queue.async { [weak self] in
                    guard let self else {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    self.beginReceiveLocked(maxLength: maxLength, cont: cont, timeout: timeout)
                }
            }
        } onCancel: {
            self.close()
        }
    }

    private func beginConnectLocked(cont: CheckedContinuation<Void, Error>, timeout: TimeInterval) {
        if isClosed || Task.isCancelled {
            let err = terminalError ?? CancellationError()
            failAndCloseLocked(err)
            cont.resume(throwing: err)
            return
        }
        connectCont = cont
        armTimeoutLocked(timeout)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.cancelTimeoutLocked()
                if let pending = self.connectCont {
                    self.connectCont = nil
                    pending.resume()
                }
            case .waiting(let nwError):
                if self.connectCont != nil {
                    self.failAndCloseLocked(nwError)
                }
            case .failed(let nwError):
                self.failAndCloseLocked(nwError)
            case .cancelled:
                self.failAndCloseLocked(CancellationError())
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func beginSendLocked(_ data: Data, cont: CheckedContinuation<Void, Error>, timeout: TimeInterval) {
        if isClosed || Task.isCancelled {
            let err = terminalError ?? CancellationError()
            failAndCloseLocked(err)
            cont.resume(throwing: err)
            return
        }
        sendCont = cont
        armTimeoutLocked(timeout)
        conn.send(content: data, contentContext: .defaultMessage, isComplete: false,
                  completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.cancelTimeoutLocked()
            guard let pending = self.sendCont else { return }
            self.sendCont = nil
            if let error {
                self.failAndCloseLocked(error)
                pending.resume(throwing: error)
            } else if self.isClosed {
                pending.resume(throwing: self.terminalError ?? CancellationError())
            } else {
                pending.resume()
            }
        })
    }

    private func beginReceiveLocked(maxLength: Int, cont: CheckedContinuation<Data?, Error>, timeout: TimeInterval) {
        if reachedEOF {
            cont.resume(returning: nil)
            return
        }
        if isClosed || Task.isCancelled {
            let err = terminalError ?? CancellationError()
            failAndCloseLocked(err)
            cont.resume(throwing: err)
            return
        }
        receiveCont = cont
        armTimeoutLocked(timeout)
        conn.receive(minimumIncompleteLength: 1, maximumLength: max(1, maxLength)) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            self.cancelTimeoutLocked()
            guard let pending = self.receiveCont else { return }
            self.receiveCont = nil
            if let content, !content.isEmpty {
                if isComplete {
                    self.reachedEOF = true
                }
                pending.resume(returning: content)
                return
            }
            if isComplete {
                self.reachedEOF = true
                pending.resume(returning: nil)
                return
            }
            if let error {
                self.failAndCloseLocked(error)
                pending.resume(throwing: error)
                return
            }
            self.reachedEOF = true
            pending.resume(returning: nil)
        }
    }

    private func armTimeoutLocked(_ seconds: TimeInterval) {
        cancelTimeoutLocked()
        let work = DispatchWorkItem { [weak self] in
            self?.failAndCloseLocked(URLError(.timedOut))
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + max(0.05, seconds), execute: work)
    }

    private func cancelTimeoutLocked() {
        timeoutWork?.cancel()
        timeoutWork = nil
    }

    private func failAndCloseLocked(_ error: Error) {
        cancelTimeoutLocked()
        if terminalError == nil {
            terminalError = error
        }
        let alreadyClosed = isClosed
        isClosed = true

        if let pending = connectCont {
            connectCont = nil
            pending.resume(throwing: error)
        }
        if let pending = sendCont {
            sendCont = nil
            pending.resume(throwing: error)
        }
        if let pending = receiveCont {
            receiveCont = nil
            pending.resume(throwing: error)
        }

        if !alreadyClosed {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
    }
}
