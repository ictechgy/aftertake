#!/usr/bin/env python3
"""Check that the built core library exports exactly the C ABI its header declares.

    scripts/check-core-exports.py windows/target/release/aftertake_core.dll
    scripts/check-core-exports.py windows/target/release/libaftertake_core.dylib

Reads the function names out of windows/core/include/aftertake_core.h and the exported symbols out of the
library, and fails when a declared function is not exported or an `aftertake_core_*` symbol is exported
that the header does not declare. A DLL's export table is read here in Python (no dumpbin needed); a
.dylib or .so is asked of `nm`.

    --list   only print the library's exported names

Runs on the Python a Mac or a CI runner already has (3.9+), standard library only.
"""
from __future__ import annotations

import re
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HEADER = ROOT / "windows" / "core" / "include" / "aftertake_core.h"
PREFIX = "aftertake_core_"


class Problem(Exception):
    pass


def declared(header: Path) -> list[str]:
    """The functions aftertake_core.h declares, in its order."""
    text = re.sub(r"/\*.*?\*/", "", header.read_text(encoding="utf-8"), flags=re.S)
    names = re.findall(r"\b(" + PREFIX + r"\w+)\s*\(", text)
    if not names or len(set(names)) != len(names):
        raise Problem(f"{header}: could not read the declarations ({names})")
    return names


def pe_exports(data: bytes) -> list[str]:
    """The names in a PE file's export table (a DLL built by MSVC or anything else)."""
    if data[:2] != b"MZ":
        raise Problem("not a PE file (no MZ)")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise Problem("not a PE file (no PE signature)")
    sections, optional_size = struct.unpack_from("<H", data, pe + 6)[0], struct.unpack_from("<H", data, pe + 20)[0]
    optional = pe + 24
    magic = struct.unpack_from("<H", data, optional)[0]
    if magic not in (0x10B, 0x20B):
        raise Problem(f"an optional header of an unknown kind ({magic:#x})")
    directories = optional + (112 if magic == 0x20B else 96)
    if struct.unpack_from("<I", data, directories - 4)[0] < 1:
        raise Problem("no data directories")
    export_rva, export_size = struct.unpack_from("<II", data, directories)
    if not export_rva or not export_size:
        return []
    table = optional + optional_size
    spans = []
    for i in range(sections):
        virtual_size, virtual_address, raw_size, raw_at = struct.unpack_from("<IIII", data, table + 40 * i + 8)
        spans.append((virtual_address, max(virtual_size, raw_size), raw_at))

    def at(rva: int) -> int:
        for address, size, raw in spans:
            if address <= rva < address + size:
                return rva - address + raw
        raise Problem(f"address {rva:#x} is in no section")

    export = at(export_rva)
    count, names_rva = struct.unpack_from("<I", data, export + 24)[0], struct.unpack_from("<I", data, export + 32)[0]
    names = []
    for i in range(count):
        start = at(struct.unpack_from("<I", data, at(names_rva) + 4 * i)[0])
        names.append(data[start:data.index(b"\0", start)].decode("ascii", "replace"))
    return names


def nm_exports(library: Path) -> list[str]:
    """The defined external symbols of a .dylib (`nm -gU`) or a .so (`nm -D --defined-only`)."""
    command = ["nm", "-gU", str(library)] if library.suffix == ".dylib" else ["nm", "-D", "--defined-only", str(library)]
    out = subprocess.run(command, capture_output=True, text=True)
    if out.returncode != 0:
        raise Problem(f"{' '.join(command)}: {out.stderr.strip()}")
    names = []
    for line in out.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 3:
            # a Mach-O symbol carries a leading underscore the C name does not have
            names.append(parts[-1][1:] if library.suffix == ".dylib" and parts[-1].startswith("_") else parts[-1])
    return names


def exports(library: Path) -> list[str]:
    data = library.read_bytes()
    return pe_exports(data) if data[:2] == b"MZ" else nm_exports(library)


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    if len(args) != 1 or set(argv) - set(args) - {"--list"}:
        print(__doc__.strip().split("\n\n")[1], file=sys.stderr)
        return 2
    library = Path(args[0])
    try:
        found = exports(library)
        if "--list" in argv:
            print("\n".join(found))
            return 0
        want = declared(HEADER)
        ours = sorted(n for n in found if n.startswith(PREFIX))
        missing = [n for n in want if n not in ours]
        extra = [n for n in ours if n not in want]
    except (OSError, Problem, struct.error, ValueError) as e:
        print(f"{library}: {e}", file=sys.stderr)
        return 1
    for name in want:
        print(f"  {'ok     ' if name in ours else 'MISSING'} {name}")
    for name in extra:
        print(f"  NOT IN THE HEADER {name}")
    print(f"{library.name}: {len(want) - len(missing)} of {len(want)} declared functions exported, "
          f"{len(extra)} exported but not declared ({len(found)} exported symbols in all)")
    return 1 if missing or extra else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
