"""What a change has to show before anyone may call it done. scripts/harness.py is the command; these are its rules.

The policy (contract/product/completion-policy.json) says which files ask for which gates. A gate is hard (it holds the
change back, and nothing waives it) or soft (it is shown, and the owner answers it). Everything a run proves is bound to a
git tree, which is what was in the folder, not to a commit: a run before the commit still counts after it, and a changed
message changes nothing.

Python 3.9+, standard library only. Only completion_said and previous_release ask GitHub anything, through gh. Nothing here changes
the checkout.
"""
from __future__ import annotations

import collections
import datetime
import functools
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import unicodedata
from pathlib import Path
from typing import Callable, Iterable, NamedTuple, Optional
from urllib.parse import quote

from fewer import TEST_FILE, beside, fewer_tests, is_test

PASS, FAIL, NOT_RUN = "pass", "fail", "not_run"
EVIDENCE_VERSION = 2                                     # 2: the tree before and after the run, and what was skipped
POLICY, ACKS = "contract/product/completion-policy.json", "contract/product/acks.json"
RELEASE_NOTES_MAC = "app/Sources/AfterTake/UI/Sheets/ReleaseNotesSheet.swift"
_CANONICAL_SEMVER = re.compile(r"^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\Z")
_DECL_STARTERS = frozenset({"static", "enum", "struct", "class", "func", "let", "var", "private", "internal", "public", "fileprivate", "case", "typealias", "init", "extension"})


def _is_blank(text: str) -> bool:
    return not "".join(ch for ch in text if not ch.isspace() and unicodedata.category(ch) != "Cf")


def _has_blank_or_cf(text: str) -> bool:
    return any(ch.isspace() or unicodedata.category(ch) == "Cf" for ch in text)


def _semver_tuple(version: str) -> tuple[int, int, int]:
    a, b, c = version.split(".")
    return (int(a), int(b), int(c))


def _lex_swift(text: str) -> tuple[list[str], list[tuple[str, str]]]:
    """Character-level Swift lexer handling nested block comments, raw/multiline strings, and standard escapes."""
    errors: list[str] = []
    tokens: list[tuple[str, str]] = []
    n = len(text)
    i = 0

    def skip_line_comment(pos: int) -> int:
        nl = text.find("\n", pos + 2)
        return n if nl < 0 else nl + 1

    def skip_block_comment(pos: int) -> int:
        depth = 1
        pos += 2
        while pos < n and depth > 0:
            if text.startswith("/*", pos):
                depth += 1
                pos += 2
            elif text.startswith("*/", pos):
                depth -= 1
                pos += 2
            else:
                pos += 1
        if depth > 0:
            errors.append("unclosed block comment")
        return pos

    def skip_interp(pos: int) -> int:
        """Advance past balanced `(...)` starting right after `\\(`."""
        depth = 1
        while pos < n and depth > 0:
            if text.startswith("//", pos):
                pos = skip_line_comment(pos)
            elif text.startswith("/*", pos):
                pos = skip_block_comment(pos)
            elif text[pos] == "#":
                j = pos
                while j < n and text[j] == "#":
                    j += 1
                if j < n and text[j] == '"':
                    pos = skip_raw_string(j, j - pos)
                else:
                    pos += 1
            elif text.startswith('"""', pos):
                pos = skip_multiline_string(pos)
            elif text[pos] == '"':
                pos, _, _ = scan_standard_string(pos)
            elif text[pos] == "(":
                depth += 1
                pos += 1
            elif text[pos] == ")":
                depth -= 1
                pos += 1
            else:
                pos += 1
        if depth > 0:
            errors.append("unclosed string interpolation")
        return pos

    def skip_raw_string(quote_pos: int, hashes: int) -> int:
        is_multi = text.startswith('"""', quote_pos)
        pos = quote_pos + (3 if is_multi else 1)
        close_delim = ('"""' if is_multi else '"') + ("#" * hashes)
        esc_delim = "\\" + ("#" * hashes)
        while pos < n:
            if not is_multi and text[pos] in ("\n", "\r"):
                errors.append("unclosed raw string literal")
                return pos + 1
            if text.startswith(close_delim, pos):
                return pos + len(close_delim)
            if text.startswith(esc_delim, pos):
                pos += len(esc_delim)
                if pos < n and text[pos] == "(":
                    pos = skip_interp(pos + 1)
                elif pos < n:
                    pos += 1
                continue
            pos += 1
        errors.append("unclosed raw string literal")
        return pos

    def skip_multiline_string(pos: int) -> int:
        pos += 3
        while pos < n:
            if text.startswith('"""', pos):
                return pos + 3
            if text[pos] == "\\":
                pos += 1
                if pos >= n:
                    break
                if text[pos] == "(":
                    pos = skip_interp(pos + 1)
                else:
                    pos += 1
                continue
            pos += 1
        errors.append("unclosed multiline string literal")
        return pos

    def scan_standard_string(pos: int) -> tuple[int, str, bool]:
        pos += 1
        chars: list[str] = []
        interp = False
        simple = {"0": "\0", "\\": "\\", "t": "\t", "n": "\n", "r": "\r", '"': '"', "'": "'"}
        while pos < n:
            ch = text[pos]
            if ch in ("\n", "\r"):
                errors.append("unclosed string literal")
                return pos + 1, "".join(chars), True
            if ch == '"':
                return pos + 1, "".join(chars), interp
            if ch == "\\":
                pos += 1
                if pos >= n:
                    errors.append("unclosed string literal")
                    return pos, "".join(chars), True
                esc = text[pos]
                if esc == "(":
                    interp = True
                    pos = skip_interp(pos + 1)
                    continue
                if esc in simple:
                    chars.append(simple[esc])
                    pos += 1
                    continue
                if esc == "u" and pos + 1 < n and text[pos + 1] == "{":
                    end_brace = text.find("}", pos + 2)
                    hex_str = text[pos + 2:end_brace] if end_brace >= 0 else ""
                    if end_brace < 0 or not (1 <= len(hex_str) <= 8) or not all(c in "0123456789abcdefABCDEF" for c in hex_str):
                        errors.append("invalid \\u{...} escape in string literal")
                        return (end_brace + 1 if end_brace >= 0 else n), "".join(chars), True
                    cp = int(hex_str, 16)
                    if cp > 0x10FFFF or 0xD800 <= cp <= 0xDFFF:
                        errors.append("invalid Unicode scalar in string literal")
                    else:
                        chars.append(chr(cp))
                    pos = end_brace + 1
                    continue
                errors.append(f"unsupported escape sequence \\{esc} in string literal")
                pos += 1
                continue
            chars.append(ch)
            pos += 1
        errors.append("unclosed string literal")
        return pos, "".join(chars), True

    while i < n:
        ch = text[i]
        if ch.isspace():
            i += 1
        elif text.startswith("//", i):
            i = skip_line_comment(i)
        elif text.startswith("/*", i):
            i = skip_block_comment(i)
        elif ch == "#":
            j = i
            while j < n and text[j] == "#":
                j += 1
            if j < n and text[j] == '"':
                i = skip_raw_string(j, j - i)
                tokens.append(("OTHER_STRING", ""))
            else:
                tokens.append(("OTHER", "#"))
                i += 1
        elif text.startswith('"""', i):
            i = skip_multiline_string(i)
            tokens.append(("OTHER_STRING", ""))
        elif ch == '"':
            i, val, interp = scan_standard_string(i)
            tokens.append(("INTERP_STRING", "") if interp else ("STRING", val))
        elif text.startswith("->", i):
            tokens.append(("PUNCT", "->"))
            i += 2
        elif ch in "()[]{}:,=.":
            tokens.append(("PUNCT", ch))
            i += 1
        elif ch == "`":
            end_bt = text.find("`", i + 1)
            if end_bt < 0 or end_bt == i + 1 or "\n" in text[i + 1:end_bt]:
                errors.append("unclosed backtick identifier")
                i = n if end_bt < 0 else end_bt + 1
            else:
                tokens.append(("IDENT", text[i + 1:end_bt]))
                i = end_bt + 1
        elif ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (text[j].isalnum() or text[j] == "_"):
                j += 1
            tokens.append(("IDENT", text[i:j]))
            i = j
        else:
            tokens.append(("OTHER", ch))
            i += 1
    return errors, tokens


def _balanced_index(tokens: list[tuple[str, str]], open_idx: int, open_ch: str, close_ch: str) -> int:
    depth = 1
    j = open_idx + 1
    while j < len(tokens) and depth > 0:
        tok = tokens[j]
        if tok == ("PUNCT", open_ch):
            depth += 1
        elif tok == ("PUNCT", close_ch):
            depth -= 1
        j += 1
    return j - 1 if depth == 0 else -1


def _split_top_commas(tokens: list[tuple[str, str]]) -> tuple[Optional[list[list[tuple[str, str]]]], Optional[str]]:
    if not tokens:
        return [], None
    parts: list[list[tuple[str, str]]] = []
    cur: list[tuple[str, str]] = []
    depth = 0
    for tok in tokens:
        if tok[0] == "PUNCT" and tok[1] in "([{":
            depth += 1
            cur.append(tok)
        elif tok[0] == "PUNCT" and tok[1] in ")]}":
            depth -= 1
            cur.append(tok)
        elif tok == ("PUNCT", ",") and depth == 0:
            if not cur:
                return None, "empty element before comma"
            parts.append(cur)
            cur = []
        else:
            cur.append(tok)
    if cur:
        parts.append(cur)
    return parts, None


def _parse_localized_arg(label: str, toks: list[tuple[str, str]]) -> Optional[str]:
    if (
        len(toks) == 8
        and toks[0] == ("IDENT", label)
        and toks[1] == ("PUNCT", ":")
        and toks[2] == ("IDENT", "String")
        and toks[3] == ("PUNCT", "(")
        and toks[4] == ("IDENT", "localized")
        and toks[5] == ("PUNCT", ":")
        and toks[6][0] == "STRING"
        and toks[7] == ("PUNCT", ")")
    ):
        val = toks[6][1]
        return val if not _is_blank(val) else None
    return None


def _parse_plain_string_arg(label: str, toks: list[tuple[str, str]]) -> Optional[str]:
    if len(toks) == 3 and toks[0] == ("IDENT", label) and toks[1] == ("PUNCT", ":") and toks[2][0] == "STRING":
        return toks[2][1]
    return None


