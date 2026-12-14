"""Search local song regions with LAION CLAP audio/text embeddings."""
from __future__ import annotations

import hashlib
import os
import tempfile
import unicodedata
from pathlib import Path
from zipfile import BadZipFile

import numpy as np

from . import _os
from . import models, similar
from .messages import t as tr
from .project import Project, ProjectError, decode, now_iso, read_json, safe_project_path

MODEL_ID = "clap-onnx"
WIN_S, HOP_S = 3.0, 1.5
PREPROCESS_VERSION = 1
CLAP_SR = 48000
EXTRA = "시맨틱 검색을 쓰려면 [ml-onnx] 선택 패키지가 필요합니다: uv sync --extra ml-onnx"


def available() -> bool:
    """Whether a marker can use CLAP without downloading weights."""
    if not models.model_status(MODEL_ID)["cached"]:
        return False
    try:
        import onnxruntime  # noqa: F401 - optional runtime probe
    except ImportError:
        return False
    return True


def _text_parts(text: str):
    """RoBERTa ByteLevel pretokenization for a query whose whitespace has been normalized."""
    contractions = ("'s", "'t", "'re", "'ve", "'m", "'ll", "'d")

    def category(char):
        kind = unicodedata.category(char)[0]
        return kind if kind in ("L", "N") else "P"

    pos = 0
    while pos < len(text):
        if text[pos] == "'" and (end := next((pos + len(k) for k in contractions if text.startswith(k, pos)), 0)):
            yield text[pos:end]
            pos = end
            continue
        end = pos + (text[pos] == " ")
        kind = category(text[end])
        end += 1
        while end < len(text) and text[end] != " " and category(text[end]) == kind:
            end += 1
        yield text[pos:end]
        pos = end


class _RobertaTokenizer:
    def __init__(self, path: Path):
        tokenizer = read_json(path)
        if not tokenizer or tokenizer["model"]["type"] != "BPE":
            raise ProjectError(tr("CLAP 모델에 RoBERTa 토크나이저(tokenizer.json)가 필요해요."))
        model = tokenizer["model"]
        self.vocab = model["vocab"]
        self.merges = {tuple(pair.split() if isinstance(pair, str) else pair): i
                       for i, pair in enumerate(model["merges"])}
        direct = set(range(33, 127)) | set(range(161, 173)) | set(range(174, 256))
        extended = dict(zip(sorted(set(range(256)) - direct), range(256, 512)))
        self.alphabet = [chr(extended.get(i, i)) for i in range(256)]

    def encode(self, text: str) -> np.ndarray:
        ids = [self.vocab["<s>"]]
        for part in _text_parts(text):
            symbols = [self.alphabet[b] for b in part.encode("utf-8")]
            while len(symbols) > 1:
                # Merge every occurrence of the lowest-ranked adjacent pair in this pre-token.
                pairs = list(zip(symbols, symbols[1:]))
                pair = min(pairs, key=lambda p: self.merges.get(p, np.inf))
                if pair not in self.merges:
                    break
                merged, i = [], 0
                while i < len(symbols):
                    if i + 1 < len(symbols) and (symbols[i], symbols[i + 1]) == pair:
                        merged.append("".join(pair))
                        i += 2
                    else:
                        merged.append(symbols[i])
                        i += 1
                symbols = merged
            ids.extend(self.vocab.get(piece, self.vocab["<unk>"]) for piece in symbols)
            if len(ids) >= 511:
                break
        return np.asarray([ids[:511] + [self.vocab["</s>"]]], dtype=np.int64)


def _clap_mel_filters() -> np.ndarray:
    # Slaney triangles with area normalization, as used by the unfused CLAP feature extractor.
    linear = 200 / 3
    log_step = np.log(6.4) / 27
    max_mel = 15 + np.log(14000 / 1000) / log_step
    mels = np.linspace(50 / linear, max_mel, 66)
    edges = np.where(mels < 15, linear * mels, 1000 * np.exp(log_step * (mels - 15)))
    freq = np.fft.rfftfreq(1024, 1 / CLAP_SR)[:, None]
    slopes = freq - edges
    up = slopes[:, :-2] / np.diff(edges)[:-1]
    down = -slopes[:, 2:] / np.diff(edges)[1:]
    return (np.maximum(0, np.minimum(up, down)) * (2 / (edges[2:] - edges[:-2]))).astype(np.float32)


