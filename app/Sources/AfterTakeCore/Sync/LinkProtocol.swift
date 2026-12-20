import Foundation

// Shared wire types and helpers for Mac <-> iOS AfterTake Link synchronization.

public struct LinkServerInfo: Codable, Equatable, Sendable {
    public var schema_version: Int
    public var server_id: String?
    public var server_name: String
    public var app_version: String
    public var port: Int
    public var requires_pairing: Bool

    public init(schema_version: Int = schemaVersion, server_id: String? = nil, server_name: String,
                app_version: String = "0.1.0", port: Int, requires_pairing: Bool = true) {
        self.schema_version = schema_version
        self.server_id = server_id
        self.server_name = server_name
        self.app_version = app_version
        self.port = port
        self.requires_pairing = requires_pairing
    }
}

public struct LinkPairRequest: Codable, Equatable, Sendable {
    public var pin: String
    public var device_name: String
    public var device_id: String

    public init(pin: String, device_name: String, device_id: String) {
        self.pin = pin
        self.device_name = device_name
        self.device_id = device_id
    }
}

public struct LinkPairResponse: Codable, Equatable, Sendable {
    public var token: String
    public var device_id: String
    public var server_id: String?
    public var server_name: String

    public init(token: String, device_id: String, server_id: String? = nil, server_name: String) {
        self.token = token
        self.device_id = device_id
        self.server_id = server_id
        self.server_name = server_name
    }
}

public struct LinkPairedDevice: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var paired_at: String

    public init(id: String, name: String, paired_at: String) {
        self.id = id
        self.name = name
        self.paired_at = paired_at
    }
}

public struct LinkProjectSummary: Codable, Equatable, Identifiable, Sendable {
    public var slug: String
    public var title: String
    public var kind: String
    public var duration: Double
    public var marks_count: Int
    public var resolved_count: Int
    public var has_master: Bool
    public var updated: String?
    public var open_on_mac: Bool
    public var id: String { slug }

    public init(slug: String, title: String, kind: String, duration: Double, marks_count: Int,
                resolved_count: Int, has_master: Bool, updated: String?, open_on_mac: Bool) {
        self.slug = slug
        self.title = title
        self.kind = kind
        self.duration = duration
        self.marks_count = marks_count
        self.resolved_count = resolved_count
        self.has_master = has_master
        self.updated = updated
        self.open_on_mac = open_on_mac
    }
}

public struct LinkAsset: Codable, Equatable, Identifiable, Sendable {
    public var asset_id: String
    public var label: String
    public var mark_id: String?
    public var kind: String      // "original" | "master" | "candidate" | "codec"
    public var format: String    // "wav" | "f32"
    public var sample_rate: Int?
    public var channels: Int?
    public var size_bytes: Int?
    public var cache_key: String
    public var id: String { asset_id }

    public init(asset_id: String, label: String, mark_id: String? = nil, kind: String,
                format: String = "wav", sample_rate: Int? = nil, channels: Int? = nil,
                size_bytes: Int? = nil, cache_key: String) {
        self.asset_id = asset_id
        self.label = label
        self.mark_id = mark_id
        self.kind = kind
        self.format = format
        self.sample_rate = sample_rate
        self.channels = channels
        self.size_bytes = size_bytes
        self.cache_key = cache_key
    }
}

public struct LinkPeaks: Codable, Equatable, Sendable {
    public var block_size: Int
    public var sample_rate: Double
    public var top: Float
    public var mins: [Float]
    public var maxs: [Float]

    public init(block_size: Int, sample_rate: Double, top: Float, mins: [Float], maxs: [Float]) {
        self.block_size = block_size
        self.sample_rate = sample_rate
        self.top = top
        self.mins = mins
        self.maxs = maxs
    }

