"""Standalone command line around Meta Stem Fission for AfterTake's managed runner.

stems_runner_install packs this one file as the module `aftertake_stem_fission` of a small wheel and installs it
beside `stem_fission` in the runner's own environment. It therefore imports nothing of `aftertake_engine`: only
the standard library, torch, soundfile, numpy (soundfile's arrays) and stem_fission.

It never downloads: the pinned checkpoints are checked (size and SHA-256) before the model is loaded, and network
calls are refused from then on. Stems appear in `<output-dir>/stems/` all at once or not at all.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

MODELS = ("v1-Small", "v1-Large")
QUALITIES = ("medium", "high", "highest")
MODES = ("four", "pair")
DEVICES = ("auto", "cpu", "mps", "cuda")
FOUR_ROLES = frozenset({"vocals", "drums", "bass", "other"})
MAX_SAMPLE_RATE = 192_000
DIRECT_WAV_SUBTYPES = ("PCM_16", "PCM_24", "PCM_32", "FLOAT")

# facebook/stem-fission at revision 42d524af9997186360cc6a5dcc227c6100ac178a: (file name, bytes, SHA-256)
_SMALL = (
    ("stem-fission-v1-Small-encoder-da2aaa09.pt", 1612655987,
     "da2aaa09c546e89a4cb7329797e0dc8c7430befb42652e62fe184f6b71b3ceee"),
    ("stem-fission-v1-Small-separator-967e9642.pt", 161745483,
     "967e9642af28005e741453542be00846cccb0dbd58bff67c0164514f60ebcef3"),
)
_LARGE_PAIR = (
    ("stem-fission-v1-Large-encoder-8045edcd.pt", 3358700595,
     "8045edcdb23bb2c459b9a8ffc6d4654a3938d0bc255d7e64f1b551ba56318269"),
    ("stem-fission-v1-Large-vocals-9b7b98a7.pt", 259305076,
     "9b7b98a72ad7f755ece33f4487fbeaedb1675a5706ea5548097a0d4332ce6331"),
)
# AfterTake installs only the two files of `_LARGE_PAIR`; four stems from v1-Large need these two as well
_LARGE_REST = (
    ("stem-fission-v1-Large-drums-d6cba0a7.pt", 259293975,
     "d6cba0a7d0a549e09a0ade99a0e9678b76b4d3e05b6840b868324fe23a35fac2"),
    ("stem-fission-v1-Large-bass-ebeedc44.pt", 259293690,
     "ebeedc44bbda1b64a4640c20b218326ae4bb34ce2ac99e070b604f1d72b54f5d"),
)
CHECKPOINTS: dict[tuple[str, str], tuple[tuple[str, int, str], ...]] = {
    ("v1-Small", "four"): _SMALL,
    ("v1-Small", "pair"): _SMALL,
    ("v1-Large", "pair"): _LARGE_PAIR,
    ("v1-Large", "four"): _LARGE_PAIR + _LARGE_REST,
}


class WrapperError(Exception):
    """Something the user can act on: printed as one line, without a traceback."""


def _is_link(path: Path) -> bool:
    return path.is_symlink() or path.is_junction()


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(prog="aftertake-stem-fission", description="Split a song with Stem Fission, offline.")
    p.add_argument("input", type=Path)
    p.add_argument("--weights-dir", type=Path, required=True)
    p.add_argument("--output-dir", type=Path, required=True)
    p.add_argument("--channels", type=int, choices=(1, 2), required=True)
    p.add_argument("--sample-rate", type=int, required=True)
    p.add_argument("--device", choices=DEVICES, default="auto")
    p.add_argument("--model", choices=MODELS, default="v1-Small")
    p.add_argument("--quality", choices=QUALITIES, default="medium")
    p.add_argument("--mode", choices=MODES, default="four")
    return p.parse_args(argv)


def validate_paths(opts: argparse.Namespace) -> None:
    if _is_link(opts.input) or not opts.input.is_file():
        raise WrapperError(f"the input is not a regular file: {opts.input}")
    if _is_link(opts.output_dir) or not opts.output_dir.is_dir():
        raise WrapperError(f"the output folder does not exist or is a link: {opts.output_dir}")
    if any(opts.output_dir.iterdir()):
        raise WrapperError(f"the output folder is not empty: {opts.output_dir}")
    if not 1 <= opts.sample_rate <= MAX_SAMPLE_RATE:
        raise WrapperError(f"the sample rate is out of range: {opts.sample_rate}")


def verify_checkpoints(weights_dir: Path, model: str, mode: str) -> None:
    """Every pinned file of this model and mode, as published: no link, no path outside the folder, same bytes."""
    if _is_link(weights_dir) or not weights_dir.is_dir():
        raise WrapperError(f"the weights folder does not exist or is a link: {weights_dir}")
    root = weights_dir.resolve()
    for name, size, sha256 in CHECKPOINTS[(model, mode)]:
        path = weights_dir / name
        if _is_link(path) or not path.resolve().is_relative_to(root):
            raise WrapperError(f"the checkpoint is a link or outside the weights folder: {name}")
        if not path.is_file():
            raise WrapperError(f"the checkpoint is missing: {name}")
        if path.stat().st_size != size:
            raise WrapperError(f"the checkpoint has the wrong size: {name}")
        with path.open("rb") as f:
            if hashlib.file_digest(f, "sha256").hexdigest() != sha256:
                raise WrapperError(f"the checkpoint failed its SHA-256 check: {name}")


def block_network(torch) -> None:
    """Refuse downloads from here on: with the checkpoints verified, any attempt is a mistake."""
    def blocked(*_args, **_kwargs):
        raise RuntimeError("network access is blocked while Stem Fission runs")

    socket.create_connection = blocked
    socket.socket.connect = blocked
    urllib.request.urlopen = blocked
    torch.hub.download_url_to_file = blocked


def resolve_device(torch, requested: str) -> str:
    def mps_ok() -> bool:
        return bool(hasattr(torch.backends, "mps") and torch.backends.mps.is_available())

    if requested == "auto":
        if os.environ.get("AFTERTAKE_RUNNER_DEVICE", "").strip().lower() == "cpu":
            return "cpu"
        return "cuda" if torch.cuda.is_available() else "mps" if mps_ok() else "cpu"
    if requested == "cuda" and not torch.cuda.is_available():
        raise WrapperError("CUDA is not available on this computer")
    if requested == "mps" and not mps_ok():
        raise WrapperError("MPS is not available on this computer")
    return requested


def _read_wav(torch, sf, path: Path, channels: int, sample_rate: int):
    """The samples of an uncompressed WAV that already has the song's form, or None when ffmpeg has to decode."""
    try:
        with sf.SoundFile(str(path)) as f:
            if (f.format not in ("WAV", "WAVEX") or f.subtype not in DIRECT_WAV_SUBTYPES
                    or f.channels != channels or f.samplerate != sample_rate):
                return None
            return torch.from_numpy(f.read(dtype="float32", always_2d=True).T.copy())
    except sf.LibsndfileError:
        return None                                     # a format libsndfile does not know (M4A)


