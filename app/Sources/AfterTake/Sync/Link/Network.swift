import AfterTakeCore
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import dnssd
import Foundation
import Network

extension AfterTakeLinkServer {
    /// What the QR says. nil when there is no address to offer: without `allowLAN` only a Tailscale address is
    /// offered, so with Tailscale off there is no link at all (never a Wi-Fi address this server would refuse).
    public func pairingPayload(host: String? = nil) -> LinkPairingPayload? {
        let port = actualPort
        guard port > 0 else { return nil }
        let chosenHost = Self.advertisedHost(requested: host, allowLAN: allowLAN,
                                             tailscale: Self.verifiedTailscaleIPv4Addresses().map(\.ip),
                                             local: Self.localIPv4Addresses().map(\.ip))
        guard let chosenHost, !chosenHost.isEmpty else { return nil }
        return LinkPairingPayload(host: chosenHost, port: port, pin: currentPIN, name: serverName)
    }

    /// The pairing link (`aftertake-link://pair?…`), under the same rule as `pairingPayload`.
    public func pairingURI(host: String? = nil) -> String? {
        pairingPayload(host: host)?.urlString
    }

    /// The address a pairing link carries. One asked for is taken only if this server serves it: a Tailscale
    /// address, or with `allowLAN` any private one. With none asked for: the first Tailscale address, and only
    /// with `allowLAN` the first private address of this Mac.
    public static func advertisedHost(requested: String?, allowLAN: Bool,
                                      tailscale: [String], local: [String]) -> String? {
        if let requested {
            let host = requested.trimmingCharacters(in: .whitespacesAndNewlines)
            guard LinkValidation.isAllowedLocalHost(host), allowLAN || LinkValidation.isTailscaleHost(host) else {
                return nil
            }
            return host
        }
        if let first = tailscale.first(where: { LinkValidation.isTailscaleHost($0) }) { return first }
        guard allowLAN else { return nil }
        return local.first { !LinkValidation.isTailscaleHost($0) && LinkValidation.peerAllowed($0, allowLAN: true) }
    }

    /// Tailscale came up, went down or changed its address: the listeners follow (also checked every 20 s). With
    /// `allowLAN` the one listener already takes every address.
    public func refreshNetworkBindings() {
        queue.async { [weak self] in
            guard let self, !self.allowLAN, self.listener != nil, self._actualPort > 0 else { return }
            self.syncTailnetListenersLocked()
        }
    }

    /// The Tailscale addresses this server is listening on now (empty with `allowLAN`: it listens on every one).
    public var boundTailscaleHosts: [String] {
        queue.sync { tailnetReady.sorted() }
    }

    // MARK: - Network Interfaces & QR Code

    public static func isVerifiedTailscaleTunnel(name: String, ip: String, isPointToPoint: Bool) -> Bool {
        isPointToPoint && name.hasPrefix("utun") && LinkValidation.isTailscaleHost(ip)
    }

    public static func verifiedTailscaleIPv4Addresses(
        from interfaces: [(name: String, ip: String, isPointToPoint: Bool)]? = nil
    ) -> [(name: String, ip: String)] {
        let list = interfaces ?? localIPv4Interfaces()
        return list
            .filter { isVerifiedTailscaleTunnel(name: $0.name, ip: $0.ip, isPointToPoint: $0.isPointToPoint) }
            .map { ($0.name, $0.ip) }
    }

    /// The Mac's Tailscale IPv4 addresses (100.64.0.0/10), `utun*` interfaces first. Empty when Tailscale is off.
    public static func tailscaleIPv4Addresses() -> [(name: String, ip: String)] {
        let found = localIPv4Addresses().filter { entry in
            let octets = entry.ip.split(separator: ".").compactMap { UInt8($0) }
            return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
        }
        // a stable partition: localIPv4Addresses already sorts by name and address
        return found.filter { $0.name.hasPrefix("utun") } + found.filter { !$0.name.hasPrefix("utun") }
    }

