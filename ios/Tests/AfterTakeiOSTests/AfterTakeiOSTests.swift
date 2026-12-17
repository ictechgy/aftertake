import AfterTakeCore
import Foundation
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

        let client = LinkClient()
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
        let songDir = serverDir.appendingPathComponent("song-a", isDirectory: true)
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
}