class _ClapOnnx:
    sample_rate = CLAP_SR

    def __init__(self, model_path: Path, ort):
        self.model_sha = models.sha256_file(model_path)
        self.tokenizer = _RobertaTokenizer(model_path.with_name("tokenizer.json"))
        self.session = ort.InferenceSession(str(model_path), providers=["CPUExecutionProvider"])
        self.options = ort.RunOptions()
        self.options.only_execute_path_to_fetches = True
        self.input_names = {item.name for item in self.session.get_inputs()}
        self.mel = _clap_mel_filters()
        self.window = np.hanning(1025)[:-1].astype(np.float32)

    def _features(self, windows: list[np.ndarray]) -> np.ndarray:
        padded = np.zeros((len(windows), 10 * CLAP_SR), dtype=np.float32)
        for i, audio in enumerate(windows):
            # CLAP's repeatpad repeats whole windows, then zero-pads to ten seconds.
            repeated = np.tile(audio, padded.shape[1] // len(audio))
            padded[i, :len(repeated)] = repeated
        centered = np.pad(padded, ((0, 0), (512, 512)), mode="reflect")
        frames = np.lib.stride_tricks.sliding_window_view(centered, 1024, axis=1)[:, ::480]
        power = np.abs(np.fft.rfft(frames * self.window, axis=2)) ** 2
        return (10 * np.log10(np.maximum(1e-10, power @ self.mel)))[:, None].astype(np.float32)

    def _run(self, output: str, ids: np.ndarray, features: np.ndarray) -> np.ndarray:
        inputs = {"input_ids": ids, "attention_mask": np.ones_like(ids), "input_features": features}
        if "is_longer" in self.input_names:
            inputs["is_longer"] = np.zeros((len(features), 1), dtype=bool)
        return self.session.run([output], inputs, self.options)[0]

    def embed_audio(self, windows: list[np.ndarray], sr: int) -> np.ndarray:
        return self._run("audio_embeds", self.tokenizer.encode(""), self._features(windows))

    def embed_text(self, text: str) -> np.ndarray:
        dummy = np.zeros((1, 1, 1001, 64), dtype=np.float32)
        return self._run("text_embeds", self.tokenizer.encode(text), dummy)[0]


def _load_embedder(allow_download: bool) -> _ClapOnnx:
    try:
        import onnxruntime as ort
    except ImportError as exc:
        raise ProjectError(tr(EXTRA)) from exc
    path = models.resolve_model(MODEL_ID, allow_download=allow_download)
    return _ClapOnnx(path, ort)


def _bounds(frames: int, sr: int) -> tuple[np.ndarray, np.ndarray]:
    win, hop = round(WIN_S * sr), round(HOP_S * sr)
    last = max(0, frames - win + hop - 1) // hop * hop
    starts = np.arange(0, last + 1 if frames else 0, hop, dtype=np.int64)
    return starts, np.minimum(starts + win, frames)


def _read_cache(path: Path, audio_sha: str, model_sha: str, sr: int, dim: int):
    try:
        with np.load(path, allow_pickle=False) as cache:
            if (cache["audio_sha256"].item() != audio_sha or cache["model_sha"].item() != model_sha
                    or cache["win_s"].item() != WIN_S or cache["hop_s"].item() != HOP_S
                    or cache["dim"].item() != dim or cache["sample_rate"].item() != sr
                    or cache["preprocess_version"].item() != PREPROCESS_VERSION):
                return None
            starts, ends, embeddings = cache["starts"], cache["ends"], cache["embeddings"]
            frames = cache["audio_frames"].item()
            if (starts.ndim != 1 or type(frames) is not int or frames < 0
                    or frames > (len(starts) + 1) * round(WIN_S * sr)
                    or embeddings.shape != (len(starts), dim) or embeddings.dtype != np.float32
                    or not np.isfinite(embeddings).all()):
                return None
            expected_starts, expected_ends = _bounds(frames, sr)
            if not np.array_equal(starts, expected_starts) or not np.array_equal(ends, expected_ends):
                return None
            return starts, ends, embeddings
    except (OSError, ValueError, TypeError, KeyError, EOFError, BadZipFile):
        return None


def _audio_embeddings(project: Project, source: Path, embedder, audio_sha: str, model_sha: str, sr: int, dim: int):
    path = safe_project_path(project.root, "work/clap-embeddings.npz", allowed_subdirs=("work",))
    cached = _read_cache(path, audio_sha, model_sha, sr, dim)
    if cached is not None:
        return cached
    meta = project.meta
    audio = decode(source, sr, int(meta.get("channels", 2))).mean(axis=1)
    if not np.isfinite(audio).all():
        raise ProjectError(tr("원곡에 NaN 또는 Inf 샘플이 있어요."))
    starts, ends = _bounds(len(audio), sr)
    embeddings = np.empty((len(starts), dim), dtype=np.float32)
    for i in range(0, len(starts), 4):
        windows = [audio[a:b] for a, b in zip(starts[i:i + 4], ends[i:i + 4], strict=True)]
        chunk = np.asarray(embedder.embed_audio(windows, sr), dtype=np.float32)
        if chunk.shape != (len(windows), dim) or not np.isfinite(chunk).all():
            raise ProjectError(tr("CLAP의 오디오 임베딩 형식이 올바르지 않아요."))
        embeddings[i:i + len(windows)] = chunk
    with project.lock():
        if models.sha256_file(project.audio_path) != audio_sha:
            raise ProjectError(tr("시맨틱 검색 중 원곡 파일이 바뀌었어요. 다시 검색해 주세요."))
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, name = tempfile.mkstemp(prefix=".clap-embeddings-", suffix=".tmp.npz", dir=path.parent)
        os.close(fd)
        tmp = Path(name)
        try:
            np.savez_compressed(tmp, audio_sha256=audio_sha, model_sha=model_sha, win_s=WIN_S, hop_s=HOP_S,
                                dim=dim, sample_rate=sr, preprocess_version=PREPROCESS_VERSION,
                                audio_frames=len(audio), starts=starts, ends=ends, embeddings=embeddings)
            _os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)
    return starts, ends, embeddings


