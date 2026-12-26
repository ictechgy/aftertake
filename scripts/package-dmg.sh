#!/bin/bash
# Make the AfterTake DMG a Mac with no git clone, no uv and no Xcode can run:
#   build/AfterTake-<version>-arm64.dmg  (AfterTake.app with its own engine in Contents/Resources/engine)
#
# Steps: refuse a tree with uncommitted changes, a signer that is not "Developer ID Application" and an ffmpeg that
# is not LGPL -> release build into a temporary folder (scripts/build-app.sh --out, bundle ID com.coden.AfterTake,
# AfterTakeBundledRelease, every text translated; build/AfterTake.app, the development build, is never touched)
# -> the engine put together beside it (scripts/bundle-mac-engine.py) -> every Mach-O file of the engine signed,
# deepest first (Developer ID, hardened runtime, timestamp) -> the engine's manifest and stretch checksum written
# again from the signed bytes -> the engine copied into the app -> Sparkle.framework (the update checks, MIT) signed
# inside out (its XPC services, Autoupdate, Updater.app, the framework; Developer ID, hardened runtime, timestamp, no
# entitlements) -> the app signed with app/Resources/AfterTake.entitlements -> codesign --verify --deep --strict -> a
# copy in a fresh /tmp folder checked (Sparkle resolves inside the bundle) and smoke-tested with no uv on PATH ->
# with --notarize: the app notarized and stapled first (so it opens
# offline), Gatekeeper asked -> the DMG (with an /Applications link), signed -> with --notarize: the DMG notarized,
# stapled, validated and assessed. Every notarization step is a hard gate.
#
# Two entitlement files, neither with an XML comment (codesign's entitlement parser, AMFI, refuses one):
#   app/Resources/AfterTake.entitlements        the app: audio-input for the beat recorder, disable-library-validation
#                                               for third-party Audio Units loaded in process (BeatAUHost)
#   app/Resources/AfterTakeEngine.entitlements  the engine's Python: disable-library-validation only, for the
#                                               extension modules it loads from wheels (all re-signed here with the
#                                               app's Team ID). The engine never records, so no microphone.
#
# Usage: scripts/package-dmg.sh [--version 0.1.0] [--build N] [--ml-extra all-ml|ml-mlx|ml-onnx|none]
#                               --ffmpeg PATH [--require-custom-ffmpeg] [--identity NAME|SHA1]
#                               [--notarize (--keychain-profile PROFILE | --notary-key PATH --notary-key-id ID [--notary-issuer UUID])]
#                               [--out FILE.dmg]
#                               [--sparkle-feed-url URL] [--sparkle-public-key KEY] [--allow-no-sparkle-key]
#                               [--skip-smoke] [--allow-dirty] [--allow-gpl-ffmpeg] [--allow-dev-sign]
#   --version            CFBundleShortVersionString and the file name (default: AFTERTAKE_VERSION or 0.1.0)
#   --build N            CFBundleVersion (default: AFTERTAKE_BUILD or 1)
#   --ml-extra           the engine's AI extra (default all-ml: MLX + ONNX Runtime)
#   --ffmpeg PATH        the arm64 ffmpeg to ship: scripts/build-lgpl-ffmpeg-mac.sh's LGPL-2.1+ build
#                        (build/ffmpeg-lgpl-arm64/bin/ffmpeg). Required, and refused unless it is LGPL-2.1+
#   --require-custom-ffmpeg  the default (kept so older commands still read the same)
#   --identity           the signing identity (default: the first "Developer ID Application" in the keychain)
#   --notarize           notarize and staple the app, then the DMG; needs --keychain-profile
#                        (a profile saved with `xcrun notarytool store-credentials`) or --notary-key PATH
#                        --notary-key-id ID [--notary-issuer UUID] (App Store Connect API .p8 key for headless
#                        notarytool authentication without a Keychain profile; Developer ID code signing still
#                        uses the keychain; mutually exclusive with --keychain-profile; --notary-issuer is
#                        required for Team API keys and omitted for Individual API keys where supported by
#                        Apple's Notary API). Asks first, through gh, whether
#                        ci.yml's `completion` passed for this commit on main, and whether the owner's checks since the
#                        last release are there (scripts/harness.py verify-done --stage release --base <that commit>)
#   --out FILE.dmg       where the DMG goes (default build/AfterTake-<version>-arm64.dmg)
#   --sparkle-feed-url   the appcast the app checks (default
#                        https://github.com/ictechgy/aftertake/releases/latest/download/appcast.xml)
#   --sparkle-public-key the Base64 EdDSA public key updates are signed with (default: AFTERTAKE_SPARKLE_PUBLIC_KEY;
#                        scripts/make-appcast.sh --init-key makes the pair and prints it). Without one the app never
#                        starts Sparkle (업데이트 확인… opens the releases page); --notarize refuses that unless
#   --allow-no-sparkle-key is given
#   For tests of this script only, never for a DMG that leaves this Mac (--notarize refuses every one of them):
#   --skip-smoke         skip the smoke test of the signed copy (the static checks still run; the summary says so)
#   --allow-dirty        package a tree with uncommitted changes (the manifest records git_dirty: true)
#   --allow-gpl-ffmpeg   package without --ffmpeg (imageio-ffmpeg's GPL build) or with a GPL one
#   --allow-dev-sign     sign with an identity that is not "Developer ID Application" (Gatekeeper refuses it)
set -euo pipefail
unset CDPATH

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${AFTERTAKE_VERSION:-0.1.0}"
BUILD="${AFTERTAKE_BUILD:-1}"
BUNDLE_ID="com.coden.AfterTake"
APP_ENTITLEMENTS="$ROOT/app/Resources/AfterTake.entitlements"
ENGINE_ENTITLEMENTS="$ROOT/app/Resources/AfterTakeEngine.entitlements"
ML_EXTRA="all-ml"
FFMPEG=""
REQUIRE_CUSTOM=1
IDENTITY=""
NOTARIZE=0
PROFILE=""
NOTARY_KEY=""
NOTARY_KEY_RAW=""
NOTARY_KEY_ABS=""
NOTARY_KEY_REAL=""
NOTARY_KEY_ID=""
NOTARY_ISSUER=""
SKIP_SMOKE=0
ALLOW_DIRTY=0
ALLOW_DEV_SIGN=0
ALLOW_GPL=0
OUT=""
SPARKLE_FEED_URL="https://github.com/ictechgy/aftertake/releases/latest/download/appcast.xml"
SPARKLE_PUBLIC_KEY="${AFTERTAKE_SPARKLE_PUBLIC_KEY:-}"
ALLOW_NO_SPARKLE_KEY=0

