import Darwin
import Foundation
import Network

/// POSIX BSD TCP listener used by `AfterTakeLinkServer` so Tailscale point-to-point interfaces (`utun*`)
/// accept connections reliably alongside `127.0.0.1` without triggering macOS `NWListener` `utun` bugs.
final class LinkTCPListener: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let queue: DispatchQueue
    private var acceptSource: DispatchSourceRead?
    private var isClosed = false
    private var fdClosed = false

    private init(fd: Int32, port: UInt16, queue: DispatchQueue) {
        self.fd = fd
        self.port = port
        self.queue = queue
    }

    deinit {
        if let src = acceptSource {
            acceptSource = nil
            src.setEventHandler(handler: nil)
            src.cancel()
        } else if !fdClosed && !isClosed {
            fdClosed = true
            Darwin.close(fd)
        }
    }

    static func bindIPv4(address: String, port: UInt16, reuseAddr: Bool = true, queue: DispatchQueue) throws -> LinkTCPListener {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        Self.configureSocket(fd, isTCPClient: false, reuseAddr: reuseAddr)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            throw POSIXError(.EINVAL)
        }
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
        }
        guard Darwin.listen(fd, 128) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        return LinkTCPListener(fd: fd, port: UInt16(bigEndian: bound.sin_port), queue: queue)
    }

    static func bindDualStackAny(port: UInt16, reuseAddr: Bool = true, queue: DispatchQueue) throws -> LinkTCPListener {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        Self.configureSocket(fd, isTCPClient: false, reuseAddr: reuseAddr)
        var zero: Int32 = 0
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        addr.sin6_addr = in6addr_any
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
        }
        guard Darwin.listen(fd, 128) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        var bound = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let nameRC = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        return LinkTCPListener(fd: fd, port: UInt16(bigEndian: bound.sin6_port), queue: queue)
    }

    func start(onAccept: @escaping @Sendable (LinkClientSocket) -> Void) {
        guard !isClosed, acceptSource == nil else { return }
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let listenFD = fd
        src.setEventHandler { [weak self] in
            guard let self, !self.isClosed else { return }
            self.acceptPendingLocked(onAccept: onAccept)
        }
        src.setCancelHandler {
            Darwin.close(listenFD)
        }
        acceptSource = src
        src.resume()
    }

    func cancel() {
        queue.async { [weak self] in
            self?.cancelLocked()
        }
    }

    func cancelLocked() {
        guard !isClosed else { return }
        isClosed = true
        if let src = acceptSource {
            acceptSource = nil
            fdClosed = true
            src.setEventHandler(handler: nil)
            src.cancel()
        } else if !fdClosed {
            fdClosed = true
            Darwin.close(fd)
        }
    }

    private func acceptPendingLocked(onAccept: @escaping @Sendable (LinkClientSocket) -> Void) {
        while !isClosed {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &len)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            Self.configureSocket(clientFD, isTCPClient: true, reuseAddr: false)
            let (peerIP, endpoint) = Self.extractPeer(&storage)
            let sock = LinkClientSocket(fd: clientFD, peerAddress: peerIP, endpoint: endpoint, queue: queue)
            onAccept(sock)
        }
    }

    private static func configureSocket(_ fd: Int32, isTCPClient: Bool, reuseAddr: Bool) {
        let fl = fcntl(fd, F_GETFL)
        if fl >= 0 { _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK) }
        let fdFlags = fcntl(fd, F_GETFD)
        if fdFlags >= 0 { _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if reuseAddr {
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        if isTCPClient {
            _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    private static func extractPeer(_ storage: inout sockaddr_storage) -> (String?, NWEndpoint) {
        switch Int32(storage.ss_family) {
        case AF_INET:
            return withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sinPtr in
                    var addr = sinPtr.pointee.sin_addr
                    let raw = withUnsafeBytes(of: &addr) { Data($0) }
                    let ip = AfterTakeLinkServer.numericAddress(raw)
                    let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: sinPtr.pointee.sin_port)) ?? .any
                    if let v4 = IPv4Address(raw) {
                        return (ip, .hostPort(host: .ipv4(v4), port: port))
                    }
                    return (ip, .hostPort(host: .name(ip ?? "0.0.0.0", nil), port: port))
                }
            }
        case AF_INET6:
            return withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6Ptr in
                    var addr = sin6Ptr.pointee.sin6_addr
                    let raw = withUnsafeBytes(of: &addr) { Data($0) }
                    let ip = AfterTakeLinkServer.numericAddress(raw)
                    let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: sin6Ptr.pointee.sin6_port)) ?? .any
                    if let v6 = IPv6Address(raw) {
                        return (ip, .hostPort(host: .ipv6(v6), port: port))
                    }
                    return (ip, .hostPort(host: .name(ip ?? "::", nil), port: port))
                }
            }
        default:
            return (nil, .hostPort(host: .name("unknown", nil), port: .any))
        }
    }
}

