import Foundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

final class CustomStemRunnerTests: XCTestCase {
    private var tmpDir: URL!

    override func setUp() {
        super.setUp()
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertake-runner-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmpDir)
        super.tearDown()
    }

    func testStoreCRUDAndSlugCollisionMatchContract() throws {
        let storeURL = tmpDir.appendingPathComponent("stem_runners.json")
        XCTAssertTrue(try CustomStemRunnerStore.load(from: storeURL).isEmpty)

        let first = try CustomStemRunnerStore.upsert(
            CustomStemRunner(
                name: "My Audio Separator",
                executable: "audio-separator",
                args: ["--output_dir", "{output_dir}", "{input}"],
                sample_locked: "require",
                terms_url: "https://example.com/terms",
                commercial_cleared: true,
                timeout_seconds: 120
            ),
            to: storeURL
        )
        XCTAssertEqual(first.id, "my-audio-separator")
        XCTAssertEqual(first.sample_locked, "require")
        XCTAssertTrue(first.commercial_cleared)

        let second = try CustomStemRunnerStore.upsert(
            CustomStemRunner(
                name: "My Audio Separator",
                executable: "demucs",
                args: ["-o", "{output_dir}", "{input}"]
            ),
            to: storeURL
        )
        XCTAssertEqual(second.id, "my-audio-separator-2")
        XCTAssertEqual(second.sample_locked, "auto")
        XCTAssertEqual(second.timeout_seconds, CustomStemRunnerStore.defaultTimeoutSeconds)

        let loaded = try CustomStemRunnerStore.load(from: storeURL)
        XCTAssertEqual(loaded.count, 2)

        XCTAssertTrue(try CustomStemRunnerStore.remove(id: "my-audio-separator", from: storeURL))
        XCTAssertFalse(try CustomStemRunnerStore.remove(id: "missing", from: storeURL))
        let remaining = try CustomStemRunnerStore.load(from: storeURL)
        XCTAssertEqual(remaining.map(\.id), ["my-audio-separator-2"])
    }

    func testValidationRejectsUnsafeOrIncompleteConfigs() throws {
        let storeURL = tmpDir.appendingPathComponent("stem_runners.json")

        XCTAssertThrowsError(try CustomStemRunnerStore.upsert(
            CustomStemRunner(name: "NoOut", executable: "tool", args: ["{input}"]),
            to: storeURL
        )) { err in
            XCTAssertEqual(err as? CustomStemRunnerError, .missingPlaceholders)
        }

        XCTAssertThrowsError(try CustomStemRunnerStore.upsert(
            CustomStemRunner(id: "../bad", name: "Bad", executable: "tool", args: ["{input}", "{output_dir}"]),
            to: storeURL
        )) { err in
            XCTAssertEqual(err as? CustomStemRunnerError, .invalidID("../bad"))
        }

        XCTAssertThrowsError(try CustomStemRunnerStore.upsert(
            CustomStemRunner(name: "BadURL", executable: "tool", args: ["{input}", "{output_dir}"], terms_url: "javascript:alert(1)"),
            to: storeURL
        )) { err in
            XCTAssertEqual(err as? CustomStemRunnerError, .invalidTermsURL("javascript:alert(1)"))
        }

        XCTAssertThrowsError(try CustomStemRunnerStore.upsert(
            CustomStemRunner(name: "BadTime", executable: "tool", args: ["{input}", "{output_dir}"], timeout_seconds: 5),
            to: storeURL
        )) { err in
            XCTAssertEqual(err as? CustomStemRunnerError, .invalidTimeout(10, 7200))
        }
    }

    func testSymlinkedConfigIsRefused() throws {
        let realFile = tmpDir.appendingPathComponent("real.json")
        try Data("{}".utf8).write(to: realFile)
        let linkURL = tmpDir.appendingPathComponent("stem_runners.json")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: realFile)

        XCTAssertThrowsError(try CustomStemRunnerStore.load(from: linkURL)) { err in
            XCTAssertEqual(err as? CustomStemRunnerError, .symlinkRefused(linkURL.path))
        }
        XCTAssertThrowsError(try CustomStemRunnerStore.upsert(CustomStemRunner.demucsPreset, to: linkURL)) { err in
            XCTAssertEqual(err as? CustomStemRunnerError, .symlinkRefused(linkURL.path))
        }
    }

    func testStemsSourceDecodesRunnerID() throws {
        let json = """
        {
          "provider": "external",
          "tool": "audio-separator",
          "runner_id": "my-audio-separator",
          "commercial_safe": false,
          "license_tier": "unverified",
          "sample_locked": true
        }
        """
        let source = try JSONDecoder().decode(StemsFile.Source.self, from: Data(json.utf8))
        XCTAssertEqual(source.runner_id, "my-audio-separator")
        XCTAssertTrue(source.isExternalSplit)
        XCTAssertEqual(source.licenseTier, .unverified)
    }

    func testEngineEnvironmentAugmentsPATHAndSlug65Parity() throws {
        let env = Paths.engineEnvironment
        let pathParts = Set((env["PATH"] ?? "").split(separator: ":").map(String.init))
        XCTAssertTrue(pathParts.contains("/opt/homebrew/bin"))
        XCTAssertTrue(pathParts.contains("/usr/local/bin"))
        XCTAssertTrue(pathParts.contains("\(NSHomeDirectory())/.local/bin"))

        let slug = CustomStemRunnerStore.slugify(String(repeating: "a", count: 65))
        XCTAssertEqual(slug.count, 64)
    }
}
