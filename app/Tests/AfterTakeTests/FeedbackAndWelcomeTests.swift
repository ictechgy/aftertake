import Darwin
import Foundation
import XCTest
@testable import AfterTake

private final class MockFeedbackURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            if (300...399).contains(response.statusCode),
               let loc = response.value(forHTTPHeaderField: "Location"),
               let redirectURL = URL(string: loc) {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectURL), redirectResponse: response)
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Minimal one-shot IPv4 loopback HTTP server to inspect raw headers sent by the default URLSession.
private final class LoopbackCaptureServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private var capturedRaw = ""
    private let done = DispatchSemaphore(value: 0)

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 1) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        listenFD = fd
        port = UInt16(bigEndian: bound.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            defer { self.done.signal() }
            let clientFD = accept(self.listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { close(clientFD) }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            var expectedBody = 0
            var headerEnd: Int? = nil
            while true {
                let n = recv(clientFD, &buf, buf.count, 0)
                if n <= 0 { break }
                data.append(buf, count: n)
                if headerEnd == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                    headerEnd = range.upperBound
                    let headerStr = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                    for line in headerStr.split(separator: "\r\n") {
                        let lower = line.lowercased()
                        if lower.hasPrefix("content-length:"),
                           let val = Int(lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) {
                            expectedBody = val
                        }
                    }
                }
                if let end = headerEnd, data.count - end >= expectedBody {
                    break
                }
            }
            self.lock.lock()
            self.capturedRaw = String(decoding: data, as: UTF8.self)
            self.lock.unlock()
            let body = #"{"ok":true,"id":"loopback-1"}"#
            let response = "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = response.withCString { send(clientFD, $0, strlen($0), 0) }
        }
    }

    func waitForRequest(timeout: TimeInterval = 5) -> String {
        _ = done.wait(timeout: .now() + timeout)
        lock.lock()
        defer { lock.unlock() }
        return capturedRaw
    }

    deinit {
        close(listenFD)
    }
}

