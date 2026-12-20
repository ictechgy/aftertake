#!/usr/bin/env bash
# Build the ffmpeg that ships inside the macOS DMG: pure LGPL-2.1+, arm64, macOS 15.0+, no Homebrew.
#
# Usage: scripts/build-lgpl-ffmpeg-mac.sh [--out <dir>] [--work <dir>] [--jobs <n>] [--verify-only]
#   --out <dir>     install prefix (default build/ffmpeg-lgpl-arm64; the binary is <dir>/bin/ffmpeg)
#   --work <dir>    downloads, source trees and the static libraries (default build/ffmpeg-lgpl-work)
#   --jobs <n>      parallel make jobs (default: the number of CPUs)
#   --verify-only   do not build, only run the release gate on <dir>/bin/ffmpeg
#
# Every source is an official release tarball fetched over HTTPS and checked against the SHA-256 pinned below
# before it is unpacked. libogg, libvorbis and opus are BSD-3-Clause and are linked statically; ffmpeg is
# configured with --disable-gpl --disable-nonfree, so the result is LGPL-2.1-or-later as a whole.
# The xiph checksums are the ones xiph publishes (downloads.xiph.org/releases/*/SHA256SUMS*). ffmpeg.org
# publishes a PGP signature (.asc) but no checksum file: the ffmpeg pin was taken from the official tarball and
# should be re-checked against ffmpeg-<version>.tar.xz.asc (gpg --verify) whenever the version changes.
#
# The script needs only Xcode or the Command Line Tools (clang, make, ar, xcrun) and /usr/bin/python3; the
# pkg-config that ffmpeg's configure asks for is a small .pc reader written into the work folder, so nothing
# is installed outside <work> and <out>. PATH is reset to the system folders so /opt/homebrew and /usr/local
# can never leak into the build, and the release gate at the end checks the binary links nothing outside
# /usr/lib and /System/Library.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/ffmpeg-lgpl-arm64"
WORK="$ROOT/build/ffmpeg-lgpl-work"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
VERIFY_ONLY=0
usage() { echo "usage: build-lgpl-ffmpeg-mac.sh [--out <dir>] [--work <dir>] [--jobs <n>] [--verify-only]" >&2; exit 2; }
while [ $# -gt 0 ]; do
    case "$1" in
        --out) [ $# -ge 2 ] || usage; OUT="$2"; shift ;;
        --work) [ $# -ge 2 ] || usage; WORK="$2"; shift ;;
        --jobs) [ $# -ge 2 ] || usage; JOBS="$2"; shift ;;
        --verify-only) VERIFY_ONLY=1 ;;
        -h|--help) usage ;;
        *) usage ;;
    esac
    shift
done
case "$JOBS" in ''|*[!0-9]*) echo "--jobs must be a number: $JOBS" >&2; exit 2 ;; esac
mkdir -p "$OUT" "$WORK"
OUT="$(cd "$OUT" && pwd)"
WORK="$(cd "$WORK" && pwd)"

# ---- pinned sources ----------------------------------------------------------------------------------------
DEPLOYMENT_TARGET="15.0"
OGG_VERSION="1.3.6"
OGG_URL="https://downloads.xiph.org/releases/ogg/libogg-$OGG_VERSION.tar.xz"
OGG_SHA256="5c8253428e181840cd20d41f3ca16557a9cc04bad4a3d04cce84808677fa1061"
VORBIS_VERSION="1.3.7"
VORBIS_URL="https://downloads.xiph.org/releases/vorbis/libvorbis-$VORBIS_VERSION.tar.xz"
VORBIS_SHA256="b33cc4934322bcbf6efcbacf49e3ca01aadbea4114ec9589d1b1e9d20f72954b"
OPUS_VERSION="1.5.2"
OPUS_URL="https://downloads.xiph.org/releases/opus/opus-$OPUS_VERSION.tar.gz"
OPUS_SHA256="65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1"
FFMPEG_VERSION="8.1.4"
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz"
FFMPEG_SHA256="8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac"

FFMPEG_CONFIGURE_FLAGS=(
    --disable-gpl --disable-nonfree --disable-version3
    --enable-audiotoolbox --enable-libopus --enable-libvorbis
    --disable-doc --disable-debug --disable-ffplay --disable-ffprobe --disable-network
    --disable-indevs --enable-indev=lavfi --disable-outdevs
    --disable-securetransport --disable-sdl2 --disable-xlib --disable-libxcb
    --disable-appkit --disable-avfoundation --disable-coreimage --disable-metal --disable-videotoolbox --disable-vulkan
    --enable-static --disable-shared
)

