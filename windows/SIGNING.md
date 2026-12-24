# AfterTake for Windows Code Signing

This document defines AfterTake's Windows Authenticode signing policy, compares the three supported signing tracks (as of 2026, including South Korea eligibility rules), and lists the exact setup steps to enable signed releases through `.github/workflows/windows-release.yml` and `scripts/sign-win.ps1`.

## Code Signing Policy & Privacy Statement

- **Project license:** MIT (`LICENSE`). Free public open-source releases contain no proprietary or dual-licensed code.
- **Third-party notices:** Bundled components and licenses are recorded in `THIRD_PARTY_NOTICES.md`, `engine/licenses/ffmpeg/`, and `engine/THIRD_PARTY_PYTHON.md`.
- **Privacy:** AfterTake collects no telemetry, analytics, or user audio. All audio processing runs locally; optional MCP integrations talk only to the AI tool configured by the user.
- **Build origin:** Official signed Windows builds are produced exclusively from this public repository on GitHub-hosted runners (`windows-latest` / `ubuntu-latest`) via `.github/workflows/windows-release.yml`.
- **Signed binaries:**
  - `AfterTake.exe` (WinUI 3 desktop app)
  - `aftertake_core.dll` (Rust core + Signalsmith Stretch)
  - `engine\python\Lib\site-packages\aftertake_engine\_native\prebuilt\win32-amd64\aftertake_stretch-*.dll` (native formant stretch library; `.sha256` sidecar refreshed after signing)
  - `engine\ffmpeg.exe` (custom LGPL-2.1+ FFmpeg 8.1.4 build; PE content digest verified against `bundle-manifest.json` and `BUILDINFO.json` after signing)
  - `AfterTake-<version>-win-x64-setup.exe` (Inno Setup 6 installer)
  - `unins000.exe` (signed automatically when built inline with `SignToolCommand` / `SignedUninstaller=yes`)
- **Hash & timestamping:** All signatures use SHA-256 file digests and RFC 3161 SHA-256 timestamps. `scripts/sign-win.ps1 -VerifyOnly` fails closed if any binary is unsigned, invalid, lacks a timestamp certificate, or fails an optional `-ExpectedSubject` match.
- **Release approval:** Production signing requires maintainer review (`workflow_dispatch`, pinned release tag, `upload_to_release` blocked for `unsigned-dryrun` and SignPath `test-signing`). Report security issues privately per `SECURITY.md`.

## Provider Comparison (2026, South Korea)

| Track | Cost | South Korea Eligibility | SmartScreen Reputation | Publisher Displayed | Signing Mode |
| --- | --- | --- | --- | --- | --- |
| **A. SignPath Foundation** | Free (OSI-approved OSS) | **Individual & team OK** | EV-class trust | `SignPath Foundation` | Async GitHub Actions artifact signing (`signpath`) |
| **B. Azure Artifact Signing** (formerly Trusted Signing) | ~$9.99/mo (Basic) | **Registered corporations / legal entities only** (individual developer Public Trust is US/Canada only; sole proprietorships require review) | Immediate Microsoft root trust | Legal entity name | Inline OIDC (`azure`) |
| **C. Commercial / OSS CA (`signtool.exe`)** | Varies (Certum Open Source / OV / EV) | Individual & business OK | Gradual (OV) / faster (EV) | Certificate subject | Inline local/CI (`signtool`) |

## Track A: SignPath Foundation (Recommended for Free MIT OSS)

Eligibility notes: AfterTake uses the MIT license, is publicly maintained on GitHub (`ictechgy/aftertake`), has published releases, and executes all workflow jobs on GitHub-hosted runners. Free Foundation signing cannot be used for commercial dual-licensed builds.

1. Apply at `https://signpath.org/open-source` (~1–2 week manual review) linking this repository, `windows/SIGNING.md`, and `SECURITY.md`.
2. Install the SignPath GitHub App on `ictechgy/aftertake`.
3. In SignPath Console, create project slug `aftertake`, policies `test-signing` and `release-signing` (restrict `release-signing` to `main` / protected reviewers), and two artifact configurations:
   - `windows-payload-zip` (ZIP containing `AfterTake.exe`, `aftertake_core.dll`, `engine/ffmpeg.exe`, and `aftertake_stretch-*.dll`):
     ```xml
     <artifact-configuration xmlns="http://signpath.io/artifact-configuration/v1">
       <zip-file>
         <pe-file path="AfterTake.exe" />
         <pe-file path="aftertake_core.dll" />
         <pe-file path="engine/ffmpeg.exe" />
         <pe-file path="engine/python/Lib/site-packages/aftertake_engine/_native/prebuilt/win32-amd64/aftertake_stretch-*.dll" />
       </zip-file>
     </artifact-configuration>
     ```
   - `windows-installer-exe` (`AfterTake-*-win-x64-setup.exe`):
     ```xml
     <artifact-configuration xmlns="http://signpath.io/artifact-configuration/v1">
       <pe-file path="AfterTake-*-win-x64-setup.exe" />
     </artifact-configuration>
     ```
   *(Adjust exact XML elements in the SignPath dashboard editor to match your approved configuration schema.)*