    public static func localIPv4Addresses() -> [(name: String, ip: String)] {
        localIPv4Interfaces().map { ($0.name, $0.ip) }
    }

    internal static func localIPv4Interfaces() -> [(name: String, ip: String, isPointToPoint: Bool)] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(first) }

        var result: [(name: String, ip: String, isPointToPoint: Bool, priority: Int)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let addr = cur.pointee
            defer { ptr = addr.ifa_next }
            let flags = Int32(addr.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = addr.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let err = getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuffer, socklen_t(hostBuffer.count),
                                  nil, 0, NI_NUMERICHOST)
            guard err == 0 else { continue }
            let ip = String(cString: hostBuffer)
            if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") { continue }
            let name = String(cString: addr.ifa_name)
            let isPointToPoint = (flags & IFF_POINTOPOINT) != 0
            let prio: Int
            if name == "en0" { prio = 0 }
            else if name.hasPrefix("en") { prio = 1 }
            else if name.hasPrefix("bridge") { prio = 2 }
            else if name.hasPrefix("utun") { prio = 3 }
            else { prio = 4 }
            result.append((name, ip, isPointToPoint, prio))
        }
        result.sort { ($0.priority, $0.name, $0.ip) < ($1.priority, $1.name, $1.ip) }
        var seen: Set<String> = []
        return result.compactMap { item in
            guard seen.insert("\(item.name):\(item.ip)").inserted else { return nil }
            return (item.name, item.ip, item.isPointToPoint)
        }
    }

    public static func qrCodeImage(from text: String, size: CGFloat = 220) -> NSImage? {
        let data = Data(text.utf8)
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = max(1, floor(size / max(extent.width, extent.height)))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: NSSize(width: extent.width * scale, height: extent.height * scale))
        img.addRepresentation(rep)
        return img
    }

    // MARK: - Listener & Connection Handling (queue only)

    func cleanupListenerLocked() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        broadcastTimer?.cancel()
        broadcastTimer = nil
        hasPendingBroadcast = false
        pendingBroadcastSlug = nil
        if let service = bonjourService {
            DNSServiceRefDeallocate(service)
            bonjourService = nil
        }
        listener?.cancelLocked()
        listener = nil
        for (_, l) in tailnetListeners {
            l.cancelLocked()
        }
        tailnetListeners.removeAll()
        tailnetReady.removeAll()
        _actualPort = 0
        for (_, item) in activeConnections {
            item.deadlineTimer?.cancel()
            item.conn.cancelLocked()
        }
        activeConnections.removeAll()
        sseClients.removeAll()
    }

    func startHeartbeatLocked() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if !self.allowLAN { self.syncTailnetListenersLocked() }
            guard !self.sseClients.isEmpty else { return }
            self.sendSSEFrameToAllLocked(Data(": keepalive\n\n".utf8))
        }
        timer.resume()
        heartbeatTimer = timer
    }

    /// One listener per Tailscale address of this Mac, on the port already bound; one whose address is gone is
    /// closed. An address that cannot be bound (the port is taken there) is tried again at the next check.
    func syncTailnetListenersLocked() {
        guard !allowLAN, listener != nil, _actualPort > 0, _actualPort <= Int(UInt16.max) else { return }
        let port = UInt16(_actualPort)
        let wanted = Set(Self.verifiedTailscaleIPv4Addresses().map(\.ip))
        for (ip, l) in tailnetListeners where !wanted.contains(ip) {
            l.cancelLocked()
            tailnetListeners.removeValue(forKey: ip)
            tailnetReady.remove(ip)
        }
        for ip in wanted.sorted() where tailnetListeners[ip] == nil {
            guard let l = try? LinkTCPListener.bindIPv4(address: ip, port: port, reuseAddr: true, queue: queue) else {
                continue
            }
            tailnetListeners[ip] = l
            tailnetReady.insert(ip)
            l.start { [weak self] conn in
                self?.acceptLocked(conn)
            }
        }
    }
}