usage() { awk '/^# Usage:/ {f = 1} /^set -euo/ {exit} f {sub(/^# ?/, ""); print}' "$0" >&2; exit 2; }
need_value() {
    [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "package-dmg: $1 needs a value" >&2; exit 2; }
    case "$2" in -*) echo "package-dmg: $1 needs a value" >&2; exit 2 ;; esac
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --version) need_value "$@"; VERSION="$2"; shift 2 ;;
        --build) need_value "$@"; BUILD="$2"; shift 2 ;;
        --ml-extra) need_value "$@"; ML_EXTRA="$2"; shift 2 ;;
        --ffmpeg) need_value "$@"; FFMPEG="$2"; shift 2 ;;
        --require-custom-ffmpeg) REQUIRE_CUSTOM=1; shift ;;
        --allow-gpl-ffmpeg) REQUIRE_CUSTOM=0; ALLOW_GPL=1; shift ;;
        --identity) need_value "$@"; IDENTITY="$2"; shift 2 ;;
        --notarize) NOTARIZE=1; shift ;;
        --keychain-profile) need_value "$@"; PROFILE="$2"; shift 2 ;;
        --notary-key) need_value "$@"; NOTARY_KEY="$2"; shift 2 ;;
        --notary-key-id) need_value "$@"; NOTARY_KEY_ID="$2"; shift 2 ;;
        --notary-issuer) need_value "$@"; NOTARY_ISSUER="$2"; shift 2 ;;
        --skip-smoke) SKIP_SMOKE=1; shift ;;
        --allow-dirty) ALLOW_DIRTY=1; shift ;;
        --allow-dev-sign) ALLOW_DEV_SIGN=1; shift ;;
        --out) need_value "$@"; OUT="$2"; shift 2 ;;
        --sparkle-feed-url) need_value "$@"; SPARKLE_FEED_URL="$2"; shift 2 ;;
        --sparkle-public-key) need_value "$@"; SPARKLE_PUBLIC_KEY="$2"; shift 2 ;;
        --allow-no-sparkle-key) ALLOW_NO_SPARKLE_KEY=1; shift ;;
        -h|--help) usage ;;
        --*=*) echo "package-dmg: unsupported --option=value syntax for ${1%%=*} (pass as two arguments)" >&2; usage ;;
        -*) echo "package-dmg: unknown option" >&2; usage ;;
        *) echo "package-dmg: unexpected argument" >&2; usage ;;
    esac
done

say() { printf '\n== %s\n' "$*"; }
die() { echo "package-dmg: $*" >&2; exit 1; }
# A release is of a commit that is done: ci.yml's `completion` passed for it on main, and the owner looked at and listened to
# what changed since the last release (scripts/harness.py ack; nothing put off counts). Asked before anything is built.
REPOSITORY="ictechgy/aftertake"
require_done() {
    local harness="$ROOT/scripts/harness.py" previous
    command -v gh >/dev/null || die "--notarize asks GitHub whether this commit is done: install gh and sign in (gh auth login)"
    python3 "$harness" completion-status --commit HEAD --repository "$REPOSITORY" --branch main >&2 || \
        die "--notarize: completion has not passed on main for this commit (above): push it, and wait for ci.yml"
    previous="$(python3 "$harness" previous-release --tag "v$VERSION" --platform mac --repository "$REPOSITORY")" || \
        die "--notarize: cannot tell what the last release of the Mac app was"
    python3 "$harness" verify-done --stage release --platform mac --base "$previous" >&2 || \
        die "--notarize: the owner's checks for the Mac app since $previous are not all there (above): scripts/harness.py ack GATE --note ..."
}
# macOS now and then refuses a change inside a *.app folder for a moment (EPERM) while it looks at the bundle
retry() { local i; for i in 1 2 3 4 5 6; do "$@" && return 0; sleep 1; done; "$@"; }

# -- what is asked, and what this Mac can do ---------------------------------------------------------------
[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die "builds the Apple silicon DMG on an Apple silicon Mac"
case "$VERSION" in ''|*[!0-9.]*|.*|*.|*..*) die "--version must look like 0.1.0: $VERSION" ;; esac
case "$BUILD" in ''|*[!0-9.]*|.*|*.|*..*) die "--build must be a number like 2 or 2.1: $BUILD" ;; esac
case "$ML_EXTRA" in all-ml|ml-mlx|ml-onnx|none) ;; *) die "--ml-extra must be all-ml, ml-mlx, ml-onnx or none" ;; esac
valid_key_id() {
    local LC_ALL=C v="$1"
    [ "${#v}" -ge 4 ] && [ "${#v}" -le 32 ] || return 1
    case "$v" in *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789]*) return 1 ;; esac
    return 0
}
valid_uuid() {
    local LC_ALL=C v="$1" hex
    [ "${#v}" -eq 36 ] || return 1
    case "$v" in ????????-????-????-????-????????????) ;; *) return 1 ;; esac
    hex="${v:0:8}${v:9:4}${v:14:4}${v:19:4}${v:24:12}"
    case "$hex" in *[!0123456789ABCDEFabcdef]*) return 1 ;; esac
    return 0
}
SYS_PY="/usr/bin/python3"
[ -x "$SYS_PY" ] || SYS_PY="$(command -v python3 || true)"
if [ -n "$PROFILE" ] && [ -n "$NOTARY_KEY$NOTARY_KEY_ID$NOTARY_ISSUER" ]; then
    die "--keychain-profile cannot be combined with --notary-key, --notary-key-id or --notary-issuer"
