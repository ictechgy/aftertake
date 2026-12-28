"""Import a song folder or Suno ZIP as a copy in an AfterTake project."""
from __future__ import annotations

import errno
import json
import os
import re
import shutil
import stat
import tempfile
import unicodedata
import zipfile
from contextlib import contextmanager
from pathlib import Path, PurePosixPath, PureWindowsPath

from . import _os
from . import lyrics as L
from . import stems
from .messages import t as tr
from .project import SCHEMA_VERSION, Project, ProjectError, audio_duration, file_lock, now_iso, probe, projects_root, read_json, safe_project_path, write_json
from .songfile import Song, parse_song

AUDIO_EXTENSIONS = stems.STEM_EXTENSIONS

# Suno section tags -> the names the app shows. Style tags like [Soft, Intimate] are not sections.
_SECTIONS = [("final chorus", "마지막 후렴"), ("pre-chorus", "프리코러스"), ("prechorus", "프리코러스"),
             ("post-chorus", "후렴 뒤"), ("chorus", "후렴"), ("hook", "후렴"), ("refrain", "후렴"),
             ("verse", "절"), ("bridge", "브릿지"), ("intro", "전주"), ("outro", "후주"), ("interlude", "간주"),
             ("solo", "간주"), ("break", "간주")]


def _section_name(tag: str) -> str | None:
    t = tag.strip().strip("[]").strip().casefold()
    for key, name in _SECTIONS:
        if t.startswith(key) or (key == "solo" and t.endswith("solo")):
            if name == "절":
                num = re.search(r"\d+", t)
                return f"{num.group()}절" if num else "절"
            return name
    return None


def line_sections(lyrics_text: str) -> list[str | None]:
    """The section of each display line (same order as lyrics.lyric_lines): the last section tag above it."""
    out, current = [], None
    for ln in lyrics_text.splitlines():
        if not ln.strip():
            continue
        if L._TAG_LINE.match(ln):
            current = _section_name(ln) or current
            continue
        out.append(current)
    return out


def line_stanzas(lyrics_text: str) -> list[int]:
    """The stanza of each display line (same order as lyrics.lyric_lines): a new one after a blank line or a
    tag line. The export's lyric files keep the song's own stanzas this way (a section can hold two)."""
    out: list[int] = []
    k, fresh = 0, False
    for ln in lyrics_text.splitlines():
        if not ln.strip() or L._TAG_LINE.match(ln):
            fresh = True
            continue
        if fresh and out:
            k += 1
        fresh = False
        out.append(k)
    return out


def stanzas_for(project, lines: list[str]) -> list[int] | None:
    """Stanzas from the project's song.md when its lyric lines are the project's lines, else None."""
    try:
        song = parse_song((Path(project.meta["source"]["song_dir"]) / "song.md").read_text(encoding="utf-8"))
    except (OSError, KeyError, ValueError):
        return None
    st = line_stanzas(song.lyrics)
    return st if L.lyric_lines(song) == lines and len(st) == len(lines) else None


def _sections_for(project, lines: list[str]) -> list[str | None] | None:
    """Sections from the project's song.md when its lyric lines are the project's lines, else None."""
    try:
        song = parse_song((Path(project.meta["source"]["song_dir"]) / "song.md").read_text(encoding="utf-8"))
    except (OSError, KeyError, ValueError):
        return None
    secs = line_sections(song.lyrics)
    return secs if L.lyric_lines(song) == lines and len(secs) == len(lines) else None


def _transcript_units(words: list[dict], cap_onsets: bool) -> tuple[list[str], list[float], list[float]]:
    """Jamo units with per-unit times, as in lyrics.align_lines."""
    units, t0s, t1s = [], [], []
    for w in words:
        u = L.match_units(w["w"])
        if not u:
            continue
        s, e = float(w["s"]), float(w["e"])
        if cap_onsets:
            s = max(s, e - (L.WORD_SLACK + L.WORD_PER_SYLLABLE * L._syllables(w["w"])))
        step = max(e - s, 0.0) / len(u)
        for q, ch in enumerate(u):
            units.append(ch)
            t0s.append(s + step * q)
            t1s.append(s + step * (q + 1))
    return units, t0s, t1s


