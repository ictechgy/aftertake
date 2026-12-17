import Foundation

extension AfterTakeLinkServer {
    private static let streamChunkSize = 256 * 1024

    // MARK: - Response Senders

    func sendJSONAndClose<T: Encodable>(_ conn: LinkClientSocket, status: Int, value: T) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? enc.encode(value) else {
            sendErrorAndClose(conn, status: 500, text: "Encoding error")
            return
        }
        sendResponseAndClose(conn, status: status, reason: Self.reasonPhrase(status),
                             headers: ["Content-Type": "application/json; charset=utf-8"], body: data)
    }

    func sendErrorAndClose(_ conn: LinkClientSocket, status: Int, text: String, extraHeaders: [String: String] = [:]) {
        struct ErrorPayload: Encodable { let error: String }
        let data = (try? JSONEncoder().encode(ErrorPayload(error: text))) ?? Data("{\"error\":\"error\"}".utf8)
        var headers = ["Content-Type": "application/json; charset=utf-8"]
        for (k, v) in extraHeaders { headers[k] = v }
        sendResponseAndClose(conn, status: status, reason: Self.reasonPhrase(status), headers: headers, body: data)
    }

    func sendEmptyResponseAndClose(_ conn: LinkClientSocket, status: Int, reason: String, headers: [String: String]) {
        var allHeaders = headers
        allHeaders["Connection"] = "close"
        let headerBytes = Self.formatHeaderBlock(status: status, reason: reason, headers: allHeaders)
        queue.async { [weak self] in
            let key = ObjectIdentifier(conn)
            conn.sendLocked(headerBytes, closeAfter: true) { [weak self] _ in
                self?.queue.async { self?.removeConnectionLocked(key) }
            }
        }
    }

    func sendResponseAndClose(_ conn: LinkClientSocket, status: Int, reason: String,
                              headers: [String: String], body: Data) {
        var allHeaders = headers
        allHeaders["Content-Length"] = "\(body.count)"
        allHeaders["Connection"] = "close"
        let headerBytes = Self.formatHeaderBlock(status: status, reason: reason, headers: allHeaders)
        var packet = headerBytes
        packet.append(body)
        queue.async { [weak self] in
            let key = ObjectIdentifier(conn)
            conn.sendLocked(packet, closeAfter: true) { [weak self] _ in
                self?.queue.async { self?.removeConnectionLocked(key) }
            }
        }
    }

    func streamFileRangeAndClose(_ conn: LinkClientSocket, status: Int, reason: String,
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
            conn.sendLocked(headerBytes, closeAfter: false) { [weak self] error in
                guard let self, error == nil else {
                    try? handle.close()
                    conn.cancel()
                    self?.queue.async { self?.removeConnectionLocked(key) }
                    return
                }
                self.fileIOQueue.async {
                    self.sendNextFileChunk(conn, key: key, handle: handle, remaining: length)
                }
            }
        }
    }

    private func sendNextFileChunk(_ conn: LinkClientSocket, key: ObjectIdentifier, handle: FileHandle, remaining: Int64) {
        if remaining <= 0 {
            try? handle.close()
            conn.send(Data(), closeAfter: true) { [weak self] _ in
                self?.queue.async { self?.removeConnectionLocked(key) }
            }
            return
        }
        let toRead = Int(min(Int64(Self.streamChunkSize), remaining))
        let chunk = (try? handle.read(upToCount: toRead)) ?? Data()
        if chunk.isEmpty {
            try? handle.close()
            queue.async {
                conn.cancelLocked()
                self.removeConnectionLocked(key)
            }
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        let isFinal = nextRemaining <= 0
        conn.send(chunk, closeAfter: isFinal) { [weak self] error in
            guard let self else {
                try? handle.close()
                return
            }
            if error != nil || isFinal {
                try? handle.close()
                self.queue.async {
                    if error != nil { conn.cancelLocked() }
                    self.removeConnectionLocked(key)
                }
            } else {
                self.fileIOQueue.async {
                    self.sendNextFileChunk(conn, key: key, handle: handle, remaining: nextRemaining)
                }
            }
        }
    }

    static func formatHeaderBlock(status: Int, reason: String, headers: [String: String]) -> Data {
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
}