fi
if [ -n "$NOTARY_KEY$NOTARY_KEY_ID$NOTARY_ISSUER" ]; then
    [ -n "$NOTARY_KEY" ] && [ -n "$NOTARY_KEY_ID" ] \
        || die "--notary-key and --notary-key-id must be given together"
    [ -n "$SYS_PY" ] || die "python3 not found"
    NOTARY_KEY_RAW="$NOTARY_KEY"
    case "$NOTARY_KEY" in
        /*) ;;
        *) NOTARY_KEY="$PWD/$NOTARY_KEY" ;;
    esac
    NOTARY_KEY_ABS="$NOTARY_KEY"
    KEY_CHECK_OUT="$("$SYS_PY" -I -c 'import fcntl, os, pathlib, stat, subprocess, sys
root_arg, raw_arg, abs_arg = sys.argv[1], sys.argv[2], sys.argv[3]
if any(c in s for s in (raw_arg, abs_arg) for c in ("\n", "\r")):
    print("ERR:newline"); sys.exit(0)
if raw_arg.endswith("/") or abs_arg.endswith("/"):
    print("ERR:unreadable"); sys.exit(0)
try:
    st_abs = os.stat(abs_arg)
except OSError:
    print("ERR:unreadable"); sys.exit(0)
if not stat.S_ISREG(st_abs.st_mode) or st_abs.st_size <= 0:
    print("ERR:unreadable"); sys.exit(0)
try:
    with open(abs_arg, "rb") as fh:
        if not fh.read(1):
            print("ERR:unreadable"); sys.exit(0)
        try:
            buf = fcntl.fcntl(fh.fileno(), 50, b"\x00" * 1024)
            fp_raw = buf.split(b"\x00", 1)[0]
            kernel_path = os.fsdecode(fp_raw) if fp_raw else ""
        except (OSError, AttributeError):
            kernel_path = ""
except OSError:
    print("ERR:unreadable"); sys.exit(0)
if any(c in kernel_path for c in ("\n", "\r")):
    print("ERR:newline"); sys.exit(0)
candidates = set()
def walk_path(p: str, depth: int = 0) -> str:
    if depth > 40:
        return "ERR:unreadable"
    if any(c in p for c in ("\n", "\r")):
        return "ERR:newline"
    candidates.add(p)
    parts = pathlib.Path(p).parts
    cur = ""
    for idx, part in enumerate(parts):
        cur = part if idx == 0 else os.path.join(cur, part)
        if os.path.islink(cur):
            candidates.add(cur)
            try:
                target = os.readlink(cur)
            except OSError:
                return "ERR:unreadable"
            if any(c in target for c in ("\n", "\r")):
                return "ERR:newline"
            prefix = target if os.path.isabs(target) else os.path.join(os.path.dirname(cur), target)
            rest = os.path.join(prefix, *parts[idx + 1:]) if idx + 1 < len(parts) else prefix
            return walk_path(rest, depth + 1)
    return ""
err = walk_path(abs_arg)
if err:
    print(err); sys.exit(0)
real_key = os.path.realpath(kernel_path or abs_arg)
if any(c in real_key for c in ("\n", "\r")):
    print("ERR:newline"); sys.exit(0)
try:
    if not os.path.samefile(abs_arg, real_key):
        print("ERR:unreadable"); sys.exit(0)
except OSError:
    print("ERR:unreadable"); sys.exit(0)
candidates.add(real_key)
if kernel_path:
    candidates.add(kernel_path)
root_abs = os.path.abspath(root_arg)
root_real = os.path.realpath(root_arg)
if os.path.exists(os.path.join(root_real, ".git")) or os.path.exists(os.path.join(root_abs, ".git")):
    try:
        st_root = os.stat(root_real)
    except OSError:
        print("ERR:in_repo"); sys.exit(0)
    root_id = (st_root.st_dev, st_root.st_ino)
    def canonical_rel(rev_parts):
        cur_dir = root_real
        canon = []
        for name in reversed(rev_parts):
            if name in ("", "."):
                continue
            if name == "..":
                if not canon:
                    return None
                canon.pop()
                cur_dir = os.path.join(root_real, *canon) if canon else root_real
                continue
            try:
                target_st = os.lstat(os.path.join(cur_dir, name))
                target_id = (target_st.st_dev, target_st.st_ino)
                matched = None
                for entry in os.listdir(cur_dir):
                    try:
                        est = os.lstat(os.path.join(cur_dir, entry))
                    except OSError:
                        continue
                    if (est.st_dev, est.st_ino) == target_id:
                        matched = entry
                        break
            except OSError:
                return ""
            if matched is None:
                return ""
            if any(c in matched for c in ("\n", "\r")):
                print("ERR:newline"); sys.exit(0)
            canon.append(matched)
            cur_dir = os.path.join(cur_dir, matched)
        return "/".join(canon) if canon else None
    in_repo_rel = set()
    for cand in candidates:
        cur = cand.rstrip("/") if cand != "/" else cand
        rev_parts = []
        for depth in range(128):
            if not cur:
                break
            try:
                lst = os.lstat(cur)
                if (lst.st_dev, lst.st_ino) == root_id:
                    rel = canonical_rel(rev_parts)
                    if rel == "":
                        print("ERR:in_repo"); sys.exit(0)
                    if rel is not None:
                        in_repo_rel.add(rel)
                    break
                if depth > 0:
                    st_dir = os.stat(cur)
                    if (st_dir.st_dev, st_dir.st_ino) == root_id:
                        rel = canonical_rel(rev_parts)
                        if rel == "":
                            print("ERR:in_repo"); sys.exit(0)
                        if rel is not None:
                            in_repo_rel.add(rel)
                        break
            except OSError:
                pass
            parent = os.path.dirname(cur)
            base = os.path.basename(cur)
            if parent == cur:
                break
            rev_parts.append(base)
            cur = parent
    if in_repo_rel:
        git_bin = "/usr/bin/git" if os.path.isfile("/usr/bin/git") else "git"
        for rel in sorted(in_repo_rel):
            tr = subprocess.run([git_bin, "-C", root_real, "ls-files", "--error-unmatch", "--", rel],
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if tr.returncode == 0:
                print("ERR:in_repo"); sys.exit(0)
            ig = subprocess.run([git_bin, "-C", root_real, "check-ignore", "-q", "--", rel],
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if ig.returncode != 0:
                print("ERR:in_repo"); sys.exit(0)
            st = subprocess.run([git_bin, "-C", root_real, "status", "--porcelain", "--untracked-files=all", "--", rel],
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            if st.returncode != 0 or st.stdout.strip():
                print("ERR:in_repo"); sys.exit(0)
print("OK:" + real_key)
' "$ROOT" "$NOTARY_KEY_RAW" "$NOTARY_KEY_ABS")"
    case "$KEY_CHECK_OUT" in
        OK:*) NOTARY_KEY_REAL="${KEY_CHECK_OUT#OK:}" ;;
        ERR:newline) die "--notary-key path must not contain line breaks" ;;
        ERR:in_repo) die "--notary-key must be outside the repository (or inside a git-ignored folder)" ;;
        *) die "--notary-key must be a readable non-empty file" ;;
    esac
    valid_key_id "$NOTARY_KEY_ID" \
        || die "--notary-key-id must be 4-32 ASCII letters or digits"
    if [ -n "$NOTARY_ISSUER" ]; then
        valid_uuid "$NOTARY_ISSUER" \
            || die "--notary-issuer must be a UUID"
    fi
fi
[ "$NOTARIZE" -eq 0 ] || [ -n "$PROFILE" ] || [ -n "$NOTARY_KEY_REAL" ] \
    || die "--notarize needs --keychain-profile PROFILE or --notary-key PATH --notary-key-id ID [--notary-issuer UUID]"
notary_auth=()
NOTARY_AUTH_LABEL=""
if [ -n "$PROFILE" ]; then
    notary_auth=(--keychain-profile "$PROFILE")
    NOTARY_AUTH_LABEL="profile $PROFILE"
elif [ -n "$NOTARY_KEY_REAL" ]; then
    notary_auth=(--key "$NOTARY_KEY_REAL" --key-id "$NOTARY_KEY_ID")
    [ -z "$NOTARY_ISSUER" ] || notary_auth+=(--issuer "$NOTARY_ISSUER")
    NOTARY_AUTH_LABEL="App Store Connect API key"
fi
# a notarized DMG leaves this Mac: none of the test-only switches may shape it
if [ "$NOTARIZE" -eq 1 ]; then
    [ "$ALLOW_DIRTY" -eq 0 ] || die "--notarize refuses --allow-dirty: notarize a committed tree"
    [ "$ALLOW_GPL" -eq 0 ] || die "--notarize refuses --allow-gpl-ffmpeg: ship the LGPL-2.1+ ffmpeg"
    [ "$ALLOW_DEV_SIGN" -eq 0 ] || die "--notarize refuses --allow-dev-sign: sign with Developer ID Application"
    [ "$SKIP_SMOKE" -eq 0 ] || die "--notarize refuses --skip-smoke: the copy must pass the smoke test"
    [ -n "$SPARKLE_PUBLIC_KEY" ] || [ "$ALLOW_NO_SPARKLE_KEY" -eq 1 ] || \
        die "--notarize needs --sparkle-public-key (or AFTERTAKE_SPARKLE_PUBLIC_KEY; scripts/make-appcast.sh --init-key), or --allow-no-sparkle-key for a release without update checks"
    PRE_DIRTY="$(git -C "$ROOT" status --porcelain -- . ':(exclude)RESEARCH*' 2>/dev/null || echo "not a git checkout")"
    [ -z "$PRE_DIRTY" ] || die "--notarize refuses uncommitted or untracked files in the repository: commit or clean the tree first"
    require_done
fi
case "$SPARKLE_FEED_URL" in https://?*) ;; *) die "--sparkle-feed-url must be an https URL: $SPARKLE_FEED_URL" ;; esac
[ -n "$PROFILE$NOTARY_KEY" ] && [ "$NOTARIZE" -eq 0 ] && echo "note: notarization credentials are used only with --notarize" >&2
[ "$REQUIRE_CUSTOM" -eq 0 ] || [ -n "$FFMPEG" ] || \
    die "pass --ffmpeg PATH: an LGPL-2.1+ arm64 build (scripts/build-lgpl-ffmpeg-mac.sh makes build/ffmpeg-lgpl-arm64/bin/ffmpeg)"
[ -z "$FFMPEG" ] || [ -f "$FFMPEG" ] || die "--ffmpeg: no such file: $FFMPEG"
[ -z "$FFMPEG" ] || FFMPEG="$(cd "$(dirname "$FFMPEG")" && pwd)/$(basename "$FFMPEG")"
for ent in "$APP_ENTITLEMENTS" "$ENGINE_ENTITLEMENTS"; do
    [ -f "$ent" ] || die "entitlements not found: $ent"
    plutil -lint "$ent" >/dev/null || die "entitlements are not a valid plist: $ent"
    if grep -q '<!--' "$ent"; then die "$ent holds an XML comment: AMFI refuses it at launch"; fi
done
if /usr/libexec/PlistBuddy -c 'Print :com.apple.security.device.audio-input' "$ENGINE_ENTITLEMENTS" >/dev/null 2>&1; then
    die "$ENGINE_ENTITLEMENTS grants the microphone: the engine never records"
fi
OUT="${OUT:-$ROOT/build/AfterTake-$VERSION-arm64.dmg}"
case "$OUT" in *.dmg) ;; *) die "--out must end in .dmg: $OUT" ;; esac
mkdir -p "$(dirname "$OUT")"
OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
HOST_PY="$(command -v python3)" || die "python3 not found (the bundling script runs on Python 3.9+)"
NOTES_PY="${SYS_PY:-$HOST_PY}"
"$NOTES_PY" -I -c 'import pathlib, sys; sys.path.insert(0, sys.argv[1] + "/scripts"); import completion; err = completion.release_notes_version_problem(pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3] == "1"); sys.exit("package-dmg: " + err if err else 0)' "$ROOT" "$VERSION" "$NOTARIZE"
BUNDLER="$ROOT/scripts/bundle-mac-engine.py"

# a DMG is made from a commit: nothing changed or added beside it (the research notes RESEARCH* are not the app's)
GIT_COMMIT="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
DIRTY="$(git -C "$ROOT" status --porcelain -- . ':(exclude)RESEARCH*' 2>/dev/null || echo "not a git checkout")"
if [ -n "$DIRTY" ]; then
    if [ "$ALLOW_DIRTY" -eq 0 ]; then
        "$NOTES_PY" -I -c 'import re, sys
lines = sys.argv[1].splitlines()[:20]
secrets = sorted({s for s in sys.argv[2:] if s}, key=len, reverse=True)
out = []
for line in lines:
    for s in secrets:
        line = line.replace(s, "[REDACTED]")
    line = re.sub(r"\S*\.p8\b", "[REDACTED.p8]", line)
    out.append(line)
sys.stderr.write("\n".join(out) + ("\n" if out else ""))
' "$DIRTY" "$NOTARY_KEY_RAW" "$NOTARY_KEY_ABS" "$NOTARY_KEY_REAL" "$NOTARY_KEY_ID" "$NOTARY_ISSUER"
        die "the tree has uncommitted changes (above): commit them first, or pass --allow-dirty for a test build"
    fi
    echo "warning: --allow-dirty: packaging uncommitted changes on top of $GIT_COMMIT" >&2
fi

if [ -z "$IDENTITY" ]; then
    IDENTITY="$(security find-identity -v -p codesigning | awk '/"Developer ID Application/ {print $2; exit}')"
    [ -n "$IDENTITY" ] || die "no \"Developer ID Application\" identity in the keychain (pass --identity)"
fi
IDENTITY_NAME="$(security find-identity -v -p codesigning | awk -v id="$IDENTITY" -F'"' \
    'index($1, id) || $2 == id {print $2; exit}')"
[ -n "$IDENTITY_NAME" ] || die "signing identity not found in the keychain: $IDENTITY"
TEAM="${IDENTITY_NAME##*(}"; TEAM="${TEAM%)}"   # "Developer ID Application: NAME (TEAMID)"
case "$IDENTITY_NAME" in
    "Developer ID Application:"*) ;;
    *)
        [ "$ALLOW_DEV_SIGN" -eq 1 ] || \
            die "$IDENTITY_NAME is not a Developer ID Application identity: Gatekeeper would refuse the DMG (--allow-dev-sign for a test build)"
        echo "warning: --allow-dev-sign: $IDENTITY_NAME is not a Developer ID Application identity" >&2 ;;
esac

WORK="$(mktemp -d "${TMPDIR:-/tmp}/aftertake-dmg.XXXXXX")"
SMOKE=""
cleanup() { rm -rf "$WORK"; [ -z "$SMOKE" ] || rm -rf "$SMOKE"; }
trap cleanup EXIT
echo "AfterTake $VERSION (build $BUILD), $BUNDLE_ID, engine $ML_EXTRA, commit $GIT_COMMIT, signed by $IDENTITY_NAME"

# -- 1. the release app, built where nothing else lives ----------------------------------------------------
say "1/9 release build"
APP="$WORK/AfterTake.app"
AFTERTAKE_BUNDLE_ID="$BUNDLE_ID" AFTERTAKE_VERSION="$VERSION" AFTERTAKE_BUILD="$BUILD" AFTERTAKE_BUNDLED_RELEASE=1 \
    AFTERTAKE_ENABLE_LINK=0 AFTERTAKE_SPARKLE_FEED_URL="$SPARKLE_FEED_URL" AFTERTAKE_SPARKLE_PUBLIC_KEY="$SPARKLE_PUBLIC_KEY" \
    "$ROOT/scripts/build-app.sh" --out "$APP" --no-sync-strings --strict-translations >/dev/null
retry codesign --remove-signature "$APP"
PLIST="$APP/Contents/Info.plist"
plist_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null; }
if [ -n "$SPARKLE_PUBLIC_KEY" ]; then
    [ "$(plist_get SUFeedURL)" = "$SPARKLE_FEED_URL" ] || die "Info.plist lacks SUFeedURL $SPARKLE_FEED_URL"
    [ "$(plist_get SUPublicEDKey)" = "$SPARKLE_PUBLIC_KEY" ] || die "Info.plist lacks the given SUPublicEDKey"
    [ "$(plist_get SUEnableSystemProfile)" = "false" ] || die "Info.plist must set SUEnableSystemProfile false"
    [ "$(plist_get SUEnableAutomaticChecks)" = "true" ] || die "Info.plist lacks SUEnableAutomaticChecks"
    [ "$(plist_get SUScheduledCheckInterval)" = "86400" ] || die "Info.plist lacks SUScheduledCheckInterval 86400"
    SPARKLE_STATE="on: $SPARKLE_FEED_URL, daily check, no system profile"
else
    for key in SUFeedURL SUPublicEDKey; do
        if plist_get "$key" >/dev/null; then die "Info.plist carries $key without a Sparkle key"; fi
    done
    SPARKLE_STATE="off (no --sparkle-public-key: 업데이트 확인… opens the releases page)"
    echo "note: no Sparkle public key: this build never checks for updates (scripts/make-appcast.sh --init-key)" >&2
fi
SPARKLE_FW="$APP/Contents/Frameworks/Sparkle.framework"
[ -f "$SPARKLE_FW/Versions/B/Sparkle" ] || die "the app lacks Contents/Frameworks/Sparkle.framework"
SPARKLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SPARKLE_FW/Versions/B/Resources/Info.plist" 2>/dev/null || echo unknown)"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")" = "$BUNDLE_ID" ] \
    || die "the built app does not carry $BUNDLE_ID"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")" = "$BUILD" ] || die "CFBundleVersion is not $BUILD"
[ "$(/usr/libexec/PlistBuddy -c 'Print :AfterTakeBundledRelease' "$PLIST" 2>/dev/null)" = "true" ] \
    || die "Info.plist lacks AfterTakeBundledRelease"
for key in NSLocalNetworkUsageDescription NSBonjourServices; do
    if /usr/libexec/PlistBuddy -c "Print :$key" "$PLIST" >/dev/null 2>&1; then
        die "Info.plist carries $key, but the iPhone link is not released"
    fi
done
for doc in LICENSE THIRD_PARTY_NOTICES.md; do
    [ -s "$APP/Contents/Resources/$doc" ] || die "the app lacks $doc"
done

# -- 2. the engine, beside the app -------------------------------------------------------------------------
say "2/9 engine ($ML_EXTRA)"
STAGED="$WORK/engine"
bundle_args=(--out "$STAGED" --ml-extra "$ML_EXTRA")
[ -z "$FFMPEG" ] || bundle_args+=(--ffmpeg "$FFMPEG")
[ "$REQUIRE_CUSTOM" -eq 0 ] || bundle_args+=(--require-custom-ffmpeg)
"$HOST_PY" -I "$BUNDLER" "${bundle_args[@]}"

# -- 3. every Mach-O file of the engine, deepest first -----------------------------------------------------
say "3/9 signing the engine's Mach-O files"
# the Python executable runs as a process of its own, so it takes the engine's entitlements
PY_REAL="$(cd "$STAGED/python/bin" && pwd -P)/$(readlink "$STAGED/python/bin/python3" || echo python3)"
[ -f "$PY_REAL" ] || die "the engine's Python executable is missing: $PY_REAL"
libs=()
while IFS= read -r -d '' f; do
    chmod u+w "$f"
    if [ "$f" = "$PY_REAL" ]; then continue; fi
    libs+=("$f")
done < <("$HOST_PY" -I "$BUNDLER" --list-macho "$STAGED")
[ "${#libs[@]}" -gt 0 ] || die "--list-macho found nothing to sign in $STAGED"
# wheels and python-build-standalone come signed ad hoc: codesign reports each replacement, so its output goes
# to a log that is shown only when a signature fails
SIGNLOG="$WORK/codesign.log"
sign() { codesign --force --options runtime --timestamp --sign "$IDENTITY" "$@" >>"$SIGNLOG" 2>&1 \
    || { cat "$SIGNLOG" >&2; die "codesign failed"; }; }
# plain files (no nested bundles), so a batch keeps the deepest-first order and saves a process per file
for ((i = 0; i < ${#libs[@]}; i += 32)); do
    sign "${libs[@]:i:32}"
done
sign --entitlements "$ENGINE_ENTITLEMENTS" "$PY_REAL"
for f in "${libs[@]}" "$PY_REAL"; do
    codesign --verify --strict "$f" 2>/dev/null || die "not signed: $f"
    codesign -d --verbose=2 "$f" 2>&1 | grep -x "TeamIdentifier=$TEAM" >/dev/null || die "not signed by $TEAM: $f"
done
if codesign -d --entitlements - --xml "$PY_REAL" 2>/dev/null | grep 'audio-input' >/dev/null; then
    die "the engine's Python carries the microphone entitlement"
fi
echo "signed ${#libs[@]} libraries and executables + the Python executable ($(basename "$PY_REAL"), engine entitlements)"

# -- 4. the manifest from the signed bytes, then the engine into the app -----------------------------------
say "4/9 refreshing the engine manifest, copying the engine into the app"
"$HOST_PY" -I "$BUNDLER" --refresh-manifest "$STAGED"
"$HOST_PY" -I "$BUNDLER" --verify "$STAGED"
ENGINE="$APP/Contents/Resources/engine"
retry ditto "$STAGED" "$ENGINE"
rm -rf "$STAGED"
"$HOST_PY" -I "$BUNDLER" --verify "$ENGINE"
MANIFEST="$ENGINE/bundle-manifest.json"
manifest_get() { "$HOST_PY" -I -c 'import json, sys; v = json.load(open(sys.argv[1])).get(sys.argv[2]); print("" if v is None else str(v).lower() if isinstance(v, bool) else v)' "$MANIFEST" "$1"; }
FFMPEG_LICENSE="$(manifest_get ffmpeg_license)"
FFMPEG_VERSION="$(manifest_get ffmpeg_version)"
FFMPEG_CUSTOM="$(manifest_get ffmpeg_custom)"
if [ "$REQUIRE_CUSTOM" -eq 1 ] && { [ "$FFMPEG_LICENSE" != "LGPL-2.1+" ] || [ "$FFMPEG_CUSTOM" != "true" ]; }; then
    die "the bundled ffmpeg is $FFMPEG_LICENSE (custom: $FFMPEG_CUSTOM), not the LGPL-2.1+ build"
fi
if [ "$REQUIRE_CUSTOM" -eq 1 ] && { [ ! -f "$ENGINE/licenses/ffmpeg/BUILDINFO.json" ] \
        || ! ls "$ENGINE/licenses/ffmpeg/"*COPYING.LGPL* >/dev/null 2>&1; }; then
    die "the engine lacks the LGPL ffmpeg's licence text and BUILDINFO.json (licenses/ffmpeg/)"
fi
[ -s "$ENGINE/THIRD_PARTY_PYTHON.md" ] || die "the engine lacks THIRD_PARTY_PYTHON.md"

# -- 5. Sparkle, inside out, then the app -------------------------------------------------------------------
say "5/9 signing Sparkle.framework (inside out), then the app"
EXE="$APP/Contents/MacOS/AfterTake"
rpaths() { otool -l "$1" | sed -n 's/^ *path \(.*\) (offset [0-9]*)$/\1/p'; }
otool -L "$EXE" | grep '@rpath/Sparkle.framework/Versions/B/Sparkle ' >/dev/null \
    || die "AfterTake does not link @rpath/Sparkle.framework/Versions/B/Sparkle"
rpaths "$EXE" | grep -x '@executable_path/../Frameworks' >/dev/null || die "AfterTake lacks the @executable_path/../Frameworks rpath"
if rpaths "$EXE" | grep -e "$ROOT" -e '/\.build/' >/dev/null; then die "AfterTake still searches the build folder for frameworks"; fi
# (pipefail: a check reads the whole output with `grep >/dev/null`; `grep -q` stops early, codesign then gets SIGPIPE
# and the pipeline fails even on a match)
SPARKLE_ITEMS=(
    "$SPARKLE_FW/Versions/B/XPCServices/Downloader.xpc"
    "$SPARKLE_FW/Versions/B/XPCServices/Installer.xpc"
    "$SPARKLE_FW/Versions/B/Autoupdate"
    "$SPARKLE_FW/Versions/B/Updater.app"
    "$SPARKLE_FW"
)
for item in "${SPARKLE_ITEMS[@]}"; do
    [ -e "$item" ] || die "Sparkle.framework lacks $item"
    retry codesign --force --options runtime --timestamp --sign "$IDENTITY" "$item" >>"$SIGNLOG" 2>&1 \
        || { cat "$SIGNLOG" >&2; die "codesign failed: $item"; }
done
for item in "${SPARKLE_ITEMS[@]}"; do
    codesign --verify --strict "$item" 2>/dev/null || die "Sparkle part does not verify: $item"
    codesign -d --verbose=2 "$item" 2>&1 | grep -x "TeamIdentifier=$TEAM" >/dev/null || die "not signed by $TEAM: $item"
    codesign -d --verbose=2 "$item" 2>&1 | grep 'flags=.*runtime' >/dev/null || die "no hardened runtime: $item"
    if codesign -d --entitlements - --xml "$item" 2>/dev/null | grep '<key>' >/dev/null; then die "entitlements on $item"; fi
done
echo "Sparkle $SPARKLE_VERSION signed inside out (${#SPARKLE_ITEMS[@]} items, TeamIdentifier=$TEAM, no entitlements)"
retry codesign --force --options runtime --timestamp --entitlements "$APP_ENTITLEMENTS" --sign "$IDENTITY" \
    "$APP/Contents/MacOS/AfterTake"
retry codesign --force --options runtime --timestamp --entitlements "$APP_ENTITLEMENTS" --sign "$IDENTITY" "$APP"

# -- 6. the signature --------------------------------------------------------------------------------------
say "6/9 codesign --verify --deep --strict"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -d --verbose=2 "$APP" 2>&1 | grep -E '^(Identifier|Format|CodeDirectory|Authority|TeamIdentifier|Timestamp|Runtime Version)' || true
codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -p - 2>/dev/null || true

# -- 7. a copy elsewhere, no uv ----------------------------------------------------------------------------
say "7/9 checking a copy in /tmp with no uv on PATH"
SMOKE="$(mktemp -d /tmp/aftertake-smoke.XXXXXX)"
ditto "$APP" "$SMOKE/AfterTake 앱.app"
COPY="$SMOKE/AfterTake 앱.app"
CLEAN_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
env -i HOME="$HOME" PATH="$CLEAN_PATH" TMPDIR="${TMPDIR:-/tmp}" LANG=ko_KR.UTF-8 /bin/sh -c 'command -v uv' >/dev/null \
    && die "uv is still on the clean PATH $CLEAN_PATH"
if [ "$SKIP_SMOKE" -eq 1 ]; then
    SMOKE_RESULT="SKIPPED (--skip-smoke: static checks only)"
    echo "smoke test skipped (--skip-smoke): static checks only"
    env -i HOME="$HOME" PATH="$CLEAN_PATH" TMPDIR="${TMPDIR:-/tmp}" "$HOST_PY" -I "$BUNDLER" \
        --verify "$COPY/Contents/Resources/engine"
else
    env -i HOME="$HOME" PATH="$CLEAN_PATH" TMPDIR="${TMPDIR:-/tmp}" "$HOST_PY" -I "$BUNDLER" \
        --verify "$COPY/Contents/Resources/engine" --run-smoke
    SMOKE_RESULT="passed"
fi
# the smoke run must not have touched the signed copy
codesign --verify --deep --strict "$COPY" || die "the smoke test changed the signed app"
echo "signature of the copy intact after the checks"
# Sparkle resolves inside the copy: the first rpath that holds Sparkle.framework is the bundle's own Frameworks
COPY_EXE="$COPY/Contents/MacOS/AfterTake"
SPARKLE_FOUND=""
while IFS= read -r rp; do
    case "$rp" in
        @executable_path|@loader_path) dir="$COPY/Contents/MacOS" ;;
        @executable_path/*|@loader_path/*) dir="$COPY/Contents/MacOS/${rp#*/}" ;;
        *) dir="$rp" ;;
    esac
    if [ -f "$dir/Sparkle.framework/Versions/B/Sparkle" ]; then SPARKLE_FOUND="$(cd "$dir" && pwd -P)"; break; fi
