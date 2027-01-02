import Foundation
import XCTest
@testable import AfterTake
@testable import AfterTakeCore

final class RunnerInstallerTests: XCTestCase {
    func testManagedStemRunnerStatusDecodesJSONContract() throws {
        let json = """
        {
          "id": "deformer-m",
          "name": "DeFormer-M 12스템 (비상업·연구용)",
          "stems_label": "12스템 · 고품질",
          "code_license": "CC-BY-NC-4.0",
          "weights_license": "CC-BY-NC-4.0",
          "license_tier": "author_restricted",
          "non_commercial_only": true,
          "approx_size_mb": 2400,
          "venv_group": "deformer",
          "entrypoint": "deformer-separate",
          "terms_url": "https://huggingface.co/facebook/DeFormer",
          "source_url": "https://github.com/facebookresearch/DeFormer",
          "summary": "12 stems",
          "installed": true,
          "registered": true,
          "executable": "/tmp/runners/_venvs/deformer/bin/deformer-separate",
          "checkpoint_path": "/tmp/runners/checkpoints/deformer_m.pt",
          "default_args": ["--ckpt", "/tmp/runners/checkpoints/deformer_m.pt", "--format", "wav", "{input}", "-o", "{output_dir}"],
          "installed_bytes": 1234567,
          "installed_at": "2026-12-20T12:00:00Z",
          "system_executable": null
        }
        """
        let decoded = try JSONDecoder().decode(ManagedStemRunnerStatus.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.id, "deformer-m")
        XCTAssertTrue(decoded.non_commercial_only)
        XCTAssertTrue(decoded.installed)
        XCTAssertTrue(decoded.registered)
        XCTAssertEqual(decoded.installed_bytes, 1234567)
        XCTAssertEqual(decoded.default_args.first, "--ckpt")
    }

    func testInitialTabPrefersEasyInstall() {
        XCTAssertEqual(CustomStemRunnersSheet.initialTab(deformerGuide: true, hasManagedCatalog: true, hasCustomRunners: true), .easy)
        XCTAssertEqual(CustomStemRunnersSheet.initialTab(deformerGuide: false, hasManagedCatalog: true, hasCustomRunners: false), .easy)
        XCTAssertEqual(CustomStemRunnersSheet.initialTab(deformerGuide: false, hasManagedCatalog: false, hasCustomRunners: true), .advanced)
    }

    func testDeFormerPresetUsesDirectCLIAndGuardsPlaceholder() {
        XCTAssertEqual(CustomStemRunner.deformerPreset.executable, "deformer-separate")
        XCTAssertEqual(
            CustomStemRunnerStore.placeholderPaths(
                executable: CustomStemRunner.deformerPreset.executable,
                args: CustomStemRunner.deformerPreset.args
            ),
            ["/path/to/deformer_m.pt"]
        )
        XCTAssertTrue(AppModel.allowNonCommercialRunnerInstall)
        XCTAssertEqual(CustomStemRunner.deformerPreset.sample_locked, "off", "12 sounds never add up to the song")
        XCTAssertEqual(CustomStemRunner.demucsPreset.args, ["-n", "htdemucs", "-o", "{output_dir}", "{input}"])
    }

    // MARK: - cold start, registered_id, partial, routing

    /// A registry written before launch (a managed install, a hand-made entry) is on the model from the first frame:
    /// the stem menu must not need the sheet opened once to show it.
    @MainActor
    func testColdStartModelReadsTheRunnerRegistry() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("runners-cold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("stem_runners.json")
        let json = """
        {"schema": 1, "runners": [
          {"id": "managed-deformer-m", "name": "DeFormer-M", "executable": "/tmp/x/deformer-separate",
           "args": ["--ckpt", "/tmp/x/deformer_m.pt", "{input}", "-o", "{output_dir}"], "sample_locked": "off"}
        ]}
        """
        try Data(json.utf8).write(to: url)
        let previous = ProcessInfo.processInfo.environment["AFTERTAKE_STEM_RUNNERS"]
        setenv("AFTERTAKE_STEM_RUNNERS", url.path, 1)
        defer {
            if let previous { setenv("AFTERTAKE_STEM_RUNNERS", previous, 1) } else { unsetenv("AFTERTAKE_STEM_RUNNERS") }
            try? FileManager.default.removeItem(at: dir)
        }
        let model = AppModel()
        XCTAssertEqual(model.customStemRunners.map(\.id), ["managed-deformer-m"])
        XCTAssertEqual(model.customStemRunners.first?.sample_locked, "off")
        XCTAssertNil(model.customStemRunnersError)
    }

