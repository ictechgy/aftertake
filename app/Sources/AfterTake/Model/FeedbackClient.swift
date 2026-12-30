import Foundation

/// Category of an in-app feedback submission sent to the AfterTake feedback endpoint.
enum FeedbackCategory: String, CaseIterable, Identifiable, Sendable {
    case bug
    case feature
    case question

    var id: String { rawValue }

    var label: String {
        switch self {
        case .bug: return String(localized: "버그 제보")
        case .feature: return String(localized: "기능 제안")
        case .question: return String(localized: "일반 문의")
        }
    }
}

/// Wire payload matching `POST https://justd2veloper.com/api/aftertake/feedback`.
struct FeedbackSubmission: Encodable, Equatable, Sendable {
    let schema_version: Int
    let category: String
    let message: String
    let contact: String?
    let app_version: String?
    let app_build: String?
    let platform: String?
    let os_version: String?
    let locale: String?
}

enum FeedbackSubmitResult: Equatable, Sendable {
    case sent(id: String?)
    case rateLimited
    case payloadTooLarge
    case serverError(status: Int)
    case networkError
    case invalidInput
    case rejectedEndpoint
}

/// Rejects HTTP redirects so feedback payloads are never forwarded to another host.
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum FeedbackClient {
    static let defaultEndpoint = URL(string: "https://justd2veloper.com/api/aftertake/feedback")!
    static let userAgent = "AfterTake-Feedback"
    static let acceptLanguage = "*"
    static let minMessageLength = 5
    static let maxMessageLength = 4000
    static let maxContactLength = 200
    static let maxPayloadBytes = 24576

    static func scalarCount(_ text: String) -> Int {
        text.unicodeScalars.count
    }

    static func isAllowedEndpoint(_ url: URL, allowLoopbackHttp: Bool = false) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil else {
            return false
        }
        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased()
        if allowLoopbackHttp, scheme == "http",
           host == "127.0.0.1" || host == "localhost" || host == "::1" {
            return true
        }
        guard scheme == "https", host == "justd2veloper.com" else {
            return false
        }
        if let port = components.port, port != 443 {
            return false
        }
        return components.path == "/api/aftertake/feedback"
            && components.query == nil
            && components.fragment == nil
    }

    static func validate(message: String, contact: String) -> Bool {
        if message.unicodeScalars.contains("\0")
            || contact.unicodeScalars.contains("\0")
            || contact.contains("\r")
            || contact.contains("\n") {
            return false
        }
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let msgLen = scalarCount(trimmedMessage)
        guard msgLen >= minMessageLength, msgLen <= maxMessageLength else {
            return false
        }
        let trimmedContact = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        return scalarCount(trimmedContact) <= maxContactLength
    }

    static func encodedData(for payload: FeedbackSubmission) -> Data? {
        try? JSONEncoder().encode(payload)
    }

    static func fitsPayloadBudget(_ payload: FeedbackSubmission) -> Bool {
        guard let data = encodedData(for: payload) else { return false }
        return data.count <= maxPayloadBytes
    }

    /// Formats a GitHub-safe copy of the draft that intentionally excludes any private reply contact.
    static func publicCopyText(
        category: FeedbackCategory,
        message: String,
        includeDiagnostics: Bool,
        diagnostics: String
    ) -> String {
        let trimmedMsg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = ["[\(category.label)]", trimmedMsg]
        if includeDiagnostics && !diagnostics.isEmpty {
            lines.append("")
            lines.append(diagnostics)
        }
        return lines.joined(separator: "\n")
    }

    static func sanitizedOSVersion(_ raw: String? = nil) -> String {
        let source: String
        if let raw {
            source = raw
        } else {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            source = "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        }
        let singleLine = source
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(singleLine.unicodeScalars.prefix(64))
    }

    static func appVersionAndBuild(infoDictionary: [String: Any]? = Bundle.main.infoDictionary) -> (version: String, build: String?) {
        let rawVersion = (infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (rawVersion?.isEmpty == false) ? rawVersion! : "dev"
        let rawBuild = (infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (rawBuild?.isEmpty == false) ? rawBuild : nil
        return (String(version.unicodeScalars.prefix(64)), build.map { String($0.unicodeScalars.prefix(64)) })
    }

    static func diagnosticsPreview(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        osVersion: String? = nil,
        locale: String = AppLanguage.active
    ) -> String {
        let info = appVersionAndBuild(infoDictionary: infoDictionary)
        let verLabel = info.version == "dev" ? "dev" : "v\(info.version)"
        let buildPart = info.build.map { " (build \($0))" } ?? ""
        let os = sanitizedOSVersion(osVersion)
        let loc = locale.trimmingCharacters(in: .whitespacesAndNewlines)
        return loc.isEmpty
            ? "AfterTake \(verLabel)\(buildPart) · \(os)"
            : "AfterTake \(verLabel)\(buildPart) · \(os) · \(loc)"
    }

    static func makePayload(
        category: FeedbackCategory,
        message: String,
        contact: String,
        includeDiagnostics: Bool,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        osVersion: String? = nil,
        locale: String = AppLanguage.active
    ) -> FeedbackSubmission? {
        guard validate(message: message, contact: contact) else { return nil }
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContact = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        let info = appVersionAndBuild(infoDictionary: infoDictionary)
        let cleanLocale = locale
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return FeedbackSubmission(
            schema_version: 1,
            category: category.rawValue,
            message: trimmedMessage,
            contact: trimmedContact.isEmpty ? nil : trimmedContact,
            app_version: includeDiagnostics ? info.version : nil,
            app_build: includeDiagnostics ? info.build : nil,
            platform: includeDiagnostics ? "mac" : nil,
            os_version: includeDiagnostics ? sanitizedOSVersion(osVersion) : nil,
            locale: includeDiagnostics && !cleanLocale.isEmpty ? String(cleanLocale.unicodeScalars.prefix(64)) : nil
        )
    }

    static func submit(
        _ payload: FeedbackSubmission,
        to endpoint: URL = defaultEndpoint,
        session: URLSession? = nil,
        allowLoopbackHttp: Bool = false
    ) async -> FeedbackSubmitResult {
        guard isAllowedEndpoint(endpoint, allowLoopbackHttp: allowLoopbackHttp) else {
            return .rejectedEndpoint
        }
        guard validate(message: payload.message, contact: payload.contact ?? "") else {
            return .invalidInput
        }
        guard let body = encodedData(for: payload) else {
            return .invalidInput
        }
        guard body.count <= maxPayloadBytes else {
            return .payloadTooLarge
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        request.httpBody = body

        let ownsSession = session == nil
        let delegate = NoRedirectDelegate()
        let activeSession: URLSession
        if let session {
            activeSession = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 20
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.httpAdditionalHeaders = [
                "User-Agent": userAgent,
                "Accept-Language": acceptLanguage,
            ]
            activeSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        }
        defer {
            if ownsSession {
                activeSession.finishTasksAndInvalidate()
            }
        }

        do {
            let (data, response) = try await activeSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .networkError
            }
            if (200...299).contains(http.statusCode) {
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      obj["ok"] as? Bool == true else {
                    return .serverError(status: http.statusCode)
                }
                return .sent(id: obj["id"] as? String)
            }
            if http.statusCode == 413 {
                return .payloadTooLarge
            }
            if http.statusCode == 429 {
                return .rateLimited
            }
            return .serverError(status: http.statusCode)
        } catch is CancellationError {
            return .networkError
        } catch let urlError as URLError where urlError.code == .cancelled {
            return .networkError
        } catch {
            return .networkError
        }
    }
}
