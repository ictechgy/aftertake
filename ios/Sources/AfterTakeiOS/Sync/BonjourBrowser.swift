import Darwin
import Foundation
import Network

struct DiscoveredMac: Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var host: String
    var port: Int
}

@MainActor
final class BonjourBrowser: NSObject, ObservableObject {
    @Published private(set) var discovered: [DiscoveredMac] = []
    @Published private(set) var isSearching = false
    @Published private(set) var localNetworkDenied = false
    @Published private(set) var statusMessage: String?

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "aftertake.ios.bonjour")
    private var resolvingServices: [String: NetService] = [:]
    private var resolvedByID: [String: DiscoveredMac] = [:]

    func start() {
        stop()
        localNetworkDenied = false
        statusMessage = nil

        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: "_aftertake._tcp", domain: nil), using: params)
        b.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isSearching = true
                    self.localNetworkDenied = false
                    self.statusMessage = nil
                case .waiting(let err):
                    self.isSearching = false
                    self.localNetworkDenied = true
                    self.statusMessage = "로컬 네트워크 권한이 없거나 Wi-Fi를 사용할 수 없어요 (\(err.localizedDescription)). 설정 > AfterTake에서 로컬 네트워크를 켜 주세요."
                case .failed(let err):
                    self.isSearching = false
                    self.statusMessage = "검색을 시작하지 못했어요: \(err.localizedDescription)"
                case .cancelled:
                    self.isSearching = false
                default:
                    break
                }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                self?.handleResults(results)
            }
        }
        browser = b
        isSearching = true
        b.start(queue: queue)
    }

    func stop() {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        for (_, svc) in resolvingServices {
            svc.stop()
            svc.delegate = nil
        }
        resolvingServices.removeAll()
        resolvedByID.removeAll()
        discovered = []
        isSearching = false
    }

    /// One-shot background lookup to recover when Mac's DHCP IP changes.
    static func resolveHost(named serviceName: String, timeout: TimeInterval = 4.0) async -> (host: String, port: Int)? {
        guard !serviceName.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                let helper = BonjourBrowser()
                var settled = false
                helper.start()
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    if let match = helper.discovered.first(where: { $0.name == serviceName }) ?? helper.discovered.first {
                        settled = true
                        helper.stop()
                        continuation.resume(returning: (match.host, match.port))
                        return
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                if !settled {
                    helper.stop()
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func handleResults(_ results: Set<NWBrowser.Result>) {
        var activeIDs: Set<String> = []
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else { continue }
            let id = "\(name)|\(type)|\(domain)"
            activeIDs.insert(id)
            if resolvingServices[id] == nil {
                let svc = NetService(domain: domain, type: type, name: name)
                svc.delegate = self
                resolvingServices[id] = svc
                svc.resolve(withTimeout: 5.0)
            }
        }
        for id in Array(resolvingServices.keys) where !activeIDs.contains(id) {
            resolvingServices[id]?.stop()
            resolvingServices[id]?.delegate = nil
            resolvingServices.removeValue(forKey: id)
        }
        for id in Array(resolvedByID.keys) where !activeIDs.contains(id) {
            resolvedByID.removeValue(forKey: id)
        }
        rebuildList()
    }

    private func rebuildList() {
        discovered = resolvedByID.values.sorted {
            ($0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending)
                || ($0.name == $1.name && $0.host < $1.host)
        }
    }

    private static func bestIPv4(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for data in addresses {
            let ip: String? = data.withUnsafeBytes { raw in
                guard let sa = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return nil }
                guard sa.pointee.sa_family == UInt8(AF_INET) else { return nil }
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count),
                                  nil, 0, NI_NUMERICHOST) == 0 else {
                    return nil
                }
                let s = String(cString: buf)
                if s.hasPrefix("127.") || s.hasPrefix("169.254.") { return nil }
                return s
            }
            if let ip { return ip }
        }
        return nil
    }
}

extension BonjourBrowser: NetServiceDelegate {
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let addresses = sender.addresses
        let port = sender.port
        let hostName = sender.hostName
        let name = sender.name
        let type = sender.type
        let domain = sender.domain
        Task { @MainActor [weak self] in
            guard let self else { return }
            let id = "\(name)|\(type)|\(domain)"
            guard self.resolvingServices[id] != nil else { return }
            let ipv4 = Self.bestIPv4(from: addresses)
            let fallbackHost = hostName.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
            let host = ipv4 ?? fallbackHost
            if let host, !host.isEmpty, port > 0 {
                self.resolvedByID[id] = DiscoveredMac(id: id, name: name, host: host, port: port)
                self.rebuildList()
            }
            sender.stop()
            sender.delegate = nil
            self.resolvingServices.removeValue(forKey: id)
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let name = sender.name
        let type = sender.type
        let domain = sender.domain
        Task { @MainActor [weak self] in
            guard let self else { return }
            let id = "\(name)|\(type)|\(domain)"
            sender.stop()
            sender.delegate = nil
            self.resolvingServices.removeValue(forKey: id)
        }
    }
}
