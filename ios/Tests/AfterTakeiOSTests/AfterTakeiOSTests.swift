import AfterTakeCore
import Foundation
import Network
import XCTest
@testable import AfterTakeiOS

@MainActor
final class AfterTakeiOSTests: XCTestCase {
    private var stores: [MobileAppStore] = []
    private var tempServerIDs: [String] = []

    private static let linkDefaultKeys = [
        "afterTakeLink.serverID",
        "afterTakeLink.host",
        "afterTakeLink.port",
        "afterTakeLink.serverName",
        "afterTakeLink.allowLAN",
    ]

    override func setUp() async throws {
        clearLinkDefaults()
    }

    override func tearDown() async throws {
        for store in stores {
            store.unpair()
        }
        stores.removeAll()
        for serverID in tempServerIDs {
            KeychainTokenStore.deleteToken(forServerID: serverID)
        }
        tempServerIDs.removeAll()
        clearLinkDefaults()
    }

    private func clearLinkDefaults() {
        let defaults = UserDefaults.standard
        for key in Self.linkDefaultKeys {
            defaults.removeObject(forKey: key)
        }
        defaults.synchronize()
    }

    private func makeCleanStore() -> MobileAppStore {
        clearLinkDefaults()
        let store = MobileAppStore()
        stores.append(store)
        return store
    }

    func testHandleIncomingURLTailscalePolicy() {
        let store = makeCleanStore()
        let validURL = URL(string: "aftertake-link://pair?host=100.64.0.1&port=48120&pin=123456&name=Studio")!
        store.handleIncomingURL(validURL)
        XCTAssertEqual(store.pendingPairingPayload?.host, "100.64.0.1")
        XCTAssertEqual(store.pendingPairingPayload?.port, 48120)
        XCTAssertEqual(store.pendingPairingPayload?.pin, "123456")
        XCTAssertEqual(store.pendingPairingPayload?.name, "Studio")
        XCTAssertNil(store.pairingError)
        XCTAssertTrue(store.showPairingSheet)

        store.pendingPairingPayload = nil
        store.showPairingSheet = false
        store.pairingError = nil

        let lanURL = URL(string: "aftertake-link://pair?host=192.168.0.10&port=48120&pin=123456&name=LAN")!
        store.handleIncomingURL(lanURL)
        XCTAssertEqual(store.pairingError, MobileAppStore.notTailscaleLinkMessage)
        XCTAssertNil(store.pendingPairingPayload)
        XCTAssertTrue(store.showPairingSheet)

        store.pendingPairingPayload = nil
        store.showPairingSheet = false
        store.pairingError = nil

        let publicURL = URL(string: "aftertake-link://pair?host=8.8.8.8&port=48120&pin=123456&name=Pub")!
        store.handleIncomingURL(publicURL)
        XCTAssertEqual(store.pairingError, MobileAppStore.notTailscaleLinkMessage)
        XCTAssertNil(store.pendingPairingPayload)
        XCTAssertTrue(store.showPairingSheet)
    }

    func testHostPermittedAndTokenMayMove() {
        let store = makeCleanStore()
        XCTAssertFalse(store.allowLAN)

        for host in ["100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::1", "127.0.0.1", "localhost", "::1"] {
            XCTAssertTrue(MobileAppStore.hostPermitted(host, allowLAN: false), host)
            XCTAssertTrue(MobileAppStore.hostPermitted(host, allowLAN: true), host)
            XCTAssertTrue(MobileAppStore.tokenMayMove(to: host), host)
        }

        for lan in ["192.168.1.5", "10.0.0.2", "172.16.0.1"] {
            XCTAssertFalse(MobileAppStore.hostPermitted(lan, allowLAN: false), lan)
            XCTAssertTrue(MobileAppStore.hostPermitted(lan, allowLAN: true), lan)
            XCTAssertFalse(MobileAppStore.tokenMayMove(to: lan), lan)
        }

        for pub in ["8.8.8.8", "example.com"] {
            XCTAssertFalse(MobileAppStore.hostPermitted(pub, allowLAN: false), pub)
            XCTAssertFalse(MobileAppStore.hostPermitted(pub, allowLAN: true), pub)
            XCTAssertFalse(MobileAppStore.tokenMayMove(to: pub), pub)
        }
    }

    func testKeychainTokenStoreRoundTrip() {
        let serverID = "test-ios-keychain-\(UUID().uuidString.lowercased())"
        tempServerIDs.append(serverID)
        KeychainTokenStore.deleteToken(forServerID: serverID)

        XCTAssertTrue(KeychainTokenStore.saveToken("tok-secret-123", forServerID: serverID))
        XCTAssertEqual(KeychainTokenStore.loadToken(forServerID: serverID), "tok-secret-123")

        KeychainTokenStore.deleteToken(forServerID: serverID)
        XCTAssertNil(KeychainTokenStore.loadToken(forServerID: serverID))
    }

    func testUpdateConnectionEndpointRefusesLANWithoutNetwork() async {
        let serverID = "srv-test-lan-\(UUID().uuidString.lowercased())"
        tempServerIDs.append(serverID)
        XCTAssertTrue(KeychainTokenStore.saveToken("tok-offline-abc", forServerID: serverID))

        let defaults = UserDefaults.standard
        defaults.set(serverID, forKey: "afterTakeLink.serverID")
        defaults.set("100.64.0.1", forKey: "afterTakeLink.host")
        defaults.set(48120, forKey: "afterTakeLink.port")
        defaults.set("TestMac", forKey: "afterTakeLink.serverName")
        defaults.set(false, forKey: "afterTakeLink.allowLAN")
        defaults.synchronize()

        let store = MobileAppStore()
        stores.append(store)
        XCTAssertTrue(store.isPaired)

        let moved = await store.updateConnectionEndpoint(host: "192.168.1.50", port: 48120)
        XCTAssertFalse(moved)
        XCTAssertEqual(store.pairingError, MobileAppStore.repairForLANMessage)
        XCTAssertEqual(store.pairedHost, "100.64.0.1")
    }