# ---- a clean environment: system tools only -----------------------------------------------------------------
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
unset CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH \
      PKG_CONFIG_PATH CFLAGS CXXFLAGS CPPFLAGS LDFLAGS CC CXX 2>/dev/null || true
export LC_ALL=C
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
FFMPEG="$OUT/bin/ffmpeg"

die() { echo "build-lgpl-ffmpeg-mac: $*" >&2; exit 1; }

# ---- the release gate (also run on its own with --verify-only) ---------------------------------------------
verify_ffmpeg() {
    local bin="$1" tmp bad
    [ -x "$bin" ] || die "no ffmpeg at $bin"
    file "$bin" | grep -q 'arm64' || die "$bin is not an arm64 binary"
    echo "== linked libraries (otool -L)"
    otool -L "$bin" | tail -n +2 | sed 's/^[[:space:]]*//'
    bad="$(otool -L "$bin" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/Frameworks/)' || true)"
    [ -z "$bad" ] || die "links something outside /usr/lib and /System/Library/Frameworks: $bad"
    local version
    version="$("$bin" -hide_banner -version)"
    echo "== $(printf '%s\n' "$version" | head -1)"
    for word in --enable-gpl --enable-nonfree --enable-version3 libx264 libx265 libvidstab libxvid librubberband \
                libfdk; do
        if printf '%s\n' "$version" | grep -q -- "$word"; then die "ffmpeg -version mentions $word"; fi
    done
    printf '%s\n' "$version" | grep -q -- '--disable-gpl' || die "ffmpeg -version lacks --disable-gpl"
    # the program ships to other people: it must not name a folder of the Mac that built it
    if strings -a "$bin" | grep -qE '/Users/|/private/var/folders/'; then
        die "$bin names a folder of this Mac (/Users/... or a temporary folder): rebuild without absolute paths"
    fi
    local encoders filters demuxers decoders
    encoders="$("$bin" -hide_banner -encoders 2>/dev/null)"
    filters="$("$bin" -hide_banner -filters 2>/dev/null)"
    demuxers="$("$bin" -hide_banner -demuxers 2>/dev/null)"
    decoders="$("$bin" -hide_banner -decoders 2>/dev/null)"
    for e in aac_at aac alac flac libopus libvorbis pcm_s16le pcm_s24le pcm_f32le pcm_s16be; do
        printf '%s\n' "$encoders" | awk '{print $2}' | grep -qx "$e" || die "encoder missing: $e"
    done
    for f in aresample afftdn ebur128 loudnorm volume pan aformat atrim afade highpass lowpass equalizer; do
        printf '%s\n' "$filters" | awk '{print $2}' | grep -qx "$f" || die "filter missing: $f"
    done
    for d in wav mp3 flac mov aiff caf ogg; do
        printf '%s\n' "$demuxers" | awk '{print $2}' | tr ',' '\n' | grep -qx "$d" || die "demuxer missing: $d"
    done
    for d in mp3float aac alac flac opus libopus vorbis pcm_s24le; do
        printf '%s\n' "$decoders" | awk '{print $2}' | grep -qx "$d" || die "decoder missing: $d"
    done
    echo "== encoders, filters, demuxers and decoders present"
    # round trip: write each container, then decode it back
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/aftertake-ffgate.XXXXXX")"
    trap 'rm -rf "$tmp"' RETURN
    local src="$tmp/src.wav"
    "$bin" -nostdin -v error -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=1" -ac 2 -c:a pcm_s24le "$src"
    "$bin" -nostdin -v error -i "$src" -c:a flac "$tmp/t.flac"
    "$bin" -nostdin -v error -i "$src" -c:a aac_at -b:a 192k "$tmp/t_at.m4a"
    "$bin" -nostdin -v error -i "$src" -c:a aac -b:a 192k "$tmp/t_aac.m4a"
    "$bin" -nostdin -v error -i "$src" -c:a alac "$tmp/t_alac.m4a"
    "$bin" -nostdin -v error -i "$src" -c:a pcm_s16be "$tmp/t.aiff"
    "$bin" -nostdin -v error -i "$src" -c:a pcm_s24le "$tmp/t.caf"
    "$bin" -nostdin -v error -i "$src" -c:a libvorbis -q:a 5 "$tmp/t.ogg"
    "$bin" -nostdin -v error -i "$src" -c:a libopus -b:a 128k "$tmp/t.opus"
    "$bin" -nostdin -v error -i "$src" -c:a pcm_f32le "$tmp/t_f32.wav"
    # no mp3 encoder in an LGPL build: write 40 silent MPEG-1 Layer III frames (128 kbit/s, 44.1 kHz, mono)
    python3 -I -c 'import sys; f = bytes([0xFF, 0xFB, 0x90, 0xC0]) + bytes(413); open(sys.argv[1], "wb").write(f * 40)' \
        "$tmp/t.mp3"
    local f
    for f in "$tmp"/t*; do
        "$bin" -nostdin -v error -i "$f" -af "aresample=44100,afftdn,loudnorm=print_format=none" -f null - \
            || die "could not decode $(basename "$f")"
    done
    "$bin" -nostdin -hide_banner -nostats -i "$src" -af ebur128=peak=true:framelog=quiet -f null - 2>&1 \
        | grep -q 'Integrated loudness' || die "ebur128 gave no summary"
    echo "== round trip passed: wav, flac, m4a (aac_at, aac, alac), aiff, caf, ogg (vorbis), opus, mp3 (decode)"
    echo "== sha256 $(shasum -a 256 "$bin" | awk '{print $1}')  $bin"
}

