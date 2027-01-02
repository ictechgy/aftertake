# Third-Party Notices & Open-Source Licenses

AfterTake itself (Swift macOS app in `app/` and Python engine in `engine/`) is licensed under the **MIT License**.

This file documents the licenses and separation boundaries for bundled, runtime, and optional on-demand open-source components integrated during Phase 0–2.

AfterTake's own code is MIT, but the downloadable macOS app (the DMG) is not only AfterTake's code: it carries a Python runtime, Python packages and an FFmpeg program, each under its own open-source licence (section 1a). A development checkout run with `uv` uses different binaries (section 1).

---

## 1. Python Engine Core Dependencies (`engine/pyproject.toml`)

- **mcp** — MIT License
- **numpy** — BSD-3-Clause License
- **pyyaml** — MIT License
- **mido** — MIT License (`Copyright (c) 2013 Ole Martin Bjørndalen`)
- **python-stretch** — MIT License (Python nanobind wrapper around Signalsmith Stretch)
  - **Signalsmith Stretch** (`Signalsmith-Audio/signalsmith-stretch` @ `88061fd4eda56a2353c5d65c74aa3f4ccf76f9da`, `signalsmith-stretch.h` sha256 `11886679...`) — MIT License (`Copyright (c) Signalsmith Audio`)
  - **Signalsmith Linear** (`Signalsmith-Audio/linear` @ `7bb1c8f36794d6980080ce817c91f8da8fe56a66`, `stft.h` sha256 `20f3695b...`) — MIT License (`Copyright (c) Signalsmith Audio`); vendored with `stretch_shim.cpp` under `engine/src/aftertake_engine/_native/` to expose formant preservation (`setFormantFactor` / `setFormantBase`).
- **Airwindows ClipOnly2** (`airwindows/airwindows`, `ClipOnly2Proc.cpp`, Clean NumPy port in `engine/src/aftertake_engine/limiter.py`) — **MIT License** (`Copyright (c) 2016 airwindows`).
- **Airwindows PurestWarm / Slew2 / DeBess Design References** (`airwindows/airwindows`, `PurestWarm2Proc.cpp`, `Slew2Proc.cpp`, `DeBessProc.cpp`) — **MIT License** (`Copyright (c) 2016–2024 Chris Johnson / airwindows`), clean NumPy vocal warmth and HF slew implementations in `engine/src/aftertake_engine/spectral.py` and `chain.py`.
- **imageio-ffmpeg** — BSD-2-Clause License (Python wrapper)
  - **Development only:** the FFmpeg program that `imageio-ffmpeg` downloads with its wheel (used by a `uv` checkout and by CI) is a **GPL** build (`--enable-gpl`, x264/x265 and other GPL parts). It runs as a separate program and is never shipped in the DMG: the release bundler deletes it from the bundle and refuses (`--require-custom-ffmpeg`) any FFmpeg whose licence is not LGPL-2.1-or-later.
  - **The DMG:** an **LGPL-2.1-or-later** FFmpeg built from the official source by `scripts/build-lgpl-ffmpeg-mac.sh` (section 1a).

---

## 1a. The macOS DMG bundle (`AfterTake.app/Contents/Resources/engine`)

The DMG's app carries its own engine so that nothing has to be installed (Apple Silicon, macOS 15.0+). `scripts/bundle-mac-engine.py` writes the full list it shipped, package by package with the path of every licence file, to **`engine/THIRD_PARTY_PYTHON.md`** inside the app (도움말 → 이용 안내 · 라이선스 및 모델 고지 → Python 패키지 목록), and `--verify` fails a bundle in which a package has no licence file. In short:

- **CPython 3.12** — PSF License 2.0, a relocatable build by **python-build-standalone** (`astral-sh/python-build-standalone`, MPL-2.0 for the build scripts; the interpreter links OpenSSL, libffi, zlib, bzip2, xz, SQLite, mpdecimal and expat in statically, each under its own permissive licence). Text: `engine/python/lib/python3.12/LICENSE.txt`.
- **FFmpeg 8.1.4** — **LGPL-2.1-or-later**, configured `--disable-gpl --disable-nonfree --disable-version3`, linking only macOS system libraries, with **libogg 1.3.6**, **libvorbis 1.3.7** and **opus 1.5.2** (BSD-3-Clause) linked in statically. It is the separate program `engine/ffmpeg`; AfterTake runs it as a subprocess and links nothing to it. Its licence texts and `BUILDINFO.json` (the official source tarball URLs, their SHA-256 and the configure line, enough to rebuild it) are in `engine/licenses/ffmpeg/`. To use a modified FFmpeg, build your own and put it at that path (then re-sign the app).
- **Python packages under weak copyleft (MPL-2.0)**, shipped unmodified with their licence files: **certifi** (MPL-2.0) and **tqdm** (MPL-2.0 AND MIT). Their source is on PyPI.
- **Python packages under permissive licences**, among them **cryptography** (Apache-2.0 OR BSD-3-Clause), **pydantic** / **pydantic-core** (MIT), **starlette** and **uvicorn** (BSD-3-Clause), **mcp**, **numpy**, **onnxruntime**, **mlx**, **huggingface-hub** and the rest listed in `THIRD_PARTY_PYTHON.md`.
- **mlx-audio-io** (1.3.24, MIT) uses two LGPL libraries: **libsoxr** (SoX Resampler, **LGPL-2.1-or-later**) and **LAME 3.100** (libmp3lame, **LGPL-2.0-or-later**, compiled into its extension on macOS), plus minimp3 (CC0-1.0) and DLPack (Apache-2.0). Their licence texts ship in `mlx_audio_io/licenses/`; the corresponding source tarball (`mlx_audio_io-1.3.24.tar.gz`, containing `src/vendor/`) is attached alongside FFmpeg 8.1.4 on each GitHub Release.
- **swift-f0's ONNX model** (~135 KB, MIT) is part of the `swift-f0` wheel and therefore inside the DMG. **No other stem separation model weights are in the DMG**: the models in section 3 are downloaded on demand, after the notice each one needs.

---

## 1b. Windows ZIP bundle and Installer (`AfterTake-win-x64`)

