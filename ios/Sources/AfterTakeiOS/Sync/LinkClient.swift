import AfterTakeCore
import Foundation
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
    private let apiSession: URLSession
    private let downloadSession: URLSession
    private let sseSession: URLSession

    private static let pathSegmentAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~:")
        return cs
    }()

    init() {
        let apiCfg = URLSessionConfiguration.ephemeral
        apiCfg.timeoutIntervalForRequest = 12
        apiCfg.timeoutIntervalForResource = 20
        apiCfg.waitsForConnectivity = false
        apiCfg.urlCache = nil
        apiCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.apiSession = URLSession(configuration: apiCfg)

        let dlCfg = URLSessionConfiguration.ephemeral
        dlCfg.timeoutIntervalForRequest = 150
        dlCfg.timeoutIntervalForResource = 300
        dlCfg.waitsForConnectivity = false
        dlCfg.urlCache = nil
        dlCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.downloadSession = URLSession(configuration: dlCfg)

        let sseCfg = URLSessionConfiguration.ephemeral
        sseCfg.timeoutIntervalForRequest = 60
        sseCfg.timeoutIntervalForResource = 86_400
        sseCfg.waitsForConnectivity = false
        sseCfg.urlCache = nil
        sseCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.sseSession = URLSession(configuration: sseCfg)
    }

    private func baseURL(host: String, port: Int) throws -> URL {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, port > 0, port <= 65535 else {
            throw LinkClientError.invalidURL
        }
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = cleanHost
        comps.port = port
        guard let url = comps.url else { throw LinkClientError.invalidURL }
        return url
    }

    private func encodeSegment(_ s: String) throws -> String {
        guard let enc = s.addingPercentEncoding(withAllowedCharacters: Self.pathSegmentAllowed),
              !enc.isEmpty else {
            throw LinkClientError.invalidURL
        }
        return enc
    }

    private func decodeServerMessage(_ data: Data?) -> String {
        guard let data,
              let dict = try? JSONDecoder().decode([String: String].self, from: data),
              let e = dict["error"] else {
            return ""
        }
        return e
    }

    private func checkResponse(_ response: URLResponse, data: Data?) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw LinkClientError.serverError(0, "Invalid HTTP response")
        }
        let msg = decodeServerMessage(data)
        switch http.statusCode {
        case 200...299:
            return http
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
            throw LinkClientError.serverError(http.statusCode, msg)
        }
    }

    // MARK: - API Calls

    func fetchInfo(host: String, port: Int) async throws -> LinkServerInfo {
        let url = try baseURL(host: host, port: port).appendingPathComponent("api/v1/info")
        let (data, resp) = try await apiSession.data(from: url)
        _ = try checkResponse(resp, data: data)
        guard let decoded = try? JSONDecoder().decode(LinkServerInfo.self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    func pair(host: String, port: Int, pin: String, deviceName: String, deviceID: String) async throws -> LinkPairResponse {
        let url = try baseURL(host: host, port: port).appendingPathComponent("api/v1/pair")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(LinkPairRequest(pin: pin, device_name: deviceName, device_id: deviceID))
        let (data, resp) = try await apiSession.data(for: req)
        _ = try checkResponse(resp, data: data)
        guard let decoded = try? JSONDecoder().decode(LinkPairResponse.self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    func fetchProjects(host: String, port: Int, token: String) async throws -> [LinkProjectSummary] {
        let url = try baseURL(host: host, port: port).appendingPathComponent("api/v1/projects")
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await apiSession.data(for: req)
        _ = try checkResponse(resp, data: data)
        guard let decoded = try? JSONDecoder().decode([LinkProjectSummary].self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    func fetchState(host: String, port: Int, token: String, slug: String) async throws -> LinkProjectState {
        let base = try baseURL(host: host, port: port)
        let sSlug = try encodeSegment(slug)
        guard let url = URL(string: "\(base.absoluteString)/api/v1/projects/\(sSlug)/state") else {
            throw LinkClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await apiSession.data(for: req)
        _ = try checkResponse(resp, data: data)
        guard let decoded = try? JSONDecoder().decode(LinkProjectState.self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    func sendOps(host: String, port: Int, token: String, slug: String,
                 request body: LinkOpBatchRequest) async throws -> LinkOpBatchResponse {
        let base = try baseURL(host: host, port: port)
        let sSlug = try encodeSegment(slug)
        guard let url = URL(string: "\(base.absoluteString)/api/v1/projects/\(sSlug)/ops") else {
            throw LinkClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, resp) = try await apiSession.data(for: req)
        _ = try checkResponse(resp, data: data)
        guard let decoded = try? JSONDecoder().decode(LinkOpBatchResponse.self, from: data) else {
            throw LinkClientError.decodingError
        }
        return decoded
    }

    /// Downloads an asset atomically to `destinationBaseURL`. Adapts extension to served representation.
    func downloadAsset(host: String, port: Int, token: String, slug: String,
                       assetID: String, preferALAC: Bool, destinationBaseURL: URL) async throws -> URL {
        let base = try baseURL(host: host, port: port)
        let sSlug = try encodeSegment(slug)
        let sAsset = try encodeSegment(assetID)
        let query = preferALAC ? "?format=alac" : ""
        guard let url = URL(string: "\(base.absoluteString)/api/v1/projects/\(sSlug)/assets/\(sAsset)\(query)") else {
            throw LinkClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (tempURL, resp) = try await downloadSession.download(for: req)
        let http = try checkResponse(resp, data: nil)

        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let ext: String
        if contentType.contains("audio/mp4") { ext = "m4a" }
        else if contentType.contains("audio/wav") { ext = "wav" }
        else if contentType.contains("audio/mpeg") { ext = "mp3" }
        else if contentType.contains("audio/flac") { ext = "flac" }
        else if contentType.contains("audio/aac") { ext = "aac" }
        else if contentType.contains("audio/aiff") { ext = "aiff" }
        else { ext = destinationBaseURL.pathExtension.isEmpty ? "bin" : destinationBaseURL.pathExtension }

        let targetURL = destinationBaseURL.deletingPathExtension().appendingPathExtension(ext)
        let fm = FileManager.default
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
        Task { [sseSession] in
            let backoffs: [UInt64] = [1, 2, 5, 10]
            var attempt = 0
            while !Task.isCancelled {
                do {
                    let base = try self.baseURL(host: host, port: port)
                    guard let url = URL(string: "\(base.absoluteString)/api/v1/events") else { return }
                    var req = URLRequest(url: url)
                    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                    let (bytes, resp) = try await sseSession.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse else {
                        throw LinkClientError.serverError(0, "Bad SSE response")
                    }
                    if http.statusCode == 401 {
                        await onStateChange(false)
                        await onUnauthorized()
                        return
                    }
                    guard (200...299).contains(http.statusCode) else {
                        throw LinkClientError.serverError(http.statusCode, "SSE status \(http.statusCode)")
                    }

                    var parser = SSEFrameParser()
                    let streamOpenedAt = Date()
                    await onStateChange(true)

                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if let payload = parser.feedByte(byte),
                           let data = payload.data(using: .utf8),
                           let evt = try? JSONDecoder().decode(LinkEvent.self, from: data) {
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
