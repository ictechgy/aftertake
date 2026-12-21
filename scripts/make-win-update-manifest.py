#!/usr/bin/env python3
"""Create or verify windows-update.json for AfterTake for Windows update checks.

Standard library only. Only HTTPS URLs on allowlisted hosts are accepted so the
client never follows untrusted redirects or plain HTTP links.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import sys
from urllib.parse import urlparse

SCHEMA_VERSION = 1
DEFAULT_RELEASES_URL = "https://github.com/ictechgy/aftertake/releases"
ALLOWED_HOSTS = frozenset({"github.com", "justd2veloper.com", "www.justd2veloper.com"})
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def validate_url(url: str, label: str) -> str:
    parsed = urlparse(url)
    if parsed.scheme != "https":
        raise ValueError(f"{label}: expected https URL, got {url!r}")
    if parsed.username or parsed.password:
        raise ValueError(f"{label}: credentials in URL are not allowed")
    host = (parsed.hostname or "").lower()
    if host not in ALLOWED_HOSTS:
        raise ValueError(f"{label}: host {host!r} is not in allowlist {sorted(ALLOWED_HOSTS)}")
    if parsed.port not in (None, 443):
        raise ValueError(f"{label}: unexpected port {parsed.port}")
    return url


def sha256_and_size(path: Path) -> tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    with path.open("rb") as fh:
        while chunk := fh.read(1 << 20):
            digest.update(chunk)
            size += len(chunk)
    return digest.hexdigest(), size


def join_prefix(prefix: str, filename: str) -> str:
    base = prefix if prefix.endswith("/") else prefix + "/"
    return validate_url(base + filename, filename)


def validate_manifest(data: object) -> dict:
    if not isinstance(data, dict):
        raise ValueError("manifest must be a JSON object")
    if data.get("schema_version") != SCHEMA_VERSION:
        raise ValueError(f"schema_version must be {SCHEMA_VERSION}")
    version = data.get("version")
    if not isinstance(version, str) or not SEMVER_RE.match(version):
        raise ValueError(f"invalid version: {version!r}")
    build = data.get("build")
    if isinstance(build, bool) or not isinstance(build, int) or build < 1:
        raise ValueError(f"invalid build: {build!r}")
    if data.get("channel") != "stable":
        raise ValueError(f"invalid channel: {data.get('channel')!r}")
    published_at = data.get("published_at")
    if not isinstance(published_at, str) or not published_at:
        raise ValueError("published_at must be a non-empty ISO-8601 string")
    datetime.fromisoformat(published_at.replace("Z", "+00:00"))
    min_build = data.get("min_windows_build")
    if isinstance(min_build, bool) or not isinstance(min_build, int) or min_build < 19041:
        raise ValueError(f"invalid min_windows_build: {min_build!r}")

    validate_url(str(data.get("installer_url", "")), "installer_url")
    inst_sha = data.get("installer_sha256")
    if not isinstance(inst_sha, str) or not SHA256_RE.match(inst_sha):
        raise ValueError(f"invalid installer_sha256: {inst_sha!r}")
    inst_size = data.get("installer_size")
    if isinstance(inst_size, bool) or not isinstance(inst_size, int) or inst_size <= 0:
        raise ValueError(f"invalid installer_size: {inst_size!r}")

    validate_url(str(data.get("release_notes_url", "")), "release_notes_url")

    has_zip_fields = any(k in data for k in ("zip_url", "zip_sha256", "zip_size"))
    if has_zip_fields:
        validate_url(str(data.get("zip_url", "")), "zip_url")
        zip_sha = data.get("zip_sha256")
        if not isinstance(zip_sha, str) or not SHA256_RE.match(zip_sha):
            raise ValueError(f"invalid zip_sha256: {zip_sha!r}")
        zip_size = data.get("zip_size")
        if isinstance(zip_size, bool) or not isinstance(zip_size, int) or zip_size <= 0:
            raise ValueError(f"invalid zip_size: {zip_size!r}")
    return data


def build_manifest(args: argparse.Namespace) -> dict:
    if not SEMVER_RE.match(args.version):
        raise ValueError(f"invalid --version: {args.version!r}")
    if args.build < 1:
        raise ValueError(f"invalid --build: {args.build!r}")
    if args.min_windows_build < 19041:
        raise ValueError(f"invalid --min-windows-build: {args.min_windows_build!r}")
    validate_url(args.download_url_prefix, "--download-url-prefix")
    if not args.installer.is_file():
        raise ValueError(f"installer not found: {args.installer}")
    notes_url = args.release_notes_url or f"{DEFAULT_RELEASES_URL}/tag/v{args.version}"
    validate_url(notes_url, "--release-notes-url")

    inst_sha, inst_size = sha256_and_size(args.installer)
    published_at = args.published_at or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    manifest: dict[str, object] = {
        "schema_version": SCHEMA_VERSION,
        "version": args.version,
        "build": args.build,
        "channel": "stable",
        "published_at": published_at,
        "min_windows_build": args.min_windows_build,
        "installer_url": join_prefix(args.download_url_prefix, args.installer.name),
        "installer_sha256": inst_sha,
        "installer_size": inst_size,
        "release_notes_url": notes_url,
    }
    if args.zip:
        if not args.zip.is_file():
            raise ValueError(f"zip not found: {args.zip}")
        zip_sha, zip_size = sha256_and_size(args.zip)
        manifest["zip_url"] = join_prefix(args.download_url_prefix, args.zip.name)
        manifest["zip_sha256"] = zip_sha
        manifest["zip_size"] = zip_size
    return validate_manifest(manifest)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Create or verify windows-update.json")
    parser.add_argument("--verify", type=Path, help="Verify an existing windows-update.json")
    parser.add_argument("--version", help="Semantic version (x.y.z)")
    parser.add_argument("--build", type=int, default=1, help="Monotonic build number (>= 1)")
    parser.add_argument("--installer", type=Path, help="Path to the Windows setup executable")
    parser.add_argument("--zip", type=Path, help="Optional path to the portable Windows ZIP")
    parser.add_argument("--download-url-prefix", help="HTTPS URL prefix where release files are served")
    parser.add_argument("--release-notes-url", help="HTTPS URL for release notes")
    parser.add_argument("--min-windows-build", type=int, default=19041, help="Minimum Windows build number")
    parser.add_argument("--published-at", help="Optional ISO-8601 UTC timestamp")
    parser.add_argument("--out", type=Path, help="Output JSON path")
    args = parser.parse_args(argv)

    try:
        if args.verify is not None:
            data = json.loads(args.verify.read_text(encoding="utf-8"))
            validate_manifest(data)
            print(f"ok: {args.verify} (v{data['version']} build {data['build']})")
            return 0
        for name in ("version", "installer", "download_url_prefix", "out"):
            if getattr(args, name) is None:
                raise ValueError(f"--{name.replace('_', '-')} is required when not using --verify")
        manifest = build_manifest(args)
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        print(f"wrote {args.out} (v{manifest['version']} build {manifest['build']})")
        return 0
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"make-win-update-manifest: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