def word_timings(lines: list[str], transcript: list[dict], line_spans: list[tuple[float, float]] | None,
                 duration: float, cap_onsets: bool) -> list[dict]:
    """Every lyric word gets {w, s, e, est}. Words matched in the transcript keep its times; the rest are
    spread over the gap they sit in by letter count and flagged `est`.

    `line_spans` (from a hand-checked lyrics.lrc) win over the transcript for where a line sits: a matched
    word outside its line's span (±0.6 s) is treated as unmatched.
    """
    units, t0s, t1s = _transcript_units(transcript, cap_onsets)
    lyric_words = [ln.split(" ") for ln in lines]
    flat, owner = [], []
    for li, ws in enumerate(lyric_words):
        for wi, w in enumerate(ws):
            u = L.match_units(w)
            flat.extend(u)
            owner.extend([(li, wi)] * len(u))
    matched = L._align(flat, units) if flat and units else [None] * len(flat)

    hits: dict[tuple[int, int], list[int]] = {}
    total: dict[tuple[int, int], int] = {}
    for pos, j in enumerate(matched):
        total[owner[pos]] = total.get(owner[pos], 0) + 1
        if j is not None:
            hits.setdefault(owner[pos], []).append(j)

    if line_spans is None:  # line spans from the matched words, interpolated where needed
        timed = L.align_lines(lines, transcript, duration, cap_onsets=cap_onsets)
        line_spans = [(t.start, t.end) for t in timed]

    out = []
    for li, ws in enumerate(lyric_words):
        ls, le = line_spans[li]
        row: list[dict | None] = []
        for wi, w in enumerate(ws):
            h = hits.get((li, wi), [])
            n = total.get((li, wi), 0)
            if n and len(h) / n >= 0.5:
                s, e = t0s[h[0]], t1s[h[-1]]
                if s >= ls - 0.6 and e <= le + 0.6:
                    s = min(max(s, ls), le)          # clamp both ends into the line: never s > e
                    e = min(max(e, s), le)
                    row.append({"w": w, "s": s, "e": e, "est": False})
                    continue
            row.append(None)
        # enforce order among matched words by start time (drop any that go backwards)
        last = ls
        for k, r in enumerate(row):
            if r is not None:
                if r["s"] < last - 1e-3:
                    row[k] = None
                else:
                    last = r["s"]
        # a matched word ends no later than the next matched word starts
        prev = None
        for r in row:
            if r is not None:
                if prev is not None:
                    prev["e"] = min(prev["e"], r["s"])
                prev = r
        # fill gaps between matched neighbours, never past them
        k = 0
        while k < len(row):
            if row[k] is not None:
                k += 1
                continue
            j = k
            while j < len(row) and row[j] is None:
                j += 1
            lo = row[k - 1]["e"] if k > 0 else ls
            hi = row[j]["s"] if j < len(row) else le
            if j == len(row) and hi - lo < 0.05 * (j - k):
                hi = lo + 0.05 * (j - k)   # trailing words may run a little past the line end
            hi = max(hi, lo)
            weights = [max(1, sum(ch.isalnum() for ch in ws[q])) for q in range(k, j)]
            t, step = lo, (hi - lo) / sum(weights)
            for q, wt in zip(range(k, j), weights):
                row[q] = {"w": ws[q], "s": t, "e": t + wt * step, "est": True}
                t += wt * step
            k = j
        for r in row:
            r["s"], r["e"] = round(r["s"], 3), round(r["e"], 3)
        out.append({"text": lines[li], "start": round(ls, 3), "end": round(le, 3), "words": row})
    return out


def _lrc_spans(lrc_text: str, lines: list[str], duration: float) -> list[tuple[float, float]] | None:
    """Line spans from lyrics.lrc when its lyric cues match song.md's lines one to one."""
    cues = L.parse_lrc(lrc_text)
    key = lambda s: "".join(L.match_units(s))  # noqa: E731
    lyric_cues = [(i, c) for i, c in enumerate(cues) if c.text]
    if len(lyric_cues) != len(lines) or any(key(c.text) != key(ln) for (_, c), ln in zip(lyric_cues, lines)):
        return None
    spans = []
    for i, c in lyric_cues:
        nxt = cues[i + 1].start if i + 1 < len(cues) else duration
        spans.append((c.start, nxt))
    return spans


MAX_SLUG = 80          # a project folder name: Windows paths stop at 260 characters, and files go inside it


def _slug(song_dir: Path) -> str:
    """A project folder name from a song folder or file name: composed Unicode (NFC), letters, digits, `_`
    and `-` only, at most MAX_SLUG long, and never a Windows device name (`con` becomes `con-song`)."""
    name = unicodedata.normalize("NFC", song_dir.name)
    slug = re.sub(r"[^\w\-]+", "-", name).strip("-")[:MAX_SLUG].strip("-") or "song"
    return f"{slug}-song" if _os.reserved_name(slug) else slug


