import Darwin
import Foundation
import Network
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

/// The Link server's network policy (2026-12-16): Tailscale and this Mac only unless `allowLAN` is set. Who may
/// connect, where the listeners are bound, what a pairing link may carry, and the request rules that go with it
/// (one `Host` header, 32 event streams).
final class LinkPolicyTests: XCTestCase {
    private var servers: [AfterTakeLinkServer] = []
    private var sockets: [Int32] = []

    override func tearDown() {
        for fd in sockets { close(fd) }
        sockets.removeAll()
        for s in servers { s.stop() }
        servers.removeAll()
        super.tearDown()
    }

    private func makeServer(allowLAN: Bool? = nil, store: LinkDeviceStore = InMemoryLinkDeviceStore(),
                            peer: (@Sendable (NWEndpoint) -> String?)? = nil) -> AfterTakeLinkServer {
        let projects: AfterTakeLinkServer.ProjectsProvider = { [] }
        let state: AfterTakeLinkServer.StateProvider = { _ in nil }
        let dir: AfterTakeLinkServer.ProjectDirProvider = { _ in nil }
        let ops: AfterTakeLinkServer.OpsHandler = { _, _ in nil }
        let server: AfterTakeLinkServer
        if let allowLAN {
            server = AfterTakeLinkServer(port: 0, serverID: "srv-policy", serverName: "PolicyMac", appVersion: "0.1.0",
                                         enableBonjour: false, allowLAN: allowLAN, deviceStore: store,
                                         projectsProvider: projects, stateProvider: state,
                                         projectDirProvider: dir, opsHandler: ops)
        } else {
            // as every caller written before the setting existed makes it
            server = AfterTakeLinkServer(port: 0, serverID: "srv-policy", serverName: "PolicyMac", appVersion: "0.1.0",
                                         enableBonjour: false, deviceStore: store,
                                         projectsProvider: projects, stateProvider: state,
                                         projectDirProvider: dir, opsHandler: ops)
        }
        server.peerAddressForTesting = peer
        servers.append(server)
        return server
    }

    // MARK: raw sockets (URLSession always sends one Host header, and never shows a refused connection's bytes)

    /// A TCP connection to an IPv4 address, or nil when nothing listens there.
    private func connect(_ host: String = "127.0.0.1", port: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { close(fd); return nil }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { close(fd); return nil }
        sockets.append(fd)
        return fd
    }

    private func write(_ fd: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        _ = Darwin.send(fd, bytes, bytes.count, 0)
    }