def parse_release_notes_catalog(text: Optional[str]) -> tuple[list[str], Optional[dict]]:
    """Structurally parse ReleaseNotesCatalog from ReleaseNotesSheet.swift."""
    prefix = f"{RELEASE_NOTES_MAC}: "
    if text is None:
        return [f"{prefix}is not there"], None
    lex_errors, tokens = _lex_swift(text)
    problems = [f"{prefix}{err}" for err in lex_errors]
    if problems:
        return problems, None

    # Locate the unique enum ReleaseNotesCatalog { ... } block.
    enum_spans: list[tuple[int, int]] = []
    i = 0
    while i + 1 < len(tokens):
        if tokens[i] == ("IDENT", "enum") and tokens[i + 1] == ("IDENT", "ReleaseNotesCatalog"):
            j = i + 2
            while j < len(tokens) and tokens[j] != ("PUNCT", "{"):
                if tokens[j] == ("PUNCT", "}"):
                    break
                j += 1
            if j >= len(tokens) or tokens[j] != ("PUNCT", "{"):
                return [f"{prefix}ReleaseNotesCatalog enum body is missing"], None
            end_j = _balanced_index(tokens, j, "{", "}")
            if end_j < 0:
                return [f"{prefix}unclosed ReleaseNotesCatalog enum body"], None
            enum_spans.append((j + 1, end_j))
            i = end_j + 1
            continue
        i += 1
    if len(enum_spans) != 1:
        return [f"{prefix}expected exactly 1 enum ReleaseNotesCatalog (found {len(enum_spans)})"], None
    cat_start, cat_end = enum_spans[0]

    # Walk top-level declarations inside ReleaseNotesCatalog to extract baselineVersion, latestNotesVersion, and catalogEntries().
    baselines: list[str] = []
    latests: list[str] = []
    fn_spans: list[tuple[int, int]] = []
    p = cat_start
    while p < cat_end:
        if tokens[p] == ("PUNCT", "{"):
            close = _balanced_index(tokens, p, "{", "}")
            if close < 0 or close >= cat_end:
                problems.append(f"{prefix}unclosed brace block inside ReleaseNotesCatalog")
                break
            p = close + 1
            continue
        if (
            p + 3 < cat_end
            and tokens[p] == ("IDENT", "static")
            and tokens[p + 1] == ("IDENT", "let")
            and tokens[p + 2][0] == "IDENT"
            and tokens[p + 2][1] in ("baselineVersion", "latestNotesVersion")
        ):
            name = tokens[p + 2][1]
            q = p + 3
            if q + 1 < cat_end and tokens[q] == ("PUNCT", ":") and tokens[q + 1] == ("IDENT", "String"):
                q += 2
            if q + 1 >= cat_end or tokens[q] != ("PUNCT", "=") or tokens[q + 1][0] != "STRING":
                problems.append(f"{prefix}{name} must be a canonical semver string literal")
                p = min(q + 1, cat_end)
                continue
            val = tokens[q + 1][1]
            after = tokens[q + 2] if q + 2 < cat_end else None
            if after is not None and not (
                after == ("OTHER", ";")
                or after == ("OTHER", "@")
                or (after[0] == "IDENT" and after[1] in _DECL_STARTERS)
            ):
                problems.append(f"{prefix}{name} must be a plain string literal with no trailing expression")
                p = q + 2
                continue
            (baselines if name == "baselineVersion" else latests).append(val)
            p = q + 2
            continue
        if (
            p + 7 < cat_end
            and tokens[p] == ("IDENT", "static")
            and tokens[p + 1] == ("IDENT", "func")
            and tokens[p + 2] == ("IDENT", "catalogEntries")
        ):
            expect = [("PUNCT", "("), ("PUNCT", ")"), ("PUNCT", "->"), ("PUNCT", "["), ("IDENT", "ReleaseNoteEntry"), ("PUNCT", "]"), ("PUNCT", "{")]
            if tokens[p + 3:p + 10] != expect:
                problems.append(f"{prefix}catalogEntries must have signature static func catalogEntries() -> [ReleaseNoteEntry]")
                break
            close_fn = _balanced_index(tokens, p + 9, "{", "}")
            if close_fn < 0 or close_fn >= cat_end:
                problems.append(f"{prefix}unclosed catalogEntries() body")
                break
            fn_spans.append((p + 10, close_fn))
            p = close_fn + 1
            continue
        p += 1

    if len(baselines) != 1 or not _CANONICAL_SEMVER.match(baselines[0]):
        problems.append(f"{prefix}baselineVersion must be declared once as a canonical semver literal")
    if len(latests) != 1 or not _CANONICAL_SEMVER.match(latests[0]):
        problems.append(f"{prefix}latestNotesVersion must be declared once as a canonical semver literal")
    if len(fn_spans) != 1:
        problems.append(f"{prefix}expected exactly 1 catalogEntries() function (found {len(fn_spans)})")
    if problems:
        return problems, None

    baseline, latest = baselines[0], latests[0]
    if _semver_tuple(latest) <= _semver_tuple(baseline):
        problems.append(f"{prefix}latestNotesVersion ({latest}) must be greater than baselineVersion ({baseline})")

    fn_start, fn_end = fn_spans[0]
    # Reject ReleaseNoteEntry(...) or ReleaseNoteItem(...) anywhere outside catalogEntries().
    for idx in range(len(tokens) - 1):
        if fn_start <= idx < fn_end:
            continue
        if tokens[idx][0] == "IDENT" and tokens[idx][1] in ("ReleaseNoteEntry", "ReleaseNoteItem") and tokens[idx + 1] == ("PUNCT", "("):
            problems.append(f"{prefix}unexpected {tokens[idx][1]}(...) outside catalogEntries()")

    seen_ids: set[str] = set()

    def parse_entry_call(arg_tokens: list[tuple[str, str]], label: str) -> Optional[dict]:
        args, err = _split_top_commas(arg_tokens)
        if err or args is None or len(args) != 3:
            problems.append(f"{prefix}{label} must pass exactly (version:, summary:, items:)")
            return None
        ver = _parse_plain_string_arg("version", args[0])
        if ver is None or not _CANONICAL_SEMVER.match(ver):
            problems.append(f"{prefix}{label} needs a canonical literal semver version")
            return None
        summary = _parse_localized_arg("summary", args[1])
        if summary is None:
            problems.append(f"{prefix}v{ver} summary must use non-empty String(localized: ...)")
            return None
        items_arg = args[2]
        if len(items_arg) < 4 or items_arg[:3] != [("IDENT", "items"), ("PUNCT", ":"), ("PUNCT", "[")] or items_arg[-1] != ("PUNCT", "]"):
            problems.append(f"{prefix}v{ver} items must be an array literal of ReleaseNoteItem(...)")
            return None
        raw_items, item_err = _split_top_commas(items_arg[3:-1])
        if item_err or raw_items is None:
            problems.append(f"{prefix}v{ver} items array is malformed ({item_err})")
            return None
        parsed_items: list[dict] = []
        for idx_item, itoks in enumerate(raw_items, 1):
            where = f"{prefix}v{ver} item {idx_item}"
            if len(itoks) < 3 or itoks[0] != ("IDENT", "ReleaseNoteItem") or itoks[1] != ("PUNCT", "(") or itoks[-1] != ("PUNCT", ")"):
                problems.append(f"{where} must be an explicit ReleaseNoteItem(...) call")
                continue
            iargs, ierr = _split_top_commas(itoks[2:-1])
            if ierr or iargs is None or len(iargs) != 4:
                problems.append(f"{where} must pass exactly (id:, symbol:, title:, detail:)")
                continue
            item_id = _parse_plain_string_arg("id", iargs[0])
            symbol = _parse_plain_string_arg("symbol", iargs[1])
            title = _parse_localized_arg("title", iargs[2])
            detail = _parse_localized_arg("detail", iargs[3])
            if item_id is None or _is_blank(item_id) or _has_blank_or_cf(item_id):
                problems.append(f"{where} needs a non-empty id without whitespace")
            elif item_id in seen_ids:
                problems.append(f"{where} duplicates id {item_id!r}")
            else:
                seen_ids.add(item_id)
            if symbol is None or _is_blank(symbol) or _has_blank_or_cf(symbol):
                problems.append(f"{where} needs a non-empty symbol without whitespace")
            if title is None:
                problems.append(f"{where} title must use non-empty String(localized: ...)")
            if detail is None:
                problems.append(f"{where} detail must use non-empty String(localized: ...)")
            if item_id and symbol and title is not None and detail is not None:
                parsed_items.append({"id": item_id, "symbol": symbol, "title": title, "detail": detail})
        return {"version": ver, "summary": summary, "items": parsed_items}

    fn_tokens = tokens[fn_start:fn_end]
    bindings: dict[str, dict] = {}
    returned: Optional[list[dict]] = None
    used_vars: set[str] = set()
    q = 0
    while q < len(fn_tokens):
        if fn_tokens[q] == ("OTHER", ";"):
            q += 1
            continue
        if fn_tokens[q] == ("IDENT", "let"):
            if q + 1 >= len(fn_tokens) or fn_tokens[q + 1][0] != "IDENT":
                problems.append(f"{prefix}invalid let binding inside catalogEntries()")
                break
            var_name = fn_tokens[q + 1][1]
            if var_name in bindings:
                problems.append(f"{prefix}duplicate binding {var_name!r} inside catalogEntries()")
                break
            r = q + 2
            if r + 1 < len(fn_tokens) and fn_tokens[r] == ("PUNCT", ":") and fn_tokens[r + 1] == ("IDENT", "ReleaseNoteEntry"):
                r += 2
            if r + 2 >= len(fn_tokens) or fn_tokens[r] != ("PUNCT", "=") or fn_tokens[r + 1] != ("IDENT", "ReleaseNoteEntry") or fn_tokens[r + 2] != ("PUNCT", "("):
                problems.append(f"{prefix}binding {var_name!r} must initialize ReleaseNoteEntry(...)")
                break
            close_call = _balanced_index(fn_tokens, r + 2, "(", ")")
            if close_call < 0:
                problems.append(f"{prefix}unclosed ReleaseNoteEntry(...) for {var_name!r}")
                break
            entry = parse_entry_call(fn_tokens[r + 3:close_call], f"entry {var_name}")
            if entry is not None:
                bindings[var_name] = entry
            q = close_call + 1
            continue
        is_ret = fn_tokens[q] == ("IDENT", "return")
        if is_ret or (fn_tokens[q] == ("PUNCT", "[") and not bindings):
            arr_open = q + 1 if is_ret else q
            if arr_open >= len(fn_tokens) or fn_tokens[arr_open] != ("PUNCT", "["):
                problems.append(f"{prefix}catalogEntries() must return an array literal")
                break
            arr_close = _balanced_index(fn_tokens, arr_open, "[", "]")
            if arr_close < 0:
                problems.append(f"{prefix}unclosed array literal in catalogEntries()")
                break
            rest = [tok for tok in fn_tokens[arr_close + 1:] if tok != ("OTHER", ";")]
            if rest:
                problems.append(f"{prefix}unexpected tokens after return array in catalogEntries()")
                break
            elems, elem_err = _split_top_commas(fn_tokens[arr_open + 1:arr_close])
            if elem_err or elems is None:
                problems.append(f"{prefix}malformed return array in catalogEntries() ({elem_err})")
                break
            out_entries: list[dict] = []
            for idx_e, etoks in enumerate(elems, 1):
                if len(etoks) == 1 and etoks[0][0] == "IDENT":
                    vname = etoks[0][1]
                    if vname not in bindings:
                        problems.append(f"{prefix}unknown entry variable {vname!r} in return array")
                        continue
                    if vname in used_vars:
                        problems.append(f"{prefix}duplicate entry reference {vname!r} in return array")
                        continue
                    used_vars.add(vname)
                    out_entries.append(bindings[vname])
                elif len(etoks) >= 3 and etoks[0] == ("IDENT", "ReleaseNoteEntry") and etoks[1] == ("PUNCT", "(") and etoks[-1] == ("PUNCT", ")"):
                    parsed = parse_entry_call(etoks[2:-1], f"entry {idx_e}")
                    if parsed is not None:
                        out_entries.append(parsed)
                else:
                    problems.append(f"{prefix}return array element {idx_e} must be a bound variable or ReleaseNoteEntry(...)")
            returned = out_entries
            break
        problems.append(f"{prefix}unexpected statement inside catalogEntries()")
        break

    if returned is None:
        if not problems:
            problems.append(f"{prefix}catalogEntries() must return an array of ReleaseNoteEntry values")
        return problems, None
    unused = sorted(set(bindings) - used_vars)
    if unused:
        problems.append(f"{prefix}unused ReleaseNoteEntry binding(s): {', '.join(unused)}")
    if len(returned) < 2:
        problems.append(f"{prefix}need at least 2 ReleaseNoteEntry definitions")
    for entry in returned:
        min_items = 3 if entry["version"] == latest else 1
        if len(entry["items"]) < min_items:
            problems.append(f"{prefix}v{entry['version']} needs at least {min_items} ReleaseNoteItem entries (got {len(entry['items'])})")
    for prev, curr in zip(returned, returned[1:]):
        if _semver_tuple(prev["version"]) <= _semver_tuple(curr["version"]):
            problems.append(f"{prefix}versions must be strictly descending without duplicates ({prev['version']} before {curr['version']})")
    if returned and returned[0]["version"] != latest:
        problems.append(f"{prefix}first entry ({returned[0]['version']}) must match latestNotesVersion ({latest})")
    if returned and returned[-1]["version"] != baseline:
        problems.append(f"{prefix}last entry ({returned[-1]['version']}) must match baselineVersion ({baseline})")
    if problems:
        return problems, None
    return [], {"baseline": baseline, "latest": latest, "entries": returned}


def release_notes_version_problem(root: Path, version: str, notarize: bool = False) -> Optional[str]:
    """Validate ReleaseNotesSheet.swift contains a real entry for `version` (and matches latestNotesVersion under notarize)."""
    path = root / RELEASE_NOTES_MAC
    if not path.is_file():
        return f"missing {path}"
    problems, catalog = parse_release_notes_catalog(path.read_text(encoding="utf-8-sig"))
    if problems or catalog is None:
        return problems[0] if problems else f"{RELEASE_NOTES_MAC}: could not parse catalog"
    if not any(entry["version"] == version for entry in catalog["entries"]):
        return f"ReleaseNotesSheet.swift has no release notes entry for v{version}: update ReleaseNotesSheet.swift first"
    if notarize and catalog["latest"] != version:
        return f"--notarize: ReleaseNotesSheet.swift latestNotesVersion is {catalog['latest']}, not {version}"
    return None
EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"  # where a first commit began
FIXED = re.compile(r"[0-9a-f]{40}([0-9a-f]{24})?\Z")     # the full name of a tree or a commit: it never means anything else later
HASH = re.compile(r"(?!0+\Z)[0-9a-f]{64}\Z")             # of a file: nothing but zeros is what somebody types who has none
# Whose changes a second pair of eyes always reads (the owner's decision). Not in the policy file, which could drop it.
REVIEWED_CLASSES = ("contract", "audio", "judge", "signing", "packaging")
# Gates the rules below ask for by name.
BUILT_IN = ("tier0", "review", "no-test-changed", "flaky", "scope", "waived-again", "platform-parity", "review-loop")
PLATFORMS = ("mac", "windows")                           # what is released, each on its own day