def _write_text_atomic(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:      # LF on Windows too
            f.write(text)
        _os.publish_mode(tmp)
        _os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


MAX_ZIP_FILES = 512
MAX_ZIP_BYTES = 4 * 1024**3
MAX_ZIP_RATIO = 200


def _extract_zip(archive: Path, destination: Path) -> None:
    try:
        with zipfile.ZipFile(archive) as z:
            infos = z.infolist()
            if len(infos) > MAX_ZIP_FILES:
                raise ProjectError(tr("ZIP 안의 파일이 너무 많아요(최대 {n}개): {path}", n=MAX_ZIP_FILES, path=archive))
            total_bytes = 0
            seen: set[str] = set()
            for info in infos:
                name = info.orig_filename      # ZipInfo.filename may already have been truncated at a NUL
                path = PurePosixPath(name)
                if (not name or "\x00" in name or "\\" in name or path.is_absolute() or PureWindowsPath(name).drive
                        or ".." in path.parts or stat.S_ISLNK(info.external_attr >> 16)):
                    raise ProjectError(tr("ZIP에서 안전하지 않은 경로를 찾았어요: {path}", path=repr(name)))
                if not info.is_dir():
                    norm = path.as_posix().casefold()
                    if norm in seen:
                        raise ProjectError(tr("ZIP 안에 대소문자만 다른 중복 경로가 있어요: {path}", path=name))
                    seen.add(norm)
                    total_bytes += info.file_size
                    if total_bytes > MAX_ZIP_BYTES:
                        raise ProjectError(tr("ZIP 압축 해제 크기가 너무 커요(최대 4 GiB): {path}", path=archive))
                    if info.file_size > 4 * 1024 * 1024 and (
                        info.compress_size <= 0 or info.file_size / info.compress_size > MAX_ZIP_RATIO
                    ):
                        raise ProjectError(tr("ZIP 압축률이 너무 높아 풀 수 없어요: {path}", path=name))
            z.extractall(destination)
    except (zipfile.BadZipFile, OSError, RuntimeError, NotImplementedError) as e:
        if isinstance(e, ProjectError):
            raise
        raise ProjectError(tr("ZIP 파일을 읽지 못했어요: {path}", path=archive)) from e


def _bundle_files(inputs: list[Path], scratch: Path) -> list[Path]:
    """Only use the selected files. Never scan the siblings of a loose file or follow folder links."""
    files = []
    for i, src in enumerate(inputs):
        if _os.is_link(src) or not src.exists():
            raise ProjectError(tr("파일이나 폴더를 찾지 못했어요: {path}", path=src))
        if src.is_file() and src.suffix.casefold() == ".zip":
            root = scratch / str(i)
            _extract_zip(src, root)
            items = root.rglob("*")
        elif src.is_dir():
            root = src
            # song.md folders often have large build trees unrelated to the song.
            items = list(root.iterdir())
            for sub in list(items):
                if (not _os.is_link(sub) and sub.is_dir()
                        and re.search(r"(?:^|[\s_-])(stems?|midi|midis|tracks|audio)$", sub.name, re.I)):
                    items.extend(sub.rglob("*"))
        else:
            files.append(src)
            continue
        files.extend(p for p in sorted(items) if not _os.is_link(p) and p.is_file()
                     and not any(s.startswith(".") or s == "__MACOSX" for s in p.relative_to(root).parts))
    return list(dict.fromkeys(files))


def _select_mix(audio: list[Path], parts: dict[Path, tuple[str, str, int]], inputs: list[Path]) -> Path | None:
    """Prefer positive mix evidence. Never promote an unidentified part because of its duration."""
    def key(s: str) -> str:          # a Mac ZIP or folder often carries names decomposed (NFD): compare composed
        return _os.nfc(s).casefold()

    titles = {key(v[0]) for v in parts.values() if v[0]}
    names = titles | {key(p.stem) for p in inputs if p.is_dir() or p.suffix.casefold() == ".zip"}
    candidates = [p for p in audio if p not in parts]
    if not parts and len(candidates) == 1 and candidates[0] in inputs:
        return candidates[0]
    for p in candidates:
        if key(p.stem) == "audio":
            return p
    for p in candidates:
        if key(p.stem) in names or re.search(
            r"(?:^|[\s_-]|\()(?:full[\s_-]*(?:mix|song)|mix(?:down)?|master|original|song|title)\)?$", p.stem, re.I
        ):
            return p
    candidates = [p for p in candidates if not re.search(r"(?:^|[\s_-])stems?$", p.parent.name, re.I)]
    if not parts and len(candidates) == 1:
        return candidates[0]
    # Wrapped exports sometimes have the titled song and a short alternate above a stems subfolder.
    # Unlabelled siblings of the stems remain ambiguous, even if there's only one.
    top = [p for p in candidates if parts and all(p.parent in f.parents[1:] for f in parts)
           and not re.search(r"\s[-–—]\s|_|\([^)]+\)$|(?:^|[- ])(?:stem|take|unknown|other|alternate)\b|-\d+$",
                             p.stem, re.I)]
    return top[0] if len(top) == 1 and not titles else None


def _bundle_text(files: list[Path], audio: Path, suffix: str) -> Path | None:
    texts = [p for p in files if p.suffix.casefold() == suffix]
    for name in ("lyrics", audio.stem.casefold()):
        if match := next((p for p in texts if p.stem.casefold() == name), None):
            return match
    return texts[0] if texts else None


def _external_stem_source(
    provider: str | None = None,
    tool: str | None = None,
    terms_url: str | None = None,
    commercial_cleared: bool = False,
) -> dict | None:
    """Build an optional `stems.import_stems` source dictionary from CLI/import provenance flags."""
    src: dict = {}
    for key, value in (("provider", provider), ("tool", tool), ("terms_url", terms_url)):
        if isinstance(value, str):
            trimmed = value.strip()
            if trimmed:
                src[key] = trimmed
    if commercial_cleared:
        src["commercial_safe"] = True
    return src or None


def import_song(song_dir: str | Path | list[str | Path], suno_words: str | Path | None = None,
                slug: str | None = None, force: bool = False, log=print, *, attach_to: Project | None = None,
                stems_only: bool = False, midi_only: bool = False, report: dict | None = None,
                provider: str | None = None, tool: str | None = None, terms_url: str | None = None,
                commercial_cleared: bool = False, sample_locked: bool = False) -> Path:
    """Import a bundle, or attach its stems and MIDI to an open song. Keep the Path API for callers."""
    from . import melody

    inputs = [Path(p).expanduser().absolute() for p in (song_dir if isinstance(song_dir, list) else [song_dir])]
    if not inputs:
        raise ProjectError(tr("오디오가 아직 없어요: {path}", path=""))
    first = inputs[0]
    with tempfile.TemporaryDirectory(prefix="aftertake-import-", ignore_cleanup_errors=True) as tmp:
        files = _bundle_files(inputs, Path(tmp))
        if midi_only:
            files = [p for p in files if p.suffix.casefold() in (".mid", ".midi")]
            if not files:
                raise ProjectError(tr("MIDI 파일이 없습니다: {path}", path=first))
        audio = [p for p in files if p.suffix.casefold() in AUDIO_EXTENSIONS]
        parts = {p: parsed for p in audio if (parsed := stems._split_stem_part(p.name))}
        midis = [p for p in files if p.suffix.casefold() in (".mid", ".midi")]
        mix = None if stems_only else _select_mix(audio, parts, inputs)
        attach = attach_to is not None and mix is None and bool(stems_only or parts or midis)
        if stems_only and (not attach or not parts):
            raise ProjectError(tr("이름을 알아볼 수 있는 스템이 없어요: {names}", names=", ".join(p.name for p in files)))
        matched = set(parts) | set(midis)
        if attach:
            dst = attach_to.root
            if attach_to.meta.get("kind") == "beat":
                raise ProjectError(tr("비트 프로젝트예요. get_beat으로 읽어 주세요: {slug}", slug=dst.name))
        else:
            if mix is None:
                if audio or midis:
                    raise ProjectError(tr("스템이나 MIDI만 있고 전체 믹스 오디오를 찾지 못했어요. 전체 곡을 audio.wav로 추가하거나 열린 곡에 스템을 넣고, MIDI는 비트 프로젝트로 가져오세요. 확인할 파일: {names}",
                                          names=", ".join(p.name for p in files)))
                if first.is_file() and first.suffix.casefold() != ".zip":
                    raise ProjectError(tr("지원하지 않는 파일 형식이에요: {path}", path=first))
                raise ProjectError(tr("오디오가 아직 없어요: {path}", path=first))
            matched.add(mix)
            log(tr("전체 믹스로 선택한 파일: {name}", name=mix.name))
            meta = next((p for p in files if p.name == "song.md"), None)
            lrc_file = _bundle_text(files, mix, ".lrc")
            lrc = lrc_file.read_text(encoding="utf-8-sig") if lrc_file else ""
            if lrc_file:
                matched.add(lrc_file)
            if meta:
                matched.add(meta)
                song = parse_song(meta.read_text(encoding="utf-8-sig"))
            else:
                tag = re.search(r"^\s*\[ti:([^\]]+)\]", lrc, re.IGNORECASE | re.MULTILINE)
                name = first.stem if len(inputs) == 1 and mix.stem.casefold() == "audio" else mix.stem
                song = Song((tag.group(1).strip() if tag else "") or _os.nfc(name), "")
            if not song.lyrics and not song.instrumental:
                lyrics = _bundle_text(files, mix, ".txt")
                if lyrics:
                    matched.add(lyrics)
                    song.lyrics = lyrics.read_text(encoding="utf-8-sig")
                else:
                    song.lyrics = "\n".join(c.text for c in L.parse_lrc(lrc))

        stem_source = _external_stem_source(
            provider=provider,
            tool=tool,
            terms_url=terms_url,
            commercial_cleared=commercial_cleared,
        )
        skipped = [p.name for p in files if p not in matched]
        if skipped:
            log(tr("건너뛴 파일: {names}", names=", ".join(skipped)))
        if attach:
            if parts:
                stems.import_stems(
                    attach_to,
                    list(parts),
                    source=stem_source,
                    sample_locked=True if sample_locked else None,
                    log=log,
                )
            if midis:
                melody.import_midi(attach_to, midis, log=log, skipped=skipped)
        else:
            if mix.is_relative_to(tmp):
                origin = inputs[int(mix.relative_to(tmp).parts[0])]
            else:
                origin = next(p for p in inputs if p == mix or p in mix.parents)
            origin = origin.resolve()
            dst = _import_project(origin if origin.is_dir() else origin.parent, mix, song, suno_words, slug, force, log,
                                  archive=None if origin.is_dir() else origin, lrc_text=lrc or None,
                                  stem_files=list(parts), midis=midis, skipped=skipped, allow_untimed=not meta,
                                  stem_source=stem_source, sample_locked=sample_locked)
        if report is not None:
            report.update(folder=str(dst), attached=bool(attach), mix=mix.name if mix else None,
                          stems=[p.name for p in parts], midi=[p.name for p in midis], skipped=skipped)
        return dst


@contextmanager
def _rollback_on_failure(dst: Path, paths: list[Path]):
    """Snapshot only the files this import can replace. Keep recovery copies if restoration itself fails."""
    backup = Path(tempfile.mkdtemp(prefix=".import-backup-", dir=dst))
    snapshots = []
    try:
        for index, path in enumerate(dict.fromkeys(paths)):
            saved = backup / str(index)
            if _os.is_link(path):
                raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=path))
            if path.is_dir():
                shutil.copytree(path, saved, symlinks=True)
            elif path.exists():
                shutil.copy2(path, saved)
            snapshots.append((path, saved))
    except BaseException:
        shutil.rmtree(backup, ignore_errors=True)
        raise

    try:
        yield
    except BaseException as failure:
        errors = []
        for path, saved in snapshots:
            try:
                if path.is_dir() and not _os.is_link(path):
                    _os.rename(path, backup / f"partial-{saved.name}")
                if saved.exists():
                    _os.replace(saved, path)
                else:
                    path.unlink(missing_ok=True)
            except OSError as error:
                errors.append(error)
        if errors:
            failure.add_note(f"Import rollback incomplete. Recovery files in {backup}: {errors}")
        else:
            shutil.rmtree(backup, ignore_errors=True)
        raise
    else:
        shutil.rmtree(backup, ignore_errors=True)


