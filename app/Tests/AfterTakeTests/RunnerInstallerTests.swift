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
    }
}