done < <(rpaths "$COPY_EXE")
[ "$SPARKLE_FOUND" = "$(cd "$COPY/Contents/Frameworks" && pwd -P)" ] \
    || die "Sparkle.framework resolves outside the copied bundle: ${SPARKLE_FOUND:-nowhere}"
codesign --verify --deep --strict "$COPY/Contents/Frameworks/Sparkle.framework" || die "Sparkle in the copy does not verify"
codesign -d --verbose=2 "$COPY/Contents/Frameworks/Sparkle.framework" 2>&1 | grep -x "TeamIdentifier=$TEAM" >/dev/null \
    || die "Sparkle in the copy is not signed by $TEAM"
echo "Sparkle resolves inside the copy: @rpath -> Contents/Frameworks/Sparkle.framework (TeamIdentifier=$TEAM)"

# -- 8. notarizing the app first, so the copy inside the DMG opens offline ---------------------------------
redact_notary() {
    local file="$1"
    [ -f "$file" ] && [ -s "$file" ] || return 0
    "$NOTES_PY" -I -c 'import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_bytes().decode("utf-8", errors="replace")
secrets = sorted({s for s in sys.argv[2:] if s}, key=len, reverse=True)
for s in secrets:
    text = text.replace(s, "[REDACTED]")
sys.stderr.write(text)
if text and not text.endswith("\n"):
    sys.stderr.write("\n")
' "$file" "$NOTARY_KEY_RAW" "$NOTARY_KEY_ABS" "$NOTARY_KEY_REAL" "$NOTARY_KEY_ID" "$NOTARY_ISSUER"
}
redact_notary_str() {
    "$NOTES_PY" -I -c 'import sys
text = sys.argv[1]
for s in sorted({x for x in sys.argv[2:] if x}, key=len, reverse=True):
    text = text.replace(s, "[REDACTED]")
print(text)
' "$1" "$NOTARY_KEY_RAW" "$NOTARY_KEY_ABS" "$NOTARY_KEY_REAL" "$NOTARY_KEY_ID" "$NOTARY_ISSUER"
}
notarize() {   # <file> <what>: submit, wait, refuse anything but Accepted (the log is printed on refusal)
    local file="$1" what="$2" result errfile log_out parsed status id
    result="$WORK/notary-$what.json"
    errfile="$WORK/notary-$what.err"
    log_out="$WORK/notary-$what-log.txt"
    if ! xcrun notarytool submit "$file" "${notary_auth[@]}" --wait --output-format json >"$result" 2>"$errfile"; then
        redact_notary "$result"
        redact_notary "$errfile"
        die "notarytool submit failed for the $what"
    fi
    if ! parsed="$("$HOST_PY" -I -c 'import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if not isinstance(d, dict):
    sys.exit(1)
print(str(d.get("status", "")).replace("\n", " ").replace("\r", " "))
print(str(d.get("id", "")).replace("\n", " ").replace("\r", " "))
' "$result" 2>/dev/null)"; then
        redact_notary "$result"
        redact_notary "$errfile"
        die "notarytool submit returned invalid JSON for the $what"
    fi
    status="$(printf '%s\n' "$parsed" | sed -n '1p')"
    id="$(printf '%s\n' "$parsed" | sed -n '2p')"
    redact_notary "$errfile"
    echo "notary ($what): $(redact_notary_str "$status"), submission $(redact_notary_str "$id")"
    if [ "$status" != "Accepted" ]; then
        if [ -n "$id" ]; then
            xcrun notarytool log "$id" "${notary_auth[@]}" >"$log_out" 2>&1 || true
            redact_notary "$log_out"
        fi
        die "the $what was not accepted by the notary service: $(redact_notary_str "$status")"
    fi
}
if [ "$NOTARIZE" -eq 1 ]; then
    say "8/9 notarizing the app ($NOTARY_AUTH_LABEL)"
    ditto -c -k --keepParent "$APP" "$WORK/AfterTake-app.zip"
    notarize "$WORK/AfterTake-app.zip" app
    retry xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl --assess --type exec --verbose=2 "$APP" || die "Gatekeeper refuses the notarized app"
    codesign --verify --deep --strict "$APP" || die "stapling broke the app's signature"