4. Add GitHub Actions settings:
   - **Secrets:** `SIGNPATH_API_TOKEN`, `SIGNPATH_ORGANIZATION_ID`
   - **Variables (optional overrides):** `SIGNPATH_PROJECT_SLUG` (default `aftertake`), `SIGNPATH_PAYLOAD_CONFIG_SLUG` (default `windows-payload-zip`), `SIGNPATH_INSTALLER_CONFIG_SLUG` (default `windows-installer-exe`), `WINDOWS_SIGN_EXPECTED_SUBJECT` (e.g. `*SignPath Foundation*`)
5. Run **Actions -> windows-release -> Run workflow** with `signing_provider=signpath`, `signpath_policy=test-signing`, `upload_to_release=false` first and verify all 5 jobs pass.
6. After approval, add the SignPath Foundation attribution line to `README.md` and run again with `signpath_policy=release-signing`.

## Track B: Azure Artifact Signing (Korean Registered Entities)

Individual developers in South Korea are **not** eligible for Public Trust Individual Developer validation (US/Canada only). Use this track only with a validated South Korean corporate/legal entity.

1. Create an Azure Artifact Signing account, complete Identity Validation in the Azure portal, and create a Public Trust certificate profile.
2. Create an Entra ID App Registration (or Managed Identity) with Federated Credentials for GitHub Actions OIDC (`repo:ictechgy/aftertake:...`) and grant the **Artifact Signing Certificate Profile Signer** role on the certificate profile.
3. Add GitHub Actions settings:
   - **Secrets:** `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`
   - **Variables:** `AZURE_CODE_SIGNING_ENDPOINT` (e.g. `https://eus.codesigning.azure.net/`), `AZURE_CODE_SIGNING_ACCOUNT`, `AZURE_CODE_SIGNING_CERT_PROFILE`, optional `WINDOWS_SIGN_EXPECTED_SUBJECT`
4. Run **Actions -> windows-release -> Run workflow** with `signing_provider=azure`.
5. Local Windows signing uses the same script:
   ```powershell
   $env:AZURE_CODE_SIGNING_ENDPOINT = "https://eus.codesigning.azure.net/"
   $env:AZURE_CODE_SIGNING_ACCOUNT = "<account>"
   $env:AZURE_CODE_SIGNING_CERT_PROFILE = "<profile>"
   scripts\build-win.ps1 -Zip -Installer -RequireCustomFfmpeg -RequireVcRedist `
     -FfmpegPath build\ffmpeg-lgpl-win-x64\bin\ffmpeg.exe `
     -SignToolCommand scripts\sign-win.ps1 -RequireSigned
   ```

## Track C: Commercial / Open Source CA (`signtool.exe`)

Supports Certum Open Source Code Signing (SimplySign), SSL.com eSigner, DigiCert/Sectigo OV/EV USB tokens, or PFX certificates.

### Local signing (certificate store / HSM / SimplySign)

Set one selector (thumbprint recommended):

```powershell
$env:AFTERTAKE_SIGN_THUMBPRINT = "<40-hex-thumbprint>"
# Optional for hardware tokens / machine store:
# $env:AFTERTAKE_SIGN_CSP = "<provider name>"
# $env:AFTERTAKE_SIGN_KEY_CONTAINER = "<container name>"
# $env:AFTERTAKE_SIGN_MACHINE_STORE = "1"
# Optional timestamp override (default http://timestamp.digicert.com, e.g. http://time.certum.pl):
# $env:AFTERTAKE_TIMESTAMP_URL = "http://time.certum.pl"

scripts\build-win.ps1 -Zip -Installer -RequireCustomFfmpeg -RequireVcRedist `
  -FfmpegPath build\ffmpeg-lgpl-win-x64\bin\ffmpeg.exe `
  -SignToolCommand scripts\sign-win.ps1 -RequireSigned
```

`AFTERTAKE_SIGN_CERT_SUBJECT` (`/n`) is also supported when a thumbprint is not specified.

### CI signing with PFX

1. Add GitHub Actions **Secrets:** `WINDOWS_SIGN_PFX_BASE64`, `WINDOWS_SIGN_PFX_PASSWORD`
2. Optional **Variables:** `WINDOWS_SIGN_TIMESTAMP_URL`, `WINDOWS_SIGN_EXPECTED_SUBJECT`
3. Run **Actions -> windows-release -> Run workflow** with `signing_provider=signtool`. The workflow decodes the PFX into `$RUNNER_TEMP` and deletes it unconditionally (`if: always()`).

## Windows in-app updates

Generate a dedicated key **outside the checkout** with OpenSSL on PATH. Keep the PEM private and backed up.

```sh
python3 scripts/make-win-update-manifest.py --init-key --private-key-out /secure/update.pem --public-key-out /secure/update.b64
```

