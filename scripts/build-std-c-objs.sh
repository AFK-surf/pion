#!/bin/sh
# Precompile standard library production C sources into relocatable `.o` files
# and a deterministic TSV manifest (`<out-dir>/lib/std-c-obj/<target>/manifest.tsv`).
#
# Usage:
#   sh scripts/build-std-c-objs.sh --out-dir <dir> [--target <t>]
set -eu

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR=""
TARGET=""

while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir)
      [ $# -ge 2 ] || { echo "error: --out-dir requires a directory" >&2; exit 2; }
      OUT_DIR="$2"
      shift 2
      ;;
    --out-dir=*)
      OUT_DIR="${1#--out-dir=}"
      shift
      ;;
    --target)
      [ $# -ge 2 ] || { echo "error: --target requires a Pion target" >&2; exit 2; }
      TARGET="$2"
      shift 2
      ;;
    --target=*)
      TARGET="${1#--target=}"
      shift
      ;;
    -h|--help)
      echo "usage: sh scripts/build-std-c-objs.sh --out-dir <dir> [--target <t>]"
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 2
      ;;
  esac
done

[ -n "$OUT_DIR" ] || { echo "error: --out-dir is required" >&2; exit 2; }

UNAME_S=$(uname -s)
UNAME_M=$(uname -m)
if [ -z "$TARGET" ]; then
  case "$UNAME_S:$UNAME_M" in
    Darwin:arm64|Darwin:aarch64) TARGET="arm64_apple" ;;
    Darwin:x86_64|Darwin:amd64)  TARGET="amd64_apple" ;;
    Linux:x86_64|Linux:amd64)    TARGET="amd64_sysv" ;;
    Linux:aarch64|Linux:arm64)   TARGET="arm64" ;;
    Linux:riscv64)               TARGET="rv64" ;;
    MINGW*:*|MSYS*:*|CYGWIN*:*|*_NT-*:*)
      . "$ROOT_DIR/scripts/win-arch.sh"
      case "$(pion_win_arch "${CC:-}")" in
        aarch64) TARGET="arm64_win" ;;
        x86_64)  TARGET="amd64_win" ;;
        *) echo "FAIL: unsupported Windows arch" >&2; exit 1 ;;
      esac
      ;;
    *) echo "FAIL: unsupported host $UNAME_S/$UNAME_M" >&2; exit 1 ;;
  esac
fi

ABI=""
MACOS_MINOS=""
OS_KEY=""
IS_LINUX=0
CFLAGS_BASE=""
case "$TARGET" in
  amd64_sysv)
    CC="${CC:-cc}"
    OS_KEY="linux"; ABI="gnu"; IS_LINUX=1
    CFLAGS_BASE="-std=gnu11 -Os -fPIE -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident -g0"
    ;;
  arm64)
    CC="${CC:-cc}"
    OS_KEY="linux"; ABI="gnu"; IS_LINUX=1
    # Match pionc's own Linux ARM64 compiles (no -mbranch-protection=none / -fno-stack-protector)
    # so bundled .o files stay byte-identical to live cc compiles.
    CFLAGS_BASE="-std=gnu11 -Os -fPIE -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident -g0"
    ;;
  rv64)
    CC="${CC:-cc}"
    OS_KEY="linux"; ABI="gnu"; IS_LINUX=1
    CFLAGS_BASE="-std=gnu11 -Os -fPIE -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident -g0"
    ;;
  arm64_apple)
    CC="${CC:-clang}"
    OS_KEY="macos"; ABI="darwin"
    MACOS_MINOS="${PION_MACOS_MINOS_MAX:-12.0}"
    MACOSX_DEPLOYMENT_TARGET="$MACOS_MINOS"
    export MACOSX_DEPLOYMENT_TARGET
    CFLAGS_BASE="-Os -fno-asynchronous-unwind-tables -g0 -mmacosx-version-min=$MACOS_MINOS"
    ;;
  amd64_apple)
    CC="${CC:-clang}"
    OS_KEY="macos"; ABI="darwin"
    MACOS_MINOS="${PION_MACOS_MINOS_MAX:-12.0}"
    MACOSX_DEPLOYMENT_TARGET="$MACOS_MINOS"
    export MACOSX_DEPLOYMENT_TARGET
    CFLAGS_BASE="-arch x86_64 -Os -fno-asynchronous-unwind-tables -g0 -mmacosx-version-min=$MACOS_MINOS"
    ;;
  amd64_win|arm64_win)
    if [ -z "${CC:-}" ]; then
      if command -v gcc >/dev/null 2>&1; then CC="gcc"; else CC="clang"; fi
    fi
    OS_KEY="windows"; ABI="mingw"
    CFLAGS_BASE="-Os -ffunction-sections -fdata-sections -fno-ident -g0"
    # Same rule as pionc's own compiles: arm64_win keeps .pdata/.xdata for SEH.
    [ "$TARGET" = arm64_win ] || CFLAGS_BASE="$CFLAGS_BASE -fno-unwind-tables -fno-asynchronous-unwind-tables"
    ;;
  *)
    echo "FAIL: unsupported target: $TARGET" >&2
    exit 1
    ;;