    public static func downsample(_ peaks: Peaks, sampleRate: Double, maxBins: Int = 1600) -> LinkPeaks {
        let count = peaks.mins.count
        guard count > maxBins, maxBins > 0 else {
            return LinkPeaks(block_size: peaks.blockSize, sample_rate: sampleRate,
                             top: peaks.top, mins: peaks.mins, maxs: peaks.maxs)
        }
        let step = (count + maxBins - 1) / maxBins
        var outMin: [Float] = []
        var outMax: [Float] = []
        outMin.reserveCapacity((count + step - 1) / step)
        outMax.reserveCapacity((count + step - 1) / step)
        var i = 0
        while i < count {
            let end = min(count, i + step)
            var lo = peaks.mins[i]
            var hi = peaks.maxs[i]
            for j in (i + 1)..<end {
                lo = min(lo, peaks.mins[j])
                hi = max(hi, peaks.maxs[j])
            }
            outMin.append(lo)
            outMax.append(hi)
            i = end
        }
        return LinkPeaks(block_size: peaks.blockSize * step, sample_rate: sampleRate,
                         top: peaks.top, mins: outMin, maxs: outMax)
    }
}

public struct LinkProjectState: Codable, Equatable {
    public var schema_version: Int
    public var revision: String
    public var project: ProjectMeta
    public var lyrics: LyricsFile?
    public var lyrics_offset: Double
    public var marks: [Mark]
    public var candidates: [Candidate]
    public var master: MasterFile?
    public var codec: CodecFile?
    public var assets: [LinkAsset]
    public var peaks: LinkPeaks?

    public init(schema_version: Int = schemaVersion, revision: String, project: ProjectMeta,
                lyrics: LyricsFile?, lyrics_offset: Double, marks: [Mark], candidates: [Candidate],
                master: MasterFile?, codec: CodecFile?, assets: [LinkAsset], peaks: LinkPeaks?) {
        self.schema_version = schema_version
        self.revision = revision
        self.project = project
        self.lyrics = lyrics
        self.lyrics_offset = lyrics_offset
        self.marks = marks
        self.candidates = candidates
        self.master = master
        self.codec = codec
        self.assets = assets
        self.peaks = peaks
    }
}

public struct LinkOp: Codable, Equatable, Sendable {
    public enum OpType: String, Codable, Sendable {
        case addMark = "add_mark"
        case updateMark = "update_mark"
        case deleteMark = "delete_mark"
        case chooseCandidate = "choose_candidate"
        case reopenMark = "reopen_mark"
        /// 보관: put a fixed version (`candidate_id` of `mark_id`) away. The chosen one is refused.
        case archiveCandidate = "archive_candidate"
        case requestAI = "request_ai"
        case triggerRender = "trigger_render"
        case triggerMaster = "trigger_master"
    }

    public var op_id: String
    public var type: OpType
    public var mark_id: String?
    public var start: Double?
    public var end: Double?
    public var kind: MarkKind?
    public var note: String?
    public var amount: MarkAmount?
    public var fmin: Double?
    public var fmax: Double?
    public var clear_band: Bool?
    public var candidate_id: String?
    public var keep_original: Bool?
    public var requested: Bool?
    public var created: String?
    /// choose_candidate: the `cache_key` of the candidate's audio the phone loaded and heard. The Mac refuses
    /// the choice (`candidate_version_changed`) when that fix was made again since. Older clients send none.
    public var expected_cache_key: String? = nil

    public init(op_id: String = UUID().uuidString.lowercased(), type: OpType,
                mark_id: String? = nil, start: Double? = nil, end: Double? = nil,
                kind: MarkKind? = nil, note: String? = nil, amount: MarkAmount? = nil,
                fmin: Double? = nil, fmax: Double? = nil, clear_band: Bool? = nil,
                candidate_id: String? = nil, keep_original: Bool? = nil,
                requested: Bool? = nil, created: String? = ISO.now(), expected_cache_key: String? = nil) {
        self.op_id = op_id
        self.type = type
        self.mark_id = mark_id
        self.start = start
        self.end = end
        self.kind = kind
        self.note = note
        self.amount = amount
        self.fmin = fmin
        self.fmax = fmax
        self.clear_band = clear_band
        self.candidate_id = candidate_id
        self.keep_original = keep_original
        self.requested = requested
        self.created = created
        self.expected_cache_key = expected_cache_key
    }
}

public struct LinkOpBatchRequest: Codable, Equatable, Sendable {
    public var client_id: String
    public var ops: [LinkOp]

    public init(client_id: String, ops: [LinkOp]) {
        self.client_id = client_id
        self.ops = ops
    }
}

public struct LinkOpReceipt: Codable, Equatable, Sendable {
    public var op_id: String
    public var status: String   // "applied" | "duplicate" | "rejected"
    public var mark_id: String?
    public var reason: String?

