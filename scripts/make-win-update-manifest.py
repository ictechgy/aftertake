#!/usr/bin/env python3
"""Create or verify windows-update.json for AfterTake for Windows update checks.

Python standard library and, for signatures only, the OpenSSL CLI.
"""
from __future__ import annotations

import argparse
import base64
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import unquote, urlsplit

SCHEMA_VERSION = 1
DEFAULT_RELEASES_URL = "https://github.com/ictechgy/aftertake/releases"
ALLOWED_HOSTS = frozenset({"github.com", "justd2veloper.com"})
SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+\Z")
SHA256_RE = re.compile(r"^[0-9a-f]{64}\Z")
SIGNATURE_ALGORITHM = "ecdsa-p256-sha256"
# DER SubjectPublicKeyInfo for id-ecPublicKey, prime256v1, uncompressed point.
P256_SPKI_PREFIX = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d03010703420004")


def openssl(*args: str, data: bytes = b"") -> bytes:
    result = subprocess.run(["openssl", *args], input=data, capture_output=True)
    if result.returncode:
        raise ValueError(f"openssl {args[0]} failed: check the update key and signature")
    return result.stdout


def public_key(pem: bytes) -> str:
    der = openssl("pkey", "-passin", "pass:", "-pubout", "-outform", "DER", data=pem)
    if not der.startswith(P256_SPKI_PREFIX) or len(der) != len(P256_SPKI_PREFIX) + 64:
        raise ValueError("expected a prime256v1 (P-256) key")
    return base64.b64encode(der).decode("ascii")


