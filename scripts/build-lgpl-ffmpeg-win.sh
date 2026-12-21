#!/usr/bin/env bash
# Run under MSYS2 MINGW64. Source pins match the macOS build.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/ffmpeg-lgpl-win-x64"
WORK="$ROOT/build/ffmpeg-lgpl-work-win"
JOBS="$(nproc 2>/dev/null || echo 4)"
VERIFY_ONLY=0
usage() { echo "usage: build-lgpl-ffmpeg-win.sh [--out <dir>] [--work <dir>] [--jobs <n>] [--verify-only]" >&2; exit 2; }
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
    --arch=x86_64 --target-os=mingw32 --cc=gcc --pkg-config=pkg-config --pkg-config-flags=--static
    --disable-gpl --disable-nonfree --disable-version3 --disable-autodetect
    --disable-doc --disable-debug --disable-ffplay --disable-ffprobe --disable-network
    --enable-static --disable-shared --extra-ldflags=-static
    # Audio, including raw PCM pipes, cover art and container probing.
    --disable-everything --enable-libopus --enable-libvorbis
    --enable-indev=lavfi --enable-protocol=file,pipe,fd
    --enable-filter=anull,aresample,afftdn,ebur128,loudnorm,volume,pan,aformat,atrim,afade,highpass,lowpass,highshelf,equalizer,sine,asetpts
    --enable-decoder=aac,aac_latm,alac,flac,mp3,mp3float,mp2,opus,libopus,vorbis,libvorbis,wmav1,wmav2,wmapro,wmalossless,wavpack,ape,mjpeg
    --enable-encoder=aac,alac,flac,libopus,libvorbis
    --enable-demuxer=wav,w64,mp3,flac,mov,aiff,caf,ogg,aac,matroska,asf,wv,ape
    --enable-muxer=wav,flac,mp4,ipod,aiff,caf,ogg,opus,null,adts
    --enable-parser=aac,aac_latm,flac,mpegaudio,opus,vorbis --enable-bsf=aac_adtstoasc
)
for pcm in s8 u8 s16le s16be s24le s24be s32le s32be f32le f32be f64le f64be alaw mulaw; do
    FFMPEG_CONFIGURE_FLAGS+=("--enable-decoder=pcm_$pcm" "--enable-encoder=pcm_$pcm"
                           "--enable-demuxer=pcm_$pcm" "--enable-muxer=pcm_$pcm")
done
export LC_ALL=C
unset CFLAGS CPPFLAGS LDFLAGS PKG_CONFIG_PATH LIBRARY_PATH CPATH
FFMPEG="$OUT/bin/ffmpeg.exe"
die() { echo "build-lgpl-ffmpeg-win: $*" >&2; exit 1; }
[ "${MSYSTEM:-}" = MINGW64 ] || die "run under MSYS2 MINGW64"