else
    say "8/9 notarization not asked (--notarize)"
    echo "Gatekeeper on this Mac (expected: Unnotarized Developer ID until notarized):"
    spctl --assess --type exec --verbose=2 "$APP" 2>&1 | sed 's/^/  /' || true
fi

# -- 9. the DMG --------------------------------------------------------------------------------------------
say "9/9 DMG"
STAGE="$WORK/stage"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/AfterTake.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname AfterTake -srcfolder "$STAGE" -ov -format UDZO "$OUT" >/dev/null
codesign --force --timestamp --sign "$IDENTITY" "$OUT"
codesign --verify --strict --verbose=2 "$OUT"
hdiutil verify "$OUT" >/dev/null 2>&1 || die "hdiutil verify failed for $OUT"
echo "hdiutil verify: ok"
if [ "$NOTARIZE" -eq 1 ]; then
    say "notarizing the DMG ($NOTARY_AUTH_LABEL)"
    notarize "$OUT" dmg
    xcrun stapler staple "$OUT"
    xcrun stapler validate "$OUT"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$OUT" \
        || die "Gatekeeper refuses the notarized DMG"
fi

SIZE_BYTES="$(stat -f %z "$OUT")"
SHA="$(shasum -a 256 "$OUT" | awk '{print $1}')"
say "done"
echo "DMG:          $OUT"
echo "size:         $SIZE_BYTES bytes ($(du -h "$OUT" | awk '{print $1}'))"
echo "SHA-256:      $SHA"
echo "version:      $VERSION (build $BUILD), $BUNDLE_ID"
echo "git_commit:   $(manifest_get git_commit) (dirty: $(manifest_get git_dirty))"
echo "ffmpeg:       $FFMPEG_VERSION, ffmpeg_license: $FFMPEG_LICENSE (custom: $FFMPEG_CUSTOM)"
echo "smoke:        $SMOKE_RESULT"
echo "signed:       $IDENTITY_NAME (hardened runtime, timestamp)"
echo "sparkle:      $SPARKLE_VERSION embedded and signed inside out; updates $SPARKLE_STATE"
if [ -z "$SPARKLE_PUBLIC_KEY" ]; then
    echo "  to turn update checks on: scripts/make-appcast.sh --init-key  (prints the public key; the private key stays"
    echo "  in the login keychain), then pass --sparkle-public-key <that key> to this script"