def init_key(private: Path, public: Path) -> None:
    pem = openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout")
    spki = public_key(pem)
    # Never truncate an existing signing key or make the PEM world-readable.
    with os.fdopen(os.open(private, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as fh:
        fh.write(pem)
    try:
        with public.open("x", encoding="ascii") as fh:
            fh.write(spki + "\n")
    except OSError:
        private.unlink()
        raise


def canonical_signing_payload(data: dict) -> bytes:
    fields = ("version", "build", "min_windows_build", "installer_size", "installer_sha256")
    return ("aftertake-win-update-v1\n" + "".join(f"{name}={data[name]}\n" for name in fields)).encode("ascii")


def public_key_pem(public: str) -> bytes:
    der = base64.b64decode(public, validate=True)
    if not der.startswith(P256_SPKI_PREFIX) or len(der) != len(P256_SPKI_PREFIX) + 64:
        raise ValueError("expected a Base64 P-256 SPKI public key")
    return openssl("pkey", "-pubin", "-inform", "DER", "-pubout", data=der)    # refuses a point that is not on the curve


def check_public_key(public: str) -> str:
    """The key without the whitespace around it, as build-win.ps1 embeds it. Any other spelling of the same bytes is refused."""
    key = public.strip()
    public_key_pem(key)
    if base64.b64encode(base64.b64decode(key)).decode("ascii") != key:
        raise ValueError("expected canonical Base64")
    return key


def verify_signature(data: dict, public: str) -> None:
    if "installer_signature" not in data:
        raise ValueError("missing installer_signature")
    pem = public_key_pem(public)
    with tempfile.TemporaryDirectory() as folder:
        pub = Path(folder) / "public.pem"
        sig = Path(folder) / "signature.der"
        pub.write_bytes(pem)
        sig.write_bytes(base64.b64decode(data["installer_signature"], validate=True))
        openssl("dgst", "-sha256", "-verify", str(pub), "-signature", str(sig),
                data=canonical_signing_payload(data))


def sign_manifest(data: dict, key: str) -> None:
    pem = sys.stdin.buffer.read() if key == "-" else Path(key).read_bytes()
    public = public_key(pem)
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "key.pem" if key == "-" else Path(key)
        if key == "-":
            with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as fh:
                fh.write(pem)
        signature = openssl("dgst", "-sha256", "-sign", str(path), data=canonical_signing_payload(data))
    data["installer_sig_alg"] = SIGNATURE_ALGORITHM
    data["installer_signature"] = base64.b64encode(signature).decode("ascii")
    verify_signature(data, public)


def validate_url(url: str, label: str) -> str:
    if any(ord(c) <= 32 for c in url):
        raise ValueError(f"{label}: invalid URL characters")
    parsed = urlsplit(url)
    if parsed.scheme != "https":
        raise ValueError(f"{label}: expected https URL, got {url!r}")
    if parsed.username is not None or parsed.password is not None:
        raise ValueError(f"{label}: credentials in URL are not allowed")
    host = (parsed.hostname or "").lower()
    if host not in ALLOWED_HOSTS:
        raise ValueError(f"{label}: host {host!r} is not in allowlist {sorted(ALLOWED_HOSTS)}")
    if parsed.port not in (None, 443):
        raise ValueError(f"{label}: unexpected port {parsed.port}")
    if host == "github.com":
        path = unquote(parsed.path, errors="strict")
        if (not parsed.path.lower().startswith("/ictechgy/aftertake/")
                or re.search(r"%(?:25|2f|5c)", parsed.path, re.I) or "\\" in path
                or any(part in (".", "..") for part in path.split("/"))):
            raise ValueError(f"{label}: expected an AfterTake repository path")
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
    if isinstance(inst_size, bool) or not isinstance(inst_size, int) or not 0 < inst_size <= 512 * 1024**2:
        raise ValueError(f"invalid installer_size: {inst_size!r}")

    validate_url(str(data.get("release_notes_url", "")), "release_notes_url")
    notes = data.get("release_notes", "")
    if not isinstance(notes, str) or len(notes) > 8192:
        raise ValueError("release_notes must be a string of at most 8192 characters")
    notes.encode("utf-8")
    if "installer_signature" in data or "installer_sig_alg" in data:
        sig = data.get("installer_signature")
        if data.get("installer_sig_alg") != SIGNATURE_ALGORITHM or not isinstance(sig, str) or not sig:
            raise ValueError("expected both installer_signature and installer_sig_alg (ecdsa-p256-sha256)")
        raw = base64.b64decode(sig, validate=True)
        if not 8 <= len(raw) <= 72 or raw[:2] != bytes([0x30, len(raw) - 2]):
            raise ValueError("expected DER ECDSA installer_signature")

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
    if args.release_notes_file:
        manifest["release_notes"] = args.release_notes_file.read_bytes().decode("utf-8")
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
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--verify", type=Path, help="Verify an existing windows-update.json")
    modes.add_argument("--init-key", action="store_true", help="Generate a new P-256 signing key pair")
    modes.add_argument("--check-public-key", metavar="SPKI", help="Validate a Base64 P-256 SPKI key and print it without surrounding whitespace")
    parser.add_argument("--private-key-out", type=Path)
    parser.add_argument("--public-key-out", type=Path)
    parser.add_argument("--sign-key-file", help="P-256 private key PEM path or - for stdin")
    parser.add_argument("--verify-public-key", help="Require a valid signature under this Base64 SPKI")
    parser.add_argument("--release-notes-file", type=Path, help="UTF-8 plain text (up to 8192 characters)")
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
        if args.verify_public_key is not None and args.verify is None:
            raise ValueError("--verify-public-key requires --verify")
        if args.sign_key_file is not None and (args.verify or args.init_key or args.check_public_key is not None):
            raise ValueError("--sign-key-file is only for manifest creation")
        if args.check_public_key is not None:
            print(check_public_key(args.check_public_key))
            return 0
        if args.init_key:
            if not args.private_key_out or not args.public_key_out:
                raise ValueError("--init-key requires --private-key-out and --public-key-out")
            init_key(args.private_key_out, args.public_key_out)
            return 0
        if args.verify is not None:
            data = json.loads(args.verify.read_text(encoding="utf-8"))
            validate_manifest(data)
            if args.verify_public_key is not None:
                verify_signature(data, args.verify_public_key)
            print(f"ok: {args.verify} (v{data['version']} build {data['build']})")
            return 0
        for name in ("version", "installer", "download_url_prefix", "out"):
            if getattr(args, name) is None:
                raise ValueError(f"--{name.replace('_', '-')} is required when not using --verify")
        manifest = build_manifest(args)
        if args.sign_key_file is not None:
            sign_manifest(manifest, args.sign_key_file)
        encoded = (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
        if len(encoded) > 64 * 1024:
            raise ValueError("manifest exceeds the client's 64 KiB limit")
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_bytes(encoded)
        print(f"wrote {args.out} (v{manifest['version']} build {manifest['build']})")
        return 0
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"make-win-update-manifest: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