    func testLinkClientTransportRejectsPublicHostAndParsesHTTP() async throws {
        let v4 = try LinkClient.validateEndpoint(host: "100.64.0.1", port: 48120)
        XCTAssertEqual(v4.cleanHost, "100.64.0.1")
        XCTAssertEqual(v4.hostHeader, "100.64.0.1:48120")

        let v6 = try LinkClient.validateEndpoint(host: "[fd7a:115c:a1e0::1]", port: 48120)
        XCTAssertEqual(v6.cleanHost, "fd7a:115c:a1e0::1")
        XCTAssertEqual(v6.hostHeader, "[fd7a:115c:a1e0::1]:48120")

        for badHost in ["8.8.8.8", "example.com", "100.64.0.1\r\nEvil: 1", "fd7a:115c:a1e0::1\r\n"] {
            XCTAssertThrowsError(try LinkClient.validateEndpoint(host: badHost, port: 48120), badHost)
        }
        XCTAssertThrowsError(try LinkClient.validateEndpoint(host: "100.64.0.1", port: 0))
        XCTAssertThrowsError(try LinkClient.validateEndpoint(host: "100.64.0.1", port: 70_000))

        // Transport-level allowLAN policy blocks private LAN hosts unless explicitly enabled.
        XCTAssertThrowsError(try LinkClient.validateEndpoint(host: "192.168.1.5", port: 48120))
        let lanAllowed = try LinkClient.validateEndpoint(host: "192.168.1.5", port: 48120, allowLAN: true)
        XCTAssertEqual(lanAllowed.cleanHost, "192.168.1.5")
        XCTAssertEqual(try LinkClient.validateEndpoint(host: "127.0.0.1", port: 48120).cleanHost, "127.0.0.1")

        let client = LinkClient()
        XCTAssertFalse(client.allowLAN)
        do {
            _ = try await client.fetchInfo(host: "192.168.1.5", port: 48120)
            XCTFail("Expected LinkClientError.invalidURL for LAN host while allowLAN is false")
        } catch LinkClientError.invalidURL {}
        do {
            _ = try await client.fetchInfo(host: "8.8.8.8", port: 48120)
            XCTFail("Expected LinkClientError.invalidURL")
        } catch LinkClientError.invalidURL {}

        XCTAssertNil(try LinkClient.parseResponseHead(from: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n".utf8)))

        let validRaw = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}".utf8)
        let parsed = try XCTUnwrap(try LinkClient.parseResponseHead(from: validRaw))
        XCTAssertEqual(parsed.head.statusCode, 200)
        XCTAssertEqual(parsed.head.contentLength, 2)
        XCTAssertEqual(parsed.head.headers["content-type"], "application/json")
        XCTAssertEqual(parsed.bodyPrefix, Data("{}".utf8))

        XCTAssertThrowsError(try LinkClient.parseResponseHead(from: Data("NOTHTTP 200 OK\r\n\r\n".utf8)))
        XCTAssertThrowsError(try LinkClient.parseResponseHead(from: Data(repeating: 0x41, count: (64 * 1024) + 1)))
    }

    func testLiveTailscaleLinkEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["AFTERTAKE_LIVE_LINK_HOST"], !host.isEmpty else {
            throw XCTSkip("Set AFTERTAKE_LIVE_LINK_HOST to run live Tailscale integration test")
        }
        let port = try XCTUnwrap(env["AFTERTAKE_LIVE_LINK_PORT"].flatMap(Int.init), "AFTERTAKE_LIVE_LINK_PORT required")
        let pin = try XCTUnwrap(env["AFTERTAKE_LIVE_LINK_PIN"], "AFTERTAKE_LIVE_LINK_PIN required")
        let slug = try XCTUnwrap(env["AFTERTAKE_LIVE_LINK_SLUG"], "AFTERTAKE_LIVE_LINK_SLUG required")
        let altHost = env["AFTERTAKE_LIVE_LINK_ALT_HOST"]
        let altPort = env["AFTERTAKE_LIVE_LINK_ALT_PORT"].flatMap(Int.init)
        let wrongPort = env["AFTERTAKE_LIVE_LINK_WRONG_SERVER_PORT"].flatMap(Int.init)
        let marksPath = env["AFTERTAKE_LIVE_LINK_MARKS_PATH"]

        // 1. Verify plain HTTP /api/v1/info reaches Tailscale host cleanly from iOS runtime.
        let client = LinkClient()
        let info = try await client.fetchInfo(host: host, port: port)
        XCTAssertFalse((info.server_id ?? "").isEmpty, "server_id must be present in /api/v1/info")

        // 2. Pair through incoming pairing URI + PIN.
        let store = makeCleanStore()
        let pairURL = try XCTUnwrap(URL(string: "aftertake-link://pair?host=\(host)&port=\(port)&pin=\(pin)&name=QA"))
        store.handleIncomingURL(pairURL)
        XCTAssertNil(store.pairingError)
        XCTAssertEqual(store.pendingPairingPayload?.host, host)
        XCTAssertTrue(store.showPairingSheet)

        let paired = await store.pair(host: host, port: port, pin: pin)
        XCTAssertTrue(paired, store.pairingError ?? "pair failed")
        XCTAssertTrue(store.isPaired)
        XCTAssertTrue(store.isOnline)
        XCTAssertEqual(store.pairedHost, host)
        XCTAssertTrue(store.projects.contains(where: { $0.slug == slug }), "Projects list missing \(slug)")
        let serverID = store.pairedServerID
        tempServerIDs.append(serverID)
        let token = try XCTUnwrap(KeychainTokenStore.loadToken(forServerID: serverID))

        // 3. Load project state and download/decode original audio into slot 0.
        await store.loadProject(slug: slug)
        let audioDeadline = Date().addingTimeInterval(10)
        while Date() < audioDeadline && (store.projectState == nil || !store.loadedAssetIDs.contains("original")) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNotNil(store.projectState)
        XCTAssertTrue(store.loadedAssetIDs.contains("original"), "Original asset did not finish loading")
        XCTAssertTrue(store.isOnline, "SSE should stay online after loading project")

        // 4. Add an iOS mark and verify op flush + server state + marks.json on disk.
        let noteText = "ios-tailscale-qa"
        store.markLyricRange(start: 1.0, end: 2.5, kind: .noise, note: noteText)
        let opDeadline = Date().addingTimeInterval(10)
        while Date() < opDeadline && !(store.pendingOpsBySlug[slug] ?? []).isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue((store.pendingOpsBySlug[slug] ?? []).isEmpty, "Pending ops did not flush within 10s")
        XCTAssertTrue(store.isOnline, "SSE should stay online after flushing ops")

        let verifiedState = try await client.fetchState(host: host, port: port, token: token, slug: slug)
        XCTAssertTrue(verifiedState.marks.contains(where: { $0.note == noteText && $0.source == "ios" }),
                      "Server state did not persist iOS mark")

        if let marksPath, !marksPath.isEmpty, FileManager.default.isReadableFile(atPath: marksPath) {
            let data = try Data(contentsOf: URL(fileURLWithPath: marksPath))
            let file = try JSONDecoder().decode(MarksFile.self, from: data)
            XCTAssertTrue(file.marks.contains(where: { $0.note == noteText && $0.source == "ios" }),
                          "marks.json on disk did not contain persisted iOS mark")
        }

        // 5. Verify endpoint migration policy (refuse LAN, refuse mismatched server_id, rotate Tailscale <-> 127.0.0.1).
        let lanMoved = await store.updateConnectionEndpoint(host: "192.168.1.99", port: port)
        XCTAssertFalse(lanMoved)
        XCTAssertEqual(store.pairingError, MobileAppStore.repairForLANMessage)
        XCTAssertEqual(store.pairedHost, host)

        if let wrongPort {
            let wrongMoved = await store.updateConnectionEndpoint(host: "127.0.0.1", port: wrongPort)
            XCTAssertFalse(wrongMoved)
            XCTAssertEqual(store.pairingError, MobileAppStore.differentMacMessage)
            XCTAssertEqual(store.pairedHost, host)
        }

        if let altHost, !altHost.isEmpty, let altPort {
            let movedAlt = await store.updateConnectionEndpoint(host: altHost, port: altPort)
            XCTAssertTrue(movedAlt, store.pairingError ?? "Failed to move endpoint to altHost")
            XCTAssertEqual(store.pairedHost, altHost)
            XCTAssertEqual(store.pairedPort, altPort)
            let altState = try await client.fetchState(host: altHost, port: altPort, token: token, slug: slug)
            XCTAssertTrue(altState.marks.contains(where: { $0.note == noteText }))

            let movedBack = await store.updateConnectionEndpoint(host: host, port: port)
            XCTAssertTrue(movedBack, store.pairingError ?? "Failed to rotate back to Tailscale host")
            XCTAssertEqual(store.pairedHost, host)
            XCTAssertEqual(store.pairedPort, port)
        }

        // 6. Unpair cleanly and verify token removal.
        store.unpair()
        XCTAssertFalse(store.isPaired)
        XCTAssertFalse(store.isOnline)
        XCTAssertNil(KeychainTokenStore.loadToken(forServerID: serverID))
    }