    func testRegisteredIDPartialAndSampleLockedDecode() throws {
        let current = """
        {"id": "audio-separator", "installed": true, "registered": true, "registered_id": "managed-audio-separator",
         "executable": "/r/_venvs/audio-separator/bin/audio-separator", "partial": false, "sample_locked": "auto"}
        """
        let a = try JSONDecoder().decode(ManagedStemRunnerStatus.self, from: Data(current.utf8))
        XCTAssertEqual(a.registered_id, "managed-audio-separator")
        XCTAssertFalse(a.partial)
        // an older engine: registered without a registered_id key means the entry with the runner's own ID
        let legacy = #"{"id": "demucs-cli", "installed": true, "registered": true}"#
        let b = try JSONDecoder().decode(ManagedStemRunnerStatus.self, from: Data(legacy.utf8))
        XCTAssertEqual(b.registered_id, "demucs-cli")
        XCTAssertEqual(b.sample_locked, "auto")
        // the current engine says null: no entry is ours, even if one has the runner's ID
        let unowned = #"{"id": "demucs-cli", "installed": true, "registered": false, "registered_id": null}"#
        XCTAssertNil(try JSONDecoder().decode(ManagedStemRunnerStatus.self, from: Data(unowned.utf8)).registered_id)
        let partial = #"{"id": "deformer-s", "venv_group": "deformer", "installed": false, "partial": true, "sample_locked": "off"}"#
        let c = try JSONDecoder().decode(ManagedStemRunnerStatus.self, from: Data(partial.utf8))
        XCTAssertTrue(c.partial)
        XCTAssertEqual(c.sample_locked, "off")
        XCTAssertNil(c.registered_id)
    }

    private func status(_ id: String, tier: String = "unverified", nc: Bool = false, group: String? = nil,
                        entry: String = "", installed: Bool = true, registeredID: String? = nil,
                        exe: String? = nil) -> ManagedStemRunnerStatus {
        ManagedStemRunnerStatus(
            id: id, name: id, stems_label: "", code_license: "", weights_license: "", license_tier: tier,
            non_commercial_only: nc, approx_size_mb: 0, venv_group: group ?? id, entrypoint: entry,
            terms_url: "", source_url: "", summary: "", installed: installed, registered: registeredID != nil,
            executable: exe, registered_id: registeredID
        )
    }

    /// A copy found on this Mac: DeFormer needs its checkpoint (advanced editor), research-only weights go through
    /// consent, and only a cleared-for-use tool registers in one click.
    func testSystemDetectedRunnerRouting() {
        XCTAssertEqual(CustomStemRunnersSheet.systemRunnerRoute(
            status("deformer-m", tier: "author_restricted", nc: true, group: "deformer", entry: "deformer-separate")), .advanced)
        XCTAssertEqual(CustomStemRunnersSheet.systemRunnerRoute(
            status("demucs-cli", tier: "author_restricted", nc: true, entry: "demucs")), .consent)
        XCTAssertEqual(CustomStemRunnersSheet.systemRunnerRoute(
            status("restricted-weights", tier: "author_restricted")), .consent)
        XCTAssertEqual(CustomStemRunnersSheet.systemRunnerRoute(
            status("audio-separator", entry: "audio-separator")), .register)
        XCTAssertTrue(StemsFile.isRestrictedRunnerID("system-demucs-cli"))
        XCTAssertTrue(StemsFile.isRestrictedRunnerID("system-deformer-m"))
    }

    @MainActor
    func testRegisterDetectedSystemDemucsSucceedsAfterConsent() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("at-sys-demucs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let runnersFile = tmp.appendingPathComponent("stem_runners.json")
        setenv("AFTERTAKE_STEM_RUNNERS", runnersFile.path, 1)
        defer { unsetenv("AFTERTAKE_STEM_RUNNERS") }

        let model = AppModel()
        let demucs = ManagedStemRunnerStatus(
            id: "demucs-cli", name: "Demucs CLI", stems_label: "4·6 stems", code_license: "MIT",
            weights_license: "Research / MUSDB18 (#327)", license_tier: "author_restricted",
            non_commercial_only: true, approx_size_mb: 1600, venv_group: "demucs-cli", entrypoint: "demucs",
            terms_url: "https://github.com/facebookresearch/demucs", source_url: "https://github.com/facebookresearch/demucs",
            summary: "", installed: false, registered: false,
            default_args: ["-n", "htdemucs", "-o", "{output_dir}", "{input}"],
            system_executable: "/opt/homebrew/bin/demucs", sample_locked: "auto"
        )
        model.registerDetectedSystemRunner(demucs, consented: true)
        XCTAssertNil(model.runnerInstallError)
        XCTAssertEqual(model.customStemRunners.first?.id, "demucs-cli")
    }