final class FeedbackAndWelcomeTests: XCTestCase {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockFeedbackURLProtocol.self]
        return URLSession(configuration: config)
    }

    override func tearDown() {
        MockFeedbackURLProtocol.handler = nil
        super.tearDown()
    }

    func testEndpointAllowlist() {
        XCTAssertTrue(FeedbackClient.isAllowedEndpoint(FeedbackClient.defaultEndpoint))
        XCTAssertFalse(FeedbackClient.isAllowedEndpoint(URL(string: "http://justd2veloper.com/api/aftertake/feedback")!))
        XCTAssertFalse(FeedbackClient.isAllowedEndpoint(URL(string: "https://example.com/api/aftertake/feedback")!))
        XCTAssertFalse(FeedbackClient.isAllowedEndpoint(URL(string: "https://justd2veloper.com:8443/api/aftertake/feedback")!))
        XCTAssertFalse(FeedbackClient.isAllowedEndpoint(URL(string: "https://user:pass@justd2veloper.com/api/aftertake/feedback")!))
        XCTAssertFalse(FeedbackClient.isAllowedEndpoint(URL(string: "https://justd2veloper.com/other")!))
        XCTAssertFalse(FeedbackClient.isAllowedEndpoint(URL(string: "https://justd2veloper.com/api/aftertake/feedback?x=1")!))
        XCTAssertFalse(FeedbackClient.isAllowedEndpoint(URL(string: "http://127.0.0.1:8787/api/aftertake/feedback")!))
        XCTAssertTrue(FeedbackClient.isAllowedEndpoint(URL(string: "http://127.0.0.1:8787/api/aftertake/feedback")!, allowLoopbackHttp: true))
    }

    func testValidationByteBudgetAndPublicCopy() throws {
        XCTAssertFalse(FeedbackClient.validate(message: "   1234  ", contact: ""))
        XCTAssertTrue(FeedbackClient.validate(message: "12345", contact: ""))
        XCTAssertTrue(FeedbackClient.validate(message: "line1\nline2", contact: ""))
        XCTAssertFalse(FeedbackClient.validate(message: String(repeating: "a", count: 4001), contact: ""))
        XCTAssertFalse(FeedbackClient.validate(message: "hello\0world", contact: ""))
        XCTAssertFalse(FeedbackClient.validate(message: "valid message", contact: String(repeating: "x", count: 201)))
        XCTAssertFalse(FeedbackClient.validate(message: "valid message", contact: "a\rb"))
        XCTAssertFalse(FeedbackClient.validate(message: "valid message", contact: "a\nb"))
        XCTAssertFalse(FeedbackClient.validate(message: "valid message", contact: "a\r\nb"))

        let withDiag = try XCTUnwrap(FeedbackClient.makePayload(
            category: .bug,
            message: "  Button alignment issue  ",
            contact: "  test@example.com  ",
            includeDiagnostics: true,
            infoDictionary: ["CFBundleShortVersionString": "0.2.1", "CFBundleVersion": "12"],
            osVersion: "macOS 15.3.0",
            locale: "ko"
        ))
        XCTAssertEqual(withDiag.schema_version, 1)
        XCTAssertEqual(withDiag.category, "bug")
        XCTAssertEqual(withDiag.message, "Button alignment issue")
        XCTAssertEqual(withDiag.contact, "test@example.com")
        XCTAssertEqual(withDiag.app_version, "0.2.1")
        XCTAssertEqual(withDiag.app_build, "12")
        XCTAssertEqual(withDiag.platform, "mac")
        XCTAssertEqual(withDiag.os_version, "macOS 15.3.0")
        XCTAssertEqual(withDiag.locale, "ko")

        let withoutDiag = try XCTUnwrap(FeedbackClient.makePayload(
            category: .feature,
            message: "Please add presets",
            contact: "   ",
            includeDiagnostics: false,
            infoDictionary: ["CFBundleShortVersionString": "0.2.1", "CFBundleVersion": "12"],
            osVersion: "macOS 15.3.0",
            locale: "en"
        ))
        XCTAssertNil(withoutDiag.contact)
        XCTAssertNil(withoutDiag.app_version)
        XCTAssertNil(withoutDiag.app_build)
        XCTAssertNil(withoutDiag.platform)
        XCTAssertNil(withoutDiag.os_version)
        XCTAssertNil(withoutDiag.locale)

        let maxUnicode = try XCTUnwrap(FeedbackClient.makePayload(
            category: .bug,
            message: String(repeating: "😀", count: 4000),
            contact: String(repeating: "가", count: 200),
            includeDiagnostics: true,
            infoDictionary: ["CFBundleShortVersionString": "0.2.1", "CFBundleVersion": "12"],
            osVersion: "macOS 15.3.0",
            locale: "ko"
        ))
        XCTAssertTrue(FeedbackClient.fitsPayloadBudget(maxUnicode))

        let copied = FeedbackClient.publicCopyText(
            category: .bug,
            message: "Sample bug report",
            includeDiagnostics: true,
            diagnostics: "AfterTake v0.2.1 (build 12) · macOS 15.3.0 · ko"
        )
        XCTAssertTrue(copied.contains("Sample bug report"))
        XCTAssertTrue(copied.contains("AfterTake v0.2.1"))
        XCTAssertFalse(copied.contains("Contact:"))
        XCTAssertFalse(copied.contains("test@example.com"))
    }

    func testDefaultSessionStripsDiagnosticsHeadersAndBody() async throws {
        let server = try LoopbackCaptureServer()
        let url = URL(string: "http://127.0.0.1:\(server.port)/api/aftertake/feedback")!
        let payload = try XCTUnwrap(FeedbackClient.makePayload(
            category: .question,
            message: "Header privacy check",
            contact: "",
            includeDiagnostics: false,
            infoDictionary: ["CFBundleShortVersionString": "9.8.7", "CFBundleVersion": "9876"],
            osVersion: "macOS 99.9.9",
            locale: "ko"
        ))
        let result = await FeedbackClient.submit(payload, to: url, session: nil, allowLoopbackHttp: true)
        XCTAssertEqual(result, .sent(id: "loopback-1"))
        let raw = server.waitForRequest()
        let parts = raw.components(separatedBy: "\r\n\r\n")
        XCTAssertEqual(parts.count, 2)
        let headers = parts[0].lowercased()
        XCTAssertTrue(headers.contains("user-agent: aftertake-feedback"))
        XCTAssertTrue(headers.contains("accept-language: *"))
        XCTAssertFalse(headers.contains("darwin"))
        XCTAssertFalse(headers.contains("cfnetwork"))
        XCTAssertFalse(headers.contains("9876"))
        let body = parts[1]
        for omittedKey in ["\"app_version\"", "\"app_build\"", "\"platform\"", "\"os_version\"", "\"locale\"", "\"contact\""] {
            XCTAssertFalse(body.contains(omittedKey), "unexpected key \(omittedKey) in body")
        }
    }

    func testSubmitResponses() async throws {
        let payload = try XCTUnwrap(FeedbackClient.makePayload(
            category: .question,
            message: "How do I export stems?",
            contact: "",
            includeDiagnostics: true,
            infoDictionary: ["CFBundleShortVersionString": "0.2.1", "CFBundleVersion": "1"],
            osVersion: "macOS 15.3.0",
            locale: "ko"
        ))
        let session = makeMockSession()

        MockFeedbackURLProtocol.handler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
            return (res, Data(#"{"ok":true,"id":"abc-123"}"#.utf8))
        }
        let sent = await FeedbackClient.submit(payload, session: session)
        XCTAssertEqual(sent, .sent(id: "abc-123"))

        MockFeedbackURLProtocol.handler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (res, Data(#"{"ok":false}"#.utf8))
        }
        let fakeOk = await FeedbackClient.submit(payload, session: session)
        XCTAssertEqual(fakeOk, .serverError(status: 200))

        MockFeedbackURLProtocol.handler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 413, httpVersion: nil, headerFields: nil)!
            return (res, Data(#"{"ok":false,"error":"payload_too_large"}"#.utf8))
        }
        let tooLarge = await FeedbackClient.submit(payload, session: session)
        XCTAssertEqual(tooLarge, .payloadTooLarge)

        // Passes the 4,000-scalar validation check, yet JSON-escaped control chars exceed the 24 KiB wire budget.
        let oversizedPayload = FeedbackSubmission(
            schema_version: 1,
            category: "bug",
            message: String(repeating: "\u{0001}", count: 4000),
            contact: String(repeating: "\u{0002}", count: 200),
            app_version: nil,
            app_build: nil,
            platform: nil,
            os_version: nil,
            locale: nil
        )
        var oversizedCalls = 0
        MockFeedbackURLProtocol.handler = { _ in
            oversizedCalls += 1
            XCTFail("oversized payload must be rejected before sending")
            throw URLError(.cancelled)
        }
        let preflightTooLarge = await FeedbackClient.submit(oversizedPayload, session: session)
        XCTAssertEqual(preflightTooLarge, .payloadTooLarge)
        XCTAssertEqual(oversizedCalls, 0)

        MockFeedbackURLProtocol.handler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
            return (res, Data(#"{"ok":false,"error":"rate_limited"}"#.utf8))
        }
        let limited = await FeedbackClient.submit(payload, session: session)
        XCTAssertEqual(limited, .rateLimited)

        MockFeedbackURLProtocol.handler = { req in
            let res = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (res, Data(#"{"ok":false,"error":"storage_unavailable"}"#.utf8))
        }
        let down = await FeedbackClient.submit(payload, session: session)
        XCTAssertEqual(down, .serverError(status: 503))

        MockFeedbackURLProtocol.handler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        let offline = await FeedbackClient.submit(payload, session: session)
        XCTAssertEqual(offline, .networkError)

        let rejected = await FeedbackClient.submit(payload, to: URL(string: "https://evil.example/api")!, session: session)
        XCTAssertEqual(rejected, .rejectedEndpoint)
    }

    func testWelcomeThankYouPolicyAndModalState() {
        XCTAssertTrue(WelcomeThankYouPolicy.shouldArm(
            showingFirstLaunchLanguage: true, hasPriorReleaseNotesVersion: false, alreadySeen: false, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldArm(
            showingFirstLaunchLanguage: true, hasPriorReleaseNotesVersion: true, alreadySeen: false, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldArm(
            showingFirstLaunchLanguage: false, hasPriorReleaseNotesVersion: false, alreadySeen: false, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldArm(
            showingFirstLaunchLanguage: true, hasPriorReleaseNotesVersion: false, alreadySeen: true, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldArm(
            showingFirstLaunchLanguage: true, hasPriorReleaseNotesVersion: false, alreadySeen: false, isDebugRun: false, isRunningTests: true, isScriptedRun: false
        ))
        // Already-armed fresh install survives language-change relaunch and still fires once.
        XCTAssertTrue(WelcomeThankYouPolicy.shouldPresentAfterLibraryTour(
            pending: true, alreadySeen: false, isReplay: false, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldPresentAfterLibraryTour(
            pending: true, alreadySeen: false, isReplay: true, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldPresentAfterLibraryTour(
            pending: false, alreadySeen: false, isReplay: false, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldPresentAfterLibraryTour(
            pending: true, alreadySeen: false, isReplay: false, isDebugRun: true, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldPresentAfterLibraryTour(
            pending: true, alreadySeen: false, isReplay: false, isDebugRun: false, isRunningTests: false, isScriptedRun: true
        ))
    }

    @MainActor
    func testAppModelCountsFeedbackAndWelcomeAsOpenModals() {
        let model = AppModel()
        XCTAssertFalse(model.anyModalOrAlertOpen)
        model.showFeedbackSheet = true
        XCTAssertTrue(model.anyModalOrAlertOpen)
        model.showFeedbackSheet = false
        model.showWelcomeThankYouAlert = true
        XCTAssertTrue(model.anyModalOrAlertOpen)
        model.showWelcomeThankYouAlert = false
        XCTAssertFalse(model.anyModalOrAlertOpen)
    }

    func testFeedbackTipPolicy() {
        XCTAssertTrue(FeedbackTipPolicy.shouldShow(
            alreadySeen: false, anyModalOrAlertOpen: false, keyCapturingOverlayOpen: false,
            isDropTargeted: false, pendingInitialTourOrWelcome: false,
            isDebugRun: false, isRunningTests: false, isScriptedRun: false, skipOnboardingEnv: false
        ))
        XCTAssertFalse(FeedbackTipPolicy.shouldShow(
            alreadySeen: true, anyModalOrAlertOpen: false, keyCapturingOverlayOpen: false,
            isDropTargeted: false, pendingInitialTourOrWelcome: false,
            isDebugRun: false, isRunningTests: false, isScriptedRun: false, skipOnboardingEnv: false
        ))
        XCTAssertFalse(FeedbackTipPolicy.shouldShow(
            alreadySeen: false, anyModalOrAlertOpen: true, keyCapturingOverlayOpen: false,
            isDropTargeted: false, pendingInitialTourOrWelcome: false,
            isDebugRun: false, isRunningTests: false, isScriptedRun: false, skipOnboardingEnv: false
        ))
        XCTAssertFalse(FeedbackTipPolicy.shouldShow(
            alreadySeen: false, anyModalOrAlertOpen: false, keyCapturingOverlayOpen: true,
            isDropTargeted: false, pendingInitialTourOrWelcome: false,
            isDebugRun: false, isRunningTests: false, isScriptedRun: false, skipOnboardingEnv: false
        ))
        XCTAssertFalse(FeedbackTipPolicy.shouldShow(
            alreadySeen: false, anyModalOrAlertOpen: false, keyCapturingOverlayOpen: false,
            isDropTargeted: true, pendingInitialTourOrWelcome: false,
            isDebugRun: false, isRunningTests: false, isScriptedRun: false, skipOnboardingEnv: false
        ))
        XCTAssertFalse(FeedbackTipPolicy.shouldShow(
            alreadySeen: false, anyModalOrAlertOpen: false, keyCapturingOverlayOpen: false,
            isDropTargeted: false, pendingInitialTourOrWelcome: true,
            isDebugRun: false, isRunningTests: false, isScriptedRun: false, skipOnboardingEnv: false
        ))
        XCTAssertFalse(FeedbackTipPolicy.shouldShow(
            alreadySeen: false, anyModalOrAlertOpen: false, keyCapturingOverlayOpen: false,
            isDropTargeted: false, pendingInitialTourOrWelcome: false,
            isDebugRun: true, isRunningTests: false, isScriptedRun: false, skipOnboardingEnv: false
        ))
        XCTAssertFalse(FeedbackTipPolicy.shouldShow(
            alreadySeen: false, anyModalOrAlertOpen: false, keyCapturingOverlayOpen: false,
            isDropTargeted: false, pendingInitialTourOrWelcome: false,
            isDebugRun: false, isRunningTests: true, isScriptedRun: false, skipOnboardingEnv: false
        ))
        XCTAssertFalse(FeedbackTipPolicy.shouldShow(
            alreadySeen: false, anyModalOrAlertOpen: false, keyCapturingOverlayOpen: false,
            isDropTargeted: false, pendingInitialTourOrWelcome: false,
            isDebugRun: false, isRunningTests: false, isScriptedRun: true, skipOnboardingEnv: false
        ))
        XCTAssertFalse(FeedbackTipPolicy.shouldShow(
            alreadySeen: false, anyModalOrAlertOpen: false, keyCapturingOverlayOpen: false,
            isDropTargeted: false, pendingInitialTourOrWelcome: false,
            isDebugRun: false, isRunningTests: false, isScriptedRun: false, skipOnboardingEnv: true
        ))
    }
}