/// Non-blocking POSIX client socket managed on `AfterTakeLinkServer.queue`.
final class LinkClientSocket: @unchecked Sendable {
    private struct PendingWrite {
        let data: Data
        var offset: Int
        let closeAfter: Bool
        let completion: (@Sendable (Error?) -> Void)?
    }

    private final class DescriptorCloser: @unchecked Sendable {
        let fd: Int32
        var remainingSources = 0
        var closed = false

        init(fd: Int32) {
            self.fd = fd
        }

        func closeIfReady() {
            guard !closed, remainingSources <= 0 else { return }
            closed = true
            Darwin.close(fd)
        }
    }

    let peerAddress: String?
    let endpoint: NWEndpoint
    var onClosed: (() -> Void)?

    private let fdHolder: DescriptorCloser
    private let queue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var readResumed = false
    private var writeSource: DispatchSourceWrite?
    private var writeResumed = false
    private var isClosed = false
    private var pendingRead: (maxLength: Int, completion: (Data?, Bool, Error?) -> Void)?
    private var writeQueue: [PendingWrite] = []

    init(fd: Int32, peerAddress: String?, endpoint: NWEndpoint, queue: DispatchQueue) {
        self.fdHolder = DescriptorCloser(fd: fd)
        self.peerAddress = peerAddress
        self.endpoint = endpoint
        self.queue = queue
    }

    deinit {
        if let src = readSource {
            readSource = nil
            src.setEventHandler(handler: nil)
            src.cancel()
            if !readResumed {
                readResumed = true
                src.resume()
            }
        }
        if let src = writeSource {
            writeSource = nil
            src.setEventHandler(handler: nil)
            src.cancel()
            if !writeResumed {
                writeResumed = true
                src.resume()
            }
        }
        fdHolder.closeIfReady()
    }

    func receiveLocked(maxLength: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
        guard !isClosed else {
            completion(nil, true, nil)
            return
        }
        pendingRead = (max(1, maxLength), completion)
        ensureReadSourceLocked()
        resumeReadLocked()
    }