    /// The sheet's quick-run and remove buttons act on the entry the engine says it wrote, and only while that entry
    /// still runs the managed executable: a hand-made entry of the same ID is never treated as the install's.
    func testManagedRegistrationUsesRegisteredIDAndExecutable() {
        let exe = "/r/_venvs/demucs-cli/bin/demucs"
        let manual = CustomStemRunner(id: "demucs-cli", name: "내 demucs", executable: "/opt/homebrew/bin/demucs",
                                      args: ["{input}", "-o", "{output_dir}"])
        let managed = CustomStemRunner(id: "managed-demucs-cli", name: "Demucs", executable: exe,
                                       args: ["-n", "htdemucs", "-o", "{output_dir}", "{input}"])
        let runner = status("demucs-cli", nc: true, registeredID: "managed-demucs-cli", exe: exe)
        XCTAssertEqual(CustomStemRunnersSheet.managedRegistration(runner, in: [manual, managed])?.id, "managed-demucs-cli")
        // the user pointed the managed entry elsewhere: no longer ours
        var moved = managed
        moved.executable = "/usr/local/bin/demucs"
        XCTAssertNil(CustomStemRunnersSheet.managedRegistration(runner, in: [manual, moved]))
        // nothing registered, or not installed: nothing to act on
        XCTAssertNil(CustomStemRunnersSheet.managedRegistration(status("demucs-cli", exe: exe), in: [manual, managed]))
        XCTAssertNil(CustomStemRunnersSheet.managedRegistration(
            status("demucs-cli", installed: false, registeredID: "managed-demucs-cli", exe: exe), in: [managed]))
    }

    /// 취소 and quitting send the installing engine one SIGTERM, never a second that would cut its clean-up short;
    /// before the engine has started there is nothing to signal (the flag stops it from starting).
    func testCancelFlagSignalsTheEngineOnce() throws {
        let flag = CancelFlag()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        XCTAssertFalse(flag.terminateOnce(p), "not started: nothing sent")
        flag.set()
        XCTAssertTrue(flag.isSet)
        try p.run()
        XCTAssertTrue(flag.terminateOnce(p))
        XCTAssertTrue(flag.terminateOnce(p), "already sent: reported, not sent again")
        p.waitUntilExit()
        XCTAssertEqual(p.terminationReason, .uncaughtSignal)
        XCTAssertEqual(p.terminationStatus, SIGTERM)
        XCTAssertTrue(flag.terminateOnce(p))
    }

    // MARK: - provenance tiers of external stems

    func testExternalStemProvenanceNamesAllFourTiers() {
        func ext(_ tool: String?, tier: String? = nil, safe: Bool? = nil) -> StemsFile.Source {
            StemsFile.Source(provider: "external", license_tier: tier, commercial_safe: safe, tool: tool)
        }
        XCTAssertEqual(stemsProvenance(ext("Logic Pro", safe: true)), "Logic Pro · 상업 사용 확인됨")
        XCTAssertEqual(stemsProvenance(ext("내 분리기")), "내 분리기 · 상업 사용 미확인")
        XCTAssertEqual(stemsProvenance(ext("Kim MelBand", tier: "dataset_notice")), "Kim MelBand · 데이터셋 안내")
        XCTAssertEqual(stemsProvenance(ext("DeFormer-M", tier: "author_restricted")), "DeFormer-M · 비상업·연구용")
        XCTAssertEqual(stemsProvenance(ext(nil)), "외부 스템 · 상업 사용 미확인")
        XCTAssertTrue(stemsProvenanceDetail(ext("DeFormer-M", tier: "author_restricted")).contains("비상업·연구용"))
    }