verify_ffmpeg() {
    local bin="$1" tmp bad deps f e d word
    [ -f "$bin" ] || die "no ffmpeg at $bin"
    objdump -f "$bin" | grep 'file format pei-x86-64' || die "not a Windows x64 PE"
    deps="$(objdump -p "$bin" | tr -d '\r' | awk '/DLL Name:/ {print tolower($3)}')"
    [ -n "$deps" ] || die "no PE imports"
    echo "$deps"
    bad="$(printf '%s\n' "$deps" | grep -Ev '^(advapi32|bcrypt|crypt32|gdi32|kernel32|msvcrt|ntdll|ole32|oleaut32|psapi|secur32|shell32|shlwapi|user32|ucrtbase|winmm|ws2_32|api-ms-win-[a-z0-9-]+)\.dll$' || true)"
    [ -z "$bad" ] || die "unexpected DLLs: $bad"
    if strings -a "$bin" | grep -Ei '([a-z]:[\\/](users|msys64|a|_work)[\\/]|/[a-z]/(users|a)/|/home/|ffmpeg-lgpl-work-win/)' >/dev/null; then
        die "local path in ffmpeg.exe"
    fi
    for f in ffmpeg-COPYING.LGPLv2.1 ffmpeg-LICENSE.md libogg-COPYING libvorbis-COPYING opus-COPYING; do
        [ -s "$OUT/share/licenses/$f" ] || die "missing $f"
    done
    grep -F "$(sha256sum "$bin" | cut -d' ' -f1)" "$OUT/BUILDINFO.json" >/dev/null || die "wrong binary hash"
    local version
    version="$("$bin" -hide_banner -version)"
    echo "== $(printf '%s\n' "$version" | head -1)"
    for word in --enable-gpl --enable-nonfree --enable-version3 x264 x265 libvidstab libxvid librubberband \
                libfdk; do
        if printf '%s\n' "$version" | grep -- "$word"; then die "ffmpeg -version mentions $word"; fi
    done
    printf '%s\n' "$version" | grep -- '--disable-gpl' || die "ffmpeg -version lacks --disable-gpl"
    local encoders filters demuxers decoders
    encoders="$("$bin" -hide_banner -encoders 2>/dev/null)"
    filters="$("$bin" -hide_banner -filters 2>/dev/null)"
    demuxers="$("$bin" -hide_banner -demuxers 2>/dev/null)"
    decoders="$("$bin" -hide_banner -decoders 2>/dev/null)"
    for e in aac alac flac libopus libvorbis pcm_s16le pcm_s24le pcm_f32le pcm_s16be; do
        printf '%s\n' "$encoders" | awk '{print $2}' | grep -x "$e" || die "encoder missing: $e"
    done
    for f in aresample afftdn ebur128 loudnorm volume pan aformat atrim afade highshelf highpass lowpass equalizer; do
        printf '%s\n' "$filters" | awk '{print $2}' | grep -x "$f" || die "filter missing: $f"
    done
    for d in wav mp3 flac mov aiff caf ogg; do
        printf '%s\n' "$demuxers" | awk '{print $2}' | tr ',' '\n' | grep -x "$d" || die "demuxer missing: $d"
    done
    for d in mp3float aac alac flac opus libopus vorbis pcm_s24le; do
        printf '%s\n' "$decoders" | awk '{print $2}' | grep -x "$d" || die "decoder missing: $d"
    done
    echo "== encoders, filters, demuxers and decoders present"
    # round trip: write each container, then decode it back
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/aftertake-ffgate.XXXXXX")"
    trap 'rm -rf "$tmp"' RETURN
    local src="$tmp/src.wav"
    "$bin" -nostdin -v error -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=1" -ac 2 -c:a pcm_s24le "$src"
    "$bin" -nostdin -v error -i "$src" -c:a flac "$tmp/t.flac"
    "$bin" -nostdin -v error -i "$src" -c:a aac -b:a 192k "$tmp/t_aac.m4a"
    "$bin" -nostdin -v error -i "$src" -c:a alac "$tmp/t_alac.m4a"
    "$bin" -nostdin -v error -i "$src" -c:a pcm_s16be "$tmp/t.aiff"
    "$bin" -nostdin -v error -i "$src" -c:a pcm_s24le "$tmp/t.caf"
    "$bin" -nostdin -v error -i "$src" -c:a libvorbis -q:a 5 "$tmp/t.ogg"
    "$bin" -nostdin -v error -i "$src" -c:a libopus -b:a 128k "$tmp/t.opus"
    "$bin" -nostdin -v error -i "$src" -c:a pcm_f32le "$tmp/t_f32.wav"
    for ((i=0;i<40;i++)); do printf '\xff\xfb\x90\xc0'; head -c 413 /dev/zero; done > "$tmp/t.mp3"
    for f in "$tmp"/t*; do
        "$bin" -nostdin -v error -i "$f" -af "aresample=44100,afftdn,loudnorm=print_format=none" -f null - \
            || die "could not decode $(basename "$f")"
    done
    "$bin" -nostdin -hide_banner -nostats -i "$src" -af ebur128=peak=true:framelog=quiet -f null - 2>&1 \
        | grep 'Integrated loudness' || die "ebur128 gave no summary"
    echo "== round trip passed: wav, flac, m4a (aac, alac), aiff, caf, ogg (vorbis), opus, mp3 (decode)"
    "$bin" -nostdin -v error -i "$src" -f f32le - | "$bin" -nostdin -v error -ar 48000 -ac 2 -f f32le -i - -af highshelf=f=7500:g=-4.5 -f null -
    echo "== sha256 $(sha256sum "$bin" | awk '{print $1}')  $bin"
}

if [ "$VERIFY_ONLY" -eq 1 ]; then
    verify_ffmpeg "$FFMPEG"
    exit 0
fi