esac

. "$ROOT_DIR/scripts/python.sh"
pion_python_init

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

MAP_FLAG="-ffile-prefix-map"
if ! "$CC" -Werror "$MAP_FLAG=$ROOT_DIR=." -x c -c - -o "$WORK_DIR/map.o" </dev/null 2>/dev/null; then
  MAP_FLAG="-fdebug-prefix-map"
fi
rm -f "$WORK_DIR/map.o"
PREFIX_FLAG="$MAP_FLAG=$ROOT_DIR=."

# On Linux pionc gives C this flag wherever the compiler knows it for the target
# (SPEC.md §6), so try it instead of repeating the list of versions.
# shellcheck disable=SC2086
if [ "$IS_LINUX" -eq 1 ] && $CC -Werror -fstack-clash-protection -x c -c - -o "$WORK_DIR/probes.o" </dev/null 2>/dev/null; then
  CFLAGS_BASE="$CFLAGS_BASE -fstack-clash-protection"
fi
# Probe -march=x86-64 so wrappers like `zig cc` (which reject x86-64) skip it cleanly.
# shellcheck disable=SC2086
if [ "$TARGET" = "amd64_sysv" ] && printf 'int x;\n' | $CC -Werror -march=x86-64 -x c -c - -o "$WORK_DIR/probes.o" 2>/dev/null; then
  CFLAGS_BASE="$CFLAGS_BASE -march=x86-64"
fi
rm -f "$WORK_DIR/probes.o"

STAGE_OBJ_DIR="$WORK_DIR/stage"
mkdir -p "$STAGE_OBJ_DIR"

# Parse std/*/pion.toml (strictly production [link], [link.<os>], [link.<target>];
# never [link.test*]), compile every source, check ELF glibc compatibility, and
# write manifest.tsv.
"$PION_PY3" -S - "$ROOT_DIR" "$STAGE_OBJ_DIR" "$TARGET" "$OS_KEY" "$ABI" "$MACOS_MINOS" "$CC" "$CFLAGS_BASE" "$PREFIX_FLAG" <<'PYEOF'
from concurrent.futures import ThreadPoolExecutor
import hashlib, os, re, shlex, subprocess, sys

root, stage_dir, target, os_key, abi, macos_minos, cc, cflags_base, prefix_flag = sys.argv[1:]
std_dir = os.path.join(root, "std")
ioerr_csrc = os.path.join(std_dir, "ioerr", "csrc")
rt_h = os.path.join(root, "runtime", "pion_rt.h")

if not os.path.isfile(rt_h):
    sys.exit(f"FAIL: missing {rt_h}")

def strip_comment(line):
    in_q = None
    esc = False
    for i, ch in enumerate(line):
        if in_q == '"':
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_q = None
        elif in_q == "'":
            if ch == "'":
                in_q = None
        elif ch in ('"', "'"):
            in_q = ch
        elif ch == "#":
            return line[:i]
    return line

def parse_toml_strings(raw):
    raw = raw.strip()
    if raw.startswith("[") and raw.endswith("]"):
        raw = raw[1:-1]
    out = []
    i, n = 0, len(raw)
    while i < n:
        ch = raw[i]
        if ch in " \t\r\n,":
            i += 1
            continue
        if ch == '"':
            j, buf = i + 1, []
            while j < n and raw[j] != '"':
                if raw[j] == "\\" and j + 1 < n:
                    j += 1
                    buf.append(raw[j])
                else:
                    buf.append(raw[j])
                j += 1
            out.append("".join(buf))
            i = j + 1
        elif ch == "'":
            j = raw.find("'", i + 1)
            if j < 0:
                sys.exit(f"FAIL: unterminated TOML string: {raw!r}")
            out.append(raw[i + 1:j])
            i = j + 1
        else:
            sys.exit(f"FAIL: unexpected TOML token in {raw!r}")
    return out

