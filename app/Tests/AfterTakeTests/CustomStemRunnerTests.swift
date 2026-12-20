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

    func testSymlinkedLockIsRefusedAndConcurrentUpsertsAreSafe() throws {
        let target = tmpDir.appendingPathComponent("real.lock")
        try Data().write(to: target)
        let lockDir = tmpDir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        let storeWithBadLock = lockDir.appendingPathComponent("stem_runners.json")
        let lockLink = lockDir.appendingPathComponent(".stem_runners.lock")
        try FileManager.default.createSymbolicLink(at: lockLink, withDestinationURL: target)

        XCTAssertThrowsError(try CustomStemRunnerStore.upsert(CustomStemRunner.demucsPreset, to: storeWithBadLock)) { err in
            XCTAssertEqual(err as? CustomStemRunnerError, .symlinkRefused(lockLink.path))
        }

        let concurrentURL = tmpDir.appendingPathComponent("concurrent/stem_runners.json")
        let errorsLock = NSLock()
        var errors: [Error] = []
        DispatchQueue.concurrentPerform(iterations: 8) { i in
            do {
                _ = try CustomStemRunnerStore.upsert(
                    CustomStemRunner(
                        id: "worker-\(i)",
                        name: "Worker \(i)",
                        executable: "tool",
                        args: ["{input}", "{output_dir}"]
                    ),
                    to: concurrentURL
                )
            } catch {
                errorsLock.lock()
                errors.append(error)
                errorsLock.unlock()
            }
        }
        XCTAssertTrue(errors.isEmpty, "Unexpected concurrent upsert errors: \(errors)")
        XCTAssertEqual(try CustomStemRunnerStore.load(from: concurrentURL).count, 8)
    }

    func testSharedContractCases() throws {
        let contractURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("contract/cases/stem-runners.json")
        let rawData = try Data(contentsOf: contractURL)
        let rootObj = try XCTUnwrap(JSONSerialization.jsonObject(with: rawData) as? [String: Any])

        let slugs = try XCTUnwrap(rootObj["slugs"] as? [[String: String]])
        for item in slugs {
            let input = try XCTUnwrap(item["input"])
            let expected = try XCTUnwrap(item["expected"])
            XCTAssertEqual(CustomStemRunnerStore.slugify(input), expected)
        }

        let valids = try XCTUnwrap(rootObj["valid_runners"] as? [[String: Any]])
        for item in valids {
            let inputData = try JSONSerialization.data(withJSONObject: try XCTUnwrap(item["input"]))
            let expectedData = try JSONSerialization.data(withJSONObject: try XCTUnwrap(item["expected"]))
            let decoded = try JSONDecoder().decode(CustomStemRunner.self, from: inputData)
            let expected = try JSONDecoder().decode(CustomStemRunner.self, from: expectedData)
            XCTAssertEqual(try CustomStemRunnerStore.validate(decoded), expected)
        }

        let invalids = try XCTUnwrap(rootObj["invalid_runners"] as? [[String: Any]])
        for item in invalids {
            let caseName = item["case"] as? String ?? "unknown"
            let runnerObj = try XCTUnwrap(item["runner"])
            let data = try JSONSerialization.data(withJSONObject: runnerObj)
            XCTAssertThrowsError(try {
                let decoded = try JSONDecoder().decode(CustomStemRunner.self, from: data)
                _ = try CustomStemRunnerStore.validate(decoded)
            }(), "Expected invalid runner case \(caseName) to fail")
        }

        let invalidDocs = try XCTUnwrap(rootObj["invalid_docs"] as? [[String: Any]])
        let cfgURL = tmpDir.appendingPathComponent("contract_runners.json")
        for item in invalidDocs {
            let caseName = item["case"] as? String ?? "unknown"
            let docData = try JSONSerialization.data(withJSONObject: try XCTUnwrap(item["doc"]))
            try docData.write(to: cfgURL)
            XCTAssertThrowsError(try CustomStemRunnerStore.load(from: cfgURL), "Expected invalid doc case \(caseName) to fail")
        }
    }

    func testThePresetsExamplePathsBlockSavingAndRunningButAnOldFileStillLoads() throws {
        // the DeFormer preset as filled in: its /path/to/... examples must be replaced first
        XCTAssertEqual(CustomStemRunnerStore.placeholderPaths(executable: CustomStemRunner.deformerPreset.executable,
                                                              args: CustomStemRunner.deformerPreset.args),
                       ["/path/to/deformer_m.pt"])
        XCTAssertThrowsError(try CustomStemRunnerStore.validate(CustomStemRunner.deformerPreset)) { error in
            XCTAssertEqual(error as? CustomStemRunnerError, .placeholderPath("/path/to/deformer_m.pt"))
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("runners-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let url = tmp.appendingPathComponent("stem_runners.json")
        XCTAssertThrowsError(try CustomStemRunnerStore.upsert(CustomStemRunner.deformerPreset, to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        // a stem_runners.json written before the check still loads, so the sheet can fix it
        var old = CustomStemRunner.deformerPreset
        old.id = "deformer-cli"
        let doc = ["schema_version": 1, "runners": [try JSONSerialization.jsonObject(with: JSONEncoder().encode(old))]] as [String: Any]
        try JSONSerialization.data(withJSONObject: doc).write(to: url)
        XCTAssertEqual(try CustomStemRunnerStore.load(from: url).map(\.id), ["deformer-cli"])
        // with the user's own paths it saves
        var mine = CustomStemRunner.deformerPreset
        mine.args = mine.args.map { $0.replacingOccurrences(of: "/path/to/", with: "/Users/me/ml/") }
        mine.id = "deformer-cli"
        XCTAssertEqual(try CustomStemRunnerStore.upsert(mine, to: url).id, "deformer-cli")
        XCTAssertEqual(CustomStemRunnersSheet.parsedArgs("a\r\n\n  b  \n"), ["a", "b"])
    }

    func testDeFormerPresetAndAuthorRestrictedClassification() throws {
        let validated = try CustomStemRunnerStore.validate(CustomStemRunner.deformerPreset, rejectPlaceholders: false)
        XCTAssertFalse(validated.commercial_cleared)
        XCTAssertEqual(validated.terms_url, "https://huggingface.co/facebook/DeFormer")
        XCTAssertEqual(validated.executable, "deformer-separate")
        XCTAssertTrue(validated.args.contains("{input}"))
        XCTAssertTrue(validated.args.contains("{output_dir}"))
        XCTAssertTrue(validated.args.contains("--ckpt"))

        XCTAssertEqual(
            StemsFile.classifyLicense(model: "deformer_m", provider: "external", commercialSafe: true),
            .authorRestricted
        )
        XCTAssertEqual(
            StemsFile.classifyLicense(provider: "external", commercialSafe: true, tool: "DeFormer CLI (비상업·연구용)"),
            .authorRestricted
        )
        XCTAssertEqual(
            StemsFile.classifyLicense(provider: "external", commercialSafe: true, runnerID: "deformer-cli"),
            .authorRestricted
        )
        XCTAssertEqual(
            StemsFile.classifyLicense(provider: "external", commercialSafe: true, termsURL: "https://huggingface.co/facebook/DeFormer"),
            .authorRestricted
        )
        XCTAssertEqual(
            StemsFile.classifyLicense(weightsLicense: "CC BY-NC 4.0", provider: "external", commercialSafe: true),
            .authorRestricted
        )
        let source = StemsFile.Source(
            provider: "external",
            commercial_safe: true,
            tool: "DeFormer CLI",
            runner_id: "deformer-cli",
            terms_url: "https://huggingface.co/facebook/DeFormer"
        )
        XCTAssertEqual(source.licenseTier, .authorRestricted)
        XCTAssertTrue(source.isResearchWeights)
    }
}
