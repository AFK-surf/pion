#!/bin/sh
# The standard library's C glue compiles without a warning (-Wall -Wextra
# -Werror) at the level `pionc build --release` uses (-Os, with glibc's
# -D_FORTIFY_SOURCE=2 checks, which need optimization) and at -O0 (debug
# builds). Linux / POSIX sources: std/*/csrc/*.c except the Windows, macOS
# and Android ones (scripts/test-windows.sh checks *_win.c for the MSVC ABI).
# Each file gets the -I entries of its package's pion.toml cc_flags and the
# runtime headers, as pionc compiles it. Compile only.
# usage: sh scripts/check-std-csrc-warnings.sh [cc]
set -eu
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
CC_BIN="${1:-${CC:-cc}}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
[ "$(uname -s)" = Linux ] || { echo "[SKIP] std C glue warning check: Linux sources (this is $(uname -s))"; exit 0; }
JOBS="$(nproc 2>/dev/null || echo 4)"
python3 -SI - "$ROOT_DIR" "$CC_BIN" "$TMP" "$JOBS" <<'PY'
import concurrent.futures, glob, os, re, subprocess, sys, time

t0 = time.monotonic()

root_dir, cc_bin, tmp_dir, jobs_s = sys.argv[1:5]
jobs = max(1, int(jobs_s))
sources = []
for src in sorted(glob.glob(os.path.join(root_dir, "std", "*", "csrc", "*.c"))):
    if src.endswith(("_win.c", "_macos.c", "_android.c")):
        continue
    pkg = src.rsplit("/csrc/", 1)[0]
    inc = []
    toml = os.path.join(pkg, "pion.toml")
    if os.path.isfile(toml):
        with open(toml, "r", encoding="utf-8") as f:
            for m in re.finditer(r'"-I([^"]*)"', f.read()):
                d = m.group(1)
                if not os.path.isabs(d):
                    d = os.path.join(pkg, d)
                inc.append("-I" + d)
    for lvl in (["-Os", "-D_FORTIFY_SOURCE=2"], ["-O0"]):
        sources.append((src, inc, lvl))

if not sources:
    print("FAIL: no std/*/csrc/*.c found", file=sys.stderr)
    sys.exit(1)

def compile_one(idx, item):
    src, inc, lvl = item
    out_o = os.path.join(tmp_dir, f"{idx}.o")
    cmd = [cc_bin, *lvl, "-Wall", "-Wextra", "-Werror", *inc, "-I" + os.path.join(root_dir, "runtime"), "-c", src, "-o", out_o]
    r = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if r.returncode != 0:
        rel = os.path.relpath(src, root_dir)
        return (idx, f"FAIL: {rel} ({' '.join(lvl)}):\n{r.stderr}")
    return (idx, None)

# Rolling worker pool of at most $JOBS compiles (no wave barrier).
fails = []
with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as ex:
    futures = [ex.submit(compile_one, i, item) for i, item in enumerate(sources, 1)]
    for fut in futures:
        _, err = fut.result()
        if err is not None:
            fails.append(err)

if fails:
    for msg in fails:
        sys.stderr.write(msg)
    print(f"FAIL: {len(fails)} std C glue compile(s) with warnings", file=sys.stderr)
    sys.exit(1)

ver = subprocess.run([cc_bin, "--version"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
cc_line = ver.stdout.splitlines()[0] if ver.stdout else cc_bin
print(f"[PASS] std/*/csrc/*.c -Wall -Wextra -Werror at -Os -D_FORTIFY_SOURCE=2 and -O0: {len(sources)} compiles with {cc_line} in {int(time.monotonic() - t0)}s")
PY