def parse_link_sections(path):
    secs = {}
    cur = None
    lines = open(path, encoding="utf-8").read().splitlines()
    i = 0
    while i < len(lines):
        s = strip_comment(lines[i]).strip()
        i += 1
        if not s:
            continue
        if s.startswith("[") and s.endswith("]"):
            cur = s[1:-1].strip()
            secs.setdefault(cur, {"c_sources": [], "cc_flags": []})
            continue
        if cur not in ("link", f"link.{os_key}", f"link.{target}"):
            continue
        if "=" not in s:
            continue
        k, v = s.split("=", 1)
        k, v = k.strip(), v.strip()
        if v.startswith("["):
            while not v.endswith("]") and i < len(lines):
                v += "\n" + strip_comment(lines[i]).strip()
                i += 1
        if k in ("c_sources", "c_source"):
            secs[cur]["c_sources"].extend(parse_toml_strings(v))
        elif k in ("cc_flags", "cc_flag"):
            secs[cur]["cc_flags"].extend(parse_toml_strings(v))
    return secs

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()

def list_headers(dirpath, rel_prefix):
    out = {}
    if not os.path.isdir(dirpath):
        return out
    for name in sorted(os.listdir(dirpath)):
        if name.endswith(".h"):
            p = os.path.join(dirpath, name)
            if os.path.isfile(p) and not os.path.islink(p):
                out[f"{rel_prefix}/{name}"] = p
    return out

ioerr_hdrs = list_headers(ioerr_csrc, "std/ioerr/csrc")
cc_argv = shlex.split(cc)
base_flags = shlex.split(cflags_base)
seen_objs = set()
jobs = []

for pkg in sorted(os.listdir(std_dir)):
    toml_path = os.path.join(std_dir, pkg, "pion.toml")
    if not os.path.isfile(toml_path):
        continue
    secs = parse_link_sections(toml_path)
    c_sources = []
    raw_flags = []
    for sec in ("link", f"link.{os_key}", f"link.{target}"):
        data = secs.get(sec)
        if not data:
            continue
        for src in data["c_sources"]:
            src = src.replace("\\", "/")
            if src not in c_sources:
                c_sources.append(src)
        raw_flags.extend(data["cc_flags"])
    if not c_sources:
        continue
    for fl in raw_flags:
        if not fl or any(c in fl for c in " \t\r\n"):
            sys.exit(f"FAIL: unsupported cc_flag {fl!r} in std/{pkg}/pion.toml")
    flags_sig = " ".join(raw_flags)
    pkg_dir = os.path.join(std_dir, pkg)
    pkg_hdrs = list_headers(os.path.join(pkg_dir, "csrc"), f"std/{pkg}/csrc")
    resolved_flags = []
    for fl in raw_flags:
        if fl.startswith("-I") and len(fl) > 2 and not fl[2:].startswith("/"):
            resolved_flags.append("-I" + os.path.normpath(os.path.join(pkg_dir, fl[2:])))
        else:
            resolved_flags.append(fl)
    for rel_c in c_sources:
        if not rel_c.endswith(".c"):
            sys.exit(f"FAIL: non-.c std source {pkg}/{rel_c}")
        src_path = os.path.join(pkg_dir, rel_c)
        if not os.path.isfile(src_path):
            sys.exit(f"FAIL: missing std source {src_path}")
        stem = os.path.splitext(os.path.basename(rel_c))[0]
        obj_name = f"{pkg}_{stem}.o"
        if obj_name in seen_objs:
            sys.exit(f"FAIL: duplicate prebuilt object name {obj_name}")
        seen_objs.add(obj_name)
        obj_path = os.path.join(stage_dir, obj_name)
        cmd = cc_argv + base_flags + [prefix_flag, "-I" + os.path.join(root, "runtime")] + resolved_flags + ["-c", src_path, "-o", obj_path]
        file_map = {f"std/{pkg}/{rel_c}": src_path, "runtime/pion_rt.h": rt_h}
        file_map.update(pkg_hdrs)
        file_map.update(ioerr_hdrs)
        jobs.append((pkg, rel_c, flags_sig, obj_name, obj_path, cmd, file_map))

if not jobs:
    sys.exit(f"FAIL: no production std c_sources found for target {target}")