def _search_audio(project: Project, query: str, limit: int, *, allow_download: bool = False,
                  _embedder=None, mark: dict | None = None) -> dict:
    norm_query = " ".join(query.strip().split())
    if not norm_query:
        raise ProjectError(tr("시맨틱 검색어를 입력해 주세요."))
    if not isinstance(limit, int) or limit < 1:
        raise ProjectError(tr("검색 결과 수는 1 이상이어야 해요."))
    source = project.audio_path
    audio_sha = models.sha256_file(source)
    try:
        embedder = _load_embedder(allow_download) if _embedder is None else _embedder
        model_sha = getattr(embedder, "model_sha", None)
        if model_sha is None:
            model_sha = f"{type(embedder).__module__}.{type(embedder).__qualname__}"
        embedding = np.asarray(embedder.embed_text(norm_query), dtype=np.float64).reshape(-1)
        norm = np.linalg.norm(embedding)
        if not np.isfinite(norm) or norm == 0:
            raise ProjectError(tr("CLAP의 텍스트 임베딩 형식이 올바르지 않아요."))
        sr = int(getattr(embedder, "sample_rate", project.meta["sample_rate"]))
        starts, ends, audio = _audio_embeddings(project, source, embedder, audio_sha, model_sha, sr, len(embedding))
    except ProjectError:
        raise
    except Exception as exc:
        raise ProjectError(tr("CLAP 모델로 소리를 검색하지 못했어요: {error}", error=exc)) from exc

    audio = audio.astype(np.float64)
    norms = np.linalg.norm(audio, axis=1)
    scores = (audio @ (embedding / norm)) / np.maximum(norms, 1e-20)
    selected: list[tuple[int, int]] = []
    found = []
    if mark is not None:
        selected.append((round(mark["start"] * sr), round(mark["end"] * sr)))
    for i in np.argsort(-scores, kind="stable"):
        a, b = int(starts[i]), int(ends[i])
        if norms[i] == 0 or any(a < end and b > start for start, end in selected):
            continue
        selected.append((a, b))
        found.append({"start": round(a / sr, 3), "end": round(b / sr, 3),
                      "score": round(float(np.clip(scores[i], -1, 1)), 4)})
        if len(found) == limit:
            break
    mark_id = mark["id"] if mark is not None else "clap-" + hashlib.sha256(norm_query.encode()).hexdigest()[:16]
    span = [mark["start"], mark["end"]] if mark is not None else None
    if models.sha256_file(project.audio_path) != audio_sha:
        raise ProjectError(tr("시맨틱 검색 중 원곡 파일이 바뀌었어요. 다시 검색해 주세요."))
    return similar.save_search(project, {"mark_id": mark_id, "mark": span, "template": span,
                                        "algorithm": similar.SEMANTIC_ALGORITHM, "query": norm_query,
                                        "at": now_iso(), "suggestions": found})


def search_audio(project: Project, query: str, limit: int = 8, *, allow_download: bool = False, _embedder=None) -> dict:
    """Store high-scoring non-overlapping CLAP regions for a normalized text query.

    An injected embedder implements embed_text(query) and embed_audio(windows, sr) and may expose model_sha
    and sample_rate. Audio windows are mono and carry their original duration, including a short final window.
    """
    return _search_audio(project, query, limit, allow_download=allow_download, _embedder=_embedder)