# -- git ----------------------------------------------------------------------------------------------------------------

def git(*args: str, root: Path, index: Optional[Path] = None, stdin: Optional[bytes] = None) -> bytes:
    """What git says, or LookupError. A hook's own GIT_DIR and GIT_INDEX_FILE would answer for another folder."""
    env = {k: v for k, v in os.environ.items() if not re.match(r"GIT_(DIR|WORK_TREE|INDEX_FILE|OBJECT_DIRECTORY|COMMON_DIR|PREFIX|NAMESPACE)$", k)}
    if index:
        env["GIT_INDEX_FILE"] = str(index)
    done = subprocess.run(["git", "-c", "core.quotepath=off", *args], cwd=str(root), env=env, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          stdin=subprocess.DEVNULL if stdin is None else None)
    if done.returncode != 0:
        raise LookupError(f"git {' '.join(args)}: {done.stderr.decode('utf-8', 'replace').strip() or f'exit {done.returncode}'}")
    return done.stdout


def say(*args: str, root: Path) -> str:
    return git(*args, root=root).decode("utf-8", "replace").strip()


@functools.lru_cache(maxsize=None)
def said_once(*args: str, root: Path) -> str:
    """What git says about things that cannot change: ask it only with full hashes. (A git that fails is asked again.)"""
    return say(*args, root=root)


def named(ref: str, kind: str, root: Path) -> str:
    ask = said_once if FIXED.match(ref) else say
    return ref if ref == EMPTY_TREE else ask("rev-parse", "--verify", "--quiet", "--end-of-options", f"{ref}^{{{kind}}}", root=root)


def commit_of(ref: str, root: Path) -> str:
    return named(ref, "commit", root)


def tree_of(ref: str, root: Path) -> str:
    return named(ref, "tree", root)


def branch_of(root: Path) -> str:
    """Current branch name, or empty string when detached or unavailable."""
    try:
        name = say("rev-parse", "--abbrev-ref", "HEAD", root=root)
    except LookupError:
        return ""
    return "" if not name or name == "HEAD" else name


def is_commit(name: object, root: Path) -> bool:
    """The full name of a commit that is here. Of a tree's name git would also say which tree it is."""
    try:
        return bool(FIXED.match(str(name))) and said_once("cat-file", "-t", str(name), root=root) == "commit"
    except LookupError:
        return False


def tree_now(root: Path) -> str:
    """What is in the folder now, as git would commit it. Nothing is staged and no commit is made: the index is a copy. A file
    git was told not to look at (assume-unchanged, skip-worktree) is looked at all the same."""
    with tempfile.TemporaryDirectory(prefix="aftertake-tree-") as temp:
        index = Path(temp) / "index"
        real = root / said_once("rev-parse", "--git-path", "index", root=root)
        if real.is_file():
            shutil.copy2(real, index)                    # with the times git goes by, so it reads only what changed
            rows = git("ls-files", "-v", "-z", root=root, index=index).split(b"\0")
            unseen = b"".join(row[2:] + b"\0" for row in rows if row[:1].islower() or row[:1] == b"S")
            for flag in ("--no-assume-unchanged", "--no-skip-worktree") if unseen else ():
                git("update-index", flag, "-z", "--stdin", root=root, index=index, stdin=unseen)
        git("-c", "core.fsmonitor=false", "-c", "core.sparseCheckout=false", "-c", "core.ignoreStat=false", "add", "-A", root=root, index=index)
        return git("write-tree", root=root, index=index).decode("ascii").strip()


@functools.lru_cache(maxsize=None)
def changed_files(old: str, new: str, root: Path) -> tuple[str, ...]:
    if not (FIXED.match(old) and FIXED.match(new)):
        raise LookupError(f"not a full hash: {old} {new}")
    said = git("diff", "--name-only", "--no-renames", "-z", old, new, "--", root=root)
    return tuple(f for f in said.decode("utf-8", "replace").split("\0") if f)


@functools.lru_cache(maxsize=None)
def entries(tree: str, root: Path) -> dict[str, tuple[str, str]]:
    """Every file of a tree: its mode (whether it may run), and git's name for its content."""
    rows = [re.split(r"[ \t]", row, maxsplit=3) for row in git("ls-tree", "-r", "-z", tree, root=root).decode("utf-8", "replace").split("\0") if row]
    return {path: (mode, blob) for mode, _, blob, path in rows}


def texts(tree: str, paths: Iterable[str], root: Path) -> dict[str, Optional[str]]:
    """The files as they are in `tree` (None: not there), in one call to git."""
    return dict((texts_once if FIXED.match(tree) else texts_of)(tree, tuple(paths), root))


def texts_of(tree: str, paths: tuple[str, ...], root: Path) -> dict[str, Optional[str]]:
    found: dict[str, Optional[str]] = dict.fromkeys(paths)
    asked = [p for p in found if "\n" not in p]
    said, at = git("cat-file", "--batch", root=root, stdin="".join(f"{tree}:{p}\n" for p in asked).encode("utf-8")) if asked else b"", 0
    for path in asked:
        end = said.index(b"\n", at)
        words, at = said[at:end].split(b" "), end + 1
        if words[-1] in (b"missing", b"ambiguous"):
            continue
        size = int(words[-1])
        if words[-2] == b"blob":
            found[path] = said[at:at + size].decode("utf-8", "replace")
        at += size + 1
    return found


texts_once = functools.lru_cache(maxsize=None)(texts_of)


def text_at(tree: str, path: str, root: Path) -> Optional[str]:
    return texts(tree, [path], root)[path]


def spec(text: Optional[str]) -> dict:
    """A JSON object, or {} for one that is not there or cannot be read (tier0 says so)."""
    try:
        found = json.loads(text or "{}")
    except ValueError:
        return {}
    return found if isinstance(found, dict) else {}


# -- what a change asks for ----------------------------------------------------------------------------------------------

@functools.lru_cache(maxsize=None)
def glob(pattern: str) -> "re.Pattern[str]":
    """`*` stays in one folder, `**` does not (fnmatch's `*` crosses folders)."""
    words = {"**/": "(?:.*/)?", "**": ".*", "*": "[^/]*"}
    return re.compile("".join(words.get(p, re.escape(p)) for p in re.split(r"(\*\*/|\*\*|\*)", pattern)) + r"\Z")


def classes_of(path: str, policy: dict) -> list[str]:
    return [name for name, c in policy["classes"].items()
            if any(glob(p).match(path) for p in c["paths"]) and not any(glob(p).match(path) for p in c.get("not", []))]


def plan(changed: Iterable[str], policy: dict) -> dict[str, list[str]]:
    """gate: the files that ask for it. A file in no class asks for every hard gate."""
    gates = policy["gates"]
    needs: dict[str, dict] = {g: {} for g, about in gates.items() if about.get("always")}
    for path in changed:
        mine = classes_of(path, policy)
        asked = [g for c in mine for g in policy["classes"][c]["hard"] + policy["classes"][c]["soft"]]
        for gate in asked if mine else [g for g, about in gates.items() if about["kind"] == "hard"]:
            needs.setdefault(gate, {})[path] = True
    return {gate: list(files) for gate, files in needs.items()}


class Rules:
    """The policy of this change and the one it started from, read as one. What either asks for is asked for, as the
    stricter one says it: a change cannot pass by first asking less of itself."""

    def __init__(self, *policies: dict):
        self.policies: list[dict] = []
        for policy in policies:
            if policy and policy not in self.policies:
                self.policies.append(policy)
        if not self.policies:
            raise LookupError(f"{POLICY} is not there")

    def plan(self, changed: Iterable[str]) -> dict[str, list[str]]:
        needs: dict[str, dict] = {}
        for policy in self.policies:
            for gate, files in plan(changed, policy).items():
                needs.setdefault(gate, {}).update(dict.fromkeys(files))
        return {gate: list(files) for gate, files in needs.items()}

    def gates(self) -> list[str]:
        return list(dict.fromkeys(g for p in self.policies for g in p["gates"]))

    def hard(self, gate: str) -> bool:
        return any(p["gates"].get(gate, {}).get("kind") == "hard" for p in self.policies)

    def forms(self, gate: str) -> list[dict]:
        """Every way the gate is written down. A gate that is hard in one of them is judged only by the hard ones."""
        found: list[dict] = []
        for policy in self.policies:
            about = policy["gates"].get(gate)
            if about and about not in found:
                found.append(about)
        return [f for f in found if f["kind"] == "hard"] or found

    def said(self, gate: str, key: str) -> object:
        """What the policies say for a key, as the strictest of them has it. What is the owner's in any of them is the owner's,
        and so is what a release waits for: also when the gate is a machine's in another."""
        every = [p["gates"][gate][key] for p in self.policies if p["gates"].get(gate, {}).get(key)]
        if key in ("level", "at_release", "record"):
            return next((v for v in ("OWNER_ACK", "hard") if v in every), every[0] if every else None)
        return next((f[key] for f in self.forms(gate) if f.get(key)), None)

    def concerns(self, gate: str, platform: str) -> bool:
        """Whether a release of `platform` waits for the gate: not when every policy says it is the other one's."""
        return platform == "all" or any(p["gates"][gate].get("platform") in (None, platform) for p in self.policies if gate in p["gates"])

    def limits(self) -> dict[str, int]:
        keys = dict.fromkeys(k for p in self.policies for k in p.get("limits", {}))
        return {k: min(p["limits"][k] for p in self.policies if k in p.get("limits", {})) for k in keys}

    def classes(self, changed: Iterable[str]) -> list[str]:
        return sorted({c for f in changed for c in classes_of(f, self.policies[0]) or ["(분류 없음)"]})


# -- where a change began ----------------------------------------------------------------------------------------------

class Start(NamedTuple):
    base: str                                            # a commit, or the empty tree
    everything: bool = False                             # on main: also what this push did not ask for, so a hole in the globs shows
    odd: tuple = ()                                      # what a reviewer has to know about it


# Nobody says what a run is of: then it is of everything there is. The commit before HEAD would leave out what came before that
# one, and a tag is no better: anybody can put one on a commit nobody reviewed, and the next change to a README would be done.
ALL_OF_IT = Start(EMPTY_TREE, True)


def start_of(base: str, root: Path, env: Optional[dict] = None) -> Start:
    """`auto` is what GitHub says about the event, for every event ci.yml runs on, and origin/main on a computer."""
    if base != "auto":
        return Start(commit_of(base, root))
    env = dict(os.environ if env is None else env)
    event = spec(Path(env["GITHUB_EVENT_PATH"]).read_text(encoding="utf-8")) if env.get("GITHUB_EVENT_PATH") else {}
    name = env.get("GITHUB_EVENT_NAME", "")
    if name.startswith("pull_request"):
        return Start(commit_of(event["pull_request"]["base"]["sha"], root))
    if env.get("GITHUB_REF") != "refs/heads/main":
        main = commit_of("origin/main", root)
        # a branch that is a part of main already has no change of its own, and nothing is not what it would be done with
        return ALL_OF_IT if env.get("GITHUB_REF") and is_part_of("HEAD", main, root) else Start(main)
    before = str(event.get("before") or "") if name == "push" else ""
    if not before.strip("0"):                            # all zeros: the branch is new. A run by hand has none either
        return ALL_OF_IT
    if is_part_of(before, "HEAD", root):
        return Start(commit_of(before, root), True)
    return ALL_OF_IT._replace(odd=(f"main이 고쳐 써짐: 앞에 있던 {before[:7]}이 이제 main에 없음",))


def is_part_of(one: str, other: str, root: Path) -> bool:
    try:
        git("merge-base", "--is-ancestor", commit_of(one, root), other, root=root)
        return True
    except LookupError:
        return False


def began(base: str, head: str, root: Path) -> str:
    """The last commit both sides have. What main did since is not this change's."""
    return base if base == EMPTY_TREE else said_once("merge-base", base, head, root=root)


# -- what a change takes away -------------------------------------------------------------------------------------------

SOURCE = re.compile(r"^(engine/src|app/Sources|ios/Sources|windows/core/src|windows/WinUI)/.*\.(py|swift|rs|cs|cpp|c|h)$")
RANK = {"n/a": 0, "off": 0, "gap": 1, "beta": 2, "shipped": 3}
PRODUCT = "contract/product/"