Set the repository Actions variable `WINDOWS_UPDATE_PUBLIC_KEY` to the single Base64 SPKI line. Configure required reviewers
on the `release` environment and store the entire PEM there as environment secret `WINDOWS_UPDATE_SIGNING_KEY_PEM`.
Both are required for publication. Before anything is built, preflight checks that the variable is a 91-byte P-256 SPKI key.
Whitespace around it is ignored in every job. Check a value yourself with
`scripts/make-win-update-manifest.py --check-public-key <base64>`, which prints the key without that whitespace. The Windows jobs
embed it and produce an unsigned test manifest. Only the approved `publish-release` job uses the PEM, on a separate Ubuntu runner. It checks the tag
against the workflow commit, downloads the verified artifacts, reads the existing release body, regenerates and signs the
manifest with the script from that commit, verifies the signature against the build key, and removes the PEM before upload.
Keep the release body within 8192 characters, including the final newline. A missing or mismatched key stops publication.
Dry runs and other non-publishing builds can omit both keys. For local builds use
`scripts/build-win.ps1 -UpdatePublicKey <base64>` or `AFTERTAKE_UPDATE_PUBLIC_KEY`.

For manual manifests append `--sign-key-file /secure/update.pem` (or `-` for stdin) and optionally `--release-notes-file notes.txt`
(UTF-8, up to 8192 characters). Check with `--verify windows-update.json --verify-public-key <base64>`.
Schema 1 signs the version, build, minimum Windows build, installer size and SHA-256. URLs and notes are outside the signature.
Keep the key stable across releases. Auto-install always requires a valid signature under the embedded P-256 key.
A trusted Authenticode app additionally requires a trusted installer with the same publisher Subject. A shared publisher
cannot establish the product or version. A failed trust lookup stops installation and can be retried.
Portable installs use the release page. Without a valid update signature the app hides the supplied notes and uses its built-in
releases URL. Direct links must use HTTPS on `github.com/ictechgy/aftertake/` or `justd2veloper.com`.

Close other AfterTake windows and connected tools first; a connected tool is reported before the download starts. AfterTake holds
the verified installer read-only until Setup signals readiness after elevation, and Setup signals only once it can wait for
AfterTake to exit (up to 60 seconds). A declined prompt or timeout leaves the app open. The verified installer stays in
`%LOCALAPPDATA%\AfterTake\Updates` for about a day, and trying again reuses it after the same size, SHA-256, signature and
publisher checks. A failed silent upgrade attempts to reopen the existing app if it is still present. For diagnostics see `%LOCALAPPDATA%\AfterTake\update.log`.

## What a release waits for

`windows-release.yml` starts with `preflight`. For every provider but `unsigned-dryrun` it wants the `completion` check of
`.github/workflows/ci.yml` to have passed for the commit, in a run that a push began. With `upload_to_release` it also requires the following,
and building and signing wait for them:

- the update public key described above;
- that `completion` on `main`;
- the owner's answers to the soft gates since the last release that had the Windows app (`scripts/harness.py verify-done --stage release
  --platform windows --base <prev-release-sha>`; `scripts/harness.py previous-release --platform windows --repository ictechgy/aftertake`
  prints that commit): the Windows ones and the shared ones, none of them put off. What only the Mac app waits for is not asked;
- the release's tag, of the very commit the workflow runs on. Make it first: `gh release create vX.Y.Z --target <commit>`, then run the
  workflow on that commit. `publish-release` looks at the tag again before it uploads, and refuses one that is missing or has moved.

`publish-release` runs in the GitHub environment `release`. Set it up once: **Settings -> Environments -> release -> Required
reviewers**, and add yourself. Without a required reviewer GitHub makes the environment by itself and asks nobody.

## Verification & SmartScreen Checklist

1. Verify any signed binary or installer locally:
   ```powershell
   scripts\sign-win.ps1 -VerifyOnly -Path `
     windows\dist\AfterTake-0.1.0-win-x64-setup.exe, `
     windows\dist\AfterTake-win-x64\AfterTake.exe, `
     windows\dist\AfterTake-win-x64\aftertake_core.dll, `
     windows\dist\AfterTake-win-x64\engine\ffmpeg.exe
   ```
2. Verify `windows/dist/AfterTake-win-x64` passes:
   ```powershell
   python scripts/bundle-win-engine.py --verify windows/dist/AfterTake-win-x64 --require-custom-ffmpeg --run-smoke
   ```
   (Signing updates `aftertake_stretch-*.dll.sha256` during `--refresh-manifest` and validates `engine\ffmpeg.exe` via its masked PE32+ content SHA-256 against `ffmpeg_pe_content_sha256` and `BUILDINFO.json`.)
3. Submit any brand-new signed installer build showing SmartScreen prompts to Microsoft Security Intelligence (`https://www.microsoft.com/en-us/wdsi/filesubmission`) to accelerate reputation.
4. Test the final signed installer on a clean Windows 10/11 PC with active audio output and microphone devices before enabling the public download link on `justd2veloper.com`.
