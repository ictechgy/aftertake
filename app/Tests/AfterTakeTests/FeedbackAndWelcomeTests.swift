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

    func testValidationAndDiagnosticsToggle() throws {
        XCTAssertFalse(FeedbackClient.validate(message: "   1234  ", contact: ""))
        XCTAssertTrue(FeedbackClient.validate(message: "12345", contact: ""))
        XCTAssertFalse(FeedbackClient.validate(message: String(repeating: "a", count: 4001), contact: ""))
        XCTAssertFalse(FeedbackClient.validate(message: "hello\0world", contact: ""))
        XCTAssertFalse(FeedbackClient.validate(message: "valid message", contact: String(repeating: "x", count: 201)))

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
            showingFirstLaunchLanguage: true, alreadySeen: false, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldArm(
            showingFirstLaunchLanguage: false, alreadySeen: false, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldArm(
            showingFirstLaunchLanguage: true, alreadySeen: true, isDebugRun: false, isRunningTests: false, isScriptedRun: false
        ))
        XCTAssertFalse(WelcomeThankYouPolicy.shouldArm(
            showingFirstLaunchLanguage: true, alreadySeen: false, isDebugRun: false, isRunningTests: true, isScriptedRun: false
        ))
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
}
