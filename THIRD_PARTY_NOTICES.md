# Third-Party Notices & Open-Source Licenses

AfterTake itself (Swift macOS app in `app/` and Python engine in `engine/`) is licensed under the **MIT License**.

This file documents the licenses and separation boundaries for bundled, runtime, and optional on-demand open-source components integrated during Phase 0–2.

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
  - Note: Pre-built FFmpeg binaries supplied by `imageio-ffmpeg` on macOS arm64 are compiled with GPL options (`--enable-gpl`, `--enable-libopus`, `--enable-libvorbis`) and remain subject to the FFmpeg binary's own GNU GPL / LGPL terms as an external subprocess executable.

---

## 2. Swift macOS App Components (`app/`)

- **CTinySoundFont** (`app/Sources/CTinySoundFont/include/tsf.h`, pinned commit `790a219810cb0fca5defa8cdbd88e2487e5efc7a`, `sha256:70d55963c98f60ebb81518eaa1f25d46888d5180eb5f5289fd6b74ffc177d197`) — **MIT License** (`schellingb/TinySoundFont`, `Copyright (C) 2017-2025 Bernhard Schelling`, based on SFZero by Steve Folta, `Copyright (C) 2012-2016 Steve Folta`, MIT License):
  > Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:
  > The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
  > THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
- **CFFTConvolver** (`app/Sources/CFFTConvolver/`, pinned `HiFi-LoFi/FFTConvolver` @ `f2cdeb04c42141d2caec19ca4f137398b2a76b85`, `FFTConvolver.cpp` sha256 `4231ff04...`, `AudioFFT.cpp` sha256 `b00fcb12...`, plus zero-allocation `clearState()` helper added in `FFTConvolver.cpp`/`FFTConvolver.h` and exposed via `convolver_bridge.cpp`) — **MIT License** (`Copyright (c) 2017 HiFi-LoFi`).
- **Apple AVFoundation / AudioToolbox (`AVAudioUnitSampler`, Core Audio, macOS `gs_instruments.dls`)** — Apple macOS system frameworks and built-in DLS assets; not redistributed in the repository.

---

## 3. Optional ML Packages & On-Demand Cached AI Models (`models_manifest.json`)

Optional Python runtime packages (`uv sync --extra ml-onnx` / `--extra ml-mlx` / `--extra all-ml`):

- **onnxruntime** — MIT License (`Microsoft Corporation`)
- **swift-f0** — MIT License (`lars76/swift-f0`)
- **huggingface-hub** — Apache-2.0 License
- **mlx** — MIT License (`Apple Inc.`)
- **mlx-audio-io** — MIT License (`Lucas Newman`)
- **mlx-audio-separator** — MIT License
- **demucs-mlx** — MIT License (`ssmall256/demucs-mlx`)

Optional AI models are downloaded on demand into `~/Library/Caches/AfterTake/models/` (never bundled inside `AfterTake.app` or saved into `projects/`). Code licenses and pre-trained model weights licenses are tracked separately:

| Model ID | Source Repository | Code License | Weights License | Attribution / Notice |
|---|---|---|---|---|
| `basic-pitch-onnx` | `spotify/basic-pitch` @ `dfb20ef5` (`nmp.onnx`) | Apache-2.0 | **Apache-2.0** | `Copyright 2022 Spotify AB`. Subject to the Apache License, Version 2.0 (`sha256:2c3c1d14...`). |
| `rmvpe-onnx` | `Dream-High/RMVPE` / `Scicom-intl/rmvpe-onnx` @ `df25b8a1` | Apache-2.0 | **MIT** | Derived from Dream-High RMVPE / RVC `rmvpe.pt` (`sha256:648e1a7b...`). |
| `swift-f0` | `lars76/swift-f0` | MIT | **MIT** | Embedded ONNX F0 detector packaged with `swift-f0`. |
| `beat-this-onnx` | `CPJKU/beat_this` / `musetric/beat-this-onnx` @ `25308706` | MIT | **MIT** | `beat_this.onnx` + `mel-filterbank.bin` + `config.json`. See upstream `CPJKU/beat_this` dataset provenance notes. |
| `clap-onnx` | `LAION-AI/CLAP` (`Xenova/clap-htsat-unfused` @ `c28f2883`) | CC0-1.0 / MIT | **Apache-2.0** | Contrastive Language-Audio Pretraining weights (`onnx/model.onnx`, `tokenizer.json`, `config.json`). |
| `kim-melband-roformer` | `KimberleyJensen/Mel-Band-Roformer-Vocal-Model` / `mlx-community/mel-roformer-kim-vocal-2-mlx` @ `64cbfcb004e39430e5f584552c05949440ec39ce` | MIT | **MIT** | Upstream author `KimberleyJensen`, MLX conversion `mlx-community` (`sha256:312c38e5...`). Weights carry MIT license metadata, though the public model card does not publish a complete training dataset list. |
| `htdemucs` / `htdemucs_6s` | `ssmall256/demucs-mlx` @ `35ecb1a9` (from `facebookresearch/demucs`) | MIT | **Research Notice (`#327`)** | Converted MLX checkpoint carries MIT metadata on Hugging Face, but upstream Meta `facebookresearch/demucs#327` notes training on MUSDB18 research datasets; explicit user consent is required before downloading/using in AfterTake. |

## 4. Excluded Non-Commercial / Copyleft Components

- **NeuralNote v2 (`MuScriptor`)** model weights (`CC-BY-NC-4.0`) are **not** bundled or downloaded by AfterTake. Only standard multi-track `.mid` files exported by the user from external NeuralNote installations can be imported via `import_midi`.
- Copyleft GPL/AGPL engines (`Rubber Band`, `Pedalboard`, `Matchering`, `Essentia`, `StemDeck`, `Synkopa`) are excluded from AfterTake binaries and Python runtime dependencies.
