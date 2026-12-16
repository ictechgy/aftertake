import Foundation

extension AfterTakeLinkServer {
    private static let maxHeaderBytes = 32 * 1024
    private static let maxBodyBytes = 2 * 1024 * 1024

    struct HTTPRequest {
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

    enum ParseResult {
        case incomplete
        case complete(HTTPRequest)
        case error(status: Int, text: String)
    }

    static func parseHTTP(from buffer: Data, remoteKey: String) -> ParseResult {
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

    static func extractHostWithoutPort(_ headerValue: String) -> String {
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
}