    public init(op_id: String, status: String, mark_id: String? = nil, reason: String? = nil) {
        self.op_id = op_id
        self.status = status
        self.mark_id = mark_id
        self.reason = reason
    }
}

public struct LinkOpBatchResponse: Codable, Equatable, Sendable {
    public var receipts: [LinkOpReceipt]
    public var revision: String

    public init(receipts: [LinkOpReceipt], revision: String) {
        self.receipts = receipts
        self.revision = revision
    }
}

public struct LinkEvent: Codable, Equatable, Sendable {
    public var event: String   // "changed" | "hello" | "ping"
    public var slug: String?
    public var at: String

    public init(event: String, slug: String? = nil, at: String = ISO.now()) {
        self.event = event
        self.slug = slug
        self.at = at
    }
}

public struct LinkPairingPayload: Equatable, Sendable {
    public var host: String
    public var port: Int
    public var pin: String
    public var name: String?

    public init(host: String, port: Int, pin: String, name: String? = nil) {
        self.host = host
        self.port = port
        self.pin = pin
        self.name = name
    }

    public var urlString: String {
        var c = URLComponents()
        c.scheme = "aftertake-link"
        c.host = "pair"
        var q = [
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "port", value: String(port)),
            URLQueryItem(name: "pin", value: pin),
        ]
        if let name, !name.isEmpty { q.append(URLQueryItem(name: "name", value: name)) }
        c.queryItems = q
        return c.string ?? "aftertake-link://pair?host=\(host)&port=\(port)&pin=\(pin)"
    }

    public init?(url: URL) {
        guard url.scheme?.lowercased() == "aftertake-link",
              url.host?.lowercased() == "pair",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let q = comps.queryItems else { return nil }
        func val(_ k: String) -> String? { q.first { $0.name == k }?.value }
        guard let host = val("host"), !host.isEmpty,
              let portStr = val("port"), let port = Int(portStr), port > 0, port <= 65535,
              let pin = val("pin"), !pin.isEmpty else { return nil }
        self.host = host
        self.port = port
        self.pin = pin
        self.name = val("name")
    }
}

public struct MobileReceiptsFile: Codable, Equatable, Sendable {
    /// The most receipts kept: past it the oldest go (the Windows app's `MAX_RECEIPTS`).
    public static let maxReceipts = 2000

    public var schema_version: Int = schemaVersion
    public var applied_ops: [String: String] = [:]
    /// The keys of `applied_ops`, oldest first (the Windows app's `applied_order`). An older app wrote only the
    /// lookup map, so it may be missing or behind: `repairOrder()` before using it.
    public var applied_order: [String] = []

    public init(schema_version: Int = schemaVersion, applied_ops: [String: String] = [:], applied_order: [String] = []) {
        self.schema_version = schema_version
        self.applied_ops = applied_ops
        self.applied_order = applied_order
    }

    private enum CodingKeys: String, CodingKey { case schema_version, applied_ops, applied_order }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema_version = try c.decode(Int.self, forKey: .schema_version)
        applied_ops = try c.decode([String: String].self, forKey: .applied_ops)
        applied_order = try c.decodeIfPresent([String].self, forKey: .applied_order) ?? []
    }

    /// The order is left out while empty, so a file with no order (an older app's) is written back as it was.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema_version, forKey: .schema_version)
        try c.encode(applied_ops, forKey: .applied_ops)
        if !applied_order.isEmpty { try c.encode(applied_order, forKey: .applied_order) }
    }

    /// Makes the order hold every receipt once: keys the map lost and repeated keys go, and receipts written by
    /// an app that kept no order come first (the oldest), sorted, as the Windows app does.
    public mutating func repairOrder() {
        var missing = Set(applied_ops.keys)
        var kept: [String] = []
        kept.reserveCapacity(applied_ops.count)
        for key in applied_order where missing.remove(key) != nil { kept.append(key) }
        applied_order = missing.sorted() + kept
    }

    /// Records a receipt (call `repairOrder()` once after reading the file). Past `limit` the oldest receipts go,
    /// in the order they were recorded: never by the spelling of their ids.
    public mutating func record(key: String, markID: String, limit: Int = MobileReceiptsFile.maxReceipts) {
        if applied_ops.updateValue(markID, forKey: key) == nil { applied_order.append(key) }
        let over = applied_ops.count - max(0, limit)
        guard over > 0 else { return }
        for key in applied_order.prefix(over) { applied_ops.removeValue(forKey: key) }
        applied_order.removeFirst(min(over, applied_order.count))
    }
}