def looser(old: dict, new: dict) -> list[str]:
    """What a policy asks for less than the one before it."""
    found = []
    for gate, about in old.get("gates", {}).items():
        now = new.get("gates", {}).get(gate)
        if now is None:
            found.append(f"게이트 {gate} 없어짐")
            continue
        for key in sorted(({*about, *now}) - {"leaves_open", "why_not_hard"}):
            was, value = about.get(key), now.get(key)
            eases = key in ("or_record", "platform")     # these two let something by: having one is less, not having it more
            stricter = (key == "kind" and value == "hard") or (key == "level" and value == "OWNER_ACK") or (value is None if eases else was is None)
            if was != value and not stricter and not (now.get("kind") == "hard" and key == "level"):
                found.append(f"{gate}: {key} {show(was)} → {show(value)}")
    for name, c in old.get("classes", {}).items():
        now = new.get("classes", {}).get(name)
        if now is None:
            found.append(f"분류 {name} 없어짐")
            continue
        for part in ("paths", "hard", "soft"):
            found += [f"{name}: {part}에서 {x} 빠짐" for x in c[part] if x not in now.get(part, []) and not (part == "soft" and x in now.get("hard", []))]
        found += [f"{name}: {x}은 이제 예외" for x in now.get("not", []) if x not in c.get("not", [])]
    found += [f"한도 {k}: {v} → {new.get('limits', {}).get(k)}" for k, v in old.get("limits", {}).items() if new.get("limits", {}).get(k, v + 1) > v]
    return found


def show(value: object) -> str:
    return "없음" if value is None else value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)


def weaker_product(name: str, old: dict, new: dict) -> list[str]:
    found = []
    if name == "features":
        old_enums, new_enums = old.get("enums") or {}, new.get("enums") or {}
        for ename, ecfg in old_enums.items():
            now_ecfg = new_enums.get(ename)
            if now_ecfg is None:
                found.append(f"enum {ename} 없어짐")
                continue
            old_nf = set(ecfg.get("not_features") or [])
            for nf in now_ecfg.get("not_features") or []:
                if nf not in old_nf:
                    found.append(f"enum {ename} not_features에 {nf} 추가됨")
        now = {f["id"]: f for f in new.get("features", [])}
        for feature in old.get("features", []):
            fid = feature["id"]
            now_f = now.get(fid, {})
            old_files = feature.get("files") or {}
            now_files = (now_f.get("files") or {}) if now_f else {}
            for side in ("mac", "windows"):
                was, is_now = feature[side]["status"], now_f.get(side, {}).get("status")
                if is_now is None or RANK.get(is_now, 0) < RANK[was]:
                    found.append(f"{fid} ({side}) {was} → {is_now or '없음'}")
                old_anchors = set(feature[side].get("anchors") or [])
                if old_anchors and now_f:
                    now_anchors = set(now_f.get(side, {}).get("anchors") or [])
                    found += [f"{fid} ({side}) anchor {a} 빠짐" for a in sorted(old_anchors - now_anchors)]
                if now_f and old_files.get(side):
                    now_side_globs = set(now_files.get(side) or [])
                    found += [f"{fid} ({side}) files glob {g} 빠짐" for g in old_files[side] if g not in now_side_globs]
            if now_f:
                now_claims = set(now_f.get("claims") or [])
                found += [f"{fid}: claim {cl} 빠짐" for cl in feature.get("claims") or [] if cl not in now_claims]
        old_parity, new_parity = old.get("parity") or {}, new.get("parity") or {}
        old_shell, new_shell = old_parity.get("shell_surfaces") or {}, new_parity.get("shell_surfaces") or {}
        for sid, old_entry in old_shell.items():
            now_entry = new_shell.get(sid)
            if not isinstance(now_entry, dict):
                found.append(f"parity.shell_surfaces.{sid} 없어짐")
                continue
            for side in ("mac", "windows"):
                now_side_globs = set(now_entry.get(side) or [])
                found += [f"parity.shell_surfaces.{sid} ({side}) glob {g} 빠짐" for g in (old_entry or {}).get(side) or [] if g not in now_side_globs]
        old_tl, new_tl = old_parity.get("timeline_layout") or {}, new_parity.get("timeline_layout") or {}
        if old_tl and not new_tl:
            found.append("parity.timeline_layout 없어짐")
        elif old_tl:
            old_tl_files, new_tl_files = old_tl.get("files") or {}, new_tl.get("files") or {}
            for lang in sorted({*old_tl_files, *new_tl_files}):
                if old_tl_files.get(lang) != new_tl_files.get(lang):
                    found.append(f"layout files.{lang} 바뀜 ({show(old_tl_files.get(lang))} → {show(new_tl_files.get(lang))})")
            old_consts = {e.get("name"): e for e in old_tl.get("constants") or [] if e.get("name")}
            new_consts = {e.get("name"): e for e in new_tl.get("constants") or [] if e.get("name")}
            found += [f"layout 상수 {n} 빠짐" for n in sorted(set(old_consts) - set(new_consts))]
            for cname in sorted(set(old_consts) & set(new_consts)):
                old_e, new_e = old_consts[cname], new_consts[cname]
                for lang in ("swift", "rust", "csharp"):
                    if old_e.get(lang) != new_e.get(lang):
                        found.append(f"layout 상수 {cname} ({lang}) 기호 바뀜 ({show(old_e.get(lang))} → {show(new_e.get(lang))})")
        old_sd, new_sd = old_parity.get("sheets_and_dialogs") or {}, new_parity.get("sheets_and_dialogs") or {}
        if old_sd and not new_sd:
            found.append("parity.sheets_and_dialogs 없어짐")
        elif old_sd:
            for key in ("mac_sheets_dir", "mac_ui_root", "win_dialogs_dir"):
                if old_sd.get(key) != new_sd.get(key):
                    found.append(f"sheets_and_dialogs.{key} 바뀜 ({show(old_sd.get(key))} → {show(new_sd.get(key))})")
            old_pairs = {(p.get("mac"), p.get("windows")) for p in old_sd.get("pairs") or []}
            new_pairs = {(p.get("mac"), p.get("windows")) for p in new_sd.get("pairs") or []}
            found += [f"sheet/dialog 대응 {m} <-> {w} 빠짐" for m, w in sorted(old_pairs - new_pairs)]
            old_diff = {(e.get("side"), e.get("path")): e.get("counterpart") for e in old_sd.get("allowed_differences") or []}
            new_diff = {(e.get("side"), e.get("path")): e.get("counterpart") for e in new_sd.get("allowed_differences") or []}
            for key in sorted(set(new_diff) - set(old_diff)):
                found.append(f"sheet/dialog 예외 추가됨 ({key[0]}:{key[1]})")
            for key in sorted(set(old_diff) & set(new_diff)):
                if old_diff[key] != new_diff[key]:
                    found.append(f"sheet/dialog 예외 counterpart 바뀜 ({key[0]}:{key[1]})")
    elif name == "invariants":
        now = {i["id"]: i for i in new.get("invariants", [])}
        for rule in old.get("invariants", []):
            mine = now.get(rule["id"])
            if mine is None:
                found.append(f"{rule['id']} 없어짐")
                continue
            for part in ("tests", "ui_smoke", "lint"):
                found += [f"{rule['id']}에서 {x} 빠짐" for x in rule.get(part, []) if x not in mine.get(part, [])]
            if mine.get("rule") != rule.get("rule"):
                found.append(f"{rule['id']}의 글이 바뀜")
    elif name == "gates":
        now = {t["tier"]: t["steps"] for t in new.get("tiers", [])}
        found += [f"tier {t['tier']}에서 {s} 빠짐" for t in old.get("tiers", []) for s in t["steps"] if s not in now.get(t["tier"], [])]
        apart = new.get("environment", {}).get("isolated", {}).get("names", [])
        found += [f"{n}을 이제 떼어 놓지 않음" for n in old.get("environment", {}).get("isolated", {}).get("names", []) if n not in apart]
    elif name == "completion-policy":
        found = looser(old, new)
    elif name == "acks":
        kept = new.get("acks", [])
        found += [f"{a.get('gate')}의 {a.get('made')} 기록이 없어지거나 바뀜" for a in old.get("acks", []) if a not in kept]
    return [f"{name}.json: {x}" for x in found]


@functools.lru_cache(maxsize=None)
def weaker(old_tree: str, new_tree: str, root: Path) -> tuple[str, ...]:
    """What a change takes away: tests, expected results, promises, rules. Adding is never on this list, so ordinary work
    does not see it. fewer.py says what it finds of the tests, and what is left to a reviewer."""
    changed = changed_files(old_tree, new_tree, root)
    specs = {f"{PRODUCT}{n}.json": n for n in ("completion-policy", "gates", "invariants", "features", "acks")}
    looked = [f for f in changed if f in specs or is_test(f) or f.startswith(("contract/golden/", "contract/cases/"))]
    old, new = texts(old_tree, looked, root), texts(new_tree, looked, root)
    found = []
    for path, name in specs.items():
        if old.get(path) is not None:
            found += [f"{name}.json 없어짐"] if new[path] is None else weaker_product(name, spec(old[path]), spec(new[path]))
    tests = [p for p in looked if p not in specs]
    files = git("ls-tree", "-r", "--name-only", "-z", new_tree, root=root).decode("utf-8", "replace").split("\0") if any(map(is_test, tests)) else []
    around = texts(new_tree, beside(filter(is_test, tests), files), root)
    found += fewer_tests({p: old[p] for p in tests}, {p: new[p] for p in tests}, around)
    found += [f"{p}: 정답 파일이 {'없어짐' if new[p] is None else '바뀜'}" for p in looked
              if p.startswith(("contract/golden/", "contract/cases/")) and old[p] is not None]
    return tuple(found)


def no_test_changed(changed: Iterable[str]) -> list[str]:
    source = [f for f in changed if SOURCE.search(f) and not TEST_FILE.search(f)]
    return [] if any(TEST_FILE.search(f) for f in changed) else source


# -- one change ----------------------------------------------------------------------------------------------------------

def platform_parity_drift(changed: Iterable[str], features_spec: dict) -> dict:
    """Advisory one-sided Mac edits on shared areas declared in features.json (files + parity.shell_surfaces)."""
    changed_list = list(changed)
    surfaces: list[tuple[str, list[str], list[str]]] = []
    for feature in features_spec.get("features") or []:
        files = feature.get("files") or {}
        if files.get("mac") and files.get("windows"):
            surfaces.append((str(feature.get("id") or "?"), list(files["mac"]), list(files["windows"])))
    for sid, entry in ((features_spec.get("parity") or {}).get("shell_surfaces") or {}).items():
        if entry.get("mac") and entry.get("windows"):
            surfaces.append((str(sid), list(entry["mac"]), list(entry["windows"])))
    mac_only_surfaces: list[tuple[str, list[str], list[str]]] = []
    for sid, mac_globs, win_globs in surfaces:
        mac_hit = [f for f in changed_list if any(glob(p).match(f) for p in mac_globs)]
        win_hit = [f for f in changed_list if any(glob(p).match(f) for p in win_globs)]
        if mac_hit and not win_hit:
            mac_only_surfaces.append((sid, mac_hit, win_globs))
    return {"mac_only_surfaces": mac_only_surfaces}


class Change:
    """From where it began to what is in the folder now, under the strictest of the policies on the way."""

    def __init__(self, root: Path, start: Start, platform: str = "all"):
        self.root, self.start, self.platform = root, start, platform
        self.tree, self.head, self.branch = tree_now(root), commit_of("HEAD", root), branch_of(root)
        self.began = began(start.base, self.head, root)
        policies = [spec(text_at(ref, POLICY, root)) for ref in (self.tree, self.began, start.base)]
        self.had_policy = bool(policies[1])
        self.rules = Rules(*policies)
        self.features_spec = spec(text_at(self.tree, f"{PRODUCT}features.json", root))
        self.changed = changed_files(tree_of(self.began, root), self.tree, root)
        self.less = [*start.odd, *weaker(tree_of(self.began, root), self.tree, root)]
        self.acks = spec(text_at(self.tree, ACKS, root)).get("acks", [])

    def parity_drift(self, paths: Optional[Iterable[str]] = None) -> dict:
        target = self.changed if paths is None else paths
        return platform_parity_drift(target, self.features_spec)

    def counts(self, tree: object, gate: str) -> bool:
        """A record is stale for a gate once a file that asks for the gate has changed since: the same globs say both."""
        if tree == self.tree:
            return True
        try:
            return gate not in self.rules.plan(changed_files(str(tree), self.tree, self.root))
        except LookupError:                              # a tree this clone does not have
            return False

    def needs(self, everything: bool = False) -> dict[str, list[str]]:
        found = self.rules.plan(self.changed)
        if everything or self.start.everything:
            for gate in self.rules.gates():
                if self.rules.hard(gate) and self.rules.said(gate, "ci"):
                    found.setdefault(gate, [])
        if self.less:
            found.setdefault("review", []).extend(self.less)
        if no_test_changed(self.changed):
            found.setdefault("no-test-changed", no_test_changed(self.changed))
        drift = self.parity_drift()
        if drift["mac_only_surfaces"]:
            notes = [f"{sid}: Mac 변경({some(mac_hit)}) — Windows 대응 미변경({', '.join(win_globs)})" for sid, mac_hit, win_globs in drift["mac_only_surfaces"]]
            found.setdefault("platform-parity", []).extend(notes)
        return {g: found[g] for g in [*self.rules.gates(), *found] if g in found and self.rules.concerns(g, self.platform)}


