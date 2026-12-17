import CryptoKit
import Foundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

final class LinkSyncTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempProject(slug: String = "test-song") throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertake-link-tests-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let dir = base.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(base)

        var wav = Data("RIFF".utf8)
        let dataBytes: UInt32 = 256 * 2 * 2
        let chunkSize: UInt32 = 36 + dataBytes
        withUnsafeBytes(of: chunkSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(Data("WAVEfmt ".utf8))
        let fmtLen: UInt32 = 16; withUnsafeBytes(of: fmtLen.littleEndian) { wav.append(contentsOf: $0) }
        let audioFmt: UInt16 = 1; withUnsafeBytes(of: audioFmt.littleEndian) { wav.append(contentsOf: $0) }
        let channels: UInt16 = 2; withUnsafeBytes(of: channels.littleEndian) { wav.append(contentsOf: $0) }
        let sampleRate: UInt32 = 44100; withUnsafeBytes(of: sampleRate.littleEndian) { wav.append(contentsOf: $0) }
        let byteRate: UInt32 = 44100 * 4; withUnsafeBytes(of: byteRate.littleEndian) { wav.append(contentsOf: $0) }
        let blockAlign: UInt16 = 4; withUnsafeBytes(of: blockAlign.littleEndian) { wav.append(contentsOf: $0) }
        let bits: UInt16 = 16; withUnsafeBytes(of: bits.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(Data("data".utf8))
        let dataLen: UInt32 = dataBytes; withUnsafeBytes(of: dataLen.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(Data(repeating: 0x2A, count: Int(dataBytes)))
        try wav.write(to: dir.appendingPathComponent("audio.wav"))

        let pf = ProjectFiles(root: dir)
        pf.write(ProjectMeta(title: "테스트 곡", slug: slug, audio: "audio.wav",
                             sample_rate: 44100, channels: 2, duration: 120.0), "project.json")
        pf.write(MarksFile(marks: []), "marks.json")
        return dir
    }

    func testPairingPayloadRoundTrip() {
        let payload = LinkPairingPayload(host: "192.168.0.42", port: 48120, pin: "123456", name: "Studio Mac")
        let url = URL(string: payload.urlString)!
        let parsed = LinkPairingPayload(url: url)
        XCTAssertEqual(parsed, payload)

        XCTAssertNil(LinkPairingPayload(url: URL(string: "https://example.com?host=a&port=1&pin=123456")!))
        XCTAssertNil(LinkPairingPayload(url: URL(string: "aftertake-link://pair?host=&port=48120&pin=123456")!))
        XCTAssertNil(LinkPairingPayload(url: URL(string: "aftertake-link://pair?host=1.2.3.4&port=99999&pin=123456")!))
    }

    func testValidationHelpers() {
        XCTAssertTrue(LinkValidation.isValidMarkID("m1a2b3c"))
        XCTAssertTrue(LinkValidation.isValidMarkID("m_01-ab"))
        XCTAssertFalse(LinkValidation.isValidMarkID(""))
        XCTAssertFalse(LinkValidation.isValidMarkID("../escape"))
        XCTAssertFalse(LinkValidation.isValidMarkID("has space"))
        XCTAssertFalse(LinkValidation.isValidMarkID("UpperCase"))
        XCTAssertFalse(LinkValidation.isValidMarkID(String(repeating: "a", count: 33)))

        XCTAssertTrue(LinkValidation.isAllowedLocalHost("localhost"))
        XCTAssertTrue(LinkValidation.isAllowedLocalHost("MacBook.local"))
        XCTAssertTrue(LinkValidation.isAllowedLocalHost("192.168.0.15"))
        XCTAssertTrue(LinkValidation.isAllowedLocalHost("10.1.2.3"))
        XCTAssertTrue(LinkValidation.isAllowedLocalHost("172.16.5.4"))
        XCTAssertTrue(LinkValidation.isAllowedLocalHost("100.88.1.2"))
        XCTAssertTrue(LinkValidation.isAllowedLocalHost("::1"))
        XCTAssertTrue(LinkValidation.isAllowedLocalHost("fe80::1"))
        XCTAssertFalse(LinkValidation.isAllowedLocalHost("evil.example.com"))
        XCTAssertFalse(LinkValidation.isAllowedLocalHost("8.8.8.8"))
    }

    func testTailscaleHostIsCGNATOrTailscaleULAOnly() {
        // 100.64.0.0/10: 100.64.0.0 – 100.127.255.255
        XCTAssertTrue(LinkValidation.isTailscaleHost("100.64.0.1"))
        XCTAssertTrue(LinkValidation.isTailscaleHost("100.88.1.2"))
        XCTAssertTrue(LinkValidation.isTailscaleHost(" 100.127.255.254 "))
        XCTAssertFalse(LinkValidation.isTailscaleHost("100.63.255.255"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("100.128.0.1"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("192.168.0.15"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("10.1.2.3"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("127.0.0.1"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("100.88.1"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("100.88.1.2.3"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("100.88.1.999"))
        // fd7a:115c:a1e0::/48
        XCTAssertTrue(LinkValidation.isTailscaleHost("fd7a:115c:a1e0::1"))
        XCTAssertTrue(LinkValidation.isTailscaleHost("[FD7A:115C:A1E0:ab12:4843:cd96:6258:b240]"))
        XCTAssertTrue(LinkValidation.isTailscaleHost("fd7a:115c:a1e0::1%utun4"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("fd7a:115c:a1e1::1"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("fe80::1"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("::1"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("MacBook.local"))
        XCTAssertFalse(LinkValidation.isTailscaleHost("localhost"))
        XCTAssertFalse(LinkValidation.isTailscaleHost(""))
        // every Tailscale host is also an allowed link host
        for host in ["100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::1"] {
            XCTAssertTrue(LinkValidation.isAllowedLocalHost(host), host)
        }
    }

    func testTailscaleAddressesAreASubsetOfLocalOnesInsideCGNAT() {
        // what this Mac has depends on whether Tailscale is running: only the filter is checked
        let local = AfterTakeLinkServer.localIPv4Addresses().map(\.ip)
        let tailscale = AfterTakeLinkServer.tailscaleIPv4Addresses()
        for entry in tailscale {
            XCTAssertTrue(LinkValidation.isTailscaleHost(entry.ip), entry.ip)
            XCTAssertTrue(local.contains(entry.ip), entry.ip)
        }
        XCTAssertEqual(tailscale.count, local.filter { LinkValidation.isTailscaleHost($0) }.count)
        if let firstOther = tailscale.firstIndex(where: { !$0.name.hasPrefix("utun") }) {
            XCTAssertFalse(tailscale[firstOther...].contains { $0.name.hasPrefix("utun") }, "utun interfaces come first")
        }
    }

    func testSSEFrameParserBlankLinesChunksAndComments() {
        var parser = SSEFrameParser()
        let raw = ": keepalive\n\nevent: hello\ndata: {\"event\":\"hello\"}\r\n\r\nevent: changed\ndata: {\"event\":\ndata: \"changed\"}\n\n"
        let bytes = Array(raw.utf8)

        // Feed byte-by-byte to verify arbitrary chunk boundaries preserve blank lines
        var frames: [String] = []
        for idx in stride(from: 0, to: bytes.count, by: 3) {
            let chunk = bytes[idx..<min(bytes.count, idx + 3)]
            frames.append(contentsOf: parser.feed(chunk))
        }
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0], "{\"event\":\"hello\"}")
        XCTAssertEqual(frames[1], "{\"event\":\n\"changed\"}")
    }

    func testAnchorHelperAndPeakDownsample() {
        let lyrics = LyricsFile(lines: [
            LyricLine(text: "첫 번째 줄", start: 10.0, end: 13.0, words: [
                Word(w: "첫", s: 10.0, e: 11.0, est: false),
                Word(w: "번째", s: 11.1, e: 12.0, est: false),
            ])
        ])
        let anchor = LinkAnchorHelper.anchor(for: 11.5, in: lyrics, offset: 0.2)
        XCTAssertEqual(anchor?.line, 1)
        XCTAssertEqual(anchor?.word, 1)
        XCTAssertEqual(anchor?.text, "번째")

        var floats = [Float](repeating: 0, count: 4096)
        floats[100] = 0.75
        floats[3000] = -0.9
        let data = floats.withUnsafeBytes { Data($0) }
        let pcm = PCM(frames: 4096, channels: 1, sampleRate: 44100, data: data)
        let fullPeaks = Peaks(pcm, blockSize: 16)
        let down = LinkPeaks.downsample(fullPeaks, sampleRate: 44100, maxBins: 32)
        XCTAssertLessThanOrEqual(down.mins.count, 32)
        XCTAssertEqual(down.mins.count, down.maxs.count)
        XCTAssertGreaterThan(down.top, 0.89)
    }

    @MainActor
    func testRealAppModelApplyMobileOpsClosedAndCorruptMarks() throws {
        let dir = try makeTempProject(slug: "real-closed")
        let pf = ProjectFiles(root: dir)

        // Create two mock candidate files on disk for two different marks
        try Data("c1".utf8).write(to: dir.appendingPathComponent("cand1.wav"))
        try Data("c2".utf8).write(to: dir.appendingPathComponent("cand2.wav"))
        pf.write(CandidatesFile(candidates: [
            Candidate(id: "c-for-m1", label: "Fix 1", file: "cand1.wav", mark_id: "m1valid"),
            Candidate(id: "c-for-m2", label: "Fix 2", file: "cand2.wav", mark_id: "m2other"),
        ]), "candidates.json")

        let model = AppModel()

        // 1. Safe canonical ID enforcement on ../escape ID, out-of-range band rejected
        let addBadBand = LinkOp(op_id: "op-band", type: .addMark, mark_id: "mbadband",
                                start: 5.0, end: 6.0, fmin: 5.0, fmax: 50_000.0)
        let addTraversal = LinkOp(op_id: "op-add-1", type: .addMark, mark_id: "../escape/path",
                                  start: 10.0, end: 11.0, kind: .noise, note: "klik")
        let addValid = LinkOp(op_id: "op-add-2", type: .addMark, mark_id: "m1valid",
                              start: 20.0, end: 21.0, kind: .beat)
        let triggerClosed = LinkOp(op_id: "op-master", type: .triggerMaster)

        let resp1 = try XCTUnwrap(model.applyMobileOps(
            LinkOpBatchRequest(client_id: "dev-jphone", ops: [addBadBand, addTraversal, addValid, triggerClosed]),
            forSlug: "real-closed",
            inDir: dir
        ))
        XCTAssertEqual(resp1.receipts[0].status, "rejected")
        XCTAssertEqual(resp1.receipts[0].reason, "invalid_band")
        XCTAssertEqual(resp1.receipts[1].status, "applied")
        XCTAssertNotEqual(resp1.receipts[1].mark_id, "../escape/path")
        XCTAssertTrue(LinkValidation.isValidMarkID(resp1.receipts[1].mark_id ?? ""))
        XCTAssertEqual(resp1.receipts[2].status, "applied")
        XCTAssertEqual(resp1.receipts[2].mark_id, "m1valid")
        XCTAssertEqual(resp1.receipts[3].status, "rejected")
        XCTAssertEqual(resp1.receipts[3].reason, "project_not_open")

        // 2. Mismatched mark_id on chooseCandidate is rejected; matching succeeds; duplicate op_id deduped
        let wrongCand = LinkOp(op_id: "op-choose-wrong", type: .chooseCandidate,
                               mark_id: "m1valid", candidate_id: "c-for-m2")
        let rightCand = LinkOp(op_id: "op-choose-ok", type: .chooseCandidate,
                               mark_id: "m1valid", candidate_id: "c-for-m1")
        let dupAdd = LinkOp(op_id: "op-add-2", type: .addMark, mark_id: "m1valid", start: 20.0, end: 21.0)
        let resp2 = try XCTUnwrap(model.applyMobileOps(
            LinkOpBatchRequest(client_id: "dev-jphone", ops: [wrongCand, rightCand, dupAdd]),
            forSlug: "real-closed",
            inDir: dir
        ))
        XCTAssertEqual(resp2.receipts[0].status, "rejected")
        XCTAssertEqual(resp2.receipts[0].reason, "candidate_not_found")
        XCTAssertEqual(resp2.receipts[1].status, "applied")
        XCTAssertEqual(resp2.receipts[2].status, "duplicate")

        // 2b. 보관 from the phone on a project that is not open: kept in app.json (its other settings stay), the
        // chosen fix and another marker's fix are refused, and the put-away fix leaves the state the phone gets
        try Data("c3".utf8).write(to: dir.appendingPathComponent("cand3.wav"))
        pf.write(CandidatesFile(candidates: [
            Candidate(id: "c-for-m1", label: "Fix 1", file: "cand1.wav", mark_id: "m1valid"),
            Candidate(id: "c-for-m2", label: "Fix 2", file: "cand2.wav", mark_id: "m2other"),
            Candidate(id: "c-spare-m1", label: "Fix 3", file: "cand3.wav", mark_id: "m1valid"),
        ]), "candidates.json")
        pf.write(AppSettingsFile(lyrics_offset: 0.25), "app.json")
        let marksBefore = try Data(contentsOf: dir.appendingPathComponent("marks.json"))
        let resp2b = try XCTUnwrap(model.applyMobileOps(
            LinkOpBatchRequest(client_id: "dev-jphone", ops: [
                LinkOp(op_id: "op-put-chosen", type: .archiveCandidate, mark_id: "m1valid", candidate_id: "c-for-m1"),
                LinkOp(op_id: "op-put-other", type: .archiveCandidate, mark_id: "m1valid", candidate_id: "c-for-m2"),
                LinkOp(op_id: "op-put-ok", type: .archiveCandidate, mark_id: "m1valid", candidate_id: "c-spare-m1"),
            ]),
            forSlug: "real-closed",
            inDir: dir
        ))
        XCTAssertEqual(resp2b.receipts.map(\.status), ["rejected", "rejected", "applied"])
        XCTAssertEqual(resp2b.receipts[0].reason, "candidate_chosen")
        XCTAssertEqual(resp2b.receipts[1].reason, "candidate_not_found")
        let settingsAfter = try XCTUnwrap(pf.read(AppSettingsFile.self, "app.json"))
        XCTAssertEqual(settingsAfter.archived_candidates, ["c-spare-m1"])
        XCTAssertEqual(settingsAfter.lyrics_offset, 0.25)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("marks.json")), marksBefore)
        let stateAfter = try XCTUnwrap(model.linkProjectState(slug: "real-closed", inDir: dir))
        XCTAssertEqual(stateAfter.candidates.map(\.id), ["c-for-m1", "c-for-m2"])
        XCTAssertEqual(stateAfter.candidates.map(\.storedNumber), [1, 1])   // per marker, stored for the phone
        XCTAssertFalse(stateAfter.assets.contains { $0.asset_id == "cand:c-spare-m1" })

        // 3. Corrupt marks.json MUST be rejected without overwriting disk!
        let corruptPayload = Data("{corrupt json!".utf8)
        try corruptPayload.write(to: dir.appendingPathComponent("marks.json"))
        let opAfterCorrupt = LinkOp(op_id: "op-after-corrupt", type: .addMark, start: 30.0, end: 30.0)
        let resp3 = try XCTUnwrap(model.applyMobileOps(
            LinkOpBatchRequest(client_id: "dev-jphone", ops: [opAfterCorrupt]),
            forSlug: "real-closed",
            inDir: dir
        ))
        XCTAssertEqual(resp3.receipts.first?.status, "rejected")
        XCTAssertEqual(resp3.receipts.first?.reason, "marks_unreadable")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("marks.json")), corruptPayload)
    }

    func testLinkServerAuthRangeOpsAndSSE() async throws {
        let projectDir = try makeTempProject()
        let slug = projectDir.lastPathComponent
        let store = InMemoryLinkDeviceStore()
        final class TestStateBox: @unchecked Sendable {
            private let lock = NSLock()
            var receipts = MobileReceiptsFile()
            func run<T>(_ body: (inout MobileReceiptsFile) -> T) -> T {
                lock.lock()
                defer { lock.unlock() }
                return body(&receipts)
            }
        }
        let stateBox = TestStateBox()

        let makeServer: () -> AfterTakeLinkServer = {
            AfterTakeLinkServer(
                port: 0,
                serverID: "srv-test-1",
                serverName: "TestMac",
                appVersion: "0.1.0",
                enableBonjour: false,
                deviceStore: store,
                projectsProvider: {
                    let pf = ProjectFiles(root: projectDir)
                    let marks = pf.read(MarksFile.self, "marks.json")?.marks ?? []
                    return [LinkProjectSummary(slug: slug, title: "테스트 곡", kind: "song",
                                               duration: 120, marks_count: marks.count, resolved_count: 0,
                                               has_master: false, updated: nil, open_on_mac: true)]
                },
                stateProvider: { reqSlug in
                    guard reqSlug == slug else { return nil }
                    let pf = ProjectFiles(root: projectDir)
                    guard let meta = pf.read(ProjectMeta.self, "project.json") else { return nil }
                    let marks = pf.read(MarksFile.self, "marks.json")?.marks ?? []
                    return LinkProjectState(revision: "rev-\(marks.count)", project: meta, lyrics: nil,
                                            lyrics_offset: 0, marks: marks, candidates: [],
                                            master: nil, codec: nil,
                                            assets: [LinkAsset(asset_id: "original", label: "원본",
                                                               kind: "original", format: "wav",
                                                               sample_rate: 44100, channels: 2,
                                                               size_bytes: 1068, cache_key: "orig-k")],
                                            peaks: nil)
                },
                projectDirProvider: { reqSlug in reqSlug == slug ? projectDir : nil },
                opsHandler: { reqSlug, batch in
                    guard reqSlug == slug else { return nil }
                    return stateBox.run { receipts in
                        let pf = ProjectFiles(root: projectDir)
                        var mf = pf.read(MarksFile.self, "marks.json") ?? MarksFile(marks: [])
                        var out: [LinkOpReceipt] = []
                        for op in batch.ops {
                            let key = "\(batch.client_id):\(op.op_id)"
                            if let prior = receipts.applied_ops[key] {
                                out.append(LinkOpReceipt(op_id: op.op_id, status: "duplicate", mark_id: prior))
                                continue
                            }
                            if op.type == .addMark {
                                let id = op.mark_id ?? "m1"
                                let m = Mark(id: id, start: op.start ?? 1.0, end: op.end ?? 1.0,
                                             kind: op.kind ?? .noise, note: op.note ?? "",
                                             amount: .normal, keep: ["melody", "timing"], anchor: nil,
                                             status: "open", chosen_candidate_id: nil,
                                             created: ISO.now(), updated: ISO.now(), source: "ios")
                                mf.marks.append(m)
                                receipts.applied_ops[key] = id
                                out.append(LinkOpReceipt(op_id: op.op_id, status: "applied", mark_id: id))
                            }
                        }
                        pf.write(mf, "marks.json")
                        pf.write(receipts, ".mobile_receipts.json")
                        return LinkOpBatchResponse(receipts: out, revision: "rev-\(mf.marks.count)")
                    }
                }
            )
        }

        let server1 = makeServer()
        let port1 = try await server1.start()
        defer { server1.stop() }
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.urlCache = nil
        sessionCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: sessionCfg)
        let base1 = "http://127.0.0.1:\(port1)"

        // 1. /info is public and includes server_id
        let (infoData, infoResp) = try await session.data(from: URL(string: "\(base1)/api/v1/info")!)
        XCTAssertEqual((infoResp as? HTTPURLResponse)?.statusCode, 200)
        let info = try JSONDecoder().decode(LinkServerInfo.self, from: infoData)
        XCTAssertEqual(info.server_id, "srv-test-1")
        XCTAssertEqual(info.port, port1)

        // 2. Pairing closed by default -> 403
        var closedPairReq = URLRequest(url: URL(string: "\(base1)/api/v1/pair")!)
        closedPairReq.httpMethod = "POST"
        closedPairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        closedPairReq.httpBody = try JSONEncoder().encode(LinkPairRequest(pin: server1.currentPIN, device_name: "JPhone", device_id: "dev1"))
        let (_, closedPairResp) = try await session.data(for: closedPairReq)
        XCTAssertEqual((closedPairResp as? HTTPURLResponse)?.statusCode, 403)

        // 3. Open pairing window -> wrong PIN 403 + rate limit 429 + PIN rotates after 5 failures
        server1.openPairingWindow(seconds: 60)
        let initialPIN = server1.currentPIN
        let wrongPIN = initialPIN == "000000" ? "111111" : "000000"
        for attempt in 0..<6 {
            var badReq = URLRequest(url: URL(string: "\(base1)/api/v1/pair")!)
            badReq.httpMethod = "POST"
            badReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            badReq.httpBody = try JSONEncoder().encode(LinkPairRequest(pin: wrongPIN, device_name: "JPhone", device_id: "dev1"))
            let (_, badResp) = try await session.data(for: badReq)
            XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, attempt < 5 ? 403 : 429)
        }
        XCTAssertNotEqual(server1.currentPIN, initialPIN)
        server1.stop()

        // 4. Fresh server: valid pair rotates PIN & issues hashed token; ?token= SSE fallback rejected
        let server2 = makeServer()
        let port2 = try await server2.start()
        defer { server2.stop() }
        let base2 = "http://127.0.0.1:\(port2)"
        server2.openPairingWindow(seconds: 60)
        let prePairPIN = server2.currentPIN

        var pairReq = URLRequest(url: URL(string: "\(base2)/api/v1/pair")!)
        pairReq.httpMethod = "POST"
        pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        pairReq.httpBody = try JSONEncoder().encode(LinkPairRequest(pin: prePairPIN, device_name: "JPhone", device_id: "dev-jphone"))
        let (pairData, pairResp) = try await session.data(for: pairReq)
        XCTAssertEqual((pairResp as? HTTPURLResponse)?.statusCode, 200)
        let paired = try JSONDecoder().decode(LinkPairResponse.self, from: pairData)
        XCTAssertEqual(paired.server_id, "srv-test-1")
        XCTAssertNotEqual(server2.currentPIN, prePairPIN)
        XCTAssertNil(store.device(forTokenHash: paired.token))
        XCTAssertNotNil(store.device(forTokenHash: AfterTakeLinkServer.sha256Hex(paired.token)))

        // Query-param token on /events must return 401
        let (_, querySseResp) = try await session.data(from: URL(string: "\(base2)/api/v1/events?token=\(paired.token)")!)
        XCTAssertEqual((querySseResp as? HTTPURLResponse)?.statusCode, 401)

        // Wrong Content-Type POST -> 415
        var badCT = URLRequest(url: URL(string: "\(base2)/api/v1/pair")!)
        badCT.httpMethod = "POST"
        badCT.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        badCT.httpBody = Data("{}".utf8)
        let (_, badCTResp) = try await session.data(for: badCT)
        XCTAssertEqual((badCTResp as? HTTPURLResponse)?.statusCode, 415)

        // 5. Range 206, If-Range mismatch -> 200, ETag 304 (no Content-Length)
        var rangeReq = URLRequest(url: URL(string: "\(base2)/api/v1/projects/\(slug)/assets/original")!)
        rangeReq.setValue("Bearer \(paired.token)", forHTTPHeaderField: "Authorization")
        rangeReq.setValue("bytes=0-63", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await session.data(for: rangeReq)
        let rangeHTTP = try XCTUnwrap(rangeResp as? HTTPURLResponse)
        XCTAssertEqual(rangeHTTP.statusCode, 206)
        XCTAssertEqual(rangeData.count, 64)
        let etag = try XCTUnwrap(rangeHTTP.value(forHTTPHeaderField: "ETag"))

        var mismatchRangeReq = rangeReq
        mismatchRangeReq.setValue("\"stale-etag\"", forHTTPHeaderField: "If-Range")
        let (fullData, fullResp) = try await session.data(for: mismatchRangeReq)
        XCTAssertEqual((fullResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertGreaterThan(fullData.count, 64)

        var etagReq = URLRequest(url: URL(string: "\(base2)/api/v1/projects/\(slug)/assets/original")!)
        etagReq.setValue("Bearer \(paired.token)", forHTTPHeaderField: "Authorization")
        etagReq.setValue(etag, forHTTPHeaderField: "If-None-Match")
        let (_, etagResp) = try await session.data(for: etagReq)
        let etagHTTP = try XCTUnwrap(etagResp as? HTTPURLResponse)
        XCTAssertEqual(etagHTTP.statusCode, 304)
        XCTAssertNil(etagHTTP.value(forHTTPHeaderField: "Content-Length"))

        // 6. Ops + idempotency
        let op = LinkOp(op_id: "op-unique-1", type: .addMark, mark_id: "m-ios1", start: 4.5, end: 4.5, kind: .noise, note: "klik")
        var opsReq = URLRequest(url: URL(string: "\(base2)/api/v1/projects/\(slug)/ops")!)
        opsReq.httpMethod = "POST"
        opsReq.setValue("Bearer \(paired.token)", forHTTPHeaderField: "Authorization")
        opsReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        opsReq.httpBody = try JSONEncoder().encode(LinkOpBatchRequest(client_id: "dev-jphone", ops: [op]))

        let (opsData1, opsResp1) = try await session.data(for: opsReq)
        XCTAssertEqual((opsResp1 as? HTTPURLResponse)?.statusCode, 200)
        let batch1 = try JSONDecoder().decode(LinkOpBatchResponse.self, from: opsData1)
        XCTAssertEqual(batch1.receipts.first?.status, "applied")

        let (opsData2, _) = try await session.data(for: opsReq)
        let batch2 = try JSONDecoder().decode(LinkOpBatchResponse.self, from: opsData2)
        XCTAssertEqual(batch2.receipts.first?.status, "duplicate")

        // 7. Raw-byte SSE parser live check with expectation (no fixed sleep)
        var sseReq = URLRequest(url: URL(string: "\(base2)/api/v1/events")!)
        sseReq.setValue("Bearer \(paired.token)", forHTTPHeaderField: "Authorization")
        let (bytes, sseResp) = try await session.bytes(for: sseReq)
        XCTAssertEqual((sseResp as? HTTPURLResponse)?.statusCode, 200)

        actor EventCollector {
            var events: [LinkEvent] = []
            func append(_ e: LinkEvent) -> [LinkEvent] {
                events.append(e)
                return events
            }
        }
        let collector = EventCollector()
        let exp = expectation(description: "SSE changed event received")
        let sseTask = Task {
            var parser = SSEFrameParser()
            for try await b in bytes {
                if let payload = parser.feedByte(b),
                   let d = payload.data(using: .utf8),
                   let evt = try? JSONDecoder().decode(LinkEvent.self, from: d) {
                    let all = await collector.append(evt)
                    if evt.event == "hello" {
                        server2.broadcastChange(slug: slug)
                    }
                    if evt.event == "changed" && all.contains(where: { $0.event == "hello" }) {
                        exp.fulfill()
                        break
                    }
                }
            }
        }
        await fulfillment(of: [exp], timeout: 5.0)
        sseTask.cancel()
        let collected = await collector.events
        XCTAssertTrue(collected.contains { $0.event == "changed" && $0.slug == slug })
    }

    func testLinkSummaryCacheHitsAndInvalidatesAndReadsClosedStateOffMainActor() async throws {
        let dir = try makeTempProject(slug: "cached-song")
        let beatDir = dir.deletingLastPathComponent().appendingPathComponent("cached-beat", isDirectory: true)
        try FileManager.default.createDirectory(at: beatDir, withIntermediateDirectories: true)
        try Data(#"{"schema_version":1,"title":"Beat","slug":"cached-beat","kind":"beat"}"#.utf8)
            .write(to: beatDir.appendingPathComponent("project.json"))

        let cache = LinkSummaryCache()
        XCTAssertEqual(cache.missCount, 0)

        let first = try XCTUnwrap(cache.summary(for: dir))
        XCTAssertEqual(first.slug, "cached-song")
        XCTAssertEqual(first.marks_count, 0)
        XCTAssertEqual(first.resolved_count, 0)
        XCTAssertFalse(first.has_master)
        XCTAssertFalse(first.open_on_mac)
        XCTAssertEqual(cache.missCount, 1)

        // Second poll with untouched files hits stamp cache (missCount unchanged)
        let second = try XCTUnwrap(cache.summary(for: dir))
        XCTAssertEqual(second, first)
        XCTAssertEqual(cache.missCount, 1)

        // Beat projects are cached as nil (excluded from song summaries) without repeated reads
        XCTAssertNil(cache.summary(for: beatDir))
        XCTAssertEqual(cache.missCount, 2)
        XCTAssertNil(cache.summary(for: beatDir))
        XCTAssertEqual(cache.missCount, 2)

        // Modifying marks.json invalidates stamp and updates counts
        let pf = ProjectFiles(root: dir)
        let resolvedMark = Mark(
            id: "m1",
            start: 1.0,
            end: 2.0,
            kind: .noise,
            note: "pop",
            amount: .normal,
            keep: [],
            status: "resolved",
            created: "2026-12-17T00:00:00Z",
            updated: "2026-12-17T00:00:00Z"
        )
        let openMark = Mark(
            id: "m2",
            start: 4.0,
            end: 5.0,
            kind: .beat,
            note: "",
            amount: .normal,
            keep: [],
            status: "open",
            created: "2026-12-16T23:59:00Z",
            updated: "2026-12-16T23:59:00Z"
        )
        pf.write(MarksFile(marks: [resolvedMark, openMark]), "marks.json")

        let afterMarks = try XCTUnwrap(cache.summary(for: dir))
        XCTAssertEqual(afterMarks.marks_count, 2)
        XCTAssertEqual(afterMarks.resolved_count, 1)
        XCTAssertEqual(afterMarks.updated, "2026-12-17T00:00:00Z")
        XCTAssertEqual(cache.missCount, 3)
        XCTAssertEqual(cache.summary(for: dir), afterMarks)
        XCTAssertEqual(cache.missCount, 3)

        // Creating master.json + master.wav updates has_master; deleting master.wav invalidates stamp
        try Data("RIFFwav".utf8).write(to: dir.appendingPathComponent("master.wav"))
        let master = MasterFile(
            file: "master.wav",
            created: "2026-12-17T01:00:00Z",
            duration: 120.0,
            inputs: MasterFile.Inputs(fixes: [], settings: MasterSettings()),
            changed: [],
            loudness: MasterFile.Loudness(
                on: false,
                target: -14.0,
                ceiling: -1.0,
                before: MasterFile.Level(i: -16.0, tp: -1.5),
                gain_db: 0.0,
                after: MasterFile.Level(i: -16.0, tp: -1.5),
                stopped_by_peak: false
            ),
            warnings: []
        )
        pf.write(master, "master.json")
        let withMaster = try XCTUnwrap(cache.summary(for: dir))
        XCTAssertTrue(withMaster.has_master)
        XCTAssertEqual(cache.missCount, 4)

        try FileManager.default.removeItem(at: dir.appendingPathComponent("master.wav"))
        let withoutAudio = try XCTUnwrap(cache.summary(for: dir))
        XCTAssertFalse(withoutAudio.has_master)
        XCTAssertEqual(cache.missCount, 5)
        XCTAssertEqual(cache.summary(for: dir), withoutAudio)
        XCTAssertEqual(cache.missCount, 5)

        // Closed project full state can be loaded off MainActor and matches AppModel.linkProjectState
        let detachedState = await Task.detached {
            AppModel.readClosedLinkProjectState(inDir: dir)
        }.value
        let unwrappedDetached = try XCTUnwrap(detachedState)
        let mainState = await MainActor.run {
            AppModel().linkProjectState(slug: "cached-song", inDir: dir)
        }
        XCTAssertEqual(unwrappedDetached, mainState)
        XCTAssertEqual(unwrappedDetached.marks.count, 2)
    }

    @MainActor
    func testSameBatchAddMarkMergeAndTriggerMasterGuards() throws {
        let dir = try makeTempProject(slug: "c1-c3-song")
        let pf = ProjectFiles(root: dir)
        let existing = Mark(
            id: "canon-1",
            start: 10.0,
            end: 10.5,
            kind: .noise,
            note: "orig",
            amount: .normal,
            keep: ["melody", "timing"],
            status: "open",
            created: ISO.now(),
            updated: ISO.now()
        )
        XCTAssertTrue(pf.write(MarksFile(marks: [existing]), "marks.json"))

        let model = AppModel()
        // 1. Closed project: add_mark merges onto canon-1 and subsequent update_mark in same batch uses canonical id.
        let closedResp = try XCTUnwrap(model.applyMobileOps(
            LinkOpBatchRequest(client_id: "dev-c1", ops: [
                LinkOp(op_id: "c-add", type: .addMark, mark_id: "prov-1", start: 10.002, end: 10.502, kind: .noise, note: "new"),
                LinkOp(op_id: "c-upd", type: .updateMark, mark_id: "prov-1", note: "edited-closed"),
            ]),
            forSlug: "c1-c3-song",
            inDir: dir
        ))
        XCTAssertEqual(closedResp.receipts.map(\.status), ["applied", "applied"])
        XCTAssertEqual(closedResp.receipts.map(\.mark_id), ["canon-1", "canon-1"])
        XCTAssertEqual(pf.read(MarksFile.self, "marks.json")?.marks.first?.note, "edited-closed")

        // Resending c-add (duplicate) + a new dependent update_mark with provisional id also resolves to canon-1.
        let closedRetry = try XCTUnwrap(model.applyMobileOps(
            LinkOpBatchRequest(client_id: "dev-c1", ops: [
                LinkOp(op_id: "c-add", type: .addMark, mark_id: "prov-1", start: 10.002, end: 10.502, kind: .noise, note: "new"),
                LinkOp(op_id: "c-upd-2", type: .updateMark, mark_id: "prov-1", note: "edited-closed-2"),
            ]),
            forSlug: "c1-c3-song",
            inDir: dir
        ))
        XCTAssertEqual(closedRetry.receipts.map(\.status), ["duplicate", "applied"])
        XCTAssertEqual(closedRetry.receipts.map(\.mark_id), ["canon-1", "canon-1"])
        XCTAssertEqual(pf.read(MarksFile.self, "marks.json")?.marks.first?.note, "edited-closed-2")

        // 2. Open project: same-batch merge + resend remap, and trigger_master guards without duplicate receipts.
        XCTAssertTrue(model.open(dir))
        defer { _ = model.closeProject(force: true) }

        let openResp = try XCTUnwrap(model.applyMobileOps(
            LinkOpBatchRequest(client_id: "dev-c1", ops: [
                LinkOp(op_id: "o-add", type: .addMark, mark_id: "prov-open", start: 10.003, end: 10.503, kind: .noise, note: "dup-spot"),
                LinkOp(op_id: "o-upd", type: .updateMark, mark_id: "prov-open", note: "edited-open"),
            ]),
            forSlug: "c1-c3-song",
            inDir: dir
        ))
        XCTAssertEqual(openResp.receipts.map(\.status), ["applied", "applied"])
        XCTAssertEqual(openResp.receipts.map(\.mark_id), ["canon-1", "canon-1"])
        XCTAssertEqual(model.marks.first(where: { $0.id == "canon-1" })?.note, "edited-open")

        model.renderingMarkID = "canon-1"
        let busyMaster = try XCTUnwrap(model.applyMobileOps(
            LinkOpBatchRequest(client_id: "dev-c1", ops: [LinkOp(op_id: "op-m-busy", type: .triggerMaster)]),
            forSlug: "c1-c3-song",
            inDir: dir
        ))
        XCTAssertEqual(busyMaster.receipts.first?.status, "rejected")
        XCTAssertEqual(busyMaster.receipts.first?.reason, "busy")
        model.renderingMarkID = nil

        model.marksUnreadable = true
        let unreadableMaster = try XCTUnwrap(model.applyMobileOps(
            LinkOpBatchRequest(client_id: "dev-c1", ops: [LinkOp(op_id: "op-m-unreadable", type: .triggerMaster)]),
            forSlug: "c1-c3-song",
            inDir: dir
        ))
        XCTAssertEqual(unreadableMaster.receipts.first?.status, "rejected")
        XCTAssertEqual(unreadableMaster.receipts.first?.reason, "marks_unreadable")
        model.marksUnreadable = false

        let receipts = pf.read(MobileReceiptsFile.self, ".mobile_receipts.json")
        XCTAssertNil(receipts?.applied_ops["dev-c1:op-m-busy"])
        XCTAssertNil(receipts?.applied_ops["dev-c1:op-m-unreadable"])
    }
}