def _create_json_exclusive(path: Path, data) -> bytes | None:
    """Create a JSON file only if absent and never follow a symlink. Returns written bytes, or None if already present."""
    if _os.is_link(path):
        raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=path))
    payload = (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    flags = (os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_CLOEXEC", 0)
             | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0))
    try:
        fd = os.open(path, flags, 0o600)
    except FileExistsError:
        if _os.is_link(path):
            raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=path)) from None
        return None
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=path)) from exc
        raise
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(payload)
        _os.publish_mode(path)
    except BaseException:
        _os.unlink(path)
        raise
    return payload


def _cleanup_created_json(dst: Path, created: dict[Path, bytes], failure: BaseException) -> None:
    """Remove only absent files this import created if they still contain the exact bytes we wrote."""
    lock_names = {"marks.json": ".app-write.lock", "candidates.json": ".engine.lock"}
    for path, expected in created.items():
        lock_name = lock_names.get(path.name)
        if lock_name is None:
            continue
        try:
            with file_lock(dst / lock_name):
                if not _os.is_link(path) and path.is_file() and path.read_bytes() == expected:
                    _os.unlink(path)
        except OSError as err:
            failure.add_note(f"Could not verify/clean {path.name} created by failed import: {err}")


@contextmanager
def _import_destination(dst: Path, force: bool, target: Path, with_stems: bool, with_midi: bool):
    try:
        dst.mkdir(parents=True, exist_ok=False)
    except FileExistsError:
        if _os.is_link(dst) or _os.is_link(dst / "project.json"):
            raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=dst)) from None
        if not force or not (dst / "project.json").is_file():
            raise ProjectError(tr("이미 있는 프로젝트예요: {path} (다시 가져오려면 --force. 마커와 수정본은 남겨요)", path=dst)) from None
        created_dir = False
    else:
        created_dir = True

    created_by_import: dict[Path, bytes] = {}
    try:
        # Separate from .engine.lock, which stems and MIDI acquire themselves.
        with file_lock(dst / ".import.lock"):
            if created_dir:
                yield None, created_by_import
                return
            for check_p in (target, dst / "project.json", dst / "lyrics.json", dst / "suno-alignment.json",
                            dst / "marks.json", dst / "candidates.json", dst / "candidates"):
                if _os.is_link(check_p):
                    raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=check_p))
            # marks.json and candidates.json are never snapshotted for rollback: existing ones belong to
            # other writers, and newly created ones are cleaned only if still byte-identical to our empty seed.
            paths = [target, dst / "lyrics.json", dst / "suno-alignment.json"]
            old_meta = read_json(dst / "project.json")
            if not isinstance(old_meta, dict):
                raise ProjectError(tr("프로젝트가 아니에요: {path}", path=dst))
            if old_meta.get("kind") == "beat":
                raise ProjectError(tr("이 이름은 비트 프로젝트가 쓰고 있어요: {path} (다른 이름으로 가져오세요)", path=dst))
            old_audio_sha = None
            if isinstance(old_meta.get("audio"), str):
                old_audio = safe_project_path(dst, old_meta["audio"])
                if old_audio.is_file():
                    old_audio_sha = stems._audio_sha256(old_audio)
                    paths.append(old_audio)
            # Publishing a stem generation retires its predecessor, and either importer
            # can rebuild melody.json. Restore those payloads before their manifests.
            if with_stems:
                paths.append(dst / "stems")
            if with_midi:
                paths.append(dst / "midi")
            if with_stems or with_midi:
                paths.append(dst / "melody.json")
            paths.extend([dst / "stems.json", dst / "project.json"])
            try:
                with _rollback_on_failure(dst, paths):
                    yield old_audio_sha, created_by_import
            except BaseException as failure:
                _cleanup_created_json(dst, created_by_import, failure)
                raise
    except BaseException:
        if created_dir:
            shutil.rmtree(dst, ignore_errors=True)
        raise