fi
if [ "$NOTARIZE" -eq 1 ]; then
    echo "notarized:    yes (app and DMG stapled; stapler validate and spctl passed)"
else
    echo "notarized:    no: Gatekeeper refuses it on another Mac until it is. To notarize and staple, run again with"
    echo "  scripts/package-dmg.sh --version $VERSION --build $BUILD --ffmpeg ${FFMPEG:-<an LGPL ffmpeg>} --require-custom-ffmpeg --sparkle-public-key ${SPARKLE_PUBLIC_KEY:-<public key>} --notarize --keychain-profile <profile>"
    echo "(stapling changes the file: the SHA-256 above is the unnotarized DMG's)"
fi
if [ -n "$SPARKLE_PUBLIC_KEY" ]; then
    echo "appcast:      after notarizing, scripts/make-appcast.sh --dmg $OUT --download-url-prefix https://github.com/ictechgy/aftertake/releases/download/v$VERSION/ --release-notes \"build/release-notes-$VERSION.md\" --out build/appcast.xml"
    echo "              then upload the DMG and appcast.xml to the v$VERSION GitHub release (the feed is $SPARKLE_FEED_URL)"
else
    # generate_appcast signs only an app whose SUPublicEDKey matches the private key: this DMG has none
    echo "appcast:      none for this DMG (no SUPublicEDKey to sign against): build it with --sparkle-public-key first"
fi
if [ "$FFMPEG_LICENSE" != "LGPL-2.1+" ]; then
    echo "warning: the bundled ffmpeg is $FFMPEG_LICENSE: shipping it puts the DMG under that licence's terms." >&2
    echo "         For a public release pass --ffmpeg with scripts/build-lgpl-ffmpeg-mac.sh's build." >&2
fi