def _find_ffmpeg() -> str | None:
    """The ffmpeg AfterTake names (its file name may carry a version), else one on PATH."""
    named = os.environ.get("AFTERTAKE_FFMPEG")
    if named and Path(named).is_file() and os.access(named, os.X_OK):
        return named
    return shutil.which("ffmpeg")


def _read_ffmpeg(torch, path: Path, channels: int, sample_rate: int):
    import numpy as np

    ffmpeg = _find_ffmpeg()
    if not ffmpeg:
        raise WrapperError("ffmpeg was not found, and this file needs it to be decoded")
    done = subprocess.run(
        [ffmpeg, "-v", "error", "-i", str(path), "-f", "f32le", "-ac", str(channels), "-ar", str(sample_rate), "-"],
        stdin=subprocess.DEVNULL, capture_output=True, check=False,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),      # no console window on Windows
    )
    if done.returncode != 0:
        lines = done.stderr.decode("utf-8", errors="replace").strip().splitlines()
        raise WrapperError(f"ffmpeg could not decode the input: {lines[-1] if lines else done.returncode}")
    if not done.stdout:
        raise WrapperError("the input has no audio")
    if len(done.stdout) % (4 * channels):
        raise WrapperError("ffmpeg's output was cut off in the middle of a frame")
    return torch.from_numpy(np.frombuffer(done.stdout, np.float32).reshape(-1, channels).T.copy())