def jobs(needs: Iterable[str], rules: Rules) -> set[str]:
    """The jobs of ci.yml those gates are proven by."""
    return {f["ci"]["job"] for gate in needs for f in rules.forms(gate) if f.get("ci")}


# -- what was run --------------------------------------------------------------------------------------------------------

class Look(NamedTuple):
    status: str                                          # pass, fail or not_run
    why: str
    record: dict = {}


def refused(evidence: dict) -> Optional[str]:
    """Why a run counts for nothing, whatever it says."""
    before, after = str(evidence.get("tree_before")), str(evidence.get("tree_after"))
    if evidence.get("schema_version") != EVIDENCE_VERSION:
        return "옛 형식의 증거"
    if not (FIXED.match(before) and FIXED.match(after)):
        return "어느 파일로 돌렸는지 없음"
    return "도는 동안 파일이 바뀜" if before != after else None


def hollow(step: dict) -> bool:
    """It says pass over a result that is not one."""
    result = step.get("result") or {}
    return step.get("status") == PASS and (result.get("status", PASS) != PASS or any(result.get(k, 0) != 0 for k in ("exit_code", "unhandled_exceptions", "crash_log_lines")))


def read_records(folder: Optional[Path]) -> list[dict]:
    """The runs and reviews left in a folder, oldest first."""
    found = []
    for file in sorted(folder.rglob("*.json")) if folder and folder.is_dir() else []:
        try:
            data = file.read_bytes()
            record = json.loads(data.decode("utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(record, dict) and record.get("kind") in ("evidence", "review"):
            found.append({**record, "file": file.name, "sha256": hashlib.sha256(data).hexdigest()})
    return sorted(found, key=lambda r: str(r.get("made")))


def of_steps(gate: str, about: dict, records: list[dict], change: Change) -> Look:
    """A gate that is a step of tier 1: the newest run that still counts."""
    seen, why, blocked = [], "안 돌림", False
    for r in records:
        if r["kind"] != "evidence" or about.get("system") not in (None, r.get("system")):
            continue
        for step in [s for s in r.get("steps") or [] if s.get("id") == about["step"]]:
            status, result = step.get("status"), step.get("result") or {}
            if status not in (PASS, FAIL, "blocked_env"):
                continue
            blocked = False
            if refused(r):
                why = str(refused(r))
            elif not change.counts(r["tree_after"], gate):
                why = "마지막 변경보다 오래된 증거"
            elif status == "blocked_env":
                why, blocked = f"이 컴퓨터에서 못 돌림: {first(step.get('detail'))}", True
            elif status == PASS and result.get("app_source") == "given":
                why = "어디서 만든 앱인지 모름"
            elif status == PASS and about["step"] == "win-ui-smoke" and not change.counts(result.get("git_tree"), gate):
                why = "다른 소스로 만든 AfterTake.exe"
            else:
                seen.append((FAIL if hollow(step) else status, step, r))
    if not seen:
        return Look(NOT_RUN, why, {"blocked": blocked})
    status, step, record = seen[-1]
    row = {"file": record["file"], "sha256": record["sha256"], "tests": step.get("tests")}
    if status == PASS and any(s == FAIL and r["tree_after"] == record["tree_after"] for s, _, r in seen):
        row["flaky"] = True
    return Look(status, first(step.get("detail")), row)


def first(text: object) -> str:
    return (str(text or "").splitlines() or [""])[0]


# -- the second pair of eyes ---------------------------------------------------------------------------------------------

REVIEWED = re.compile(r"Reviewed-Tree: ([0-9a-f]{40}) (approve|changes) by=(\S+) author=(\S+)\s*\Z")


def same_name(one: str, other: str) -> bool:
    """`claude-opus-5.6` and `Claude Opus 5.6` are one writer, and so is `opus-5.6`."""
    a, b = (re.sub(r"[\W_]", "", name.casefold()) for name in (one, other))
    return bool(a and b) and (a == b or (min(len(a), len(b)) >= 4 and (a in b or b in a)))


def who(name: str, mail: str) -> set[str]:
    """The names one goes by: the name in git and the one in the address (`1+somebody@users.noreply.github.com` is somebody)."""
    own = mail.split("@")[0].split("+")[-1]
    return {name, own if not re.fullmatch(r"(?i)no-?reply", own) else ""} - {""}


def said_in_commits(base: str, head: str, root: Path) -> list[dict]:
    """What the commits since `base` say, oldest first. Each commit is a row of its own, with its tree and its writers (author,
    committer, co-authors; none for one that changes no file, which is how a review comes), and the reviews in its message
    are the rows after it."""
    said, trees = [], {}
    span = head if base == EMPTY_TREE else f"{base}..{head}"
    rows = git("log", "-z", "--reverse", "--topo-order", "--no-show-signature", "--encoding=UTF-8", "--format=%H%n%T%n%P%n%ct%n%an%n%ae%n%cn%n%ce%n%B", span, root=root)
    for entry in rows.decode("utf-8", "replace").split("\0"):
        if not entry.strip():
            continue
        commit, tree, parents, when, author, author_mail, committer, committer_mail, body = entry.split("\n", 8)
        made = datetime.datetime.fromtimestamp(int(when), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        trees[commit], mother, writers = tree, parents.split(" ")[0], set()
        if tree != (trees.get(mother) or (tree_of(mother, root) if mother else EMPTY_TREE)):
            writers = who(author, author_mail) | who(committer, committer_mail)
            for name, mail in re.findall(r"(?mi)^[ \t]*co-authored-by:[ \t]*([^<\n]*?)[ \t]*(?:<([^>\n]*)>?.*)?$", body):
                writers |= who(name, mail)
        said.append({"kind": "commit", "tree": tree, "writers": writers, "made": made})
        for line in body.splitlines():
            found = REVIEWED.match(line)
            if found:
                said.append({"kind": "review", "tree": found[1], "verdict": found[2], "reviewer": found[3], "author": found[4], "made": made, "file": f"commit {commit[:7]}"})
            elif line.startswith("Reviewed-Tree:"):
                said.append({"kind": "review", "verdict": "unreadable", "made": made, "file": f"commit {commit[:7]}"})
    return said


def relevant_local_record(record: dict, change: Change, valid_trees: set[str]) -> bool:
    """Keep a local review record only if it belongs to this change (never cross sibling branches, never drop exact-tree rejections after rebase)."""
    rec_tree = str(record.get("tree") or "")
    if rec_tree and rec_tree in valid_trees:
        return True
    if not FIXED.match(rec_tree):
        return False
    rec_branch = record.get("branch")
    if isinstance(rec_branch, str) and rec_branch and change.branch and rec_branch != change.branch:
        return False
    rec_base = record.get("base")
    has_base = isinstance(rec_base, str) and bool(rec_base)
    if has_base and rec_base != change.began:
        return False
    rec_changed = record.get("changed")
    if isinstance(rec_changed, list) and all(isinstance(p, str) for p in rec_changed):
        diff = set(rec_changed)
    else:
        try:
            diff = set(changed_files(tree_of(change.began, change.root), rec_tree, change.root))
        except LookupError:
            return False
    if not diff:
        return False
    return bool(diff & set(change.changed)) if has_base else diff <= set(change.changed)


def with_records(said: list[dict], records: Iterable[dict], change: Optional[Change] = None) -> list[dict]:
    """The reviews left on this computer, each put before the first commit made after it."""
    found = list(said)
    valid_trees = ({e["tree"] for e in said if e["kind"] == "commit"} | {change.tree}) if change is not None else set()
    for r in sorted((r for r in records if r["kind"] == "review"), key=lambda r: str(r.get("made"))):
        if change is not None and not relevant_local_record(r, change, valid_trees):
            continue
        found.insert(next((n for n, e in enumerate(found) if e["made"] > str(r.get("made"))), len(found)), {**r, "made": str(r.get("made")), "here": True})
    return found


def review_loop(said: list[dict], change: Change, limits: dict[str, int], review: Optional[Look] = None, release: bool = False) -> dict:
    """Count distinct rejected review trees and detect true oscillation (returning to a rejected tree after moving away)."""
    round_limit = limits.get("review_rounds", 3)
    if release:
        return {"rounds": 0, "limit": round_limit, "oscillated": False, "stop": False, "reasons": []}
    seen_reviews: set[tuple[str, str, str]] = set()
    states: list[str] = []
    first_rejected_pos: dict[str, int] = {}
    rejected_trees: list[str] = []

    def push_state(tree: str) -> int:
        if not states or states[-1] != tree:
            states.append(tree)
        return len(states) - 1

    for e in said:
        if e["kind"] == "commit":
            push_state(e["tree"])
            continue
        if e["kind"] != "review":
            continue
        reviewer = str(e.get("reviewer") or "")
        key = re.sub(r"[\W_]", "", reviewer.casefold())
        verdict = str(e.get("verdict") or "")
        if verdict != "changes" or not key:
            continue
        rtree = str(e.get("tree") or "")
        if not FIXED.match(rtree):
            rtree = states[-1] if states else change.tree
        dedupe = (rtree, key, verdict)
        if dedupe in seen_reviews:
            continue
        seen_reviews.add(dedupe)
        if e.get("here") or rtree not in states:
            pos = push_state(rtree)
        else:
            pos = len(states) - 1 - states[::-1].index(rtree)
        first_rejected_pos.setdefault(rtree, pos)
        if rtree not in rejected_trees:
            rejected_trees.append(rtree)

    push_state(change.tree)
    oscillated = any(t in states[pos + 1:] for t, pos in first_rejected_pos.items())
    rounds = len(rejected_trees)
    reasons: list[str] = []
    if rounds >= round_limit:
        reasons.append(f"검토-수정 {rounds}/{round_limit}회 도달")
    if oscillated:
        reasons.append("이전에 반려된 트리로 되돌아감 (진동)")
    unresolved = review is None or review.status != PASS
    return {"rounds": rounds, "limit": round_limit, "oscillated": oscillated, "stop": bool(unresolved and reasons), "reasons": reasons}


def is_one_of(name: object, names: Iterable[object]) -> bool:
    return any(same_name(str(name or ""), str(other or "")) for other in names)


def is_back(no: str, fine: str, change: Change) -> bool:
    """Something of the tree they turned down is here again that was not in the one they approved after it: the content of a file
    or its mode, each by itself (a script that is as it was is back, also when it may run now), or the same test, check or rule
    taken away."""
    here, root = change.tree, change.root
    turned_down, approved, now = (entries(tree, root) for tree in (no, fine, here))
    for path in changed_files(no, fine, root):
        (mode, blob), (fine_mode, fine_blob), (mode_now, blob_now) = (files.get(path, ("", "")) for files in (turned_down, approved, now))
        if fine_blob != blob == blob_now or (fine_mode and fine_mode != mode == mode_now):
            return True
    return bool({*weaker(fine, no, root)} & {*weaker(fine, here, root)})


def of_review(said: list[dict], author: str, change: Change, release: bool = False) -> Look:
    """An approval by somebody who wrote none of it, of a tree this change went through and nothing under review has changed
    since.

    Whoever asked for changes has to come back and approve the very tree it was by then. Nobody else's approval takes that back,
    and neither does theirs of any other tree: what they had to say may be of a file that no review is asked for. If they have
    written here themselves since, they take back what they said and approve nothing: somebody else still has to. And if
    anything they turned down is here again (is_back), so is what they said of it, until they approve that.

    Over a whole release one change's writer is another's reviewer. There an approval has to come from somebody who wrote
    nothing since the approval before it."""
    where: dict[object, list[int]] = collections.defaultdict(list)       # tree: the commits, by number, that have it
    commits = [e for e in said if e["kind"] == "commit"]
    for n, e in enumerate(commits, 1):
        where[e["tree"]].append(n)
    if not commits or commits[-1]["tree"] != change.tree:
        where[change.tree].append(len(commits) + 1)                      # what is in no commit yet
    everybody = {w for e in commits for w in e["writers"]}
    asked: dict[str, list] = collections.defaultdict(list)               # who asked for changes: each tree they turned down, and their word
    answered: dict[str, str] = {}                                        # and the tree they have approved since the last of them
    good, why, now, reviewed = [], "검토 기록 없음", 0, 0
    for r in said:
        if r["kind"] == "commit":
            now += 1
            continue
        reviewer = str(r.get("reviewer") or "")
        key = re.sub(r"[\W_]", "", reviewer.casefold())
        at = max((n for n in where.get(r.get("tree"), ()) if n <= now or r.get("here")), default=0)
        if r.get("verdict") not in ("approve", "changes") or not key:
            why = f"못 읽는 검토 줄 ({r['file']})"
        elif r["verdict"] == "changes":
            asked[key].append((r["tree"] if at else commits[now - 1]["tree"] if now else change.tree, r))
            answered.pop(key, None)
        elif not at:
            why = f"이 변경에 없는 트리를 검토함 ({str(r.get('tree'))[:12]})"
        else:
            if key in asked and at >= now:                               # the tree of the commit that says so, or what is in the folder
                answered[key] = r["tree"]
            if is_one_of(reviewer, (r.get("author"), author, *({w for e in commits[reviewed:now] for w in e["writers"]} if release else everybody))):
                why = "쓴 쪽이 스스로 검토함"
            else:
                reviewed = max(reviewed, at)
                good.append(r)
    for key, trees in asked.items():
        if key not in answered or any(is_back(tree, answered[key], change) for tree, _ in trees):
            return Look(FAIL, f"{trees[-1][1]['reviewer']}: 고치라고 함", trees[-1][1])
    for r in reversed(good):
        if not change.counts(r["tree"], "review"):
            stale = "마지막 변경 전에 검토함"
        elif r["tree"] != change.tree and weaker(r["tree"], change.tree, change.root):
            stale = "검토한 뒤에 또 약해짐"
        else:
            return Look(PASS, str(r["reviewer"]), r)
        why = stale if r is good[-1] else why
    return Look(NOT_RUN, why)


# -- the owner's word --------------------------------------------------------------------------------------------------

def today_utc() -> datetime.date:
    return datetime.datetime.now(datetime.timezone.utc).date()


def day(text: object) -> datetime.date:
    return datetime.date.fromisoformat(str(text))


def waived_since_look(gate: str, acks: list[dict]) -> int:
    count = 0
    for a in acks:
        if a["gate"] == gate:
            count = count + 1 if a["what"] == "waiver" else 0
    return count


# What a run of scripts/qa-win-live.ps1 has to say for each gate it answers, besides its whole walk through the window.
LIVE_QA = {"win-live-qa": ("gui_status",), "win-gpu-stems": ("gui_status", "gpu_bench_status")}
NOT_PASSED = ("gui_failed", "gui_skipped", "gui_missing")
NONE_OF = (*NOT_PASSED, "crash_log_lines")


_STEP_ID = re.compile(r"^[0-9]+[A-Za-z0-9_-]{0,15}\Z")


def live_qa_problems(gate: str, result: object, required_steps: Iterable[str] = ()) -> list[str]:
    """Why a qa-result.json is no pass for a gate. Its status alone is a word: what it counted has to say the same."""
    if not isinstance(result, dict) or result.get("kind") != "qa-win-live":
        return ["it is no result of scripts/qa-win-live.ps1"]
    found = [f"{key} is {result.get(key)}" for key in LIVE_QA.get(gate, ("gui_status",)) if result.get(key) != "PASS"]
    found += [f"{key} is {result.get(key)}" for key in ("exit_code", "crash_log_lines") if type(result.get(key)) is not int or result[key] != 0]
    passed = result.get("gui_passed")
    if not (isinstance(passed, list) and passed and all(isinstance(step, str) and step.strip() for step in passed)):
        found.append("gui_passed names no step that passed, or one without a name")
    else:
        ids = [step.split(".", 1)[0].strip() for step in passed]
        if any(not _STEP_ID.fullmatch(sid) for sid in ids):
            found.append("gui_passed contains an invalid step id")
        counts = collections.Counter(ids)
        dups = sorted(sid for sid, n in counts.items() if n > 1 and _STEP_ID.fullmatch(sid))
        if dups:
            found.append(f"gui_passed repeats step id(s): {', '.join(dups)}")
        req = [str(s).strip() for s in required_steps if str(s).strip()]
        if req:
            missing = sorted(set(req) - set(counts))
            if missing:
                found.append(f"gui_passed is missing required step(s): {', '.join(missing)}")
            extra = set(counts) - set(req)
            if extra:
                found.append(f"gui_passed contains {len(extra)} undeclared step(s) outside $RequiredGuiSteps")
    found += [f"{key} is {show(result.get(key))}, and not an empty list" for key in NOT_PASSED if result.get(key) != []]
    if result.get("git_dirty") is not False:
        found.append("the bundle was made with changes that are in no commit, or does not say")
    if not FIXED.match(str(result.get("git_commit"))):
        found.append("it does not say which commit the bundle was made from")
    found += [f"{key} is no hash of a file" for key in ("exe_sha256", "app_sha256") if not HASH.match(str(result.get(key)))]
    return found


def _strip_ps_comments(text: str, mask_strings: bool = False) -> str:
    """Replace PowerShell comments (<#...#> and #...) outside quotes (and optionally strings) with spaces while preserving newlines."""
    out: list[str] = []
    i, n = 0, len(text)

    def emit_string(start: int, stop: int) -> None:
        out.append("".join("\n" if c == "\n" else " " for c in text[start:stop]) if mask_strings else text[start:stop])

    while i < n:
        ch = text[i]
        if ch == "<" and i + 1 < n and text[i + 1] == "#":
            end = text.find("#>", i + 2)
            stop = n if end < 0 else end + 2
            out.append("".join("\n" if c == "\n" else " " for c in text[i:stop]))
            i = stop
            continue
        if ch == "#":
            end = text.find("\n", i + 1)
            stop = n if end < 0 else end
            out.append(" " * (stop - i))
            i = stop
            continue
        if ch == "'":
            start = i
            i += 1
            while i < n:
                if text[i] == "'":
                    if i + 1 < n and text[i + 1] == "'":
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            emit_string(start, i)
            continue
        if ch == '"':
            start = i
            i += 1
            while i < n:
                if text[i] == "`" and i + 1 < n:
                    i += 2
                    continue
                if text[i] == '"':
                    if i + 1 < n and text[i + 1] == '"':
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            emit_string(start, i)
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def required_live_qa_steps(root: Path, tree: Optional[str] = None) -> Optional[list[str]]:
    """Strictly parse a single $RequiredGuiSteps = @(...) literal declaration from scripts/qa-win-live.ps1 (None only when absent)."""
    rel = "scripts/qa-win-live.ps1"
    if tree is not None:
        text = text_at(tree, rel, root)
        if text is None:
            return None
    else:
        path = root / rel
        if not path.is_file():
            return None
        text = path.read_text(encoding="utf-8-sig")
    raw = text.lstrip("\ufeff")
    cleaned = _strip_ps_comments(raw, mask_strings=False)
    masked = _strip_ps_comments(raw, mask_strings=True)
    if re.search(r"(?i)\b(?:Set-Variable|New-Variable|Clear-Variable|Remove-Variable|Set-Item|Set-Content|sv|set|nv|clv|rv|si|sc)\b[^\n]*RequiredGuiSteps\b", cleaned):
        raise ValueError(f"{rel}: $RequiredGuiSteps cannot be modified via variable cmdlets")
    var_ps = r"\$(?:\{(?:(?:script|global|local|private|variable):)?RequiredGuiSteps\}|(?:(?:script|global|local|private|variable):)?RequiredGuiSteps)"
    if re.search(rf"(?i){var_ps}\s*,[^\n;]*=(?!=)", masked):
        raise ValueError(f"{rel}: tuple assignment to $RequiredGuiSteps is not supported")
    assignments = list(re.finditer(
        rf"(?i)(?P<var>{var_ps})(?P<idx>(?:\s*\[[^\]]*\])*)\s*(?:(?P<op>[+\-*/%]?=)(?!=)|\.(?:Add|AddRange|Insert|Remove|RemoveAt|Clear|Set|SetValue)\s*\()",
        masked,
    ))
    if not assignments:
        raise ValueError(f"{rel}: $RequiredGuiSteps declaration not found")
    if len(assignments) > 1:
        raise ValueError(f"{rel}: multiple or mutated $RequiredGuiSteps assignments are not supported")
    assign = assignments[0]
    if not re.search(r"(?:^|[\n;])[ \t]*\Z", cleaned[:assign.start()]):
        raise ValueError(f"{rel}: $RequiredGuiSteps must be declared at statement start")
    if assign.group("var").casefold() != "$requiredguisteps":
        raise ValueError(f"{rel}: braced or scoped $RequiredGuiSteps declaration is not supported")
    if assign.group("idx"):
        raise ValueError(f"{rel}: indexed assignment to $RequiredGuiSteps is not supported")
    if assign.group("op") != "=":
        raise ValueError(f"{rel}: $RequiredGuiSteps must use a plain '=' assignment")
    arr_open = re.match(r"[ \t]*@\(", cleaned[assign.end():])
    if arr_open is None:
        raise ValueError(f"{rel}: $RequiredGuiSteps must be assigned an @(...) array literal")
    i, n = assign.end() + arr_open.end(), len(cleaned)
    items: list[str] = []
    expect_item = True
    closed = False
    while i < n:
        while i < n and cleaned[i].isspace():
            i += 1
        if i >= n:
            break
        ch = cleaned[i]
        if ch == ")":
            closed = True
            break
        if expect_item:
            if ch not in ("'", '"'):
                raise ValueError(f"{rel}: $RequiredGuiSteps contains non-literal entry near {cleaned[i:i + 20]!r}")
            quote = ch
            i += 1
            chars: list[str] = []
            terminated = False
            while i < n:
                c = cleaned[i]
                if quote == '"' and c == "`" and i + 1 < n:
                    chars.append(cleaned[i + 1])
                    i += 2
                    continue
                if c == quote:
                    if i + 1 < n and cleaned[i + 1] == quote:
                        chars.append(quote)
                        i += 2
                        continue
                    i += 1
                    terminated = True
                    break
                chars.append(c)
                i += 1
            if not terminated:
                raise ValueError(f"{rel}: $RequiredGuiSteps has an unterminated string literal")
            val = "".join(chars).strip()
            if not val:
                raise ValueError(f"{rel}: $RequiredGuiSteps contains a blank step id")
            if not _STEP_ID.fullmatch(val):
                raise ValueError(f"{rel}: $RequiredGuiSteps contains an invalid step id")
            items.append(val)
            expect_item = False
        else:
            if ch != ",":
                raise ValueError(f"{rel}: $RequiredGuiSteps expected ',' near {cleaned[i:i + 20]!r}")
            i += 1
            expect_item = True
    if not closed:
        raise ValueError(f"{rel}: $RequiredGuiSteps declaration is unclosed")
    tail = re.split(r"[\n;]", cleaned[i + 1:], maxsplit=1)[0]
    if tail.strip():
        raise ValueError(f"{rel}: unsupported trailing expression after $RequiredGuiSteps array literal")
    if not items:
        raise ValueError(f"{rel}: $RequiredGuiSteps is empty")
    if len(set(items)) != len(items):
        raise ValueError(f"{rel}: $RequiredGuiSteps contains duplicate step ids")
    return items


def proof_of(gate: str, name: str, sha: str, result: dict) -> dict:
    """What `ack --file` writes down of a result that passed. acks.json is public: hashes and counts, and none of the names, paths
    and rows that are in the file."""
    step_ids = sorted({step.split(".", 1)[0].strip() for step in result["gui_passed"]})
    if not step_ids or any(not _STEP_ID.fullmatch(sid) for sid in step_ids):
        raise ValueError("gui_passed contains invalid step id")
    return {"file": name, "qa_sha256": sha, "commit": result["git_commit"], "exe_sha256": result["exe_sha256"], "app_sha256": result["app_sha256"],
            **{key: result[key] for key in LIVE_QA.get(gate, ("gui_status",))}, **{key: len(result[key]) for key in ("gui_passed", *NOT_PASSED)},
            "gui_step_ids": step_ids,
            "crash_log_lines": result["crash_log_lines"]}


def is_proof(gate: str, proof: object, required_steps: Optional[Iterable[str]] = None) -> bool:
    """Whether that is all there, and says what a pass says. What it cannot say is that the file was ever there: the owner does."""
    if not isinstance(proof, dict):
        return False
    counts = {key: proof.get(key) for key in ("gui_passed", *NONE_OF)}
    base_ok = bool(proof.get("file") and FIXED.match(str(proof.get("commit"))) and all(HASH.match(str(proof.get(key))) for key in ("qa_sha256", "exe_sha256", "app_sha256"))
                   and all(proof.get(key) == "PASS" for key in LIVE_QA.get(gate, ("gui_status",)))
                   and all(type(n) is int for n in counts.values()) and counts["gui_passed"] > 0 and not any(counts[key] for key in NONE_OF))
    if not base_ok:
        return False
    if "gui_step_ids" in proof:
        ids = proof["gui_step_ids"]
        if not (isinstance(ids, list) and all(isinstance(s, str) and bool(_STEP_ID.fullmatch(s)) for s in ids)):
            return False
        if len(set(ids)) != len(ids) or len(ids) != counts["gui_passed"]:
            return False
    if required_steps is not None:
        req = [str(s).strip() for s in required_steps if str(s).strip()]
        if not req or "gui_step_ids" not in proof:
            return False
        if set(proof["gui_step_ids"]) != set(req):
            return False
    return True


def is_proven(record: dict, root: Path, required_steps: Optional[Iterable[str]] = None) -> bool:
    """The result it names is of a commit that is here, with the very tree the record is of."""
    return (is_proof(record["gate"], record.get("proof"), required_steps=required_steps)
            and is_commit(record["proof"]["commit"], root) and tree_of(record["proof"]["commit"], root) == record["tree"])


def check_acks(acks: list, rules: Rules, today: Optional[datetime.date] = None) -> list[str]:
    """What is wrong with the owner's records. A waiver that ran out turns no unrelated work red; with `today`, a record of a
    day that has not come is no record."""
    found: list[str] = []
    limits, good = rules.limits(), []
    for n, a in enumerate(acks, 1):
        where = f"acks.json {n}"
        try:
            gate, what, made = a["gate"], a["what"], day(a["made"])
            until = day(a["until"]) if what == "waiver" else made
            fine = isinstance(a["note"], str) and a["note"].strip() and what in ("ack", "waiver")
        except (KeyError, TypeError, ValueError) as e:
            found.append(f"{where}: not a record ({type(e).__name__}: {e})")
            continue
        forms = rules.forms(gate)
        if not fine:
            found.append(f"{where}: an ack or a waiver says what it is and why")
        elif not forms:
            found.append(f"{where}: no such gate: {gate}")
        elif rules.hard(gate):
            found.append(f"{where}: {gate} is hard: nothing waives it and nobody answers for it")
        elif rules.said(gate, "level") != "OWNER_ACK":
            found.append(f"{where}: {gate} is a warning: there is nothing to answer")
        elif today and made > today:
            found.append(f"{where}: made on {made}, and today is {today}")
        elif good and made < day(good[-1]["made"]):
            found.append(f"{where}: made before the one above it. Records are added at the end")
        elif what == "ack" and not FIXED.match(str(a.get("tree"))):
            found.append(f"{where}: an ack is of a tree")
        elif what == "ack" and rules.said(gate, "record") and not is_proof(gate, a.get("proof")):
            found.append(f"{where}: {gate} is answered with a result that passed (harness.py ack {gate} --file), and this has none")
        elif what == "waiver" and not 1 <= (until - made).days <= limits["waiver_days"]:
            found.append(f"{where}: a waiver lasts 1 to {limits['waiver_days']} days")
        elif what == "waiver" and waived_since_look(gate, good) > limits["waiver_renewals"]:
            found.append(f"{where}: {gate} was put off {limits['waiver_renewals'] + 1} times already. Look at it, or take the gate out")
        elif what == "waiver" and len(open_waivers([g for g in good if g["gate"] != gate], made)) >= limits["open_waivers"]:
            found.append(f"{where}: {limits['open_waivers']} waivers were open already")
        else:
            good.append(a)
    return found


def open_waivers(acks: list[dict], today: datetime.date) -> list[dict]:
    """Of each gate the newest record counts and no other: one that ran out does not bring back the one before it."""
    newest = {a["gate"]: a for a in acks}
    return [a for a in newest.values() if a["what"] == "waiver" and day(a["made"]) <= today <= day(a["until"])]


def of_owner(gate: str, change: Change, today: datetime.date, release: bool = False) -> tuple[str, str]:
    """ACKED, WAIVED or NEEDS_OWNER_ACK, by the newest record. An ack lasts until a file that asks for the gate changes, a
    waiver until its day, and a release takes no waiver."""
    no = "NEEDS_OWNER_ACK"
    if check_acks(change.acks, change.rules, today):
        return no, "acks.json이 규칙에 안 맞음"
    a = next((a for a in reversed(change.acks) if a["gate"] == gate), None)
    if a is None:
        return no, "아직 확인 전"
    if a["what"] == "waiver":
        if release:
            return no, "미룬 것은 출시에서 안 받음"
        return ("WAIVED", f"{a['until']}까지: {a['note']}") if open_waivers([a], today) else (no, f"{a['until']}에 미룬 기한이 끝남")
    if not change.counts(a["tree"], gate):
        return no, "확인한 뒤에 바뀜"
    if change.rules.said(gate, "record"):
        if change.rules.said(gate, "record") == "qa-win-live":
            try:
                req = required_live_qa_steps(change.root, change.tree)
            except ValueError as e:
                return no, f"필수 live QA 단계를 읽지 못함: {e}"
            if not is_proven(a, change.root, required_steps=req):
                if req is not None and is_proven(a, change.root, required_steps=None):
                    return no, "증명이 현재 필수 live QA 단계를 모두 덮지 못함 — 새 qa-result.json으로 다시 확인 필요"
                return no, "증명에 적힌 것이 여기 있는 커밋이 아니거나 그 트리가 아님"
        elif not is_proven(a, change.root):
            return no, "증명에 적힌 것이 여기 있는 커밋이 아니거나 그 트리가 아님"
    return "ACKED", a["note"]


def stands_in(record: str, gate: str, change: Change, today: datetime.date) -> Optional[dict]:
    """The owner's own run (`record`) for a window this computer had no desktop to show: only one with its result, of files that
    neither its own gate nor this one has seen change since."""
    if of_owner(record, change, today, release=True)[0] != "ACKED":
        return None
    a = next(a for a in reversed(change.acks) if a["gate"] == record)
    try:
        req = required_live_qa_steps(change.root, change.tree) if change.rules.said(record, "record") == "qa-win-live" else None
    except ValueError:
        return None
    return a if is_proven(a, change.root, required_steps=req) and change.counts(a["tree"], gate) else None


def with_record(acks: list[dict], record: dict, rules: Rules, required_steps: Optional[Iterable[str]] = None) -> list[dict]:
    """The records with one more, or SystemExit with why not."""
    problems = check_acks([*acks, record], rules, today_utc())
    if problems:
        raise SystemExit("\n".join(p.split(": ", 1)[1] if p.startswith(f"acks.json {len(acks) + 1}: ") else p for p in problems))
    if (record.get("what") == "ack" and rules.said(record.get("gate", ""), "record") == "qa-win-live"
            and required_steps is not None and not is_proof(record["gate"], record.get("proof"), required_steps=required_steps)):
        raise SystemExit(f"{record['gate']} proof does not cover all required live QA steps")
    return [*acks, record]


def waiver(gate: str, note: str, days: int, today: datetime.date) -> dict:
    return {"gate": gate, "what": "waiver", "made": today.isoformat(), "until": (today + datetime.timedelta(days=days)).isoformat(), "note": note.strip()}


def ack(gate: str, note: str, tree: str, today: datetime.date, proof: Optional[dict] = None) -> dict:
    return {"gate": gate, "what": "ack", "made": today.isoformat(), "tree": tree, "note": note.strip(), **({"proof": proof} if proof else {})}


# -- the verdict ---------------------------------------------------------------------------------------------------------

def of_job(about: dict, needs: dict) -> Look:
    job, wanted = about["ci"]["job"], about["ci"].get("output")
    said = needs.get(job) or {}
    result = said.get("result")
    if result == "success" and wanted:
        got = (said.get("outputs") or {}).get(wanted)
        if got != about["ci"]["value"]:                  # a job that says nothing is not one that says it could not
            return Look(FAIL if got == "FAIL" else NOT_RUN, f"job {job}: {wanted}={got or '없음'}", {"blocked": got == "BLOCKED_ENV"})
    return Look({"success": PASS, "failure": FAIL}.get(str(result), NOT_RUN), f"job {job}: {result or '없음'}")


def verify(change: Change, *, records: Iterable[dict] = (), author: str = "", tier0: Optional[Look] = None, needs: Optional[dict] = None, trusted: bool = False,
           system: str = "Darwin", everything: bool = False, stage: str = "done", expect: Iterable[str] = (), opened: Iterable[str] = (),
           today: Optional[datetime.date] = None) -> dict:
    """The receipt. `needs`: what ci.yml's jobs came to; without it, the records on this computer count, and what this
    computer cannot run is left to CI by name. Only a `trusted` run (GitHub's own) may say DONE."""
    today, release, rules, root = today or today_utc(), stage == "release", change.rules, change.root
    needed, expect = change.needs(everything), list(expect)
    said = said_in_commits(change.began, change.head, root)
    review_timeline = said if needs is not None else with_records(said, records, change)
    review = of_review(review_timeline, author, change, release)
    loop = review_loop(review_timeline, change, rules.limits(), review, release)
    if review.status == FAIL:                            # somebody who was asked nothing, and says that it is wrong, is heard
        needed.setdefault("review", [])
    hard, left, soft = [], [], []

    def look(gate: str, about: dict) -> Look:
        if gate == "review":
            return review
        if needs is not None:
            found = of_job(about, needs) if about.get("ci") else Look(NOT_RUN, "CI가 이 게이트를 모름")
        elif gate == "tier0":
            found = tier0 or Look(NOT_RUN, "안 돌림")
        elif about.get("step"):
            found = of_steps(gate, about, list(records), change)
        else:
            found = Look(NOT_RUN, "CI만 돌림")
        # Only for a run that said it could not: one that failed, or said nothing, is not answered from elsewhere.
        mine = stands_in(about["or_record"], gate, change, today) if found.record.get("blocked") and about.get("or_record") else None
        return Look(PASS, f"주인 PC의 {about['or_record']} ({mine['proof']['file']} {mine['proof']['qa_sha256'][:12]})") if mine else found

    def here(gate: str, about: dict) -> bool:
        return gate in ("tier0", "review") or bool(about.get("step") and about.get("system") in (None, system))

    for gate, files in needed.items():
        forms = rules.forms(gate)
        if release and rules.said(gate, "at_release") == "hard":
            if gate == "release-notes.mac":
                new_notes = text_at(change.tree, RELEASE_NOTES_MAC, root)
                problems, new_cat = parse_release_notes_catalog(new_notes)
                if problems or new_cat is None:
                    hard.append({"gate": gate, "status": FAIL, "why": problems[0] if problems else f"{RELEASE_NOTES_MAC}가 없음"})
                    continue
                old_notes = text_at(tree_of(change.began, root), RELEASE_NOTES_MAC, root)
                _, old_cat = parse_release_notes_catalog(old_notes) if old_notes is not None else ([], None)
                if RELEASE_NOTES_MAC not in change.changed or (old_cat is not None and new_cat == old_cat):
                    hard.append({"gate": gate, "status": FAIL, "why": f"{change.began[:12]} 뒤에 앱이 바뀌었으나 {RELEASE_NOTES_MAC}의 릴리즈 노트 항목이 바뀌지 않음"})
                    continue
            state, why = of_owner(gate, change, today, release)
            hard.append({"gate": gate, "status": PASS if state == "ACKED" else NOT_RUN, "why": why})
        elif rules.hard(gate):
            if release and gate != "review":
                continue                                 # the machine's part is in the commit's `completion` check
            looks = [(look(gate, about), about) for about in forms]
            found, about = min(looks, key=lambda pair: (FAIL, NOT_RUN, PASS).index(pair[0].status))
            if found.status == NOT_RUN and needs is None and not here(gate, about):
                left.append({"gate": gate, "job": about["ci"]["job"], "why": found.why})
                continue
            row = {"gate": gate, "status": found.status, "why": found.why}
            row.update({k: found.record[k] for k in ("tests", "file", "sha256") if found.record.get(k)})
            hard.append(row)
            if found.record.get("flaky"):
                soft.append({"gate": "flaky", "status": "WARN", "why": f"{gate}: 같은 파일에서 앞서 실패함"})
        elif rules.said(gate, "level") == "OWNER_ACK":
            state, why = of_owner(gate, change, today, release)
            soft.append({"gate": gate, "status": state, "why": why})
            if state == "WAIVED" and waived_since_look(gate, change.acks) > 1:
                soft.append({"gate": "waived-again", "status": "WARN", "why": f"{gate}: 보지 않고 {waived_since_look(gate, change.acks)}번째 미룸"})
        else:
            soft.append({"gate": gate, "status": "WARN", "why": some(files)})
    if release and not change.changed:                   # nobody was asked anything, and that is no answer
        hard.append({"gate": "base", "status": NOT_RUN, "why": f"{change.began[:12]}부터 바뀐 파일이 없음: --base는 지난 출시의 커밋"})
    outside = [f for f in change.changed if expect and not any(glob(p).match(f) for p in expect)]
    if outside:
        soft.append({"gate": "scope", "status": "WARN", "why": f"말한 범위 밖: {some(outside)}"})
    if loop["stop"]:
        soft.append({"gate": "review-loop", "status": "WARN", "why": f"{'; '.join(loop['reasons'])} — 자동 수정 중단, 주인에게 결정 요청 (보류·1회 추가·범위 분리)"})
    elif loop["rounds"] >= loop["limit"]:
        soft.append({"gate": "review-loop", "status": "WARN", "why": f"승인 전 검토-수정 {loop['rounds']}/{loop['limit']}회 반복됨"})
    for job, said in (needs or {}).items():              # a job nobody asked about that did not go well is still not fine
        if said.get("result") not in ("success", "skipped") and job not in jobs(needed, rules):
            hard.append({"gate": f"job {job}", "status": FAIL, "why": str(said.get("result"))})
    head_tree = tree_of(change.head, root)
    if needs is not None and change.tree != head_tree:
        hard.append({"gate": "tree", "status": FAIL, "why": "커밋에 없는 파일이 있음"})

    states = {h["status"] for h in hard}
    verdict = "FAIL" if FAIL in states else "INCOMPLETE" if NOT_RUN in states or not (hard or release) else "DONE" if trusted and needs is not None else "READY"
    limits = [f"{h['gate']}: {rules.said(h['gate'], 'leaves_open')}" for h in hard if h["status"] == PASS and rules.said(h["gate"], "leaves_open")]
    if release:
        limits += ["completion: 기계 시험은 이 커밋의 completion 체크가 말함"]
        limits += [f"{g}: {rules.said(g, 'proven_by')}이 만들면서 확인함" for g in rules.gates() if rules.said(g, "proven_by") and rules.concerns(g, change.platform)]
        limits += [f"platform: {change.platform} 출시만 봄. 다른 쪽 화면과 PC 확인은 그쪽을 출시할 때 봄"] if change.platform != "all" else []
    if not change.had_policy:
        limits.append(f"정책: 시작한 곳({change.began[:7]})에는 정책이 없어 이 변경의 정책으로만 봄")
    policy = change.rules.policies[0]
    return {
        "schema_version": 1, "kind": "receipt", "verdict": verdict, "stage": stage, "platform": change.platform, "issuer": "ci" if trusted and needs is not None else "local",
        "git_head": change.head, "tree": change.tree, "committed": change.tree == head_tree, "base": change.began,
        "policy_sha256": hashlib.sha256(json.dumps(policy, sort_keys=True).encode("utf-8")).hexdigest(), "policies": len(change.rules.policies),
        "changed_files": len(change.changed), "classes": rules.classes(change.changed),
        "hard": hard, "left_to_ci": left, "soft": soft, "weaker": change.less,
        "review_loop": {k: loop[k] for k in ("rounds", "limit", "oscillated", "stop")},
        "open": [*(f"직접 적음: {o.strip()}" for o in opened if o.strip()), *limits],
        "exit_code": {"FAIL": 1, "INCOMPLETE": 3}.get(verdict, 0),
    }


def some(items: list[str]) -> str:
    return items[0] + (f" 외 {len(items) - 1}개" if len(items) > 1 else "") if items else ""


def crashed(problem: str, stage: str) -> dict:
    """The receipt of a check that broke: a check that breaks has not passed."""
    return {"schema_version": 1, "kind": "receipt", "verdict": "FAIL", "stage": stage, "issuer": "local", "git_head": "", "tree": "", "committed": True, "base": "",
            "changed_files": 0, "classes": [], "hard": [{"gate": "verify-done", "status": FAIL, "why": problem}], "left_to_ci": [], "soft": [], "weaker": [], "open": [], "exit_code": 1}


# -- the policy itself ----------------------------------------------------------------------------------------------------

CLASS_KEYS, GATE_KEYS = {"paths", "not", "hard", "soft"}, {"kind", "always", "step", "system", "ci", "record", "or_record", "level", "at_release", "platform", "proven_by", "why_not_hard", "leaves_open"}
JUDGES = (
    "scripts/harness.py", "scripts/completion.py", "scripts/fewer.py", "scripts/render.py",
    "scripts/lint-winui-xaml-safety.py", "scripts/mac-ui-smoke.py", "scripts/qa-win-live.ps1",
    "scripts/sync-strings.sh", "scripts/check-core-exports.py",
    POLICY, ".github/workflows/ci.yml", ".github/workflows/windows-release.yml", ".githooks/pre-push",
)


def check_policy(policy: dict, files: list[str], tier1: dict, tier2: list[str], ci_jobs: Iterable[str]) -> list[str]:
    """What is wrong with the policy. `tier1`: each step and the system it needs; `files`: all of git's."""
    found: list[str] = []

    def need(ok: object, what: str) -> None:
        if not ok:
            found.append(what)
    gates, classes = policy["gates"], policy["classes"]
    ci_jobs = set(ci_jobs)
    asked = {g for c in classes.values() for g in [*c["hard"], *c["soft"]]}
    for gate, about in gates.items():
        hard = about.get("kind") == "hard"
        need(not set(about) - GATE_KEYS, f"{gate}: {sorted(set(about) - GATE_KEYS)} mean nothing")
        need(about.get("kind") in ("hard", "soft"), f"{gate}: neither hard nor soft")
        need(gate in asked or about.get("always") or gate in BUILT_IN or about.get("proven_by"), f"{gate}: no class asks for it")
        if hard:
            need(about.get("leaves_open"), f"{gate}: does not say what it leaves open")
            need(gate == "review" or about.get("ci"), f"{gate}: hard, and no job of ci.yml proves it")
        else:
            need(about.get("why_not_hard"), f"{gate}: soft, and does not say why it is not hard")
            need(about.get("level") in ("OWNER_ACK", "WARN"), f"{gate}: a soft gate is OWNER_ACK or WARN")
            need("ci" not in about and "step" not in about, f"{gate}: a machine proves it, so it is hard")
        if about.get("ci"):
            need(about["ci"].get("job") in ci_jobs, f"{gate}: ci.yml has no job {about['ci'].get('job')}")
            need(("output" in about["ci"]) == ("value" in about["ci"]), f"{gate}: an output goes with the value it has to have")
        if about.get("step"):
            step = about["step"]
            need(step in tier1, f"{gate}: tier 1 has no step {step}")
            need(tier1.get(step) in (None, about.get("system")), f"{gate}: {step} runs on {tier1.get(step)}, not {about.get('system')}")
        if about.get("or_record"):
            other = gates.get(about["or_record"], {})
            need(other.get("level") == "OWNER_ACK" and other.get("record"), f"{gate}: {about['or_record']} is no answer of the owner's with a result")
        need(about.get("at_release") in (None, "hard"), f"{gate}: at_release is hard, or is not there")
        need(not about.get("at_release") or (not hard and about.get("level") == "OWNER_ACK"), f"{gate}: hard at a release, and there is no answer of the owner's to wait for")
        need(about.get("platform") in (None, *PLATFORMS), f"{gate}: no such platform: {about.get('platform')}")
        need(not about.get("platform") or about.get("at_release") or about.get("proven_by"), f"{gate}: a platform is said of what a release waits for")
    for gate in BUILT_IN:
        need(gate in gates, f"the gate {gate} is not there")
    need(gates.get("tier0", {}).get("always") is True and gates.get("tier0", {}).get("kind") == "hard", "tier0 is hard and always asked for")
    need(gates.get("review", {}).get("kind") == "hard", "review is hard")
    for step in tier1:
        need(any(a.get("step") == step for a in gates.values()), f"no gate asks for tier 1's {step}")
    release = {g for g, a in gates.items() if a.get("at_release") == "hard"}
    need(release == set(tier2), f"hard at a release: {sorted(release)}; tier 2 in gates.json: {sorted(tier2)}")
    for name, c in classes.items():
        need(not set(c) - CLASS_KEYS, f"{name}: {sorted(set(c) - CLASS_KEYS)} mean nothing")
        for kind in ("hard", "soft"):
            for gate in c[kind]:
                need(gates.get(gate, {}).get("kind") == kind, f"{name}: {gate} is no {kind} gate")
        for pattern in [*c["paths"], *c.get("not", [])]:
            need(any(glob(pattern).match(f) for f in files), f"{name}: {pattern} is no file's name any more")
    for name in REVIEWED_CLASSES:
        need("review" in classes.get(name, {}).get("hard", []), f"{name}: always asks for a review")
    for path in JUDGES:
        need("review" in plan([path], policy) and classes_of(path, policy), f"{path} judges changes, and nothing asks for a review of it")
    for path in files:
        need(classes_of(path, policy), f"{path}: in no class of completion-policy.json. Say there what a change to it has to show")
    limits = policy["limits"]
    expected_limits = {"waiver_days", "waiver_renewals", "open_waivers", "review_rounds"}
    limits_ok = (
        set(limits) == expected_limits
        and all(type(v) is int for v in limits.values())
        and all(limits[k] >= 0 for k in ("waiver_days", "waiver_renewals", "open_waivers"))
        and limits["review_rounds"] >= 1
    )
    need(limits_ok, f"limits: {limits}")
    return found


# -- a release --------------------------------------------------------------------------------------------------------------

def ask_github(path: str) -> object:
    done = subprocess.run(["gh", "api", path], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
    if done.returncode != 0:
        raise LookupError(f"gh api {path}: {done.stderr.decode('utf-8', 'replace').strip()}")
    return json.loads(done.stdout.decode("utf-8"))


# What each platform is released as.
ASSETS = {"mac": re.compile(r"\.dmg\Z"), "windows": re.compile(r"win-x64(-setup\.exe|\.zip)\Z")}


def published(platform: str, repository: str, ask: Callable = ask_github) -> list[str]:
    """The tags a platform was released at, the newest first. Not a draft, and not a release whose file never arrived: GitHub
    lists an upload that broke off too, with no bytes. One that has only the Mac app did not ask for the Windows checks: what
    changed for Windows since is still to be looked at when Windows is released next."""
    def arrived(asset: dict) -> bool:
        return asset.get("state", "uploaded") == "uploaded" and (asset.get("size") or 0) > 0 and bool(ASSETS[platform].search(str(asset.get("name"))))
    found, page = [], 1
    while True:
        rows = ask(f"repos/{repository}/releases?per_page=100&page={page}")
        found += [r for r in rows if not r.get("draft") and any(map(arrived, r.get("assets") or []))]
        if len(rows) < 100:
            return [str(r["tag_name"]) for r in sorted(found, key=lambda r: str(r.get("published_at") or ""), reverse=True)]
        page += 1


def previous_release(root: Path, repository: str, platform: str = "all", tag: str = "", ask: Callable = ask_github) -> str:
    """The commit of the last release of a platform that is a part of HEAD, or the empty tree when there was none. `tag` is the
    one being made. What GitHub has at the tag counts, and never a tag of this clone: that one can be anywhere, and so can its
    name be later. So the answer is a commit's own name. `all` is since the last release of each: the last commit that is a part
    of both, or a release of the Mac app alone would hide what changed for Windows before it."""
    if platform == "all":
        mac, windows = (previous_release(root, repository, p, tag, ask) for p in PLATFORMS)
        return EMPTY_TREE if EMPTY_TREE in (mac, windows) else began(mac, windows, root)
    here = commit_of("HEAD", root)
    for name in published(platform, repository, ask):
        if name == tag:
            continue
        at = str(ask(f"repos/{repository}/commits/tags/{quote(name, safe='')}").get("sha"))
        if not re.fullmatch(r"[0-9a-f]{40}", at):
            raise LookupError(f"GitHub does not say which commit {name} is of: {at}")
        if at != here and is_commit(at, root) and is_part_of(at, here, root):
            return at
    return EMPTY_TREE


def completion_said(commit: str, repository: str, branch: str = "", ask: Callable = ask_github) -> Look:
    """What the `completion` job of ci.yml came to for a commit. The newest run counts, and only one that a push began: GitHub
    says then what was pushed. A run by hand can be started again and again for one commit, a pull request's is of a merge
    that is not this commit, and `branch` leaves out the runs of any other branch."""
    runs = [r for r in ask(f"repos/{repository}/actions/workflows/ci.yml/runs?head_sha={commit}&per_page=100")["workflow_runs"]
            if r.get("head_sha") == commit and r.get("event") == "push" and branch in ("", r.get("head_branch"))]
    if not runs:
        return Look(NOT_RUN, f"ci.yml never ran for a push of {commit[:12]}" + (f" on {branch}" if branch else ""))
    run = max(runs, key=lambda r: r["id"])
    said = [j.get("conclusion") or j.get("status") for j in ask(f"repos/{repository}/actions/runs/{run['id']}/jobs?per_page=100")["jobs"] if j.get("name") == "completion"]
    where = f"completion of run {run['id']} ({run.get('head_branch')}, {commit[:12]})"
    if said == ["success"]:
        return Look(PASS, f"{where}: success")
    return Look(FAIL if "failure" in said else NOT_RUN, f"{where}: {', '.join(map(str, said)) or 'not there yet'}")