if [ "$VERIFY_ONLY" -eq 1 ]; then
    verify_ffmpeg "$FFMPEG"
    exit 0
fi

[ "$(uname -s)" = Darwin ] || die "this builds the macOS ffmpeg; run it on a Mac"
[ "$(uname -m)" = arm64 ] || die "run this on an Apple Silicon Mac (arm64)"
for tool in clang make ar ranlib xcrun curl shasum tar python3 otool file strings install; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool not found: install Xcode or the Command Line Tools (xcode-select --install)"
done
SDK="$(xcrun --sdk macosx --show-sdk-path)" || die "no macOS SDK: install Xcode or the Command Line Tools"

DL="$WORK/downloads"
SRC="$WORK/src"
PREFIX="$WORK/prefix"          # static libogg, libvorbis, opus
TOOLS="$WORK/tools"
mkdir -p "$DL" "$TOOLS"

fetch() {   # <url> <sha256> -> path of the verified tarball
    local url="$1" want="$2" file have
    file="$DL/$(basename "$url")"
    if [ -f "$file" ]; then
        have="$(shasum -a 256 "$file" | awk '{print $1}')"
        [ "$have" = "$want" ] || { echo "cached $(basename "$file") does not match its pin; downloading again" >&2; rm -f "$file"; }
    fi
    if [ ! -f "$file" ]; then
        curl --proto '=https' --tlsv1.2 -fsSL --retry 3 -o "$file.part" "$url" >&2 || die "download failed: $url"
        mv "$file.part" "$file"
    fi
    have="$(shasum -a 256 "$file" | awk '{print $1}')"
    if [ "$have" != "$want" ]; then
        rm -f "$file"
        die "SHA-256 mismatch for $url: expected $want, got $have"
    fi
    echo "$file"
}

unpack() {   # <tarball> <dir name> -> fresh source tree
    local tarball="$1" name="$2"
    rm -rf "$SRC/$name"
    mkdir -p "$SRC"
    tar -xf "$tarball" -C "$SRC"
    [ -d "$SRC/$name" ] || die "$(basename "$tarball") did not unpack to $name"
    echo "$SRC/$name"
}

# ffmpeg's configure needs pkg-config for libopus and libvorbis: a small reader for the .pc files in $PREFIX
cat > "$TOOLS/pkg-config" <<'PKGCONFIG'
#!/usr/bin/python3 -I
"""Minimal pkg-config for build-lgpl-ffmpeg-mac.sh: reads .pc files from PKG_CONFIG_LIBDIR only."""
import os, re, sys

DIRS = [d for d in os.environ.get("PKG_CONFIG_LIBDIR", "").split(":") if d]
OPS = {"<", "<=", "=", "!=", ">=", ">"}


def load(name):
    for d in DIRS:
        path = os.path.join(d, name + ".pc")
        if os.path.isfile(path):
            break
    else:
        return None
    variables, fields = {}, {}
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.split("#", 1)[0].strip()
            m = re.match(r"^([A-Za-z0-9_.]+)\s*([=:])\s*(.*)$", line)
            if not m:
                continue
            key, sep, value = m.groups()
            value = re.sub(r"\$\{([^}]+)\}", lambda v: variables.get(v.group(1), ""), value)
            if sep == "=":
                variables[key] = value
            else:
                fields[key.lower()] = value
    return fields