    func testPendingOpsProtectsUnreadablePrimaryWithJournalMergesOnRecoveryAndPropagatesWriteFailure() async throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("ios-p04-\(UUID().uuidString.lowercased())", isDirectory: true)
        let supportRoot = tmpRoot.appendingPathComponent("support", isDirectory: true)
        let cacheRoot = tmpRoot.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: supportRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let serverID = "srv-p04-\(UUID().uuidString.lowercased())"
        tempServerIDs.append(serverID)
        XCTAssertTrue(KeychainTokenStore.saveToken("tok-p04", forServerID: serverID))

        let defaults = UserDefaults.standard
        defaults.set(serverID, forKey: "afterTakeLink.serverID")
        defaults.set("127.0.0.1", forKey: "afterTakeLink.host")
        defaults.set(1, forKey: "afterTakeLink.port")
        defaults.set("RecoveryMac", forKey: "afterTakeLink.serverName")
        defaults.set(false, forKey: "afterTakeLink.allowLAN")
        defaults.synchronize()

        let serverDir = supportRoot.appendingPathComponent(serverID, isDirectory: true)
        let songDir = serverDir.appendingPathComponent(MobileAppStore.slugDirectoryName(serverID: serverID, slug: "song-a"), isDirectory: true)
        try fm.createDirectory(at: songDir, withIntermediateDirectories: true)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: serverDir.path) }

        let stateJSON = #"""
        {"schema_version":1,"revision":"r1","project":{"schema_version":1,"title":"Song A","slug":"song-a","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":10.0},"lyrics_offset":0,"marks":[],"candidates":[],"assets":[]}
        """#
        try Data(stateJSON.utf8).write(to: songDir.appendingPathComponent("state.json"), options: .atomic)

        let primaryURL = serverDir.appendingPathComponent("pending_ops.json")
        let journalURL = serverDir.appendingPathComponent("pending_ops.recovery.json")
        let corruptBytes = Data("{corrupt json".utf8)
        try corruptBytes.write(to: primaryURL, options: .atomic)

        // 1. Corrupt primary blocks overwrite and spills new edits into pending_ops.recovery.json
        let store = MobileAppStore(appSupportRoot: supportRoot, cacheRoot: cacheRoot)
        stores.append(store)
        XCTAssertTrue(store.pendingOpsRecoveryBlocked)
        await store.loadProject(slug: "song-a")
        XCTAssertNotNil(store.projectState)

        store.quickMarkHere(note: "while-blocked")
        XCTAssertEqual(try Data(contentsOf: primaryURL), corruptBytes)
        XCTAssertTrue(fm.fileExists(atPath: journalURL.path))
        let journalDict = try JSONDecoder().decode([String: [LinkOp]].self, from: Data(contentsOf: journalURL))
        XCTAssertEqual(journalDict["song-a"]?.map(\.note), ["while-blocked"])
        XCTAssertEqual(store.pendingOpsBySlug["song-a"]?.map(\.note), ["while-blocked"])

        // 2. Restore readable primary: next edit merges primary + journal + new op by op_id and clears block
        let olderSongA = LinkOp(op_id: "op-old-a", type: .addMark, mark_id: "m-old-a", start: 0.5, end: 0.5, kind: .noise, note: "older-a")
        let olderOther = LinkOp(op_id: "op-other", type: .addMark, mark_id: "m-other", start: 1.0, end: 1.0, kind: .noise, note: "other-song")
        let restoredPrimaryData = try JSONEncoder().encode(["song-a": [olderSongA], "other-song": [olderOther]])
        try restoredPrimaryData.write(to: primaryURL, options: .atomic)

        store.markLyricRange(start: 2.0, end: 3.0, kind: .noise, note: "triggers-merge")
        XCTAssertFalse(store.pendingOpsRecoveryBlocked)
        XCTAssertFalse(fm.fileExists(atPath: journalURL.path))
        let merged = try JSONDecoder().decode([String: [LinkOp]].self, from: Data(contentsOf: primaryURL))
        XCTAssertEqual(merged["other-song"]?.map(\.op_id), ["op-other"])
        XCTAssertEqual(merged["song-a"]?.compactMap(\.note), ["older-a", "while-blocked", "triggers-merge"])

        // 3. Journal left on disk alongside readable primary is merged + removed cleanly on store launch
        let extraJournalOp = LinkOp(op_id: "op-journal-extra", type: .triggerMaster)
        let dupJournalOp = olderSongA
        try JSONEncoder().encode(["song-a": [dupJournalOp, extraJournalOp]]).write(to: journalURL, options: .atomic)
        let restarted = MobileAppStore(appSupportRoot: supportRoot, cacheRoot: cacheRoot)
        stores.append(restarted)
        XCTAssertFalse(restarted.pendingOpsRecoveryBlocked)
        XCTAssertFalse(fm.fileExists(atPath: journalURL.path))
        XCTAssertEqual(restarted.pendingOpsBySlug["song-a"]?.filter { $0.op_id == "op-old-a" }.count, 1)
        XCTAssertTrue(restarted.pendingOpsBySlug["song-a"]?.contains(where: { $0.op_id == "op-journal-extra" }) == true)

        // 4. Write failure on enqueueAndApply does not advance selection or show success toast
        let beforeSel = restarted.selectedMarkID
        let beforeOpsCount = restarted.pendingOpsBySlug["song-a"]?.count ?? 0
        await restarted.loadProject(slug: "song-a")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: serverDir.path)
        restarted.quickMarkHere(note: "cannot-write")
        XCTAssertEqual(restarted.selectedMarkID, beforeSel)
        XCTAssertEqual(restarted.pendingOpsBySlug["song-a"]?.count, beforeOpsCount)
        XCTAssertEqual(restarted.toastMessage, "기기에 변경을 저장하지 못했어요")

        restarted.triggerMaster()
        XCTAssertEqual(restarted.toastMessage, "기기에 변경을 저장하지 못했어요")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: serverDir.path)
    }

    func testSlugCacheDirectoriesDoNotCollideAndVerifySlugOwner() async throws {
        XCTAssertNotEqual(
            MobileAppStore.slugDirectoryName(serverID: "srv-1", slug: "mix.1"),
            MobileAppStore.slugDirectoryName(serverID: "srv-1", slug: "mix_1")
        )
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("ios-c4-\(UUID().uuidString.lowercased())", isDirectory: true)
        let supportRoot = tmpRoot.appendingPathComponent("support", isDirectory: true)
        let cacheRoot = tmpRoot.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: supportRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let serverID = "srv-c4-\(UUID().uuidString.lowercased())"
        tempServerIDs.append(serverID)
        XCTAssertTrue(KeychainTokenStore.saveToken("tok-c4", forServerID: serverID))

        let defaults = UserDefaults.standard
        defaults.set(serverID, forKey: "afterTakeLink.serverID")
        defaults.set("127.0.0.1", forKey: "afterTakeLink.host")
        defaults.set(1, forKey: "afterTakeLink.port")
        defaults.set("CacheMac", forKey: "afterTakeLink.serverName")
        defaults.set(false, forKey: "afterTakeLink.allowLAN")
        defaults.synchronize()

        let serverDir = supportRoot.appendingPathComponent(serverID, isDirectory: true)
        let writeState = { (slug: String, title: String, encodedSlug: String) throws in
            let dir = serverDir.appendingPathComponent(MobileAppStore.slugDirectoryName(serverID: serverID, slug: slug), isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let stateJSON = #"""
            {"schema_version":1,"revision":"r-\#(encodedSlug)","project":{"schema_version":1,"title":"\#(title)","slug":"\#(encodedSlug)","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":10.0},"lyrics_offset":0,"marks":[],"candidates":[],"assets":[]}
            """#
            try Data(stateJSON.utf8).write(to: dir.appendingPathComponent("state.json"), options: .atomic)
            let token = "\(serverID.utf8.count):\(serverID)|\(slug.utf8.count):\(slug)"
            try Data(token.utf8).write(to: dir.appendingPathComponent(".cache_owner"), options: .atomic)
        }
        try writeState("mix.1", "Dot Title", "mix.1")
        try writeState("mix_1", "Underscore Title", "mix_1")
        try writeState("bad-slug", "Wrong State", "different-slug")

        let store = MobileAppStore(appSupportRoot: supportRoot, cacheRoot: cacheRoot)
        stores.append(store)

        await store.loadProject(slug: "mix.1")
        XCTAssertEqual(store.projectState?.project.title, "Dot Title")

        await store.loadProject(slug: "mix_1")
        XCTAssertEqual(store.projectState?.project.title, "Underscore Title")

        // Mismatched project.slug in cached state.json must be rejected offline.
        await store.loadProject(slug: "bad-slug")
        XCTAssertNil(store.projectState)
    }

    func testRetryableRejectionsStayQueuedWhilePermanentRejectionsAreDropped() async throws {
        XCTAssertTrue(MobileAppStore.isRetryableRejectionReason("receipts_unreadable"))
        XCTAssertTrue(MobileAppStore.isRetryableRejectionReason("marks_unreadable"))
        XCTAssertTrue(MobileAppStore.isRetryableRejectionReason("settings_unreadable"))
        XCTAssertTrue(MobileAppStore.isRetryableRejectionReason("busy"))
        XCTAssertTrue(MobileAppStore.isRetryableRejectionReason("project_not_open"))
        XCTAssertTrue(MobileAppStore.isRetryableRejectionReason("save_failed"))
        XCTAssertFalse(MobileAppStore.isRetryableRejectionReason("mark_not_found"))
        XCTAssertFalse(MobileAppStore.isRetryableRejectionReason("candidate_chosen"))
        XCTAssertFalse(MobileAppStore.isRetryableRejectionReason(nil))

        final class MockLinkServer: @unchecked Sendable {
            private let queue = DispatchQueue(label: "test.ios.mock.link")
            private let lock = NSLock()
            private let listener: NWListener
            private let serverID: String
            private(set) var port: Int = 0
            private var allowDrain = false
            private var canonicalAdded = false
            private var sseConnections: [NWConnection] = []
            var opsRequests: [LinkOpBatchRequest] = []
            private var stateProvider: (Bool) -> String
            private var responder: (Bool, LinkOpBatchRequest) -> LinkOpBatchResponse

            init(serverID: String, stateProvider: @escaping (Bool) -> String,
                 responder: @escaping (Bool, LinkOpBatchRequest) -> LinkOpBatchResponse) throws {
                self.serverID = serverID
                self.stateProvider = stateProvider
                self.responder = responder
                self.listener = try NWListener(using: .tcp, on: .any)
            }

            func start() async throws -> Int {
                try await withCheckedThrowingContinuation { cont in
                    let resumeLock = NSLock()
                    var resumed = false
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        if case .ready = state, let p = self.listener.port?.rawValue {
                            let shouldResume = resumeLock.withLock {
                                guard !resumed else { return false }
                                resumed = true
                                return true
                            }
                            if shouldResume {
                                self.lock.withLock { self.port = Int(p) }
                                cont.resume(returning: Int(p))
                            }
                        } else if case .failed(let err) = state {
                            let shouldResume = resumeLock.withLock {
                                guard !resumed else { return false }
                                resumed = true
                                return true
                            }
                            if shouldResume { cont.resume(throwing: err) }
                        }
                    }
                    listener.newConnectionHandler = { [weak self] conn in
                        self?.handle(conn)
                    }
                    listener.start(queue: queue)
                }
            }

            func stop() {
                listener.cancel()
                let conns = lock.withLock {
                    let c = sseConnections
                    sseConnections.removeAll()
                    return c
                }
                for c in conns { c.cancel() }
            }

            func setAllowDrain(_ value: Bool) {
                lock.withLock { allowDrain = value }
            }

            func requestCount() -> Int {
                lock.withLock { opsRequests.count }
            }

            func lastOpsRequest() -> LinkOpBatchRequest? {
                lock.withLock { opsRequests.last }
            }

            private func handle(_ conn: NWConnection) {
                conn.start(queue: queue)
                readRequest(conn, buffer: Data())
            }

            private func readRequest(_ conn: NWConnection, buffer: Data) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
                    guard let self else { conn.cancel(); return }
                    var acc = buffer
                    if let data { acc.append(data) }
                    let delim = Data("\r\n\r\n".utf8)
                    guard let range = acc.range(of: delim) else {
                        if isComplete { conn.cancel() } else { self.readRequest(conn, buffer: acc) }
                        return
                    }
                    let headText = String(data: acc[..<range.lowerBound], encoding: .utf8) ?? ""
                    let lines = headText.components(separatedBy: "\r\n")
                    let reqParts = (lines.first ?? "").split(separator: " ")
                    let method = reqParts.first.map(String.init) ?? "GET"
                    let path = reqParts.dropFirst().first.map(String.init) ?? "/"
                    var contentLen = 0
                    for line in lines.dropFirst() {
                        if let idx = line.firstIndex(of: ":") {
                            let name = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                            if name == "content-length", let n = Int(line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)) {
                                contentLen = n
                            }
                        }
                    }
                    let bodyStart = range.upperBound
                    if acc.count - bodyStart < contentLen && !isComplete {
                        self.readRequest(conn, buffer: acc)
                        return
                    }
                    let body = Data(acc[bodyStart..<min(acc.count, bodyStart + contentLen)])
                    self.respond(conn, method: method, path: path, body: body)
                }
            }

            private func respond(_ conn: NWConnection, method: String, path: String, body: Data) {
                if path == "/api/v1/events" {
                    lock.withLock { sseConnections.append(conn) }
                    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\r\n: keepalive\n\n"
                    conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
                    return
                }
                let payload: Data
                if path == "/api/v1/info" {
                    let currentPort = lock.withLock { port }
                    payload = Data(#"{"schema_version":1,"server_id":"\#(serverID)","server_name":"MockMac","app_version":"0.1.0","port":\#(currentPort),"requires_pairing":true}"#.utf8)
                } else if path == "/api/v1/projects" {
                    payload = Data(#"[{"slug":"song-a","title":"Song A","kind":"song","duration":10.0,"marks_count":1,"resolved_count":0,"has_master":false,"open_on_mac":true}]"#.utf8)
                } else if path == "/api/v1/projects/song-a/state" {
                    let isCanonical = lock.withLock { canonicalAdded }
                    payload = Data(stateProvider(isCanonical).utf8)
                } else if method == "POST", path == "/api/v1/projects/song-a/ops",
                          let batch = try? JSONDecoder().decode(LinkOpBatchRequest.self, from: body) {
                    let drain: Bool = lock.withLock {
                        opsRequests.append(batch)
                        if batch.ops.contains(where: { $0.op_id == "op-add" }) {
                            canonicalAdded = true
                        }
                        return allowDrain
                    }
                    let resp = responder(drain, batch)
                    payload = (try? JSONEncoder().encode(resp)) ?? Data("{}".utf8)
                } else {
                    payload = Data("{}".utf8)
                }
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
                var wire = Data(head.utf8)
                wire.append(payload)
                conn.send(content: wire, completion: .contentProcessed { _ in conn.cancel() })
            }
        }

        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("ios-c2-\(UUID().uuidString.lowercased())", isDirectory: true)
        let supportRoot = tmpRoot.appendingPathComponent("support", isDirectory: true)
        let cacheRoot = tmpRoot.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: supportRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let serverID = "srv-c2-\(UUID().uuidString.lowercased())"
        tempServerIDs.append(serverID)
        XCTAssertTrue(KeychainTokenStore.saveToken("tok-c2", forServerID: serverID))

        let makeStateJSON: @Sendable (String) -> String = { markID in
            #"""
            {"schema_version":1,"revision":"r-\#(markID)","project":{"schema_version":1,"title":"Song A","slug":"song-a","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":10.0},"lyrics_offset":0,"marks":[{"id":"\#(markID)","start":1.0,"end":1.5,"kind":"noise","note":"draft","amount":"normal","keep":["melody","timing"],"status":"open","created":"2026-12-17T00:00:00Z","updated":"2026-12-17T00:00:00Z"}],"candidates":[],"assets":[]}
            """#
        }
        let stateJSON = makeStateJSON("prov-1")
        let mock = try MockLinkServer(
            serverID: serverID,
            stateProvider: { isCanonical in makeStateJSON(isCanonical ? "canon-1" : "prov-1") },
            responder: { drain, batch in
                if !drain {
                    return LinkOpBatchResponse(
                        receipts: batch.ops.map { op in
                            switch op.op_id {
                            case "op-add":
                                return LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: "canon-1")
                            case "op-upd":
                                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "marks_unreadable")
                            case "op-del":
                                return LinkOpReceipt(op_id: op.op_id, status: "rejected", mark_id: op.mark_id, reason: "mark_not_found")
                            default:
                                return LinkOpReceipt(op_id: op.op_id, status: "rejected", reason: "mark_not_found")
                            }
                        },
                        revision: "r-canon-1"
                    )
                }
                return LinkOpBatchResponse(
                    receipts: batch.ops.map { LinkOpReceipt(op_id: $0.op_id, status: "applied", mark_id: $0.mark_id) },
                    revision: "r3"
                )
            }
        )
        let port = try await mock.start()
        defer { mock.stop() }

        let defaults = UserDefaults.standard
        defaults.set(serverID, forKey: "afterTakeLink.serverID")
        defaults.set("127.0.0.1", forKey: "afterTakeLink.host")
        defaults.set(1, forKey: "afterTakeLink.port")
        defaults.set("MockMac", forKey: "afterTakeLink.serverName")
        defaults.set(false, forKey: "afterTakeLink.allowLAN")
        defaults.synchronize()

        let serverDir = supportRoot.appendingPathComponent(serverID, isDirectory: true)
        let songDir = serverDir.appendingPathComponent(MobileAppStore.slugDirectoryName(serverID: serverID, slug: "song-a"), isDirectory: true)
        try fm.createDirectory(at: songDir, withIntermediateDirectories: true)
        try Data(stateJSON.utf8).write(to: songDir.appendingPathComponent("state.json"), options: .atomic)
        let owner = "\(serverID.utf8.count):\(serverID)|6:song-a"
        try Data(owner.utf8).write(to: songDir.appendingPathComponent(".cache_owner"), options: .atomic)

        let queuedOps = [
            LinkOp(op_id: "op-add", type: .addMark, mark_id: "prov-1", start: 1.0, end: 1.5, kind: .noise, note: "draft"),
            LinkOp(op_id: "op-upd", type: .updateMark, mark_id: "prov-1", note: "retry-edit"),
            LinkOp(op_id: "op-del", type: .deleteMark, mark_id: "missing-id"),
        ]
        try JSONEncoder().encode(["song-a": queuedOps]).write(to: serverDir.appendingPathComponent("pending_ops.json"), options: .atomic)

        let store = MobileAppStore(appSupportRoot: supportRoot, cacheRoot: cacheRoot)
        stores.append(store)
        await store.loadProject(slug: "song-a")
        let initialMark = try XCTUnwrap(store.projectState?.marks.first)
        store.selectMark(initialMark)

        // Moving to the loopback mock triggers one flush batch.
        let moved = await store.updateConnectionEndpoint(host: "127.0.0.1", port: port)
        XCTAssertTrue(moved, store.pairingError ?? "")

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if mock.requestCount() >= 1 && store.pendingOpsBySlug["song-a"]?.count == 1 {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        let stableCount = mock.requestCount()
        try await Task.sleep(nanoseconds: 150_000_000)

        // Retryable marks_unreadable op stays queued with remapped canonical id; flush breaks cleanly without spinning.
        XCTAssertTrue((1...2).contains(stableCount), "unexpected request count \(stableCount)")
        XCTAssertEqual(mock.requestCount(), stableCount)
        XCTAssertEqual(store.pendingOpsBySlug["song-a"]?.map(\.op_id), ["op-upd"])
        XCTAssertEqual(store.pendingOpsBySlug["song-a"]?.first?.mark_id, "canon-1")
        XCTAssertEqual(store.selectedMarkID, "canon-1")
        XCTAssertTrue(store.projectState?.marks.contains(where: { $0.id == "canon-1" }) == true)
        XCTAssertFalse(store.projectState?.marks.contains(where: { $0.id == "prov-1" }) == true)

        // Next flush drains the retryable op once desktop succeeds.
        mock.setAllowDrain(true)
        await store.flushPendingOps(for: "song-a")
        XCTAssertEqual(mock.requestCount(), stableCount + 1)
        XCTAssertNil(store.pendingOpsBySlug["song-a"])
        XCTAssertEqual(mock.lastOpsRequest()?.ops.first?.mark_id, "canon-1")
    }

    func testLinkClientDownloadAssetEnforcesByteCap() async throws {
        final class OversizeAssetServer: @unchecked Sendable {
            private let queue = DispatchQueue(label: "test.ios.oversize.asset")
            private let listener: NWListener
            private let modeLock = NSLock()
            private var useContentLength = true

            init() throws {
                self.listener = try NWListener(using: .tcp, on: .any)
            }

            func setUseContentLength(_ value: Bool) {
                modeLock.withLock { useContentLength = value }
            }

            func start() async throws -> Int {
                try await withCheckedThrowingContinuation { cont in
                    let lock = NSLock()
                    var resumed = false
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        if case .ready = state, let port = self.listener.port?.rawValue {
                            let ok = lock.withLock {
                                guard !resumed else { return false }
                                resumed = true
                                return true
                            }
                            if ok { cont.resume(returning: Int(port)) }
                        } else if case .failed(let err) = state {
                            let ok = lock.withLock {
                                guard !resumed else { return false }
                                resumed = true
                                return true
                            }
                            if ok { cont.resume(throwing: err) }
                        }
                    }
                    listener.newConnectionHandler = { [weak self] conn in
                        self?.serve(conn)
                    }
                    listener.start(queue: queue)
                }
            }

            func stop() {
                listener.cancel()
            }

            private func serve(_ conn: NWConnection) {
                conn.start(queue: queue)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, _, _ in
                    guard let self else { conn.cancel(); return }
                    let includeLen = self.modeLock.withLock { self.useContentLength }
                    let body = Data(repeating: 0x41, count: 512)
                    var head = "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\n"
                    if includeLen {
                        head += "Content-Length: \(body.count)\r\n"
                    }
                    head += "Connection: close\r\n\r\n"
                    var packet = Data(head.utf8)
                    packet.append(body)
                    conn.send(content: packet, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
        }

        let srv = try OversizeAssetServer()
        defer { srv.stop() }
        let port = try await srv.start()
        let client = LinkClient()
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertake-dl-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        // 1. Oversized Content-Length header is refused immediately.
        let dest1 = tmpRoot.appendingPathComponent("out1.wav")
        srv.setUseContentLength(true)
        do {
            _ = try await client.downloadAsset(
                host: "127.0.0.1", port: port, token: "tok", slug: "song",
                assetID: "original", preferALAC: false, destinationBaseURL: dest1, maxBytes: 128
            )
            XCTFail("Expected downloadAsset to refuse oversized Content-Length")
        } catch let LinkClientError.serverError(code, _) {
            XCTAssertEqual(code, 0)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest1.path))

        // 2. Unbounded response without Content-Length is refused during streaming.
        let dest2 = tmpRoot.appendingPathComponent("out2.wav")
        srv.setUseContentLength(false)
        do {
            _ = try await client.downloadAsset(
                host: "127.0.0.1", port: port, token: "tok", slug: "song",
                assetID: "original", preferALAC: false, destinationBaseURL: dest2, maxBytes: 128
            )
            XCTFail("Expected downloadAsset to refuse unbounded body past maxBytes")
        } catch let LinkClientError.serverError(code, _) {
            XCTAssertEqual(code, 0)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest2.path))
    }

    func testDefaultCompareCandidatePrefersChosenThenFirstFix() throws {
        let stateJSON = #"""
        {"schema_version":1,"revision":"r1","project":{"schema_version":1,"title":"Parity","slug":"parity","audio":"audio.wav","sample_rate":48000,"channels":2,"duration":10.0},"lyrics_offset":0,"marks":[
          {"id":"m1","start":1.0,"end":1.5,"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"2026-12-17T00:00:00Z","updated":"2026-12-17T00:00:00Z"},
          {"id":"m2","start":2.0,"end":2.5,"kind":"noise","note":"","amount":"normal","keep":[],"status":"resolved","chosen_candidate_id":"c2","created":"2026-12-17T00:00:00Z","updated":"2026-12-17T00:00:00Z"}
        ],"candidates":[
          {"id":"c3","mark_id":"m1","label":"Fix 3","file":"candidates/c3.wav"},
          {"id":"c1","mark_id":"m1","label":"Fix 1","file":"candidates/c1.wav"},
          {"id":"c2","mark_id":"m2","label":"Fix 2","file":"candidates/c2.wav"},
          {"id":"c4","mark_id":"m2","label":"Fix 4","file":"candidates/c4.wav"}
        ],"assets":[
          {"asset_id":"cand:c3","label":"Fix 3","kind":"candidate","mark_id":"m1","format":"wav","size_bytes":100,"cache_key":"k3"},
          {"asset_id":"cand:c1","label":"Fix 1","kind":"candidate","mark_id":"m1","format":"wav","size_bytes":100,"cache_key":"k1"},
          {"asset_id":"cand:c2","label":"Fix 2","kind":"candidate","mark_id":"m2","format":"wav","size_bytes":100,"cache_key":"k2"},
          {"asset_id":"cand:c4","label":"Fix 4","kind":"candidate","mark_id":"m2","format":"wav","size_bytes":100,"cache_key":"k4"}
        ]}
        """#
        let state = try JSONDecoder().decode(LinkProjectState.self, from: Data(stateJSON.utf8))
        let m1 = state.marks[0]
        let m2 = state.marks[1]
        // Without a chosen candidate, pick the first (lowest-numbered) candidate with an asset rather than the last.
        XCTAssertEqual(
            MobileAppStore.defaultCompareCandidate(for: m1, candidates: state.candidates, assets: state.assets)?.id,
            "c3"
        )
        // With a chosen candidate, prefer the chosen one even when it is not the first.
        XCTAssertEqual(
            MobileAppStore.defaultCompareCandidate(for: m2, candidates: state.candidates, assets: state.assets)?.id,
            "c2"
        )
    }

    func testDominantChannelDiffPreservesStereoAntiPhase() {
        let orig: [Float] = [0.5, -0.5]
        let fix: [Float] = [0.0, 0.0]
        let diff = orig.withUnsafeBufferPointer { ob in
            fix.withUnsafeBufferPointer { fb in
                MobileAppStore.dominantChannelDiff(orig: ob, fix: fb, frame: 0, origChannels: 2, fixChannels: 2)
            }
        }
        XCTAssertEqual(abs(diff), 0.5, accuracy: 1e-6)
    }

    func testLoopRangePadsShortMarkersToThreeSeconds() throws {
        func makeMark(start: Double, end: Double) throws -> Mark {
            let json = #"""
            {"id":"m","start":\#(start),"end":\#(end),"kind":"noise","note":"","amount":"normal","keep":[],"status":"open","created":"2026-12-17T00:00:00Z","updated":"2026-12-17T00:00:00Z"}
            """#
            return try JSONDecoder().decode(Mark.self, from: Data(json.utf8))
        }
        let early = try makeMark(start: 0.4, end: 0.6)
        XCTAssertEqual(MobileAppStore.loopRange(for: early, duration: 10.0, padShortLoop: true), 0.0...3.0)
        XCTAssertEqual(MobileAppStore.loopRange(for: early, duration: 10.0, padShortLoop: false), 0.4...0.6)

        let middle = try makeMark(start: 4.9, end: 5.1)
        let midRange = try XCTUnwrap(MobileAppStore.loopRange(for: middle, duration: 10.0, padShortLoop: true))
        XCTAssertEqual(midRange.lowerBound, 3.5, accuracy: 1e-6)
        XCTAssertEqual(midRange.upperBound, 6.5, accuracy: 1e-6)

        let late = try makeMark(start: 9.2, end: 9.6)
        XCTAssertEqual(MobileAppStore.loopRange(for: late, duration: 10.0, padShortLoop: true), 7.0...10.0)

        let shortSong = try makeMark(start: 0.4, end: 0.6)
        XCTAssertEqual(MobileAppStore.loopRange(for: shortSong, duration: 2.0, padShortLoop: true), 0.0...2.0)

        let longMark = try makeMark(start: 2.0, end: 6.0)
        XCTAssertEqual(MobileAppStore.loopRange(for: longMark, duration: 10.0, padShortLoop: true), 2.0...6.0)

        let point = try makeMark(start: 1.0, end: 1.0)
        XCTAssertNil(MobileAppStore.loopRange(for: point, duration: 10.0, padShortLoop: true))
    }

    func testAFixCanBeChosenOnlyWhenTheVersionHeardIsLoaded() {
        let assets = [
            LinkAsset(asset_id: "cand:c1", label: "Fix 1", mark_id: "m1", kind: "candidate", cache_key: "k1"),
            LinkAsset(asset_id: "cand:c2", label: "Fix 2", mark_id: "m1", kind: "candidate", cache_key: "k2"),
        ]
        func ready(_ id: String = "c1", selected: String = "cand:c1", slot1: String? = "cand:c1", key: String? = "k1",
                   loaded: Set<String> = ["cand:c1"], in list: [LinkAsset] = assets) -> Bool {
            MobileAppStore.candidateReady(id, selectedAssetID: selected, slot1AssetID: slot1, slot1CacheKey: key,
                                          loadedAssetIDs: loaded, assets: list)
        }
        XCTAssertTrue(ready())
        XCTAssertFalse(ready(loaded: []), "still loading")
        XCTAssertFalse(ready(selected: "original"), "the original is what is heard")
        XCTAssertFalse(ready(slot1: "cand:c2", key: "k2", loaded: ["cand:c1", "cand:c2"]), "another fix is loaded")
        XCTAssertFalse(ready(key: nil))
        // the Mac made the fix again since it was loaded: its asset has another cache_key now
        let remade = [LinkAsset(asset_id: "cand:c1", label: "Fix 1", mark_id: "m1", kind: "candidate", cache_key: "k1-new")]
        XCTAssertFalse(ready(in: remade))
        XCTAssertFalse(ready(in: []))
    }

    func testChooseCandidateCarriesTheCacheKeyHeard() throws {
        let op = MobileAppStore.chooseCandidateOp(markID: "m1", candidateID: "c1", heardCacheKey: "k1")
        XCTAssertEqual(op.type, .chooseCandidate)
        XCTAssertEqual(op.candidate_id, "c1")
        XCTAssertEqual(op.expected_cache_key, "k1")
        XCTAssertEqual(op.keep_original, false)
        let back = try JSONDecoder().decode(LinkOp.self, from: JSONEncoder().encode(op))
        XCTAssertEqual(back.expected_cache_key, "k1")
        // 원본 유지 carries no key
        let keep = MobileAppStore.chooseCandidateOp(markID: "m1", candidateID: nil, heardCacheKey: "k1")
        XCTAssertNil(keep.expected_cache_key)
        XCTAssertEqual(keep.keep_original, true)
        let text = try XCTUnwrap(String(data: JSONEncoder().encode(keep), encoding: .utf8))
        XCTAssertFalse(text.contains("expected_cache_key"))
        // an op from an older phone (no key) still reads
        let old = try JSONDecoder().decode(LinkOp.self, from: Data(#"{"op_id":"o1","type":"choose_candidate","mark_id":"m1","candidate_id":"c1"}"#.utf8))
        XCTAssertNil(old.expected_cache_key)
    }
}
