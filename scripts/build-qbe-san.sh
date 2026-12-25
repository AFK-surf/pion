#!/bin/sh
# Build ASan+UBSan QBE once into <out_dir> with bounded parallelism:
#
#   sh scripts/build-qbe-san.sh <out_dir>
#   sh scripts/build-qbe-san.sh --key       # print the hash of everything the build depends on
#
# A finished <out_dir> is reused only while <out_dir>/stamp matches both that
# hash and the files present, so a restored CI cache that is old, incomplete or
# altered is rebuilt. CI cache keys carry the same hash (--key).
#
# Outputs:
#   <out_dir>/config.h
#   <out_dir>/obj/<path_with_underscores>.o  (e.g. main.c.o, arm64_macho.c.o)
#   <out_dir>/qbe
#   <out_dir>/qbe.cc
#   <out_dir>/stamp
#
# Exits 77 when ${CC:-cc} cannot compile, link and run a minimal
# `-fsanitize=address,undefined -fno-sanitize-recover=all` program.
set -eu

OUT_DIR="${1:?usage: build-qbe-san.sh <out_dir> | --key}"
MODE=build
if [ "$OUT_DIR" = "--key" ]; then
  MODE=key
  OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion-qbe-san-key.XXXXXX")"
  trap 'rm -rf "$OUT_DIR"' EXIT
fi
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
QBE_DIR="$ROOT_DIR/vendor/qbe"
CC_BIN="${CC:-cc}"

# On Linux ARM64, GCC libasan8 suffers ~4s per-process startup overhead; prefer
# clang for ASan+UBSan QBE when available (qbe.cc records the compiler used).
if [ "$(uname -s)" = "Linux" ] && { [ "$(uname -m)" = "aarch64" ] || [ "$(uname -m)" = "arm64" ]; }; then
  case "$CC_BIN" in
    cc|gcc)
      if command -v clang >/dev/null 2>&1; then
        _probe_c="$OUT_DIR/.clang_san_probe"
        mkdir -p "$OUT_DIR"
        if printf 'int main(void){return 0;}\n' | clang -x c - -fsanitize=address,undefined -fno-sanitize-recover=all -o "$_probe_c" 2>/dev/null \
          && "$_probe_c" 2>/dev/null; then
          CC_BIN="clang"
        fi
        rm -f "$_probe_c"
      fi
      ;;
  esac
fi

mkdir -p "$OUT_DIR"

# Probe ASan+UBSan toolchain support.
PROBE_BIN="$OUT_DIR/.san_probe"
if ! printf 'int main(void){return 0;}\n' | "$CC_BIN" -x c - -fsanitize=address,undefined -fno-sanitize-recover=all -o "$PROBE_BIN" 2>/dev/null \
  || ! "$PROBE_BIN" 2>/dev/null; then
  rm -f "$PROBE_BIN"
  exit 77
fi
rm -f "$PROBE_BIN"

OS="$(uname -s)"
ARCH="$(uname -m)"
case "$OS" in
  *Darwin*)
    case "$ARCH" in
      *arm64*) DEFTGT="T_arm64_apple" ;;
      *)       DEFTGT="T_amd64_apple" ;;
    esac
    ;;
  *MINGW*|*MSYS*|*CYGWIN*)
    DEFTGT="T_amd64_win"
    ;;
  *)
    case "$ARCH" in
      *aarch64*|*arm64*) DEFTGT="T_arm64" ;;
      *riscv64*)         DEFTGT="T_rv64" ;;
      *)                 DEFTGT="T_amd64_sysv" ;;
    esac
    ;;
esac

python3 -S - "$MODE" "$CC_BIN" "$DEFTGT" "$QBE_DIR" "$OUT_DIR" "$ROOT_DIR/scripts/build-qbe-san.sh" <<'PYEOF'
import hashlib, os, platform, shutil, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

mode, cc, deftgt, qbe_dir, out_dir, script = sys.argv[1:7]
obj_dir = os.path.join(out_dir, "obj")
stamp = os.path.join(out_dir, "stamp")

def tool(*cmd):
    """What a tool says about itself; a tool this system lacks is part of the identity too."""
    try:
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=dict(os.environ, LC_ALL="C"))
        return b"%d\n" % r.returncode + r.stdout
    except OSError:
        return b"absent"