def requirements(text):
    toks, out, i = text.replace(",", " ").split(), [], 0
    while i < len(toks):
        if i + 2 < len(toks) and toks[i + 1] in OPS:
            out.append((toks[i], toks[i + 1], toks[i + 2]))
            i += 3
        else:
            out.append((toks[i], None, None))
            i += 1
    return out


def vkey(v):
    return [int(p) if p.isdigit() else 0 for p in re.split(r"[.\-+~]", v)]


def satisfied(have, op, want):
    if op is None:
        return True
    a, b = vkey(have), vkey(want)
    n = max(len(a), len(b))
    a, b = a + [0] * (n - len(a)), b + [0] * (n - len(b))
    return {"<": a < b, "<=": a <= b, "=": a == b, "!=": a != b, ">=": a >= b, ">": a > b}[op]


def main(argv):
    flags = [a for a in argv if a.startswith("--")]
    names = " ".join(a for a in argv if not a.startswith("--"))
    if "--version" in flags:
        print("0.29.2")
        return 0
    if any(f.startswith("--atleast-pkgconfig-version") for f in flags):
        return 0
    static = "--static" in flags
    order, seen, errors = [], set(), []

    def visit(name, op, want, top):
        pc = load(name)
        if pc is None:
            errors.append(f"Package {name} was not found in the pkg-config search path.")
            return
        if not satisfied(pc.get("version", "0"), op, want):
            errors.append(f"Requested '{name} {op} {want}' but version of {name} is {pc.get('version')}")
            return
        if top:
            order.append(("top", name, pc))
        if name in seen:
            return
        seen.add(name)
        if not top:
            order.append(("dep", name, pc))
        reqs = pc.get("requires", "")
        if static:
            reqs += " " + pc.get("requires.private", "")
        for req in requirements(reqs):
            visit(*req, top=False)

    for req in requirements(names):
        visit(*req, top=True)
    if errors:
        if "--print-errors" in flags or "--exists" not in flags:
            print("\n".join(errors), file=sys.stderr)
        return 1
    if "--exists" in flags:
        return 0
    if "--modversion" in flags:
        for kind, _, pc in order:
            if kind == "top":
                print(pc.get("version", ""))
        return 0
    out = []
    pcs = [pc for _, _, pc in order]
    if "--cflags" in flags:
        cflags = []
        for pc in pcs:
            for tok in pc.get("cflags", "").split():
                if tok not in cflags:
                    cflags.append(tok)
        out += cflags
    if "--libs" in flags:
        libs = []
        for pc in pcs:
            libs += pc.get("libs", "").split()
            if static:
                libs += pc.get("libs.private", "").split()
        kept = []
        for tok in reversed(libs):      # keep the last -l (static link order), the first -L
            if tok not in kept:
                kept.insert(0, tok)
        dirs = [t for t in kept if t.startswith("-L")]
        out += dirs + [t for t in kept if not t.startswith("-L")]
    print(" ".join(out))
    return 0


sys.exit(main(sys.argv[1:]))
PKGCONFIG
chmod +x "$TOOLS/pkg-config"

export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
ARCH_FLAGS="-arch arm64 -isysroot $SDK -mmacosx-version-min=$DEPLOYMENT_TARGET"

build_autotools() {   # <source dir> [configure flags...]
    local dir="$1"; shift
    ( cd "$dir"
      CC=clang CFLAGS="$ARCH_FLAGS -O2" LDFLAGS="$ARCH_FLAGS" \
          ./configure --prefix="$PREFIX" --host=aarch64-apple-darwin --disable-shared --enable-static "$@" >/dev/null
      make -j"$JOBS" >/dev/null
      make install >/dev/null )
}

rm -rf "$PREFIX"
mkdir -p "$PREFIX"

echo "== libogg $OGG_VERSION"
dir="$(unpack "$(fetch "$OGG_URL" "$OGG_SHA256")" "libogg-$OGG_VERSION")"
build_autotools "$dir"

echo "== libvorbis $VORBIS_VERSION"
dir="$(unpack "$(fetch "$VORBIS_URL" "$VORBIS_SHA256")" "libvorbis-$VORBIS_VERSION")"
# libvorbis 1.3.7's configure adds -force_cpusubtype_ALL on Darwin, which the arm64 toolchain rejects
sed -i '' 's/ -force_cpusubtype_ALL//g' "$dir/configure"
build_autotools "$dir" --with-ogg="$PREFIX" --disable-oggtest --disable-docs --disable-examples