public enum LinkAnchorHelper {
    public static func anchor(for t: Double, in lyrics: LyricsFile?, offset: Double = 0) -> Anchor? {
        guard let lines = lyrics?.lines else { return nil }
        struct Flat { let line: Int; let index: Int; let text: String; let s: Double; let e: Double; let est: Bool }
        var words: [Flat] = []
        for (li, line) in lines.enumerated() {
            for (wi, w) in line.words.enumerated() {
                words.append(Flat(line: li + 1, index: wi, text: w.w, s: w.s + offset, e: w.e + offset, est: w.est))
            }
        }
        guard !words.isEmpty else { return nil }
        let chosen: Flat
        if let inside = words.first(where: { t >= $0.s && t <= $0.e }) {
            chosen = inside
        } else if let next = words.first(where: { $0.s >= t && $0.s - t <= 1.5 }) {
            chosen = next
        } else if let prev = words.last(where: { $0.e <= t }) {
            chosen = prev
        } else {
            chosen = words[0]
        }
        return Anchor(
            line: chosen.line,
            word: chosen.index,
            text: chosen.text,
            word_start: chosen.s.rounded(toPlaces: 3),
            offset: (t - chosen.s).rounded(toPlaces: 3),
            est: chosen.est
        )
    }
}

/// Incremental WHATWG SSE parser operating on raw bytes so blank-line event delimiters are never skipped.
public struct SSEFrameParser: Sendable {
    private static let maxLineBytes = 64 * 1024
    private static let maxEventBytes = 64 * 1024

    private var lineBuffer: [UInt8] = []
    private var discardingLongLine = false
    private var eventDataLines: [String] = []
    private var eventDataBytes = 0

    public init() {}

    public mutating func feed<S: Sequence>(_ bytes: S) -> [String] where S.Element == UInt8 {
        var events: [String] = []
        for b in bytes {
            if let payload = feedByte(b) {
                events.append(payload)
            }
        }
        return events
    }

    public mutating func feedByte(_ byte: UInt8) -> String? {
        if byte == 0x0A {
            if lineBuffer.last == 0x0D {
                lineBuffer.removeLast()
            }
            defer {
                lineBuffer.removeAll(keepingCapacity: true)
                discardingLongLine = false
            }
            guard !discardingLongLine else { return nil }
            let line = String(decoding: lineBuffer, as: UTF8.self)
            return processLine(line)
        }
        if !discardingLongLine {
            if lineBuffer.count < Self.maxLineBytes {
                lineBuffer.append(byte)
            } else {
                discardingLongLine = true
                lineBuffer.removeAll(keepingCapacity: true)
            }
        }
        return nil
    }

    private mutating func processLine(_ line: String) -> String? {
        if line.isEmpty {
            guard !eventDataLines.isEmpty else { return nil }
            let payload = eventDataLines.joined(separator: "\n")
            eventDataLines.removeAll(keepingCapacity: true)
            eventDataBytes = 0
            return payload
        }
        if line.hasPrefix(":") {
            return nil
        }
        let field: Substring
        let value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            var rest = line[line.index(after: colon)...]
            if rest.first == " " {
                rest = rest.dropFirst()
            }
            value = rest
        } else {
            field = line[...]
            value = ""
        }
        if field == "data" {
            let addBytes = value.utf8.count
            if eventDataBytes + addBytes <= Self.maxEventBytes {
                eventDataLines.append(String(value))
                eventDataBytes += addBytes
            } else {
                // Drop oversized event to keep memory bounded
                eventDataLines.removeAll(keepingCapacity: true)
                eventDataBytes = 0
            }
        }
        return nil
    }
}

public enum LinkValidation {
    public static func isValidMarkID(_ id: String) -> Bool {
        let scalars = Array(id.unicodeScalars)
        guard !scalars.isEmpty, scalars.count <= 32 else { return false }
        let first = scalars[0]
        let isLowerAlphaNum: (UnicodeScalar) -> Bool = {
            ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9")
        }
        guard isLowerAlphaNum(first) else { return false }
        return scalars.dropFirst().allSatisfy {
            isLowerAlphaNum($0) || $0 == "_" || $0 == "-"
        }
    }