def _import_project(src: Path, audio: Path, song: Song, suno_words: str | Path | None, slug: str | None,
                    force: bool, log, *, archive: Path | None = None, lrc_text: str | None = None,
                    stem_files: list[Path], midis: list[Path], skipped: list[str], allow_untimed: bool = False,
                    stem_source: dict | None = None, sample_locked: bool = False) -> Path:
    if slug is not None:
        slug_s = _os.nfc(slug.strip()) if isinstance(slug, str) else ""
        # one folder name, and one Windows can hold too (no `:` or `?`, no trailing dot, not a device name):
        # a project made on a Mac has to open there
        if (not slug_s or slug_s in (".", "..") or Path(slug_s).name != slug_s or "/" in slug_s or "\\" in slug_s
                or "\x00" in slug_s or not _os.portable_name(slug_s)):
            raise ProjectError(tr("올바른 프로젝트 이름이 아니에요: {slug}", slug=slug))
        dir_name = slug_s
    else:
        dir_name = _slug(archive.with_suffix("") if archive else src)

    root = projects_root()
    root.mkdir(parents=True, exist_ok=True)
    dst = safe_project_path(root, dir_name)
    if (dst / "project.json").is_symlink():
        raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=dst / "project.json"))
    # Report a beat name collision before probing audio, including on --force.
    old_meta = read_json(dst / "project.json") or {}
    if isinstance(old_meta, dict) and old_meta.get("kind") == "beat":
        raise ProjectError(tr("이 이름은 비트 프로젝트가 쓰고 있어요: {path} (다른 이름으로 가져오세요)", path=dst))
    if (dst / "project.json").exists() and not force:
        raise ProjectError(tr("이미 있는 프로젝트예요: {path} (다시 가져오려면 --force. 마커와 수정본은 남겨요)", path=dst))

    lines = L.lyric_lines(song)
    if archive is None and lrc_text is None and lines and (src / "lyrics.lrc").exists():
        lrc_text = (src / "lyrics.lrc").read_text(encoding="utf-8")
    suno_text: str | None = None
    transcript: list[dict] = []
    source, cap = "lrc", False
    if lines:
        if suno_words:
            try:
                suno_text = Path(suno_words).expanduser().read_text(encoding="utf-8")
                transcript = L.suno_words(suno_text)
            except (OSError, L.LyricsError) as e:
                raise ProjectError(str(e)) from e
            source, cap = "suno", False
        elif archive is None and (src / "build" / "transcript.json").exists():
            try:
                raw_tr = json.loads((src / "build" / "transcript.json").read_text(encoding="utf-8"))
                transcript = raw_tr["words"]
                if not isinstance(transcript, list):
                    raise ValueError("words is not a list")
            except (OSError, ValueError, KeyError, TypeError) as e:
                raise ProjectError(tr("whisper 전사 파일을 읽지 못했어요: {error}", error=e)) from e
            source, cap = "whisper", True

    sr, ch = probe(audio)
    target = safe_project_path(dst, "audio" + audio.suffix.lower())
    for check_p in (target, dst / "project.json", dst / "lyrics.json", dst / "suno-alignment.json",
                    dst / "marks.json", dst / "candidates.json", dst / "candidates"):
        if check_p.is_symlink():
            raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=check_p))

    with _import_destination(dst, force, target, bool(stem_files), bool(midis)) as (old_audio_sha, created_by_import):
        fd, tmp_audio = tempfile.mkstemp(prefix=".audio.", suffix=".part", dir=dst)
        os.close(fd)
        try:
            shutil.copy2(audio, tmp_audio)
            _os.publish_mode(tmp_audio)
            duration = audio_duration(Path(tmp_audio), sr, ch)
            _os.replace(tmp_audio, target)
        except BaseException:
            Path(tmp_audio).unlink(missing_ok=True)
            raise
        new_audio_sha = stems._audio_sha256(target)
        log(f"오디오 사본: {target.name} ({sr} Hz, {ch}ch, {duration:.2f}초)")

        lyrics = {"schema_version": SCHEMA_VERSION, "source": "none", "lines": []}
        if lines:
            spans = _lrc_spans(lrc_text, lines, duration) if (lrc_text is not None and suno_text is None) else None
            if suno_text is not None:
                _write_text_atomic(dst / "suno-alignment.json", suno_text)
            if not transcript and spans is None and archive is None and not allow_untimed:
                log("가사 시각 정보가 없어 가사 없이 가져옵니다.")
            else:
                lyrics["lines"] = word_timings(lines, transcript, spans, duration, cap)
                secs = line_sections(song.lyrics)
                if len(secs) == len(lyrics["lines"]):
                    for ln, sec in zip(lyrics["lines"], secs):
                        if sec:
                            ln["section"] = sec
                st = line_stanzas(song.lyrics)
                if len(st) == len(lyrics["lines"]):
                    for ln, k in zip(lyrics["lines"], st):
                        ln["stanza"] = k
                lyrics["source"] = "text" if not transcript and spans is None else source + ("+lrc" if spans else "")
                est = sum(w["est"] for ln in lyrics["lines"] for w in ln["words"])
                n = sum(len(ln["words"]) for ln in lyrics["lines"])
                log(f"가사: {len(lines)}줄, 단어 {n}개 (추정 {est}개, 출처 {lyrics['source']})")

        write_json(dst / "lyrics.json", lyrics)
        write_json(dst / "project.json", {
            "schema_version": SCHEMA_VERSION, "title": song.title, "slug": dst.name, "audio": target.name,
            "sample_rate": sr, "channels": ch, "duration": round(duration, 4), "audio_sha256": new_audio_sha,
            "source": {"song_dir": str(archive or src), "audio": audio.name, "imported_at": now_iso()},
        })
        for name, lock_name, empty in (
            ("marks.json", ".app-write.lock", {"schema_version": SCHEMA_VERSION, "marks": []}),
            ("candidates.json", ".engine.lock", {"schema_version": SCHEMA_VERSION, "candidates": []}),
        ):
            target_json = dst / name
            with file_lock(dst / lock_name):
                written = _create_json_exclusive(target_json, empty)
            if written is not None:
                created_by_import[target_json] = written
        (dst / "candidates").mkdir(exist_ok=True)
        if stem_files:
            stems.import_stems(
                Project(dst),
                stem_files,
                source=stem_source,
                sample_locked=True if sample_locked else None,
                log=log,
            )
        elif (dst / "stems.json").is_file() and not (dst / "stems.json").is_symlink() and old_audio_sha != new_audio_sha:
            proj = Project(dst)
            with proj.lock():
                sdata = read_json(dst / "stems.json", None)
                if isinstance(sdata, dict):
                    for part in sdata.get("parts") or []:
                        if isinstance(part, dict):
                            part["fix"] = False
                            part["pitch_ok"] = False
                            part["stale"] = True
                    if isinstance(sdata.get("source"), dict):
                        sdata["source"]["sample_locked"] = False
                    write_json(dst / "stems.json", sdata)
        if midis:
            from . import melody
            melody.import_midi(Project(dst), midis, log=log, skipped=skipped)
        log(f"프로젝트: {dst}")
    return dst