- **CPython 3.12** (python-build-standalone, PSF-2.0) ships with `engine/python/LICENSE.txt`. The generated `engine/THIRD_PARTY_PYTHON.md` lists the exact installed wheels, versions and licence paths.
- **FFmpeg 8.1.4** (LGPL-2.1-or-later) runs separately as `engine/ffmpeg.exe`. It includes static **libogg 1.3.6**, **libvorbis 1.3.7** and **opus 1.5.2** (BSD-3-Clause). Find the licence texts and pinned source URLs, hashes and configuration in `engine/licenses/ffmpeg/` and its `BUILDINFO.json`. Rebuild with `scripts/build-lgpl-ffmpeg-win.sh` or replace the executable with a compatible modified build.
- The self-contained desktop app includes **.NET 8**, **Microsoft.WindowsAppSDK** and **Microsoft.Graphics.Win2D**. See the [runtime notices](https://github.com/dotnet/runtime/blob/main/THIRD-PARTY-NOTICES.TXT), [Windows App SDK](https://github.com/microsoft/WindowsAppSDK) and [Win2D](https://github.com/microsoft/Win2D) for their licences and components.
- **swift-f0** includes its MIT-licensed ONNX pitch model (~135 KB) in the `ml-onnx` wheel; the `ml-win` DirectML build does not bundle it and uses built-in YIN instead. Stem separation weights download on demand as described in section 3.
- **Microsoft Visual C++ 2015–2022 Redistributable (x64)** (`vc_redist.x64.exe`, Microsoft-signed) may be embedded inside the Inno Setup installer and installed quietly only when `msvcp140.dll` / `msvcp140_1.dll` or the matching VC++ runtime registry version is missing. It is redistributed unmodified under Microsoft’s Visual Studio redistributable terms (required by `onnxruntime`).
- **Inno Setup 6** (Modified BSD / Inno Setup License) provides the Windows setup/uninstall stub for `AfterTake-<version>-win-x64-setup.exe`.
- **Update checks:** the Windows app checks `https://github.com/ictechgy/aftertake/releases/latest/download/windows-update.json` once a day (`자동으로 업데이트 확인`, toggleable in the Update dialog; off during `--self-check` or when `AFTERTAKE_DISABLE_UPDATES=1`). **No system profile or telemetry is sent.** Found updates show a quiet bottom-right badge and open the validated HTTPS GitHub Releases / download page in the default browser.

---

## 2. Swift macOS App Components (`app/`)

- **CTinySoundFont** (`app/Sources/CTinySoundFont/include/tsf.h`, pinned commit `790a219810cb0fca5defa8cdbd88e2487e5efc7a`, `sha256:70d55963c98f60ebb81518eaa1f25d46888d5180eb5f5289fd6b74ffc177d197`) — **MIT License** (`schellingb/TinySoundFont`, `Copyright (C) 2017-2025 Bernhard Schelling`, based on SFZero by Steve Folta, `Copyright (C) 2012 Steve Folta`, MIT License):
  > Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:
  > The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
  > THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
- **CFFTConvolver** (`app/Sources/CFFTConvolver/`, pinned `HiFi-LoFi/FFTConvolver` @ `f2cdeb04c42141d2caec19ca4f137398b2a76b85`, `FFTConvolver.cpp` sha256 `4231ff04...`, `AudioFFT.cpp` sha256 `b00fcb12...`, plus zero-allocation `clearState()` helper added in `FFTConvolver.cpp`/`FFTConvolver.h` and exposed via `convolver_bridge.cpp`) — **MIT License** (`Copyright (c) 2017 HiFi-LoFi`, same MIT text as above; `AudioFFT.cpp` also contains the Ooura FFT fallback, Copyright Takuya Ooura, unused when built with Apple Accelerate on macOS).
- **Apple AVFoundation / AudioToolbox (`AVAudioUnitSampler`, Core Audio, macOS `gs_instruments.dls`)** — Apple macOS system frameworks and built-in DLS assets; not redistributed in the repository.
- **Sparkle 2** (`sparkle-project/Sparkle`, Swift Package `from: "2.7.0"`, resolved **2.11.0** in `app/Package.resolved`; the official binary XCFramework) — **MIT License** (`Copyright (c) 2006-2013 Andy Matuschak` and the other holders listed below), with bsdiff/bspatch (BSD-2-Clause, Colin Percival), sais-lite (MIT, Yuta Mori), Ed25519 (zlib, Orson Peters) and `SUSignatureVerifier.m` (BSD-2-Clause, Mark Hamlin) compiled in. Only the macOS app links it (`Contents/Frameworks/Sparkle.framework`, re-signed with the app's Developer ID); `AfterTakeCore`, the iPhone app and the Windows app do not. Full text: appendix A below.
  - **What it does:** a release DMG built with a feed and an EdDSA public key (`SUFeedURL`, `SUPublicEDKey`) checks `https://github.com/ictechgy/aftertake/releases/latest/download/appcast.xml` once a day (`SUEnableAutomaticChecks`, `SUScheduledCheckInterval` 86400); 설정 → 업데이트 turns the automatic check off, and 업데이트 확인… checks on demand. **No system profile is sent** (`SUEnableSystemProfile` false): the request carries only what any HTTPS download does (the app name and version in the User-Agent). An update is offered first, then installed only when its EdDSA signature and the code signature match. A source build, a build without a key, a debug or screenshot run and a test run never start Sparkle; 업데이트 확인… then opens the releases page.

---

## 3. Optional ML Packages & On-Demand Cached AI Models (`models_manifest.json`)

Optional Python runtime packages (`uv sync --extra ml-onnx` / `--extra ml-mlx` / `--extra ml-win` / `--extra all-ml`):

- **onnxruntime** — MIT License (`Microsoft Corporation`)
- **onnxruntime-directml** — MIT License (`Microsoft Corporation`); `[ml-win]`, Windows x64 only. It installs the same `onnxruntime` module, so it replaces `[ml-onnx]` / `[all-ml]` there (`[tool.uv] conflicts` refuses the pair).
- **swift-f0** — MIT License (`lars76/swift-f0`)
- **huggingface-hub** — Apache-2.0 License
- **mlx** — MIT License (`Apple Inc.`) — the MLX packages install only on macOS arm64 (environment markers in `engine/pyproject.toml`)
- **mlx-audio-io** — MIT License (`Lucas Newman`)
- **mlx-audio-separator** — MIT License
- **demucs-mlx** — MIT License (`ssmall256/demucs-mlx`)

Optional AI models are downloaded on demand into the user cache folder (`~/Library/Caches/AfterTake/models/` on macOS, `%LOCALAPPDATA%\AfterTake\models\` on Windows; never saved into `projects/`). The one exception is `swift-f0`, whose ~135 KB MIT ONNX file is embedded in the `swift-f0` Python package and so is part of the `all-ml` engine inside the DMG (it is never downloaded separately). No other model is bundled inside `AfterTake.app`. Code licenses and pre-trained model weights licenses are tracked separately:

| Model ID | Source Repository | Code License | Weights License | Attribution / Notice |
|---|---|---|---|---|
| `basic-pitch-onnx` | `spotify/basic-pitch` @ `dfb20ef5` (`nmp.onnx`) | Apache-2.0 | **Apache-2.0** | `Copyright 2022 Spotify AB`. Subject to the Apache License, Version 2.0 (`sha256:2c3c1d14...`). |
| `rmvpe-onnx` | `Dream-High/RMVPE` / `Scicom-intl/rmvpe-onnx` @ `df25b8a1` | Apache-2.0 | **MIT** | Derived from Dream-High RMVPE / RVC `rmvpe.pt` (`sha256:648e1a7b...`). |
| `swift-f0` | `lars76/swift-f0` | MIT | **MIT** | ~135 KB ONNX F0 detector embedded in the `swift-f0` wheel: installed with `ml-onnx` / `all-ml` and therefore included in the DMG's engine; not downloaded on demand. |
| `beat-this-onnx` | `CPJKU/beat_this` / `musetric/beat-this-onnx` @ `25308706` | MIT | **MIT** | `beat_this.onnx` + `mel-filterbank.bin` + `config.json`. See upstream `CPJKU/beat_this` dataset provenance notes. |
| `clap-onnx` | `LAION-AI/CLAP` (`Xenova/clap-htsat-unfused` @ `c28f2883`) | CC0-1.0 / MIT | **Apache-2.0** | Contrastive Language-Audio Pretraining weights (`onnx/model.onnx`, `tokenizer.json`, `config.json`). |
| `kim-melband-roformer` | Weights `KimberleyJSN/melbandroformer` @ `ac9b0614ab3cd7f77219e18ba494dfd93956c348` (`MelBandRoformer.ckpt`, `sha256:87201f4d...`); MLX conversion `mlx-community/mel-roformer-kim-vocal-2-mlx` @ `64cbfcb004e39430e5f584552c05949440ec39ce` | MIT | **MIT (`#18`) / MUSDB18+MoisesDB trained (`#3`) — `dataset_notice`** | Weights relicensed MIT by Kimberley Jensen on 2026-04-22 (`#18`), trained on ~1,400 tracks including MUSDB18 & MoisesDB (`#3`, 2024-08-17); `commercial_safe: false`, explicit user notice confirmation required before download/use (see "Kim MelBand RoFormer provenance" below). Runs on MLX (`local-mlx`). |
| `kim-melband-roformer-onnx` | The same checkpoint as exported to ONNX by `audiojs/mel-roformer` @ `c1aba02c00a0bee852d6754fe6ede8164f90a4b3` (`mel-roformer.fp16.onnx`, `sha256:adcbbb82...`; `LICENSE` `sha256:cf8a86f9...`, kept beside the weights) | MIT (export: audiojs; model code: Phil Wang `lucidrains/BS-RoFormer`, Roman Solovyev `ZFTurbo/Music-Source-Separation-Training`, both MIT) | **MIT (`#18`) / MUSDB18+MoisesDB trained (`#3`) — `dataset_notice`** | `MIT License, Copyright (c) Kimberley Jensen`. Same checkpoint/training provenance as `kim-melband-roformer` (`commercial_safe: false`, `dataset_notice`); explicit user notice confirmation required before download/use. Runs on ONNX Runtime (`local-onnx`): Windows, or a Mac without MLX. Measured on this Mac against the MLX conversion: 56.7 dB SNR between the two vocal stems, 0-sample lag. |
| `scnet-large-onnx` | `audiojs/scnet-large` @ `95f22d9e68f6cab78aef358f1a0de248d4edf805` (`scnet-large.int8.onnx`, `sha256:b2dc586a1e0e6c0afe4915e9057ea29111397b7bbf589edc3d85de91de79cd72`; `LICENSE` `sha256:0bdf1b69335198118ab16cfc50d337b496b8c6d90e83beeaba4643781ab62513`, kept beside the weights), exported from `starrytong/SCNet` @ `5d95bf96b19c3eede63248d171efeca8e3abb948` | MIT (`starrytong/SCNet`; export: audiojs) | **MIT (`starrytong/SCNet#35`) / MUSDB18-HQ trained — `dataset_notice`** | `MIT License, Copyright (c) 2024 starrytong`. 4 stems (drums, bass, other, vocals), int8 weights computed in float32; the STFT pair, the input standardization and the overlap-add run in `stems_local.py`. AfterTake keeps only its drums and bass, split from what Kim MelBand RoFormer left (the hybrid 4-stem split, `local-onnx`; see "SCNet-large provenance" below). `commercial_safe: false`: explicit user consent is required before downloading/using. |
| `scnet-onnx` | `audiojs/scnet` @ `e71bcdb42bce1d62b7fae25ba90fcbcf90f73f46` (`scnet.int8.onnx`, `sha256:98228931494151762a1c4ab1ec7899a894b1f81fd4a509921a9d2f9bacc50845`; `LICENSE` `sha256:0bdf1b69335198118ab16cfc50d337b496b8c6d90e83beeaba4643781ab62513`), exported from `starrytong/SCNet` @ `5d95bf96b19c3eede63248d171efeca8e3abb948` | MIT (`starrytong/SCNet`; export: audiojs) | **MIT (`starrytong/SCNet#35`) / MUSDB18-HQ trained — `dataset_notice`** | `MIT License, Copyright (c) 2024 starrytong`. Compact 12.9 MB 4-stem model (`drums, bass, other, vocals`) sharing the `scnet-large-onnx` STFT/tensor contract for fast single-stage ONNX 4-stem splits (`--model scnet`). `commercial_safe: false`: explicit user consent is required before downloading/using. |
| `subroformer` | `archimickey/SubRoformer` @ `52aec5eb034f06b897421de603b09622d83a9548` (`subroformer_base_4stem_1400000_ema_perceptual_finetuned_200000_fp16.safetensors`, `sha256:c0ac06e4a16ce7e765ea6622b7d58bfa58957a03cab0fc42b15387a399c6c177`; `LICENSE` `sha256:97701d1f07fe51066881d92e0e79b93aa547768387c8389b82b53ec5f1468366`) | MIT (`ArchiMickey/SubRoformer`) | **MIT (`ArchiMickey/SubRoformer`) / MUSDB18-HQ + 500 internal songs trained — `dataset_notice`** | `MIT License, Copyright (c) 2026 ArchiMickey` (`arXiv:2611.08130`). Native 48 kHz subband time-domain 4-stem model (`vocals, bass, drums, other`); `docs/checkpoints.md` grants commercial/distillation/conversion rights under MIT while disclosing training on 100 MUSDB18-HQ songs + 500 internal songs. `commercial_safe: false`: explicit user consent is required before downloading/using. |
| `htdemucs` / `htdemucs_6s` | `ssmall256/demucs-mlx` @ `35ecb1a9` (from `facebookresearch/demucs`) | MIT | **Research Only (`#327`, `sigsep#87`) — `author_restricted`** | Converted MLX checkpoint carries MIT metadata on Hugging Face, but Demucs maintainers explicitly restrict weights to scientific/research purposes (`facebookresearch/demucs#327`, `sigsep/demucs#87` applies to commercial inference); `htdemucs_6s` additionally trained on Meta internal `CC-BY-NC` data for guitar/piano. Explicit user consent is required before downloading/using. |

### Kim MelBand RoFormer provenance (re-verified at primary sources)

- **Weights licence, from the rights holder.** `KimberleyJSN/melbandroformer` on Hugging Face (the download that `KimberleyJensen/Mel-Band-Roformer-Vocal-Model`'s README points to) declares `license: mit` in its model card since commit `ac9b0614ab3cd7f77219e18ba494dfd93956c348` (2026-04-22, by `KimberleyJSN`). The author wrote the same day on GitHub (`KimberleyJensen/Mel-Band-Roformer-Vocal-Model#18`, as repository owner): "I have changed the license to MIT on huggingface, that can apply to the Kim_Vocal_2 too, you are free to use these models and redistribute them in any way you like."
- **Earlier terms, superseded.** The card said `license: unknown` from the upload (2024-08-06), `license: gpl-3.0` from 2025-06-17 (`discussions/2`), and the author wrote in `discussions/1` (2024-08-20) that the weights were released "for personal / research usage". The MIT grant of 2026-04-22 is the current one; the checkpoint file itself (`sha256:87201f4d...`) has not changed since 2024-08-06. The GitHub code repository has no `LICENSE` file; the MIT text AfterTake keeps beside the ONNX weights is the one audiojs ships with its export.
- **`CC-BY-NC-SA-4.0` labels seen elsewhere are not this checkpoint's.** On Hugging Face they are on other Mel-Band RoFormer models (`Sucial/Aspiration_Mel_Band_Roformer`, `Sucial/Dereverb-Echo_Mel_Band_Roformer`; `becruily/mel-band-roformer-deux` is `CC-BY-NC-4.0`). Every redistribution of this checkpoint found (`mlx-community`, `audiojs`, `phuongnse`, `TrevorJS`, `mlboydaisuke`, `thepatch`, `Allinsama`) is tagged MIT; the `gpl-3.0` copies (`Intel/…openvino`, `mochiya98/…`) date from the GPL period.
- **Training data disclosure (`#3`, 2024-08-17).** In `KimberleyJensen/Mel-Band-Roformer-Vocal-Model#3` (2024-08-17), the author explicitly stated the model was trained on roughly 1,400 songs including **MUSDB18** and **MoisesDB** (plus donor datasets), both of which carry non-commercial/research terms (and MUSDB18 incorporates MedleyDB `CC BY-NC-SA` tracks). Accordingly, AfterTake classifies both `kim-melband-roformer` and `kim-melband-roformer-onnx` as `license_tier: "dataset_notice"` with `commercial_safe: false`, and requires explicit user notice consent before download or separation.

### SCNet-large provenance (checked 2026-12-14 at the sources)

- **Weights licence, from the rights holder.** In `starrytong/SCNet#35` ("License for pretrained weights", opened 2026-06-23), the repository owner `starrytong` answered on 2026-07-17 (https://github.com/starrytong/SCNet/issues/35#issuecomment-4999873539): "I confirm that the released SCNet and SCNet-large pretrained weights are distributed under the MIT License, consistent with the source code. You are welcome to redistribute the original checkpoints and format-converted versions, including ONNX exports, as part of your MIT-licensed tool, with appropriate attribution." Later comments on the issue (2026-11-22, 2026-12-01, 2026-12-03) ask about commercial use and the training data; none has an answer from the owner, and none takes the grant back.
- **The file AfterTake runs.** `audiojs/scnet-large` (Hugging Face, `license: mit`, revision `95f22d9e68f6cab78aef358f1a0de248d4edf805`, 2026-10-07) exports the checkpoint `SCNet-large_starrytong_fixed.ckpt` (`sha256:65900dfa07d6b6e5d784c0f143920200a4bd281d6e78a806c549d0b912d5885e`, Music-Source-Separation-Training release v1.0.9, `config_musdb18_scnet_large_starrytong.yaml`; model code `ZFTurbo/Music-Source-Separation-Training` `models/scnet` @ `84b1eac0887756b4f1a9d7a1ff49105939749ed2`, MIT) to `scnet-large.int8.onnx`. Graph checked on the file: `mix_spec` `[1, 4, 2049, 476]` in, `stems_spec` `[1, 16, 2049, 476]` out. audiojs reports MUSDB18 median SDR 10.96 / 10.26 / 8.20 / 6.92 dB (vocals / drums / bass / other) for the export.
- **Not settled by the licence: the training data.** SCNet and SCNet-large were trained on MUSDB18-HQ, whose audio is licensed for non-commercial research only (part of it is MedleyDB audio under `CC BY-NC-SA`). The audiojs card says plainly that whether those terms reach the weights "no project has settled". AfterTake therefore records them as `weights_license: "MIT (starrytong/SCNet#35) / MUSDB18-HQ trained"`, `license_tier: "dataset_notice"`, `commercial_safe: false`, asks for notice consent before download or execution, and marks songs built from them for review in the release checklist and `stem_provenance`.

### SubRoformer provenance

- **Weights licence & dataset disclosure.** `ArchiMickey/SubRoformer` (`docs/checkpoints.md`, `LICENSE`) explicitly releases code, checkpoints, and converted artifacts under MIT (covering commercial use, conversion, fine-tuning/distillation, and redistribution), while disclosing in `README.md` and `docs/checkpoints.md` that the released models were trained on **100 MUSDB18-HQ songs** and **500 internal songs** and advising downstream users to verify dataset terms. AfterTake classifies `subroformer` as `license_tier: "dataset_notice"` (`commercial_safe: false`) and requires explicit user consent before downloading or running it.

### 4-tier stem provenance & verified external lossless WAV workflow

- **4 provenance states (`license_tier`)**:
  1. `cleared` — commercially cleared weights and training/source provenance (e.g. `rmvpe-onnx`, `basic-pitch-onnx`, `beat-this-onnx`, `clap-onnx`, `aftertake-beat`, or user-confirmed cleared external WAV stems).
  2. `unverified` — external/imported stems whose license terms were not explicitly verified/cleared.
  3. `dataset_notice` — open MIT weights whose authors disclosed non-commercial/research datasets in training (`kim-melband-roformer`, `kim-melband-roformer-onnx`, `scnet-onnx`, `scnet-large-onnx`, `subroformer`).
  4. `author_restricted` — weights explicitly restricted to research/scientific use by authors or licensors (`htdemucs`, `htdemucs_6s`, `CC-BY-NC`).
- **Verified external lossless sample-locked WAV import (`import_stems --sample-locked`)**: For commercial releases that avoid local research/dataset-notice ML weights altogether, AfterTake accepts lossless external DAW or commercial-tool WAV stems (`external` / `import` providers) when they form a complete 2/4/6-stem split matching the song audio hash, pass uniform lag and raw sum checks (`<= -25 dB` pre-fold / `< -100 dB` residual in float64), unlocking pitch edits and Vocal Retake without invoking local ML separation weights.

## 4. Excluded Non-Commercial / Copyleft Components

- **NeuralNote v2 (`MuScriptor`)** model weights (`CC-BY-NC-4.0`) are **not** bundled or downloaded by AfterTake. Only standard multi-track `.mid` files exported by the user from external NeuralNote installations can be imported via `import_midi`.
- **DeFormer (`facebookresearch/DeFormer`, `facebook/DeFormer`)** code and weights (`CC-BY-NC-4.0`, non-commercial/research only; undisclosed training dataset) are **not** bundled or ported in AfterTake or its DMG. In the free open-source build, users who explicitly accept the non-commercial `CC-BY-NC-4.0` terms may optionally install it on demand into their own isolated folder (`~/Library/Application Support/AfterTake/runners/`) directly from the pinned official GitHub commit (`5adac7a7b51d...`) and Hugging Face revision (`5e8783ca563f...`) with SHA-256 verification, checked again on every reinstall (via `AFTERTAKE_DISABLE_NC_RUNNER_INSTALL=1` / `AppModel.allowNonCommercialRunnerInstall = false` this helper is disabled in any future commercial build). Stems produced externally by DeFormer or via this optional runner are always classified `author_restricted` (`commercial_safe: false`), also when the user renames the runner (the `managed-deformer-*` runner ID and the managed install's own executable carry the tier). Its 12 sounds come in as **up to 10 lanes**; they do not add up to the song sample for sample, so the runner is registered with `sample_locked: "off"` and its stems can be listened to and compared but **not used for retakes or pitch edits**. On macOS it runs on the CPU.
- **Optional External CLI Runners (`audio-separator[cpu]==0.49.1` MIT, `demucs==4.1.0` CLI with MIT code and `htdemucs` research-only weights `#327`, `uv` MIT/Apache-2.0)** are **not** bundled in the DMG. When a user explicitly agrees to a runner's terms, the app may install it on demand into `~/Library/Application Support/AfterTake/runners/` (using a pinned, checksum-verified `uv` under `~/Library/Application Support/AfterTake/tools/`, a managed CPython 3.12.13 and a PyPI cutoff date recorded in the install receipt) without modifying the signed app bundle. The Demucs CLI is `non_commercial_only` (consent required, its stems always `author_restricted`). `audio-separator` builds one dependency (`diffq`) from source, so it needs the Xcode command line tools; the individual checkpoints it fetches carry their own upstream licenses and remain `unverified` until cleared by the user. A runner the user registered by hand is never overwritten or removed by a managed install or uninstall.
- **Meta Stem Fission (`facebookresearch/stem-fission`, `facebook/stem-fission`)**, runners `stem-fission-small` (v1-Small, 4 stems) and `stem-fission-large-vocals` (v1-Large, vocals + instrumental), is **not** bundled or ported in AfterTake or its DMG, and it is **not an official Meta product**: AfterTake is not affiliated with or endorsed by Meta. Its code and weights are MIT (Meta), and it includes code from PupuM2D (MIT).
  - *Install*: only when a user agrees to the terms, into the same isolated runners folder (`~/Library/Application Support/AfterTake/runners/`, on Windows `%APPDATA%\AfterTake\runners\`), from GitHub commit `5f4ab8b5...` and Hugging Face revision `42d524af...`. The source archive, each checkpoint and both licence notices are checked against pinned SHA-256 values; `LICENSE` and `LICENSE_PupuM2D` are kept beside the checkpoints. The SHA-256 values of the source archive, the licence notices and the checkpoints are pinned in `engine/src/aftertake_engine/stems_runner_install.py`; the install receipt records the source commit, the Hugging Face revision and the checkpoint checksums.
  - *Provenance*: the training audio is undisclosed, so the stems are classified `unverified` (`commercial_safe: false`) until the user clears them.
  - *Import*: the runners are registered with `sample_locked: "require"`, so stems that do not add up to the song sample for sample are refused. The instrumental of `stem-fission-large-vocals` is the song minus the vocals. AfterTake's own small wrapper (MIT) runs the model with network access blocked.
- **GPL/AGPL code is not in the DMG.** The GPL/AGPL engines `Rubber Band`, `Pedalboard`, `Matchering`, `Essentia`, `StemDeck` and `Synkopa` are not used at all. The GPL FFmpeg build that `imageio-ffmpeg` downloads is used only in a development checkout and CI; the DMG ships the LGPL-2.1-or-later FFmpeg instead (section 1a), and the bundler refuses a GPL or nonfree one.
- **LGPL and MPL components are in the DMG**, unmodified and with their licence texts: FFmpeg (LGPL-2.1+, a separate program), libsoxr (LGPL-2.1+) and LAME (LGPL-2.0+) inside mlx-audio-io, certifi and tqdm (MPL-2.0). See section 1a for where their texts and sources are.

---

## 5. Windows Core Rust Crates (`windows/Cargo.lock`)

The Windows app's core (`windows/core`, crate `aftertake-core`, MIT) uses only permissively licensed crates and no UI toolkit. `windows/core/tests/licenses.rs` asks cargo for the licence of every crate in `Cargo.lock` and fails the build on one that is not on this list's terms (no GPL, LGPL or MPL), on a UI toolkit crate, and on a UI part of Microsoft's binding crates being turned on.

Linked into the library on every platform:

- **serde**, **serde_core**, **serde_json**, **itoa** — MIT OR Apache-2.0
- **memchr** — Unlicense OR MIT
- **zmij** — MIT
- **unicode-normalization** — (MIT OR Apache-2.0) AND Unicode-3.0 (Unicode data tables)
- **tinyvec** — Zlib OR Apache-2.0 OR MIT
- **cpal** (the audio output: WASAPI on Windows, CoreAudio on macOS) — Apache-2.0 (`Copyright (c) The CPAL contributors`)
- **dasp_sample** — MIT OR Apache-2.0
- **memmap2** (decoded audio is read through a memory map of the app's own copy) — MIT OR Apache-2.0

Linked into `aftertake_core.dll` (Windows builds only):

- **windows-sys**, **windows-targets** and its import library `windows_x86_64_msvc` (plain Win32 declarations: Job Objects, threads, file times) — MIT OR Apache-2.0
- **windows**, **windows-core**, **windows-collections**, **windows-future**, **windows-numerics**, **windows-result**, **windows-strings**, **windows-threading**, **windows-link** (Microsoft's bindings, used by cpal for WASAPI; only the audio, COM and device-property parts are turned on, no WinUI, XAML or WebView binding) — MIT OR Apache-2.0

Linked into `libaftertake_core.dylib` (macOS builds, used for development and CI; not shipped):

- **coreaudio-rs** — MIT OR Apache-2.0
- **objc2**, **objc2-encode**, **objc2-foundation**, **block2** — MIT
- **objc2-core-audio**, **objc2-core-audio-types**, **objc2-audio-toolbox**, **objc2-core-foundation**, **dispatch2** — Zlib OR Apache-2.0 OR MIT
- **mach2** — BSD-2-Clause OR MIT OR Apache-2.0
- **bitflags**, **libc** — MIT OR Apache-2.0

C++ compiled into the library (`windows/core/native/player_stretch.cpp`, playback speed with the pitch kept):

- **Signalsmith Stretch** and **Signalsmith Linear** — MIT License (`Copyright (c) Signalsmith Audio`). The same vendored headers the engine uses (`engine/src/aftertake_engine/_native/`, revisions and checksums in section 1); the core compiles them statically and exports none of their symbols.

Used only while building (procedural macros and build scripts, not part of the library):

- **serde_derive**, **syn**, **quote**, **proc-macro2**, **windows-implement**, **windows-interface** — MIT OR Apache-2.0
- **unicode-ident** — (MIT OR Apache-2.0) AND Unicode-3.0
- **cc**, **find-msvc-tools**, **shlex** (compile the C++ above) — MIT OR Apache-2.0

`Cargo.lock` also names the crates cpal would use on platforms AfterTake is not built for (Linux `alsa`, Android `ndk` / `jni`, the web `wasm-bindgen` / `web-sys`, iOS `objc2-avf-audio`, and what they need). They are never compiled into an AfterTake build; all are MIT, Apache-2.0, BSD or Zlib licensed, and the licence test checks them too.

---

## Appendix A. Sparkle 2 licence (verbatim, from the 2.11.0 release)

```text
Copyright (c) 2006-2013 Andy Matuschak.
Copyright (c) 2009-2013 Elgato Systems GmbH.
Copyright (c) 2011-2014 Kornel Lesiński.
Copyright (c) 2015-2017 Mayur Pawashe.
Copyright (c) 2014 C.W. Betts.
Copyright (c) 2014 Petroules Corporation.
Copyright (c) 2014 Big Nerd Ranch.
All rights reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

=================
EXTERNAL LICENSES
=================

bspatch.c and bsdiff.c, from bsdiff 4.3 <http://www.daemonology.net/bsdiff/>:

Copyright 2003-2005 Colin Percival
All rights reserved

Redistribution and use in source and binary forms, with or without
modification, are permitted providing that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.

--

sais.c and sais.h, from sais-lite (2010/08/07) <https://sites.google.com/site/yuta256/sais>:

The sais-lite copyright is as follows:

Copyright (c) 2008-2010 Yuta Mori All Rights Reserved.

Permission is hereby granted, free of charge, to any person
obtaining a copy of this software and associated documentation
files (the "Software"), to deal in the Software without
restriction, including without limitation the rights to use,
copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following
conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
OTHER DEALINGS IN THE SOFTWARE.

--

Portable C implementation of Ed25519, from https://github.com/orlp/ed25519

Copyright (c) 2015 Orson Peters <orsonpeters@gmail.com>

This software is provided 'as-is', without any express or implied warranty. In no event will the
authors be held liable for any damages arising from the use of this software.

Permission is granted to anyone to use this software for any purpose, including commercial
applications, and to alter it and redistribute it freely, subject to the following restrictions:

1. The origin of this software must not be misrepresented; you must not claim that you wrote the
   original software. If you use this software in a product, an acknowledgment in the product
   documentation would be appreciated but is not required.

2. Altered source versions must be plainly marked as such, and must not be misrepresented as
   being the original software.

3. This notice may not be removed or altered from any source distribution.

--

SUSignatureVerifier.m:

Copyright (c) 2011 Mark Hamlin.

All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted providing that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```