    func send(_ data: Data, closeAfter: Bool = false, completion: (@Sendable (Error?) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                completion?(POSIXError(.ECANCELED))
                return
            }
            self.sendLocked(data, closeAfter: closeAfter, completion: completion)
        }
    }

    func sendLocked(_ data: Data, closeAfter: Bool = false, completion: (@Sendable (Error?) -> Void)? = nil) {
        guard !isClosed else {
            completion?(POSIXError(.ECANCELED))
            return
        }
        writeQueue.append(PendingWrite(data: data, offset: 0, closeAfter: closeAfter, completion: completion))
        if writeQueue.count == 1 {
            flushWritesLocked()
        }
    }

    func cancel() {
        queue.async { [weak self] in
            self?.cancelLocked()
        }
    }

    func cancelLocked() {
        guard !isClosed else { return }
        failAllLocked(nil)
    }

    // MARK: - Private (queue only)

    private func ensureReadSourceLocked() {
        guard readSource == nil, !isClosed else { return }
        let src = DispatchSource.makeReadSource(fileDescriptor: fdHolder.fd, queue: queue)
        let holder = fdHolder
        holder.remainingSources += 1
        src.setEventHandler { [weak self] in
            self?.handleReadReadyLocked()
        }
        src.setCancelHandler { [weak self] in
            holder.remainingSources -= 1
            holder.closeIfReady()
            _ = self
        }
        readSource = src
        readResumed = false
    }

    private func ensureWriteSourceLocked() {
        guard writeSource == nil, !isClosed else { return }
        let src = DispatchSource.makeWriteSource(fileDescriptor: fdHolder.fd, queue: queue)
        let holder = fdHolder
        holder.remainingSources += 1
        src.setEventHandler { [weak self] in
            self?.flushWritesLocked()
        }
        src.setCancelHandler { [weak self] in
            holder.remainingSources -= 1
            holder.closeIfReady()
            _ = self
        }
        writeSource = src
        writeResumed = false
    }

    private func resumeReadLocked() {
        if let src = readSource, !readResumed {
            readResumed = true
            src.resume()
        }
    }

    private func suspendReadLocked() {
        if let src = readSource, readResumed {
            readResumed = false
            src.suspend()
        }
    }

    private func resumeWriteLocked() {
        if let src = writeSource, !writeResumed {
            writeResumed = true
            src.resume()
        }
    }

    private func suspendWriteLocked() {
        if let src = writeSource, writeResumed {
            writeResumed = false
            src.suspend()
        }
    }

    private func handleReadReadyLocked() {
        guard !isClosed, let req = pendingRead else {
            suspendReadLocked()
            return
        }
        suspendReadLocked()
        var buf = [UInt8](repeating: 0, count: req.maxLength)
        while true {
            let n = buf.withUnsafeMutableBytes { ptr -> Int in
                Darwin.recv(fdHolder.fd, ptr.baseAddress, req.maxLength, 0)
            }
            if n > 0 {
                pendingRead = nil
                req.completion(Data(buf[0..<n]), false, nil)
                return
            }
            if n == 0 {
                pendingRead = nil
                req.completion(nil, true, nil)
                return
            }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK {
                resumeReadLocked()
                return
            }
            let posixErr = POSIXError(POSIXErrorCode(rawValue: err) ?? .ECONNRESET)
            pendingRead = nil
            req.completion(nil, true, posixErr)
            cancelLocked()
            return
        }
    }

    private func flushWritesLocked() {
        while !isClosed, !writeQueue.isEmpty {
            let offset = writeQueue[0].offset
            let data = writeQueue[0].data
            if offset < data.count {
                let remaining = data.count - offset
                let sent = data.withUnsafeBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.send(fdHolder.fd, base.advanced(by: offset), remaining, 0)
                }
                if sent > 0 {
                    writeQueue[0].offset += sent
                    continue
                }
                if sent == 0 {
                    failAllLocked(POSIXError(.EPIPE))
                    return
                }
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    ensureWriteSourceLocked()
                    resumeWriteLocked()
                    return
                }
                failAllLocked(POSIXError(POSIXErrorCode(rawValue: err) ?? .EPIPE))
                return
            }

            let finished = writeQueue.removeFirst()
            finished.completion?(nil)
            if finished.closeAfter {
                cancelLocked()
                return
            }
        }
        suspendWriteLocked()
    }

    private func failAllLocked(_ error: Error?) {
        guard !isClosed else { return }
        isClosed = true

        let readHandler = pendingRead?.completion
        pendingRead = nil
        let queuedWrites = writeQueue
        writeQueue.removeAll()

        if let src = readSource {
            readSource = nil
            src.setEventHandler(handler: nil)
            src.cancel()
            if !readResumed {
                readResumed = true
                src.resume()
            }
        }
        if let src = writeSource {
            writeSource = nil
            src.setEventHandler(handler: nil)
            src.cancel()
            if !writeResumed {
                writeResumed = true
                src.resume()
            }
        }
        fdHolder.closeIfReady()

        let closedCallback = onClosed
        onClosed = nil

        if let readHandler {
            readHandler(nil, true, error)
        }
        let writeErr = error ?? POSIXError(.ECANCELED)
        for item in queuedWrites {
            item.completion?(writeErr)
        }
        closedCallback?()
    }
}