def retime_lyrics(project, suno_words: str, log=print) -> dict:
    """Replace a project's word timings with Suno's own lyric alignment, keeping the lyric text.

    `suno_words` is a path to the saved `audio-lyrics-alignment` result (or `start end word` lines), or that
    text itself. Whisper word times on a full mix run early by up to a second; Suno's are where the words are
    sung. Refuses an alignment that matches less than 60% of the words: that is most likely another take.
    """
    lines = [ln["text"] for ln in project.lyrics.get("lines", [])]
    if not lines:
        raise ProjectError("이 프로젝트에는 가사가 없습니다.")
    src = str(suno_words).strip()
    text = src if src[:1] in "{[" or "\n" in src else Path(src).expanduser().read_text(encoding="utf-8")
    try:
        transcript = L.suno_words(text)
    except L.LyricsError as e:
        raise ProjectError(str(e)) from None
    new = word_timings(lines, transcript, None, float(project.meta["duration"]), False)
    secs = _sections_for(project, lines) or [ln.get("section") for ln in project.lyrics["lines"]]
    for ln, sec in zip(new, secs):
        if sec:
            ln["section"] = sec
    for ln, k in zip(new, stanzas_for(project, lines) or [ln.get("stanza") for ln in project.lyrics["lines"]]):
        if k is not None:
            ln["stanza"] = k
    n = sum(len(ln["words"]) for ln in new)
    est = sum(w["est"] for ln in new for w in ln["words"])
    if n and (n - est) / n < 0.6:
        raise ProjectError(f"가사와 맞는 단어가 {n - est}/{n}개뿐입니다. 다른 테이크의 정렬 같습니다(곡 ID를 확인하세요).")
    old = read_json(project.root / "lyrics.json", {"lines": []})
    shifts = [w2["s"] - w1["s"] for l1, l2 in zip(old.get("lines", []), new) if len(l1.get("words", [])) == len(l2["words"])
              for w1, w2 in zip(l1["words"], l2["words"])]
    _write_text_atomic(project.root / "suno-alignment.json", text)
    write_json(project.root / "lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "suno", "lines": new})
    out = {"words": n, "estimated": est,
           "median_shift": round(sorted(shifts)[len(shifts) // 2], 3) if shifts else None}
    log(f"가사 시각을 Suno 정렬로 바꿨습니다: 단어 {n}개(추정 {est}개)"
        + (f", 예전보다 가운데값 {out['median_shift']:+.2f}초" if shifts else ""))
    if project.lyrics_offset:
        log(f"앱의 가사 오프셋이 {project.lyrics_offset:+.2f}초로 남아 있습니다. 필요 없으면 앱에서 0으로 돌리세요.")
    return out
