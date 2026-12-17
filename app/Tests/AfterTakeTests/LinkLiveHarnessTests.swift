import AVFoundation
import Foundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

final class LinkLiveHarnessTests: XCTestCase {
    @MainActor
    func testLiveTailscaleLinkServerHarness() async throws {
        guard let readyPath = ProcessInfo.processInfo.environment["AFTERTAKE_RUN_LIVE_LINK_SERVER"],
              !readyPath.isEmpty else {
            throw XCTSkip("Set AFTERTAKE_RUN_LIVE_LINK_SERVER to run live Mac Link server harness")
        }

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("aftertake-live-mac-link-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let slug = "synthetic-tailscale-song"
        let songDir = tempRoot.appendingPathComponent(slug, isDirectory: true)
        try fm.createDirectory(at: songDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let wavURL = songDir.appendingPathComponent("audio.wav")
        let audioFile = try AVAudioFile(forWriting: wavURL, settings: fmt.settings)
        let frames: AVAudioFrameCount = 48_000 * 4
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buffer.frameLength = frames
        if let ch = buffer.floatChannelData {
            for i in 0..<Int(frames) {
                let t = Double(i) / 48_000.0
                let v = Float(0.2 * sin(2.0 * Double.pi * 440.0 * t))
                ch[0][i] = v
                ch[1][i] = v
            }
        }
        try audioFile.write(from: buffer)
        audioFile.close()

        let pf = ProjectFiles(root: songDir)
        pf.write(ProjectMeta(title: "Synthetic Tailscale Song", slug: slug, audio: "audio.wav",
                             sample_rate: 48_000, channels: 2, duration: 4.0), "project.json")
        pf.write(MarksFile(marks: []), "marks.json")

        final class WeakServerBox: @unchecked Sendable {
            weak var server: AfterTakeLinkServer?
        }

        let model = AppModel()
        let serverABox = WeakServerBox()
        let serverA = AfterTakeLinkServer(
            port: 0,
            serverID: "srv-tailscale-qa-a",
            serverName: "AfterTake QA Mac",
            appVersion: "0.1.0",
            enableBonjour: false,
            allowLAN: false,
            deviceStore: InMemoryLinkDeviceStore(),
            projectsProvider: {
                await MainActor.run {
                    [LinkProjectSummary(slug: slug, title: "Synthetic Tailscale Song", kind: "song",
                                        duration: 4.0, marks_count: 0, resolved_count: 0,
                                        has_master: false, updated: nil, open_on_mac: false)]
                }
            },
            stateProvider: { reqSlug in
                guard reqSlug == slug else { return nil }
                return await MainActor.run {
                    model.linkProjectState(slug: slug, inDir: songDir)
                }
            },
            projectDirProvider: { reqSlug in
                reqSlug == slug ? songDir : nil
            },
            opsHandler: { reqSlug, req in
                guard reqSlug == slug else { return nil }
                let resp = try await MainActor.run {
                    try model.applyMobileOps(req, forSlug: slug, inDir: songDir)
                }
                if resp?.receipts.contains(where: { $0.status == "applied" }) == true {
                    serverABox.server?.broadcastChange(slug: slug)
                }
                return resp
            }
        )
        serverABox.server = serverA

        let serverB = AfterTakeLinkServer(
            port: 0,
            serverID: "srv-tailscale-qa-b",
            serverName: "AfterTake QA Other Mac",
            appVersion: "0.1.0",
            enableBonjour: false,
            allowLAN: false,
            deviceStore: InMemoryLinkDeviceStore(),
            projectsProvider: { [] },
            stateProvider: { _ in nil },
            projectDirProvider: { _ in nil },
            opsHandler: { _, _ in nil }
        )

        let portA = try await serverA.start()
        defer { serverA.stop() }
        let portB = try await serverB.start()
        defer { serverB.stop() }
        serverA.openPairingWindow(seconds: 300)

        let tailscaleDeadline = Date().addingTimeInterval(5)
        while serverA.boundTailscaleHosts.isEmpty && Date() < tailscaleDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let boundTailscale = serverA.boundTailscaleHosts
        XCTAssertFalse(boundTailscale.isEmpty, "Expected an active Tailscale IPv4 listener")
        let uri = try XCTUnwrap(serverA.pairingURI(), "Expected pairing URI for Tailscale address")
        XCTAssertTrue(uri.hasPrefix("aftertake-link://pair?host=100."), "Unexpected pairing URI: \(uri)")

        let payload = try XCTUnwrap(serverA.pairingPayload())
        let readyURL = URL(fileURLWithPath: readyPath)
        let stopURL = URL(fileURLWithPath: readyPath + ".stop")
        try? fm.removeItem(at: stopURL)

        let readyObject: [String: Any] = [
            "host": payload.host,
            "port": portA,
            "pin": payload.pin,
            "pairing_uri": uri,
            "alt_host": "127.0.0.1",
            "alt_port": portA,
            "wrong_port": portB,
            "slug": slug,
            "marks_path": songDir.appendingPathComponent("marks.json").path,
            "bound_tailscale": boundTailscale,
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: readyObject, options: [.sortedKeys])
        try jsonData.write(to: readyURL, options: .atomic)

        let stopDeadline = Date().addingTimeInterval(120)
        while !fm.fileExists(atPath: stopURL.path) && Date() < stopDeadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(fm.fileExists(atPath: stopURL.path), "Timed out waiting for .stop signal")
        try? fm.removeItem(at: stopURL)
        try? fm.removeItem(at: readyURL)
    }
}