    /// What the server sends up to the end of its header block (or until it closes, or 5 s pass).
    private func readHead(_ fd: Int32) -> String {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let end = Data("\r\n\r\n".utf8)
        while data.range(of: end) == nil {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Everything the server sends until it closes the connection.
    private func readAll(_ fd: Int32) -> String {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func status(_ response: String) -> Int? {
        let parts = response.split(separator: " ", maxSplits: 2)
        return parts.count >= 2 ? Int(parts[1]) : nil
    }

    /// The status of one request sent as written.
    private func request(_ raw: String, to host: String = "127.0.0.1", port: Int,
                         file: StaticString = #filePath, line: UInt = #line) -> Int? {
        guard let fd = connect(host, port: port) else {
            XCTFail("no connection to \(host):\(port)", file: file, line: line)
            return nil
        }
        write(fd, raw)
        return status(readHead(fd))
    }

    /// A private address of this Mac that is not a Tailscale one (its Wi-Fi or Ethernet address), if it has one.
    private var lanAddress: String? {
        AfterTakeLinkServer.localIPv4Addresses().map(\.ip).first {
            !LinkValidation.isTailscaleHost($0) && LinkValidation.peerAllowed($0, allowLAN: true)
        }
    }

    // MARK: who may connect

    func testPeerPolicyAllowsThisMacAndTailscaleAndTheLocalNetworkOnlyWhenAllowed() {
        // always: this machine and Tailscale, also as IPv4 carried in IPv6
        for ip in ["127.0.0.1", "127.1.2.3", "::1", "::ffff:127.0.0.1", "100.64.0.0", "100.88.1.2", "100.127.255.255",
                   "::ffff:100.92.1.1", "fd7a:115c:a1e0::ab", "[fd7a:115c:a1e0:ab12::1]", "fd7a:115c:a1e0::1%utun4"] {
            XCTAssertTrue(LinkValidation.peerAllowed(ip, allowLAN: false), ip)
            XCTAssertTrue(LinkValidation.peerAllowed(ip, allowLAN: true), ip)
        }
        // the local network (RFC 1918, link-local, unique local) only with allowLAN
        for ip in ["10.0.0.5", "172.16.0.1", "172.31.255.254", "192.168.1.2", "169.254.10.20", "::ffff:192.168.1.2",
                   "fc00::1", "fd00::1", "fd7a:115c:a1e1::1", "fe80::42", "fe80::42%en0", "febf::1"] {
            XCTAssertFalse(LinkValidation.peerAllowed(ip, allowLAN: false), ip)
            XCTAssertTrue(LinkValidation.peerAllowed(ip, allowLAN: true), ip)
        }
        // never: the internet, the edges just outside each range, names, and what is not an address
        for ip in ["8.8.8.8", "1.1.1.1", "100.63.255.255", "100.128.0.1", "172.15.0.1", "172.32.0.1", "192.169.0.1",
                   "169.253.1.1", "::ffff:8.8.8.8", "2001:4860:4860::8888", "fec0::1", "::", "0.0.0.0",
                   "localhost", "MacBook.local", "", "192.168.1", "192.168.1.2.3", "192.168.1.x"] {
            XCTAssertFalse(LinkValidation.peerAllowed(ip, allowLAN: false), ip)
            XCTAssertFalse(LinkValidation.peerAllowed(ip, allowLAN: true), ip)
        }
        // the same rule on raw bytes, as the server reads them off the socket
        XCTAssertTrue(LinkValidation.peerAllowed(bytes: [127, 0, 0, 1], allowLAN: false))
        XCTAssertTrue(LinkValidation.peerAllowed(bytes: [100, 100, 1, 2], allowLAN: false))
        XCTAssertFalse(LinkValidation.peerAllowed(bytes: [192, 168, 0, 9], allowLAN: false))
        XCTAssertTrue(LinkValidation.peerAllowed(bytes: [192, 168, 0, 9], allowLAN: true))
        XCTAssertFalse(LinkValidation.peerAllowed(bytes: [1, 2, 3], allowLAN: true))
        XCTAssertEqual(AfterTakeLinkServer.numericAddress(Data([192, 168, 0, 9])), "192.168.0.9")
        XCTAssertEqual(AfterTakeLinkServer.numericAddress(Data([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] + [UInt8](repeating: 0, count: 9) + [1])),
                       "fd7a:115c:a1e0::1")
    }

    func testTheLocalNetworkIsOffUnlessAskedFor() {
        XCTAssertFalse(makeServer().allowLAN)
        XCTAssertTrue(makeServer(allowLAN: true).allowLAN)
    }

    /// A port already taken is still found (the app then falls back to a free one): two servers cannot share one.
    func testASecondServerOnTheSamePortFailsToStart() async throws {
        for allowLAN in [false, true] {
            let first = makeServer(allowLAN: allowLAN)
            let port = try await first.start()
            for secondAllowLAN in [false, true] {
                let second = AfterTakeLinkServer(port: UInt16(port), enableBonjour: false, allowLAN: secondAllowLAN,
                                                 deviceStore: InMemoryLinkDeviceStore(),
                                                 projectsProvider: { [] }, stateProvider: { _ in nil },
                                                 projectDirProvider: { _ in nil }, opsHandler: { _, _ in nil })
                servers.append(second)
                do {
                    _ = try await second.start()
                    XCTFail("port \(port) taken twice (\(allowLAN), \(secondAllowLAN))")
                } catch {}
            }
            first.stop()
        }
    }

    @MainActor
    func testTheAppStartsItsServerWithTheLocalNetworkOff() {
        XCTAssertFalse(AppModel().linkAllowLAN)
    }

    /// A peer outside the policy gets 403 and is closed without the server reading anything: the test sends nothing.
    func testAPeerOutsideThePolicyIsRefusedBeforeItsRequestIsRead() async throws {
        let wifi = makeServer(peer: { _ in "192.168.1.20" })
        let port = try await wifi.start()
        let fd = try XCTUnwrap(connect(port: port))
        let refusal = readAll(fd)                       // nothing was sent: the answer comes on its own
        XCTAssertEqual(status(refusal), 403)
        XCTAssertTrue(refusal.contains("Peer not permitted"), refusal)
        XCTAssertTrue(refusal.contains("Connection: close"), refusal)
        // and a full request from there is answered the same, whatever its Host claims
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", port: port), 403)

        // the same peer once the local network is allowed
        let allowed = makeServer(allowLAN: true, peer: { _ in "192.168.1.20" })
        let allowedPort = try await allowed.start()
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: 192.168.1.20\r\n\r\n", port: allowedPort), 200)

        // the internet never, also with the local network allowed
        let open = makeServer(allowLAN: true, peer: { _ in "8.8.8.8" })
        let openPort = try await open.start()
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", port: openPort), 403)

        // Tailscale and this Mac always
        let tailnet = makeServer(peer: { _ in "100.88.1.2" })
        let tailnetPort = try await tailnet.start()
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: 100.88.1.2\r\n\r\n", port: tailnetPort), 200)
        let tailnet6 = makeServer(peer: { _ in "fd7a:115c:a1e0::9" })
        let tailnet6Port = try await tailnet6.start()
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: [fd7a:115c:a1e0::9]\r\n\r\n", port: tailnet6Port), 200)
        let own = makeServer()                           // the real peer address: 127.0.0.1
        let ownPort = try await own.start()
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", port: ownPort), 200)
        // an address that cannot be told is not served
        let unknown = makeServer(allowLAN: true, peer: { _ in nil })
        let unknownPort = try await unknown.start()
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", port: unknownPort), 403)
    }

    // MARK: where it listens

    /// Without allowLAN nothing listens on this Mac's Wi-Fi or Ethernet address: the connection is refused, not
    /// answered. With it the same address is served.
    func testNothingListensOnTheLocalNetworkAddressWithoutAllowLAN() async throws {
        let closed = makeServer()
        let port = try await closed.start()
        XCTAssertNotNil(connect("127.0.0.1", port: port), "this Mac itself is always served")
        // this Mac's Tailscale addresses are listened on, on the same port (none when Tailscale is off).
        let tailscale = AfterTakeLinkServer.verifiedTailscaleIPv4Addresses().map(\.ip)
        XCTAssertEqual(Set(closed.boundTailscaleHosts), Set(tailscale))
        if let ts = tailscale.first {
            XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: \(ts):\(port)\r\n\r\n", to: ts, port: port), 200)
        }
        guard let lan = lanAddress else {
            throw XCTSkip("this Mac has no private address outside Tailscale to try")
        }
        XCTAssertNil(connect(lan, port: port), "\(lan):\(port) must not be listening")

        let open = makeServer(allowLAN: true)
        let openPort = try await open.start()
        XCTAssertTrue(open.boundTailscaleHosts.isEmpty, "one listener takes every address")
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: \(lan):\(openPort)\r\n\r\n", to: lan, port: openPort), 200)
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", port: openPort), 200)
    }

    // MARK: the pairing link

    func testAPairingLinkCarriesALocalNetworkAddressOnlyWithAllowLAN() async throws {
        let wifi = "192.168.0.15", tail = "100.88.1.2"
        // no address asked for: Tailscale first; with Tailscale off there is no link at all unless allowLAN
        XCTAssertNil(AfterTakeLinkServer.advertisedHost(requested: nil, allowLAN: false, tailscale: [], local: [wifi]))
        XCTAssertEqual(AfterTakeLinkServer.advertisedHost(requested: nil, allowLAN: false, tailscale: [tail], local: [wifi, tail]), tail)
        XCTAssertEqual(AfterTakeLinkServer.advertisedHost(requested: nil, allowLAN: true, tailscale: [tail], local: [wifi, tail]), tail)
        XCTAssertEqual(AfterTakeLinkServer.advertisedHost(requested: nil, allowLAN: true, tailscale: [], local: [wifi]), wifi)
        XCTAssertNil(AfterTakeLinkServer.advertisedHost(requested: nil, allowLAN: true, tailscale: [], local: ["8.8.8.8"]))
        XCTAssertNil(AfterTakeLinkServer.advertisedHost(requested: nil, allowLAN: false, tailscale: [wifi], local: [wifi]),
                     "an address handed in as Tailscale is still checked")
        // an address asked for
        XCTAssertNil(AfterTakeLinkServer.advertisedHost(requested: wifi, allowLAN: false, tailscale: [tail], local: [wifi]))
        XCTAssertNil(AfterTakeLinkServer.advertisedHost(requested: "MacBook.local", allowLAN: false, tailscale: [], local: []))
        XCTAssertNil(AfterTakeLinkServer.advertisedHost(requested: "127.0.0.1", allowLAN: false, tailscale: [], local: []))
        XCTAssertEqual(AfterTakeLinkServer.advertisedHost(requested: " \(tail) ", allowLAN: false, tailscale: [], local: []), tail)
        XCTAssertEqual(AfterTakeLinkServer.advertisedHost(requested: wifi, allowLAN: true, tailscale: [], local: []), wifi)
        XCTAssertNil(AfterTakeLinkServer.advertisedHost(requested: "8.8.8.8", allowLAN: true, tailscale: [], local: []))

        // the running server, by default
        let closed = makeServer()
        XCTAssertNil(closed.pairingURI(host: tail), "no link before it listens")
        let port = try await closed.start()
        XCTAssertNil(closed.pairingURI(host: wifi))
        XCTAssertNil(closed.pairingPayload(host: wifi))
        let link = try XCTUnwrap(closed.pairingURI(host: tail))
        let payload = try XCTUnwrap(LinkPairingPayload(url: try XCTUnwrap(URL(string: link))))
        XCTAssertEqual(payload.host, tail)
        XCTAssertEqual(payload.port, port)
        XCTAssertEqual(payload.pin, closed.currentPIN)
        if let own = closed.pairingPayload() {
            XCTAssertTrue(LinkValidation.isTailscaleHost(own.host), own.host)   // Tailscale is on here
        } else {
            XCTAssertTrue(AfterTakeLinkServer.tailscaleIPv4Addresses().isEmpty, "off: no link, never a Wi-Fi one")
        }

        // with the local network allowed
        let open = makeServer(allowLAN: true)
        _ = try await open.start()
        XCTAssertEqual(open.pairingPayload(host: wifi)?.host, wifi)
        XCTAssertNil(open.pairingURI(host: "8.8.8.8"))
    }

    // MARK: the request

    func testHTTP11NeedsExactlyOneHostHeader() async throws {
        let server = makeServer()
        let port = try await server.start()
        let path = "GET /api/v1/info"
        XCTAssertEqual(request("\(path) HTTP/1.1\r\n\r\n", port: port), 400, "missing")
        XCTAssertEqual(request("\(path) HTTP/1.1\r\nAccept: */*\r\n\r\n", port: port), 400, "missing among others")
        XCTAssertEqual(request("\(path) HTTP/1.1\r\nHost:\r\n\r\n", port: port), 400, "empty")
        XCTAssertEqual(request("\(path) HTTP/1.1\r\nHost:   \r\n\r\n", port: port), 400, "blank")
        XCTAssertEqual(request("\(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nHost: 127.0.0.1\r\n\r\n", port: port), 400, "twice")
        XCTAssertEqual(request("\(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nhOST: evil.example.com\r\n\r\n", port: port), 400,
                       "twice, in another case")
        // the reason is said
        let fd = try XCTUnwrap(connect(port: port))
        write(fd, "\(path) HTTP/1.1\r\n\r\n")
        XCTAssertTrue(readAll(fd).contains("Missing Host"))
        let twice = try XCTUnwrap(connect(port: port))
        write(twice, "\(path) HTTP/1.1\r\nHost: a.local\r\nHost: b.local\r\n\r\n")
        XCTAssertTrue(readAll(twice).contains("Duplicate Host"))
        // one Host: served when it is a host this server answers to
        XCTAssertEqual(request("\(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n", port: port), 200)
        XCTAssertEqual(request("\(path) HTTP/1.1\r\nHost: evil.example.com\r\n\r\n", port: port), 403)
        // HTTP/1.0 has no Host header to require (as the Windows app)
        XCTAssertEqual(request("\(path) HTTP/1.0\r\n\r\n", port: port), 200)
        // the body is not waited for before the header is judged
        XCTAssertEqual(request("POST /api/v1/pair HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 500\r\n\r\n", port: port), 400)
    }

    private struct HTTPContract: Decodable {
        struct Peer: Decodable {
            let ip: String
            let allowLan: Bool
            let status: Int
        }
        struct Request: Decodable {
            let name, raw: String
            let status: Int
        }
        struct Pairing: Decodable {
            let allowLan: Bool
            let candidates, hosts: [String]
        }
        struct Streams: Decodable {
            let limit, accepted, overflow: Int
        }
        let peers: [Peer]
        let requests: [Request]
        let pairing: [Pairing]
        let sse: Streams
    }

    private func httpContract() throws -> HTTPContract {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("contract/cases/link-http.json")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(HTTPContract.self, from: Data(contentsOf: url))
    }

    func testSharedHTTPContract() async throws {
        let contract = try httpContract()
        let info = "GET /api/v1/info HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        for peer in contract.peers {
            let server = makeServer(allowLAN: peer.allowLan, peer: { _ in peer.ip })
            let port = try await server.start()
            let fd = try XCTUnwrap(connect(port: port))
            // A disallowed peer receives the refusal before sending any request bytes.
            if peer.status != 403 { write(fd, info) }
            XCTAssertEqual(status(readHead(fd)), peer.status, peer.ip)
            server.stop()
        }

        let server = makeServer()
        let port = try await server.start()
        for example in contract.requests {
            XCTAssertEqual(request(example.raw, port: port), example.status, example.name)
        }
        for example in contract.pairing {
            let pairing = makeServer(allowLAN: example.allowLan)
            let pairingPort = try await pairing.start()
            var hosts: [String] = []
            for candidate in example.candidates {
                guard let uri = pairing.pairingURI(host: candidate) else { continue }
                let payload = try XCTUnwrap(LinkPairingPayload(url: try XCTUnwrap(URL(string: uri))))
                XCTAssertEqual(payload.port, pairingPort)
                XCTAssertEqual(payload.host, candidate)
                hosts.append(payload.host)
            }
            XCTAssertEqual(hosts, example.hosts)
            pairing.stop()
        }
    }

    func testEventStreamsStopAtThirtyTwo() async throws {
        let sse = try httpContract().sse
        XCTAssertEqual(sse.limit, 32)
        XCTAssertEqual(AfterTakeLinkServer.maxSSEConnections, sse.limit)
        let store = InMemoryLinkDeviceStore()
        store.saveDevice(LinkPairedDevice(id: "dev-1", name: "JPhone", paired_at: ISO.now()),
                         tokenHash: AfterTakeLinkServer.sha256Hex("stream-token"))
        let server = makeServer(store: store)
        let port = try await server.start()
        let open = "GET /api/v1/events HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer stream-token\r\n\r\n"

        var streams: [Int32] = []
        for i in 0..<sse.limit {
            let fd = try XCTUnwrap(connect(port: port), "stream \(i)")
            write(fd, open)
            let head = readHead(fd)
            XCTAssertEqual(status(head), sse.accepted, "stream \(i)")
            XCTAssertTrue(head.contains("text/event-stream"), "stream \(i)")
            streams.append(fd)
        }
        XCTAssertEqual(server.connectedClientCount, 32)

        // one more is refused, and takes no place
        XCTAssertEqual(request(open, port: port), sse.overflow)
        XCTAssertEqual(request(open, port: port), sse.overflow)
        XCTAssertEqual(server.connectedClientCount, 32)
        // ordinary requests are not counted with the streams
        XCTAssertEqual(request("GET /api/v1/info HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", port: port), 200)

        // one stream ends: its place is free again
        let gone = streams.removeLast()
        sockets.removeAll { $0 == gone }
        close(gone)
        let deadline = Date().addingTimeInterval(5)
        while server.connectedClientCount > 31, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(server.connectedClientCount, 31)
        XCTAssertEqual(request(open, port: port), 200)
        XCTAssertEqual(server.connectedClientCount, 32)
    }

    func testVerifiedTailscaleTunnelExcludesNonTunnelAndNonPointToPointInterfaces() {
        let filtered = AfterTakeLinkServer.verifiedTailscaleIPv4Addresses(from: [
            (name: "utun4", ip: "100.88.1.2", isPointToPoint: true),
            (name: "en0", ip: "100.88.1.3", isPointToPoint: false),
            (name: "utun5", ip: "100.88.1.4", isPointToPoint: false),
            (name: "vpn0", ip: "100.88.1.5", isPointToPoint: true),
            (name: "utun6", ip: "192.168.1.5", isPointToPoint: true),
        ])
        XCTAssertEqual(filtered.map(\.name), ["utun4"])
        XCTAssertEqual(filtered.map(\.ip), ["100.88.1.2"])
    }

    func testALACCachePruneEvictsOldestWhileKeepingNewestAndNonAudioFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertake-alac-prune-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let oldM4a = dir.appendingPathComponent("aaa.m4a")
        let midM4a = dir.appendingPathComponent("bbb.m4a")
        let keepM4a = dir.appendingPathComponent("ccc.m4a")
        let staleTmp = dir.appendingPathComponent(".dead.tmp.m4a")
        let freshTmp = dir.appendingPathComponent(".live.tmp.m4a")
        let unrelated = dir.appendingPathComponent("notes.txt")
        for u in [oldM4a, midM4a, keepM4a, staleTmp, freshTmp, unrelated] {
            try Data(repeating: 0x41, count: 100).write(to: u)
        }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: oldM4a.path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-1800)], ofItemAtPath: midM4a.path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-1200)], ofItemAtPath: staleTmp.path)

        AfterTakeLinkServer.pruneALACCache(in: dir, maxBytes: 200, keepURL: keepM4a, staleTempAge: 600)

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldM4a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: midM4a.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepM4a.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleTmp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshTmp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }
}