DL="$WORK/downloads"
SRC="$WORK/src"
PREFIX="$WORK/prefix"          # static libogg, libvorbis, opus
mkdir -p "$DL"
fetch() {   # <url> <sha256> -> path of the verified tarball
    local url="$1" want="$2" file have
    file="$DL/$(basename "$url")"
    if [ -f "$file" ]; then
        have="$(sha256sum "$file" | awk '{print $1}')"
        [ "$have" = "$want" ] || { echo "cached $(basename "$file") does not match its pin; downloading again" >&2; rm -f "$file"; }
    fi
    if [ ! -f "$file" ]; then
        curl --proto '=https' --tlsv1.2 -fsSL --retry 3 -o "$file.part" "$url" >&2 || die "download failed: $url"
        mv "$file.part" "$file"
    fi
    have="$(sha256sum "$file" | awk '{print $1}')"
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

export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
build_autotools() {
    local dir="$1"; shift
    ( cd "$dir"
      CC=gcc CFLAGS="-O2" LDFLAGS="-static" ./configure --prefix="$PREFIX" --host=x86_64-w64-mingw32 \
          --disable-shared --enable-static "$@" >/dev/null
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
build_autotools "$dir" --with-ogg="$PREFIX" --disable-oggtest --disable-docs --disable-examples

echo "== opus $OPUS_VERSION"
dir="$(unpack "$(fetch "$OPUS_URL" "$OPUS_SHA256")" "opus-$OPUS_VERSION")"
build_autotools "$dir" --disable-doc --disable-extra-programs

echo "== ffmpeg $FFMPEG_VERSION"
dir="$(unpack "$(fetch "$FFMPEG_URL" "$FFMPEG_SHA256")" "ffmpeg-$FFMPEG_VERSION")"
( cd "$dir"
  ./configure "${FFMPEG_CONFIGURE_FLAGS[@]}" >"$WORK/ffmpeg-configure.log" 2>&1 \
      || { tail -40 "$WORK/ffmpeg-configure.log"; tail -60 ffbuild/config.log; die "configure failed"; }
  make -j"$JOBS" ffmpeg.exe >"$WORK/ffmpeg-make.log" 2>&1 \
      || { tail -80 "$WORK/ffmpeg-make.log"; die "make failed"; } )
mkdir -p "$OUT/bin"
install -m 0755 "$dir/ffmpeg.exe" "$FFMPEG"

# licences and a record of exactly what went in
LIC="$OUT/share/licenses"
mkdir -p "$LIC"
cp "$dir/COPYING.LGPLv2.1" "$LIC/ffmpeg-COPYING.LGPLv2.1"
cp "$dir/LICENSE.md" "$LIC/ffmpeg-LICENSE.md"
cp "$SRC/libogg-$OGG_VERSION/COPYING" "$LIC/libogg-COPYING"
cp "$SRC/libvorbis-$VORBIS_VERSION/COPYING" "$LIC/libvorbis-COPYING"
cp "$SRC/opus-$OPUS_VERSION/COPYING" "$LIC/opus-COPYING"
FFMPEG_SHA="$(sha256sum "$FFMPEG" | awk '{print $1}')"
# All interpolated values are fixed release identifiers, flags, URLs and hex digests.
printf '%s\n' "{
    \"license\": \"LGPL-2.1-or-later\",
    \"built_by\": \"scripts/build-lgpl-ffmpeg-win.sh\",
    \"arch\": \"x86_64\",
    \"ffmpeg\": {\"version\": \"$FFMPEG_VERSION\", \"url\": \"$FFMPEG_URL\", \"sha256\": \"$FFMPEG_SHA256\",
               \"configure\": \"${FFMPEG_CONFIGURE_FLAGS[*]}\"},
    \"static_libraries\": [
        {\"name\": \"libogg\", \"version\": \"$OGG_VERSION\", \"license\": \"BSD-3-Clause\", \"url\": \"$OGG_URL\", \"sha256\": \"$OGG_SHA256\"},
        {\"name\": \"libvorbis\", \"version\": \"$VORBIS_VERSION\", \"license\": \"BSD-3-Clause\", \"url\": \"$VORBIS_URL\", \"sha256\": \"$VORBIS_SHA256\"},
        {\"name\": \"opus\", \"version\": \"$OPUS_VERSION\", \"license\": \"BSD-3-Clause\", \"url\": \"$OPUS_URL\", \"sha256\": \"$OPUS_SHA256\"}
    ],
    \"binary_sha256\": \"$FFMPEG_SHA\"
}" >"$OUT/BUILDINFO.json"

verify_ffmpeg "$FFMPEG"
echo "built $FFMPEG"