def run_job(job):
    pkg, rel_c, flags_sig, obj_name, obj_path, cmd, file_map = job
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        return (pkg, rel_c, r.stdout + r.stderr, None)
    h = hashlib.sha256()
    for rel, path in sorted(file_map.items(), key=lambda kv: kv[0].encode("utf-8")):
        h.update(rel.encode("utf-8") + b"\0" + sha256_file(path).encode("ascii") + b"\n")
    row = f"std/{pkg}/{rel_c}\t{flags_sig}\t{h.hexdigest()}\t{obj_name}\t{sha256_file(obj_path)}"
    return (pkg, rel_c, "", row)

workers = min(len(jobs), os.cpu_count() or 4, 8)
_rt_jobs = os.environ.get("PION_RT_JOBS", "")
if _rt_jobs.isdigit() and int(_rt_jobs) > 0:
    workers = min(workers, int(_rt_jobs))
manifest_rows = []
with ThreadPoolExecutor(max_workers=workers) as ex:
    for pkg, rel_c, err_out, row in ex.map(run_job, jobs):
        if row is None:
            sys.stderr.write(err_out)
            sys.exit(f"FAIL: compiling std/{pkg}/{rel_c} failed")
        manifest_rows.append(row)

manifest_path = os.path.join(stage_dir, "manifest.tsv")
with open(manifest_path, "w", encoding="utf-8", newline="\n") as f:
    f.write("v1\n")
    f.write(f"target={target}\tabi={abi}\tmacos_minos={macos_minos}\n")
    for row in manifest_rows:
        f.write(row + "\n")

print(f"Built {len(manifest_rows)} std C objects for {target} (abi={abi})")
PYEOF

if [ "$IS_LINUX" -eq 1 ]; then
  if ! command -v readelf >/dev/null 2>&1; then
    echo "FAIL: readelf is required on Linux to verify <= GLIBC_2.34 compatibility" >&2
    exit 1
  fi
  for obj in "$STAGE_OBJ_DIR"/*.o; do
    BAD_OBJ=$(readelf -sW "$obj" | grep -E 'GLIBC_(2\.(3[5-9]|[4-9][0-9])|[3-9])|UND[[:space:]]+__isoc23_' || true)
    if [ -n "$BAD_OBJ" ]; then
      echo "FAIL: disallowed glibc > 2.34 or __isoc23 symbol in $obj:" >&2
      printf '%s\n' "$BAD_OBJ" >&2
      exit 1
    fi
  done
  # Unlinked .o files omit @GLIBC_X.Y tags; link all objects once with unresolved
  # pion_* symbols ignored so readelf checks the resolved version tags as well.
  printf 'int main(void){return 0;}\n' > "$WORK_DIR/check_main.c"
  # shellcheck disable=SC2086
  $CC "$WORK_DIR/check_main.c" -Wl,--whole-archive "$STAGE_OBJ_DIR"/*.o -Wl,--no-whole-archive \
    -Wl,--allow-shlib-undefined -Wl,--unresolved-symbols=ignore-in-object-files \
    -lm -lpthread -ldl -o "$WORK_DIR/check_glibc"
  BAD_LINK=$(readelf -sW "$WORK_DIR/check_glibc" | grep -E 'GLIBC_(2\.(3[5-9]|[4-9][0-9])|[3-9])' || true)
  if [ -n "$BAD_LINK" ]; then
    echo "FAIL: linked std C objects require glibc > 2.34:" >&2
    printf '%s\n' "$BAD_LINK" >&2
    exit 1
  fi
  MAX_GLIBC=$(readelf -sW "$WORK_DIR/check_glibc" | grep -oE 'GLIBC_[0-9.]+' | sort -uV | tail -n 1 || true)
  echo "Verified std C objects ELF symbols: max ${MAX_GLIBC:-none} (<= GLIBC_2.34), no __isoc23_*"
fi

DEST_DIR="$OUT_DIR/lib/std-c-obj/$TARGET"
mkdir -p "$OUT_DIR/lib/std-c-obj"
TMP_DEST="$OUT_DIR/lib/std-c-obj/.${TARGET}.tmp.$$"
rm -rf "$TMP_DEST"
mv "$STAGE_OBJ_DIR" "$TMP_DEST"
rm -rf "$DEST_DIR"
mv "$TMP_DEST" "$DEST_DIR"
echo "Installed prebuilt std C objects: $DEST_DIR"