    /// A Tailscale address: IPv4 inside 100.64.0.0/10 (CGNAT, what a tailnet hands out) or IPv6 inside Tailscale's
    /// ULA prefix fd7a:115c:a1e0::/48. Brackets and a zone suffix are accepted, as in `isAllowedLocalHost`.
    public static func isTailscaleHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let pct = host.firstIndex(of: "%") {
            host = String(host[..<pct])
        }
        guard !host.isEmpty else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4 {
            let octets = parts.compactMap { UInt8($0) }
            return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
        }
        // fd7a:115c:a1e0::/48, with or without leading zeros in a group
        let groups = host.split(separator: ":", omittingEmptySubsequences: false)
        guard groups.count >= 4, groups.count <= 8 else { return false }
        let head = groups.prefix(3).map { UInt16($0, radix: 16) }
        return head == [0xfd7a, 0x115c, 0xa1e0]
    }

    /// Whether a connection from this address is served: the socket's own peer address, whatever the request's
    /// `Host` says. This machine (127.0.0.0/8, ::1) and Tailscale (100.64.0.0/10, fd7a:115c:a1e0::/48) always;
    /// a private or link-local address (RFC 1918, 169.254.0.0/16, fc00::/7, fe80::/10) only with `allowLAN`;
    /// anything else never. An IPv4 address carried in IPv6 (::ffff:a.b.c.d) is read as the IPv4 one. Only
    /// numeric addresses: a name is never a peer.
    public static func peerAllowed(_ rawAddress: String, allowLAN: Bool) -> Bool {
        var text = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("[") && text.hasSuffix("]") {
            text = String(text.dropFirst().dropLast())
        }
        if let pct = text.firstIndex(of: "%") {
            text = String(text[..<pct])
        }
        guard !text.isEmpty else { return false }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            return peerAllowed(bytes: withUnsafeBytes(of: &v4) { Array($0) }, allowLAN: allowLAN)
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 {
            return peerAllowed(bytes: withUnsafeBytes(of: &v6) { Array($0) }, allowLAN: allowLAN)
        }
        return false
    }

    /// The same rule on the address's bytes in network order: 4 for IPv4, 16 for IPv6.
    public static func peerAllowed(bytes b: [UInt8], allowLAN: Bool) -> Bool {
        if b.count == 4 {
            if b[0] == 127 { return true }                                   // 127.0.0.0/8
            if b[0] == 100 && (64...127).contains(b[1]) { return true }      // Tailscale 100.64.0.0/10
            guard allowLAN else { return false }
            return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
                || (b[0] == 169 && b[1] == 254)
        }
        guard b.count == 16 else { return false }
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {   // ::ffff:a.b.c.d
            return peerAllowed(bytes: Array(b[12..<16]), allowLAN: allowLAN)
        }
        if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }          // ::1
        if Array(b[0..<6]) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] { return true }  // Tailscale fd7a:115c:a1e0::/48
        guard allowLAN else { return false }
        return (b[0] & 0xfe) == 0xfc || (b[0] == 0xfe && (b[1] & 0xc0) == 0x80)     // fc00::/7, fe80::/10
    }

    public static func isAllowedLocalHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let pct = host.firstIndex(of: "%") {
            host = String(host[..<pct])
        }
        guard !host.isEmpty else { return false }
        if host == "localhost" || host.hasSuffix(".local") {
            return true
        }
        // IPv4 checks
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4 {
            let octets = parts.compactMap { UInt8($0) }
            if octets.count == 4 {
                let a = octets[0], b = octets[1]
                if a == 127 { return true }                       // loopback 127.0.0.0/8
                if a == 10 { return true }                        // RFC 1918 10.0.0.0/8
                if a == 172 && (16...31).contains(b) { return true } // RFC 1918 172.16.0.0/12
                if a == 192 && b == 168 { return true }           // RFC 1918 192.168.0.0/16
                if a == 169 && b == 254 { return true }           // link-local 169.254.0.0/16
                if a == 100 && (64...127).contains(b) { return true } // CGNAT / Tailscale 100.64.0.0/10
                return false
            }
        }
        // IPv6 loopback / link-local / unique local
        if host == "::1" || host == "0:0:0:0:0:0:0:1" {
            return true
        }
        if host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return host.contains(":")
        }
        return false
    }
}