echo "== opus $OPUS_VERSION"
dir="$(unpack "$(fetch "$OPUS_URL" "$OPUS_SHA256")" "opus-$OPUS_VERSION")"
build_autotools "$dir" --disable-doc --disable-extra-programs

# no shared copy may sit next to the static ones, or the linker would prefer it
find "$PREFIX/lib" \( -name '*.dylib' -o -name '*.la' \) -delete

echo "== ffmpeg $FFMPEG_VERSION"
dir="$(unpack "$(fetch "$FFMPEG_URL" "$FFMPEG_SHA256")" "ffmpeg-$FFMPEG_VERSION")"
rm -rf "$OUT"
mkdir -p "$OUT"
# `ffmpeg -version` prints the configure line as it was given, so it names no folder of this Mac: no --prefix
# (nothing is installed: the program is copied out of the build tree), pkg-config found on PATH, the SDK through
# SDKROOT, and the include and library folders of the static libraries through pkg-config only
( cd "$dir"
  PATH="$TOOLS:$PATH" SDKROOT="$SDK" ./configure --arch=arm64 --target-os=darwin --cc=clang \
      --pkg-config=pkg-config --pkg-config-flags=--static \
      --extra-cflags="-mmacosx-version-min=$DEPLOYMENT_TARGET" \
      --extra-ldflags="-mmacosx-version-min=$DEPLOYMENT_TARGET" \
      "${FFMPEG_CONFIGURE_FLAGS[@]}" >"$WORK/ffmpeg-configure.log" 2>&1 \
      || { tail -40 "$WORK/ffmpeg-configure.log" >&2; tail -60 ffbuild/config.log >&2 2>/dev/null; die "ffmpeg configure failed"; }
  PATH="$TOOLS:$PATH" SDKROOT="$SDK" make -j"$JOBS" >"$WORK/ffmpeg-make.log" 2>&1 \
      || { tail -60 "$WORK/ffmpeg-make.log" >&2; die "ffmpeg build failed"; } )
mkdir -p "$OUT/bin"
install -m 0755 "$dir/ffmpeg" "$FFMPEG"

# licences and a record of exactly what went in
LIC="$OUT/share/licenses"
mkdir -p "$LIC"
cp "$dir/COPYING.LGPLv2.1" "$LIC/ffmpeg-COPYING.LGPLv2.1"
cp "$dir/LICENSE.md" "$LIC/ffmpeg-LICENSE.md"
cp "$SRC/libogg-$OGG_VERSION/COPYING" "$LIC/libogg-COPYING"
cp "$SRC/libvorbis-$VORBIS_VERSION/COPYING" "$LIC/libvorbis-COPYING"
cp "$SRC/opus-$OPUS_VERSION/COPYING" "$LIC/opus-COPYING"
FFMPEG_SHA="$(shasum -a 256 "$FFMPEG" | awk '{print $1}')"
python3 -I - "$OUT/BUILDINFO.json" <<PY
import json, sys
info = {
    "license": "LGPL-2.1-or-later",
    "built_by": "scripts/build-lgpl-ffmpeg-mac.sh",
    "macos_deployment_target": "$DEPLOYMENT_TARGET",
    "arch": "arm64",
    "ffmpeg": {"version": "$FFMPEG_VERSION", "url": "$FFMPEG_URL", "sha256": "$FFMPEG_SHA256",
               "configure": "${FFMPEG_CONFIGURE_FLAGS[*]}"},
    "static_libraries": [
        {"name": "libogg", "version": "$OGG_VERSION", "license": "BSD-3-Clause", "url": "$OGG_URL", "sha256": "$OGG_SHA256"},
        {"name": "libvorbis", "version": "$VORBIS_VERSION", "license": "BSD-3-Clause", "url": "$VORBIS_URL", "sha256": "$VORBIS_SHA256"},
        {"name": "opus", "version": "$OPUS_VERSION", "license": "BSD-3-Clause", "url": "$OPUS_URL", "sha256": "$OPUS_SHA256"},
    ],
    "binary_sha256": "$FFMPEG_SHA",
}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(info, fh, indent=2)
    fh.write("\n")
PY

verify_ffmpeg "$FFMPEG"
echo "built $FFMPEG"