def load_audio(torch, sf, path: Path, channels: int, sample_rate: int):
    """Float32 samples [channels, samples] at the song's own rate."""
    x = _read_wav(torch, sf, path, channels, sample_rate)
    if x is None:
        x = _read_ffmpeg(torch, path, channels, sample_rate)
    if x.shape[-1] == 0:
        raise WrapperError("the input has no audio")
    if not torch.isfinite(x).all():
        raise WrapperError("the input has broken samples (NaN or Inf)")
    if not torch.any(x):
        raise WrapperError("the input is silent")
    return x


def check_stems(torch, stems: dict, x, *, mode: str, channels: int) -> dict:
    """The model's stems in the song's channels. Only a pair gets a part made by subtraction: four stems stay as
    the model gave them, so AfterTake's own sum check still means something."""
    expected = frozenset({"vocals"}) if mode == "pair" else FOUR_ROLES
    if set(stems) != expected:
        raise WrapperError(f"unexpected stems: {', '.join(sorted(stems))}")
    out = {}
    for role, y in stems.items():
        if tuple(y.shape) != (2, x.shape[-1]):
            raise WrapperError(f"the {role} stem has the wrong shape: {tuple(y.shape)}")
        if not torch.isfinite(y).all():
            raise WrapperError(f"the {role} stem has broken samples (NaN or Inf)")
        # averaged here: ffmpeg's own stereo-to-mono of a float file comes out 3 dB louder than the song
        out[role] = y.mean(0, keepdim=True) if channels == 1 else y
    if mode == "pair":
        out["instrumental"] = x - out["vocals"]
    return out


def write_stems(torch, sf, stems: dict, output_dir: Path, sample_rate: int) -> Path:
    """Write 32-bit float WAVs to a temp folder, read each back, then give the folder its name."""
    target = output_dir / "stems"
    with tempfile.TemporaryDirectory(dir=output_dir, prefix=".work-", ignore_cleanup_errors=True) as work:
        staged = Path(work) / "stems"
        staged.mkdir()
        for role, y in stems.items():
            path = staged / f"{role}.wav"
            sf.write(str(path), y.T.contiguous().numpy(), sample_rate, subtype="FLOAT")
            back, rate = sf.read(str(path), always_2d=True, dtype="float32")
            z = torch.from_numpy(back.T.copy())
            if rate != sample_rate or not torch.isfinite(z).all() or not torch.equal(y, z):
                raise WrapperError(f"the {role} stem did not read back as written")
        if target.exists():
            raise WrapperError(f"the stems folder already exists: {target}")
        staged.rename(target)
    return target


def run(opts: argparse.Namespace) -> Path:
    validate_paths(opts)
    print("Checking the Stem Fission checkpoints…", flush=True)
    verify_checkpoints(opts.weights_dir, opts.model, opts.mode)

    import soundfile as sf
    import torch

    block_network(torch)
    from stem_fission import StemSeparator

    device = resolve_device(torch, opts.device)
    x = load_audio(torch, sf, opts.input, opts.channels, opts.sample_rate)
    print(f"Loading Stem Fission {opts.model} ({device})…", flush=True)
    sep = StemSeparator.from_pretrained(
        opts.model,
        stems=["vocals"] if opts.mode == "pair" else None,
        quality=opts.quality,
        device=device,
        weights_dir=opts.weights_dir,
    )
    print("Separating…", flush=True)
    stems = check_stems(torch, sep.separate(x, opts.sample_rate), x, mode=opts.mode, channels=opts.channels)
    target = write_stems(torch, sf, stems, opts.output_dir, opts.sample_rate)
    print(f"Wrote {len(stems)} stems.", flush=True)
    return target


def main(argv: list[str] | None = None) -> int:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")
    try:
        run(parse_args(argv))
    except WrapperError as exc:
        print(f"Error: {exc}", file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