def read(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return b"absent"

def digest(items):
    h = hashlib.sha256()
    for name, data in items:
        h.update(b"%s\0%d\0" % (name.encode(), len(data)) + data)
    return h.hexdigest()

def inputs():
    """Sources, this script (compile list and flags), compiler, linker, libc and system."""
    items = [("script", read(script)), ("deftgt", deftgt.encode()), ("cc", cc.encode()),
             ("cc --version", tool(cc, "--version")), ("uname", " ".join(platform.uname()[i] for i in (0, 4)).encode())]
    if sys.platform == "darwin":
        items += [("sw_vers", tool("sw_vers")), ("sdk", tool("xcrun", "--show-sdk-version")),
                  ("sdk build", tool("xcrun", "--show-sdk-build-version"))]
    else:
        items += [("os-release", read("/etc/os-release")), ("ld", tool("ld", "--version")), ("libc", tool("ldd", "--version"))]
    for v in ("MACOSX_DEPLOYMENT_TARGET", "SDKROOT", "CPATH", "C_INCLUDE_PATH", "LIBRARY_PATH"):
        items.append((v, os.environ.get(v, "").encode()))
    for d, dirs, files in os.walk(qbe_dir):
        dirs.sort()
        for f in sorted(files):
            if f.endswith((".c", ".h")):
                path = os.path.join(d, f)
                items.append(("src " + os.path.relpath(path, qbe_dir).replace(os.sep, "/"), read(path)))
    return digest(items)

def outputs():
    objs = sorted(os.listdir(obj_dir)) if os.path.isdir(obj_dir) else []
    names = ["config.h", "qbe", "qbe.cc"] + ["obj/" + f for f in objs]
    return digest([(n, read(os.path.join(out_dir, n))) for n in names])

key = inputs()
if mode == "key":
    print(key)
    raise SystemExit(0)
qbe_bin = os.path.join(out_dir, "qbe")
if os.access(qbe_bin, os.X_OK) and read(stamp).decode("ascii", "replace").split() == [key, outputs()]:
    print(f"Reusing {qbe_bin} (ASan+UBSan, inputs {key[:16]})")
    raise SystemExit(0)

# Remove stale outputs before building; the stamp goes first and comes back last.
for name in ("stamp", "qbe", "qbe.cc"):
    if os.path.lexists(os.path.join(out_dir, name)):
        os.remove(os.path.join(out_dir, name))
shutil.rmtree(obj_dir, ignore_errors=True)
os.makedirs(obj_dir)
with open(os.path.join(out_dir, "config.h"), "w", encoding="ascii") as f:
    f.write(f"#define Deftgt {deftgt}\n")

def usable_cpus():
    try:
        n = len(os.sched_getaffinity(0))
    except AttributeError:
        n = os.cpu_count() or 1
    try:
        q, p = open("/sys/fs/cgroup/cpu.max").read().split()[:2]
        if q != "max":
            n = min(n, max(1, int(q) // int(p)))
    except (OSError, ValueError):
        pass
    return max(1, n)

jobs_env = os.environ.get("PION_QBE_SAN_JOBS", "")
jobs = int(jobs_env) if jobs_env.isdigit() and int(jobs_env) > 0 else min(usable_cpus(), 8)

srcs = [
    "main.c", "util.c", "parse.c", "abi.c", "cfg.c", "mem.c", "ssa.c",
    "alias.c", "load.c", "copy.c", "fold.c", "gvn.c", "gcm.c", "simpl.c",
    "ifopt.c", "live.c", "spill.c", "postopt.c", "rega.c", "emit.c", "check.c",
    "amd64/targ.c", "amd64/sysv.c", "amd64/isel.c", "amd64/emit.c", "amd64/winabi.c", "amd64/elf.c",
    "arm64/targ.c", "arm64/abi.c", "arm64/isel.c", "arm64/emit.c", "arm64/macho.c",
    "rv64/targ.c", "rv64/abi.c", "rv64/isel.c", "rv64/emit.c",
]

san_flags = ["-fsanitize=address,undefined", "-fno-sanitize-recover=all"]
t0 = time.time()

def compile_one(src):
    obj = os.path.join(obj_dir, src.replace("/", "_") + ".o")
    cmd = [cc, "-std=c99", "-O1", "-g", "-w", *san_flags, "-fno-omit-frame-pointer",
           "-I", out_dir, "-I", qbe_dir, "-c", os.path.join(qbe_dir, src), "-o", obj]
    r = subprocess.run(cmd)
    if r.returncode != 0:
        raise SystemExit(f"FAIL: build-qbe-san.sh failed compiling {src} (exit {r.returncode})")
    return obj

with ThreadPoolExecutor(max_workers=jobs) as pool:
    objs = list(pool.map(compile_one, srcs))

r = subprocess.run([cc, *san_flags, *objs, "-o", qbe_bin])
if r.returncode != 0:
    raise SystemExit(f"FAIL: build-qbe-san.sh failed linking {qbe_bin} (exit {r.returncode})")

dt_ms = int((time.time() - t0) * 1000)
print(f"Built {qbe_bin} (ASan+UBSan, -j {jobs}) in {dt_ms} ms")
with open(os.path.join(out_dir, "qbe.cc"), "w", encoding="utf-8") as f:
    f.write(cc + "\n")
with open(stamp, "w", encoding="ascii") as f:
    f.write(f"{key}\n{outputs()}\n")
PYEOF