    /// A managed DeFormer renamed by the user ("내 분리기", commercial_safe claimed) still reads as research-only:
    /// the runner ID carries the tier, in Swift as in the engine and the Windows core.
    func testRenamedManagedDeFormerStaysResearchOnly() {
        for runner in ["managed-deformer-m", "managed-deformer-s", "deformer-m", "managed-demucs-cli", "demucs-cli"] {
            let source = StemsFile.Source(provider: "external", commercial_safe: true, tool: "내 분리기", runner_id: runner)
            XCTAssertEqual(source.licenseTier, .authorRestricted, runner)
            XCTAssertEqual(stemsProvenance(source), "내 분리기 · 비상업·연구용", runner)
            XCTAssertTrue(stemsProvenanceDetail(source).contains("커스텀 러너: \(runner)"), runner)
        }
        let cleared = StemsFile.Source(provider: "external", commercial_safe: true, tool: "내 분리기", runner_id: "my-split")
        XCTAssertEqual(cleared.licenseTier, .cleared)
        XCTAssertFalse(StemsFile.isRestrictedRunnerID("managed-audio-separator"))
    }

    // MARK: Meta Stem Fission

    private func stemFissionRunner(_ id: String, name: String, model: String, mode: String) throws -> ManagedStemRunnerStatus {
        let weights = "/tmp/runners/checkpoints/stem-fission"
        let json: [String: Any] = [
            "id": id, "name": name, "stems_label": "4스템", "code_license": "MIT",
            "weights_license": "MIT (Meta / PupuM2D 고지 포함 · 학습 음원 미확인)", "license_tier": "unverified",
            "non_commercial_only": false, "approx_size_mb": 2900, "venv_group": "stem-fission",
            "entrypoint": "aftertake-stem-fission", "terms_url": "https://huggingface.co/facebook/stem-fission",
            "source_url": "https://github.com/facebookresearch/stem-fission", "summary": "summary",
            "installed": true, "registered": true, "sample_locked": "require",
            "executable": "/tmp/runners/_venvs/stem-fission/bin/aftertake-stem-fission",
            "checkpoint_path": weights, "checkpoints": ["\(weights)/encoder.pt", "\(weights)/separator.pt"],
            "default_args": ["--weights-dir", weights, "--model", model, "--mode", mode, "--quality", "medium",
                             "--channels", "{channels}", "--sample-rate", "{sample_rate}", "--device", "auto",
                             "{input}", "--output-dir", "{output_dir}"],
        ]
        return try JSONDecoder().decode(ManagedStemRunnerStatus.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testStemFissionRunnerPresentationAndLicenseTier() throws {
        let small = try stemFissionRunner("stem-fission-small", name: "Stem Fission v1-Small 4스템 (MIT)", model: "v1-Small", mode: "four")
        let large = try stemFissionRunner(
            "stem-fission-large-vocals", name: "Stem Fission v1-Large 보컬 전용 2스템 (MIT)", model: "v1-Large", mode: "pair"
        )
        for (runner, title) in [(small, "Stem Fission v1-Small"), (large, "Stem Fission v1-Large")] {
            XCTAssertFalse(runner.isRestricted)
            XCTAssertEqual(runner.sample_locked, "require")
            let p = CustomStemRunnersSheet.presentation(for: runner)
            XCTAssertEqual(p.title, title)
            XCTAssertEqual(p.licenseBadge, "MIT")
            XCTAssertFalse(p.isRestricted)
            XCTAssertNotNil(p.variantTag)
            XCTAssertNotEqual(p.headline, runner.summary)
            let footnote = try XCTUnwrap(p.footnote)
            XCTAssertTrue(footnote.contains("PupuM2D") && footnote.contains("Meta"))
            // never research-only, and never cleared by itself
            XCTAssertEqual(
                StemsFile.classifyLicense(
                    weightsLicense: runner.weights_license, provider: "external", tool: runner.name,
                    runnerID: runner.id, termsURL: runner.terms_url
                ),
                .unverified
            )
        }
    }

    func testStemFissionRunnerTimeEstimates() throws {
        XCTAssertEqual(StemEstimateTarget.fromManagedRunner(id: "stem-fission-small"), .stemFissionSmall)
        XCTAssertEqual(StemEstimateTarget.fromManagedRunner(id: "managed-stem-fission-small-2"), .stemFissionSmall)
        XCTAssertEqual(StemEstimateTarget.fromManagedRunner(id: "stem-fission-large-vocals"), .stemFissionLargeVocals)
        XCTAssertEqual(StemEstimateTarget.fromManagedRunner(id: "managed-stem-fission-large-vocals"), .stemFissionLargeVocals)

        func custom(_ id: String, args: [String]) -> StemEstimateTarget {
            .fromCustomRunner(CustomStemRunner(id: id, name: "Mine", executable: "/opt/aftertake-stem-fission", args: args))
        }
        XCTAssertEqual(custom("r", args: ["--model", "v1-Large", "{input}"]), .stemFissionLargeVocals)
        XCTAssertEqual(custom("large", args: ["--model", "v1-Small", "{input}"]), .stemFissionSmall)
        XCTAssertEqual(custom("large", args: ["{input}"]), .stemFissionLargeVocals)
        XCTAssertEqual(custom("r", args: ["{input}"]), .stemFissionSmall)

        func estimate(
            _ target: StemEstimateTarget, device: String? = "auto", appleSilicon: Bool = true, quality: String = "fast",
            environment: [String: String] = [:]
        ) -> StemTimeEstimate {
            StemTimeEstimator.estimate(
                target: target, songDuration: 200, quality: quality, isAppleSilicon: appleSilicon,
                runnerArgs: ["--model", "x", "--quality", "medium"] + (device.map { ["--device", $0] } ?? [])
                    + ["{input}", "--output-dir", "{output_dir}"],
                environment: environment
            )
        }
        let small = estimate(.stemFissionSmall), large = estimate(.stemFissionLargeVocals)
        XCTAssertEqual([small.minSeconds, small.maxSeconds], [60, 120])          // 200 s × 0.27–0.45 + 8–20 s
        XCTAssertEqual([large.minSeconds, large.maxSeconds], [480, 840])         // 200 s × 2.4–4.0 + 15–35 s
        XCTAssertEqual(estimate(.stemFissionSmall, device: "mps"), small)
        XCTAssertEqual(estimate(.stemFissionSmall, quality: "precise"), small, "the runner keeps its own --quality")
        let smallCPU = estimate(.stemFissionSmall, device: "cpu"), largeCPU = estimate(.stemFissionLargeVocals, device: "cpu")
        XCTAssertEqual([smallCPU.minSeconds, smallCPU.maxSeconds], [240, 360])   // rounded to whole minutes
        XCTAssertEqual([largeCPU.minSeconds, largeCPU.maxSeconds], [1200, 2040])
        XCTAssertEqual(estimate(.stemFissionLargeVocals, appleSilicon: false), largeCPU)
        // AFTERTAKE_RUNNER_DEVICE=cpu decides where the runner picks by itself, not over a device named in its arguments
        for value in ["cpu", " CPU "] {
            let env = ["AFTERTAKE_RUNNER_DEVICE": value]
            XCTAssertEqual(estimate(.stemFissionSmall, environment: env), smallCPU)
            XCTAssertEqual(estimate(.stemFissionSmall, device: nil, environment: env), smallCPU)
            XCTAssertEqual(estimate(.stemFissionLargeVocals, environment: env), largeCPU)
            XCTAssertEqual(estimate(.stemFissionSmall, device: "mps", environment: env), small)
        }
        XCTAssertEqual(estimate(.stemFissionSmall, environment: ["AFTERTAKE_RUNNER_DEVICE": "cuda"]), small)
        XCTAssertNil(largeCPU.exceedsTimeoutWarning(timeoutSeconds: 7200))
        XCTAssertTrue(small.weightsCached)

        let root = URL(fileURLWithPath: "/tmp/aftertake-runners-sf", isDirectory: true)
        let exe = root.appendingPathComponent("_venvs/stem-fission/bin/aftertake-stem-fission").path
        XCTAssertTrue(StemTimeEstimator.isManagedStemFissionExecutable(exe, runnersRoot: root))
        XCTAssertTrue(StemTimeEstimator.isManagedRunnerExecutable(exe, runnersRoot: root))
        XCTAssertFalse(StemTimeEstimator.isManagedDeFormerExecutable(exe, runnersRoot: root))
        XCTAssertFalse(StemTimeEstimator.isManagedRunnerExecutable("/opt/aftertake-stem-fission", runnersRoot: root))
        let deformer = root.appendingPathComponent("_venvs/deformer/bin/deformer-separate").path
        XCTAssertTrue(StemTimeEstimator.isManagedRunnerExecutable(deformer, runnersRoot: root))
        XCTAssertFalse(StemTimeEstimator.isManagedStemFissionExecutable(deformer, runnersRoot: root))
    }
}
