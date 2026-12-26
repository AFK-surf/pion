#!/bin/sh
# E2E: first-class cross compilation (SPEC.md §6.1).
#  1. target specs: libc suffixes and one-to-one triple aliases (doctor --json);
#  2. no toolchain (no Zig, no cross GCC): E_CROSS_NO_TOOLCHAIN with a fix,
#     before any compile; E_TARGET_LIBC_NEEDS_ZIG; multi-target --json failure;
#  3. target lists (--json / --out-dir, one target too; one JSON line on
#     stdout, per-target output), option errors, E_PROFILE_STRIPPED (--strip);
#  4. with Zig (PION_ZIG or PATH; skipped without): one command builds
#     glibc-floor / musl / Windows x64 / Windows ARM64 executables, checks their
#     machine types and static-ness (and `diag deps` gates), cache keys (same spec hits; glibc floor,
#     libc and Zig version miss), the runtime flag table against
#     `build-runtime.sh --print-flags --target`, and on a Linux host runs the
#     host-arch glibc-floor and musl executables: their output equals the
#     native build's, and on the p92 float program it differs only in libm
#     (transcendental) results; and builds the std/tls probe (std/fetch) for
#     both, checks NEEDED, and runs an https:// request / the static-musl
#     TLS-unsupported error against a local server.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(cd "$(dirname "$PIONC")" && pwd)/$(basename "$PIONC")" ;;
esac
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_cross.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
unset PION_TARGET PION_TARGET_LIBC || true

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

HOST_TARGET="$("$PIONC" --version --json | python3 -S -c 'import json,sys; print(json.load(sys.stdin)["target"])')"
case "$HOST_TARGET" in
  amd64_sysv) FOREIGN=arm64 ;;
  *) FOREIGN=amd64_sysv ;;
esac

PKG="$TMP_DIR/app"
mkdir -p "$PKG"
cat > "$PKG/pion.toml" <<EOF
[package]
name = "xapp"
version = "0.1.0"

[dependencies]
os = { path = "$ROOT_DIR/std/os" }
proc = { path = "$ROOT_DIR/std/proc" }
EOF
cat > "$PKG/main.pion" <<'EOF'
import "os"
import "proc"

fn main(w : World) -> Unit {
  let mut acc = 0.0
  let mut i = 1
  while i <= 1000 {
    let x = i.to_double()
    acc = acc + 1.0 / (x * x) + x * 0.001 * 0.3
    i = i + 1
  }
  io_println(w, "xapp windows=" + os::is_windows().to_string() + " float=" + acc.to_string())
  match os::cwd(w) {
    Ok(_) => io_println(w, "cwd ok")
    Err(e) => io_println(w, "cwd err " + e.message)
  }
}
EOF

# ---------------------------------------------------------------- 1. specs
EMPTY_BIN="$TMP_DIR/empty_bin"
mkdir -p "$EMPTY_BIN"
python3 -S - "$PIONC" "$EMPTY_BIN" "$PKG" "$TMP_DIR" <<'PYEOF' || fail "target specs and triple aliases"
from concurrent.futures import ThreadPoolExecutor
import json, os, subprocess, sys

pionc, empty, pkg, tmp = sys.argv[1:]
clean = dict(os.environ, PATH=empty)
for key in ("CC", "CXX", "PION_ZIG"):
    clean.pop(key, None)
specs = """\
amd64_sysv amd64_sysv amd64_sysv -
amd64_sysv-gnu amd64_sysv amd64_sysv -
amd64_sysv-gnu.2.28 amd64_sysv-gnu.2.28 amd64_sysv gnu.2.28
arm64-musl arm64-musl arm64 musl
rv64-gnu.2.31.1 rv64-gnu.2.31.1 rv64 gnu.2.31.1
x86_64-linux-gnu amd64_sysv amd64_sysv -
x86_64-linux-gnu.2.28 amd64_sysv-gnu.2.28 amd64_sysv gnu.2.28
aarch64-linux-gnu.2.17 arm64-gnu.2.17 arm64 gnu.2.17
x86_64-linux-musl amd64_sysv-musl amd64_sysv musl
aarch64-linux-musl arm64-musl arm64 musl
riscv64-linux-musl rv64-musl rv64 musl
aarch64-macos arm64_apple arm64_apple -
x86_64-macos amd64_apple amd64_apple -
x86_64-windows-gnu amd64_win amd64_win -
aarch64-windows-gnu arm64_win arm64_win -
""".splitlines()
invalid = "amd64_win-musl arm64_apple-gnu.2.28 arm64-gnu.x arm64-gnu.2 x86_64-linux-uclibc wasm32-musl".split()

def check(row):
    spec, *want = row.split()
    doctor = [pionc, "doctor", "--target", spec, "--json"]
    if want:
        out = subprocess.run(doctor, env=clean, stdout=subprocess.PIPE).stdout
        t = json.loads(out)["targets"][0]
        got = [t["target"], t["base"], t["libc"] or "-"]
        if got != want:
            raise SystemExit(f"spec {spec}: got {got}, want {want}")
        return
    r = subprocess.run(doctor, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if not r.returncode or b'"code":"E_TARGET_UNKNOWN"' not in r.stdout:
        raise SystemExit(f"bad spec {spec}: {r.stdout!r}")
    out = os.path.join(tmp, "bad-" + spec)
    if not subprocess.run([pionc, "build", "--target", spec, "-o", out, pkg],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        raise SystemExit(f"build accepted bad spec {spec}")

with ThreadPoolExecutor(max_workers=4) as pool:
    list(pool.map(check, specs + invalid))
PYEOF
echo "[PASS] target specs and triple aliases"

# ------------------------------------------------------- 2. no toolchain
NO_TC_ERR="$TMP_DIR/no_tc.err"
if env -u CC -u CXX -u PION_ZIG PATH="$EMPTY_BIN" "$PIONC" build --target "$FOREIGN" -o "$TMP_DIR/no_tc" "$PKG" 2>"$NO_TC_ERR"; then
  fail "cross build without any toolchain succeeded"
fi
grep -q 'error\[E_CROSS_NO_TOOLCHAIN\]' "$NO_TC_ERR" || fail "no E_CROSS_NO_TOOLCHAIN: $(cat "$NO_TC_ERR")"
grep -q 'PION_ZIG' "$NO_TC_ERR" || fail "no fix in: $(cat "$NO_TC_ERR")"
if grep -q -i -E 'linker|ld:|undefined' "$NO_TC_ERR"; then
  fail "linker output leaked: $(cat "$NO_TC_ERR")"
fi
[ "$(wc -l < "$NO_TC_ERR" | tr -d ' ')" = "1" ] || fail "expected one diagnostic line: $(cat "$NO_TC_ERR")"
if env -u CC -u CXX -u PION_ZIG PATH="$EMPTY_BIN" "$PIONC" build --target "$HOST_TARGET-musl" -o "$TMP_DIR/no_tc" "$PKG" 2>"$NO_TC_ERR"; then
  case "$HOST_TARGET" in amd64_sysv|arm64|rv64) fail "musl without Zig succeeded" ;; esac
fi
case "$HOST_TARGET" in
  amd64_sysv|arm64|rv64) grep -q 'E_CROSS_NO_TOOLCHAIN' "$NO_TC_ERR" || fail "musl without Zig: $(cat "$NO_TC_ERR")" ;;
esac
if CC=cc PATH="$EMPTY_BIN" "$PIONC" build --target "$FOREIGN-gnu.2.28" -o "$TMP_DIR/no_tc" "$PKG" 2>"$NO_TC_ERR"; then
  fail "glibc floor with CC=cc succeeded"
fi
grep -q 'E_TARGET_LIBC_NEEDS_ZIG' "$NO_TC_ERR" || fail "CC=cc + gnu.2.28: $(cat "$NO_TC_ERR")"
MT_OUT="$(env -u CC -u CXX -u PION_ZIG PATH="$EMPTY_BIN" "$PIONC" build --target "$FOREIGN,$FOREIGN-musl" --out-dir "$TMP_DIR/mt_fail" --json "$PKG" 2>/dev/null || true)"
printf '%s' "$MT_OUT" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] is False, d
assert [t["ok"] for t in d["targets"]] == [False, False], d
assert all(t["exit_code"] == 1 and t["bytes"] == 0 for t in d["targets"]), d
' || fail "multi-target failure json: $MT_OUT"
DOC_OUT="$(env -u CC -u CXX -u PION_ZIG PATH="$EMPTY_BIN" "$PIONC" doctor --target "$FOREIGN" --json || true)"
printf '%s' "$DOC_OUT" | grep -q '"ready":false' || fail "doctor without toolchain: $DOC_OUT"
printf '%s' "$DOC_OUT" | grep -q '"code":"E_CROSS_NO_TOOLCHAIN"' || fail "doctor code: $DOC_OUT"
# Only CXX set (no CC): the C side still picks its own cross driver / check.
if env -u CC -u PION_ZIG CXX=c++ PATH="$EMPTY_BIN" "$PIONC" build --target "$FOREIGN" -o "$TMP_DIR/no_tc" "$PKG" 2>"$NO_TC_ERR"; then
  fail "CXX-only cross build without a C toolchain succeeded"
fi
grep -q 'error\[E_CROSS_NO_TOOLCHAIN\]' "$NO_TC_ERR" || fail "CXX-only: $(cat "$NO_TC_ERR")"
[ "$(wc -l < "$NO_TC_ERR" | tr -d ' ')" = "1" ] || fail "CXX-only: expected one diagnostic line: $(cat "$NO_TC_ERR")"
# A PION_ZIG that does not exist is rejected before compiling.
if env -u CC -u CXX PION_ZIG="$TMP_DIR/no/such/zig" PATH="$EMPTY_BIN" "$PIONC" build --target "$FOREIGN" -o "$TMP_DIR/no_tc" "$PKG" 2>"$NO_TC_ERR"; then
  fail "cross build with a missing PION_ZIG succeeded"
fi
grep -q 'error\[E_CROSS_NO_TOOLCHAIN\].*PION_ZIG' "$NO_TC_ERR" || fail "missing PION_ZIG: $(cat "$NO_TC_ERR")"
[ "$(wc -l < "$NO_TC_ERR" | tr -d ' ')" = "1" ] || fail "missing PION_ZIG: expected one diagnostic line: $(cat "$NO_TC_ERR")"
# ... and so is one that names a directory.
if env -u CC -u CXX PION_ZIG="$TMP_DIR" PATH="$EMPTY_BIN" "$PIONC" build --target "$FOREIGN" -o "$TMP_DIR/no_tc" "$PKG" 2>"$NO_TC_ERR"; then
  fail "cross build with PION_ZIG naming a directory succeeded"
fi
grep -q 'error\[E_CROSS_NO_TOOLCHAIN\].*PION_ZIG' "$NO_TC_ERR" || fail "PION_ZIG directory: $(cat "$NO_TC_ERR")"
[ "$(wc -l < "$NO_TC_ERR" | tr -d ' ')" = "1" ] || fail "PION_ZIG directory: expected one diagnostic line: $(cat "$NO_TC_ERR")"
# The per-process driver memo is never read back from the environment.
FORGED="$(env -u CC -u CXX "PION_CROSS_CC_MEMO_$FOREIGN=zig	/forged/zig" PATH="$EMPTY_BIN" "$PIONC" doctor --target "$FOREIGN" --json || true)"
printf '%s' "$FORGED" | grep -q '/forged/zig' && fail "inherited driver memo trusted: $FORGED"
echo "[PASS] missing cross toolchain diagnostics"

# ------------------------------------------------------- 3. option errors
# --json / --out-dir make even one target a list of one.
ONE="$("$PIONC" build --target "$HOST_TARGET" --json --out-dir "$TMP_DIR/one" "$PKG")" || fail "one-target --json: $ONE"
printf '%s' "$ONE" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] and len(d["targets"]) == 1 and d["targets"][0]["ok"] and d["targets"][0]["output"] == "", d
' || fail "one-target --json: $ONE"
# One target fails (no cross toolchain), one builds: stdout is exactly one
# JSON line, and each target's diagnostics stay with that target.
set +e
env -u CC -u CXX PION_ZIG="$TMP_DIR/no/zig" "$PIONC" build --target "$HOST_TARGET,$FOREIGN" --json --out-dir "$TMP_DIR/mixed" "$PKG" >"$TMP_DIR/mixed.out" 2>"$TMP_DIR/mixed.err"
MIXED_RC=$?
set -e
[ "$MIXED_RC" = 1 ] || fail "mixed multi-target build exit $MIXED_RC"
[ "$(wc -l < "$TMP_DIR/mixed.out" | tr -d ' ')" = "1" ] || fail "mixed --json stdout is not one line: $(cat "$TMP_DIR/mixed.out")"
python3 -S - "$TMP_DIR/mixed.out" "$HOST_TARGET" "$FOREIGN" <<'PYEOF' || fail "mixed --json: $(cat "$TMP_DIR/mixed.out")"
import json, sys
d = json.load(open(sys.argv[1]))
host, foreign = d["targets"]
assert d["ok"] is False and host["target"] == sys.argv[2] and foreign["target"] == sys.argv[3], d
assert host["ok"] and "E_CROSS_NO_TOOLCHAIN" not in host["output"], d
assert not foreign["ok"] and "E_CROSS_NO_TOOLCHAIN" in foreign["output"], d
PYEOF
case "$HOST_TARGET" in
  amd64_win|arm64_win) ;; # children inherit the streams on Windows hosts
  *) grep -q "^--- $FOREIGN (exit code 1) ---" "$TMP_DIR/mixed.err" || fail "per-target stderr block: $(cat "$TMP_DIR/mixed.err")" ;;
esac
ERR_OUT="$("$PIONC" build --target "$HOST_TARGET,$HOST_TARGET" "$PKG" 2>&1 || true)"
printf '%s' "$ERR_OUT" | grep -q 'E_BUILD_TARGET_DUPLICATE' || fail "duplicate target: $ERR_OUT"
ERR_OUT="$("$PIONC" build --target "" -o "$TMP_DIR/empty_t" "$PKG" 2>&1 || true)"
printf '%s' "$ERR_OUT" | grep -q 'E_TARGET_UNKNOWN' || fail "--target \"\": $ERR_OUT"
ERR_OUT="$("$PIONC" doctor --target "" --json 2>&1 || true)"
printf '%s' "$ERR_OUT" | grep -q 'E_TARGET_UNKNOWN' || fail "doctor --target \"\": $ERR_OUT"
: > "$TMP_DIR/a_file"
ERR_OUT="$("$PIONC" build --target "$HOST_TARGET,wasm32" --out-dir "$TMP_DIR/a_file/sub" --json "$PKG" 2>&1 || true)"
printf '%s' "$ERR_OUT" | grep -q '"code":"E_BUILD_OUT_DIR"' || fail "--out-dir under a file: $ERR_OUT"
ERR_OUT="$("$PIONC" build --profile --strip -o "$TMP_DIR/prof" "$PKG" 2>&1 || true)"
printf '%s' "$ERR_OUT" | grep -q 'E_PROFILE_STRIPPED' || fail "--profile --strip: $ERR_OUT"
case "$HOST_TARGET" in
  amd64_win|arm64_win) ;;
  *)
    "$PIONC" build -o "$TMP_DIR/plain" "$PKG"
    "$PIONC" build --strip -o "$TMP_DIR/stripped" "$PKG"
    "$PIONC" diag native-size --json "$TMP_DIR/plain" >/dev/null || fail "native-size on unstripped build"
    case "$HOST_TARGET" in
      arm64_apple|amd64_apple) ;; # ld64 -x -S: locals and debug info only
      *)
        if "$PIONC" diag native-size --json "$TMP_DIR/stripped" >/dev/null 2>&1; then
          fail "--strip kept the ELF symbol table"
        fi
        ;;
    esac
    [ "$(wc -c < "$TMP_DIR/stripped")" -lt "$(wc -c < "$TMP_DIR/plain")" ] || fail "--strip did not shrink"
    [ "$("$TMP_DIR/stripped")" = "$("$TMP_DIR/plain")" ] || fail "--strip changed behavior"
    # --strip reaches --emit-cdylib links too.
    mkdir -p "$TMP_DIR/lib"
    printf 'pub extern "C" fn xlib_add(a : Int, b : Int) -> Int {\n  a + b\n}\n\nfn helper_one(a : Int) -> Int {\n  a * 3\n}\n\npub extern "C" fn xlib_three(a : Int) -> Int {\n  helper_one(a)\n}\n' > "$TMP_DIR/lib/lib.pion"
    "$PIONC" build --no-main --emit-cdylib "$TMP_DIR/lib/plain.so" "$TMP_DIR/lib/lib.pion"
    "$PIONC" build --no-main --strip --emit-cdylib "$TMP_DIR/lib/stripped.so" "$TMP_DIR/lib/lib.pion"
    [ "$(wc -c < "$TMP_DIR/lib/stripped.so")" -lt "$(wc -c < "$TMP_DIR/lib/plain.so")" ] || fail "--strip did not shrink the cdylib"
    ;;
esac
echo "[PASS] build option errors and --strip"

# 3b. A project's native inputs (doctor --target <spec> <project>), link-only
# flags, and C driver values with arguments (CC="cc -O0", a path with spaces).
NAT="$TMP_DIR/natproj"
mkdir -p "$NAT/csrc"
cat > "$NAT/pion.toml" <<EOF
[package]
name = "natproj"
version = "0.1.0"

[link.linux]
libs = ["xnosuchlib_e2e"]
c_sources = ["csrc/glue.c"]

[link.windows]
libs = ["xnosuchlib_e2e"]
c_sources = ["csrc/glue.c"]
EOF
printf '#include <xnosuch_e2e_header.h>\nint nat_glue(void) { return 1; }\n' > "$NAT/csrc/glue.c"
printf 'fn main(w : World) -> Unit {\n  io_println(w, "nat")\n}\n' > "$NAT/main.pion"
DJ="$(env -u CC -u CXX "$PIONC" doctor --target "$FOREIGN" --json "$NAT" || true)"
printf '%s' "$DJ" | python3 -S -c '
import json, sys
t = json.load(sys.stdin)["targets"][0]
assert "link_flags" in t, t
p = [x for x in t["packages"] if x["name"] == "natproj"]
assert p and p[0]["libs"] == ["xnosuchlib_e2e"] and p[0]["lib_tables"] == ["[link.linux] libs = [\"xnosuchlib_e2e\"]"], t
assert len(p[0]["c_sources"]) == 1 and p[0]["c_sources"][0].endswith("csrc/glue.c"), t
' || fail "doctor --target $FOREIGN <project>: $DJ"
OUT="$("$PIONC" doctor --target "$FOREIGN" --json "$TMP_DIR/no_such_project" 2>&1 || true)"
printf '%s' "$OUT" | grep -q '"code":"E_DOCTOR_PROJECT"' || fail "doctor with a missing project: $OUT"
case "$HOST_TARGET" in
  amd64_win|arm64_win) ;;
  *)
    command -v cc >/dev/null 2>&1 || fail "no cc on a POSIX host"
    mkdir -p "$TMP_DIR/cc dir"
    ln -s "$(command -v cc)" "$TMP_DIR/cc dir/cc"
    for ccv in "cc -O0" "$TMP_DIR/cc dir/cc"; do
      rm -f "$TMP_DIR/ccw"
      CC="$ccv" "$PIONC" build -o "$TMP_DIR/ccw" "$PKG" 2>"$TMP_DIR/ccw.err" || fail "CC='$ccv': $(tail -3 "$TMP_DIR/ccw.err")"
      "$TMP_DIR/ccw" | grep -q '^xapp windows=false' || fail "CC='$ccv' output"
    done
    ;;
esac
echo "[PASS] doctor <project> native inputs / link flags; CC with arguments"

# 3c. The optimization level of c_sources: --release adds -Os (/O1 for
# cl.exe / clang-cl), debug adds none, a package's own -O* in cc_flags wins,
# and the level is part of the C object's cache key.
case "$HOST_TARGET" in
  amd64_win|arm64_win) ;;
  *)
    OL="$TMP_DIR/optlvl"
    mkdir -p "$OL/drv" "$OL/own/csrc" "$OL/plain/csrc"
    REAL_CC="$(command -v cc)"
    cat > "$OL/drv/cc" <<CCEOF
#!/bin/sh
case " \$* " in *" -c "*) echo "\$*" >> "$OL/log" ;; esac
exec "$REAL_CC" "\$@"
CCEOF
    # A cl.exe / clang-cl stand-in: answers the version probe, logs a
    # compile and fails it (the flags are what is checked).
    for n in cl clang-cl; do
      cat > "$OL/drv/$n" <<CLEOF
#!/bin/sh
[ \$# = 0 ] && { echo "Microsoft (R) C/C++ Optimizing Compiler Version 19.40.0 for x64" >&2; exit 0; }
echo "\$*" >> "$OL/log.$n"
exit 1
CLEOF
    done
    chmod +x "$OL/drv/cc" "$OL/drv/cl" "$OL/drv/clang-cl"
    for d in own plain; do
      printf 'int %s_glue(void) { return 7; }\n' "$d" > "$OL/$d/csrc/glue.c"
      printf 'extern "C" fn %s_glue() -> Int\n\nfn main(w : World) -> Unit {\n  io_println(w, unsafe { %s_glue() }.to_string())\n}\n' "$d" "$d" > "$OL/$d/main.pion"
    done
    printf '[package]\nname = "own"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/glue.c"]\ncc_flags = ["-O2", "-funwind-tables"]\n' > "$OL/own/pion.toml"
    printf '[package]\nname = "plain"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/glue.c"]\n' > "$OL/plain/pion.toml"
    # olvl <log> <the one -O*/ /O* flag of every glue.c compile, "" for none> <flag never present> [<flag always present>]
    olvl() {
      python3 -S - "$@" <<'PYEOF' || fail "c_sources optimization level ($1): $(head -3 "$1" 2>/dev/null)"
import sys
log, want, never = sys.argv[1], sys.argv[2], sys.argv[3]
always = sys.argv[4] if len(sys.argv) > 4 else ""
lines = [l.split() for l in open(log) if "glue.c" in l]
assert lines, "no glue.c compile logged"
for t in lines:
    opts = [x for x in t if x.startswith(("-O", "/O"))]
    assert (opts == [want]) if want else not opts, (want, opts)
    assert never not in t, (never, t)
    assert not always or always in t, (always, t)
PYEOF
    }
    CAS_OL="$OL/cas"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_OL" CC="$OL/drv/cc" "$PIONC" build -o "$OL/p_dbg" "$OL/plain" >/dev/null 2>&1 || fail "c_sources debug build"
    olvl "$OL/log" "" -fno-asynchronous-unwind-tables
    rm -f "$OL/log"
    # Same CAS: the release object is compiled again (the level is in its key).
    PION_CACHE_DIR="$CAS_OL" CC="$OL/drv/cc" "$PIONC" build --release -o "$OL/p_rel" "$OL/plain" >/dev/null 2>&1 || fail "c_sources release build"
    # Release: also no unwind tables (the runtime's flags, scripts/build-runtime.sh).
    olvl "$OL/log" -Os -O3 -fno-asynchronous-unwind-tables
    [ "$("$OL/p_rel")" = 7 ] || fail "c_sources release build output"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_OL" CC="$OL/drv/cc" "$PIONC" build --release -o "$OL/o_rel" "$OL/own" >/dev/null 2>&1 || fail "c_sources release build with cc_flags -O2"
    # The package's own level and unwind choice win.
    olvl "$OL/log" -O2 -fno-asynchronous-unwind-tables
    for n in cl clang-cl; do
      PION_CACHE_DIR="$OL/cas_$n" CC="$OL/drv/$n" CXX="$OL/drv/$n" "$PIONC" build --release -o "$OL/x_$n" "$OL/plain" >/dev/null 2>&1 || true
      olvl "$OL/log.$n" /O1 -fno-asynchronous-unwind-tables
    done
    # Unwind-table default, one assertion per row of
    # language (C / C++ / ObjC++) x target (this host; Linux glibc / musl and
    # Windows through a Zig stand-in, Windows also with each ABI) x mode (debug / release / release
    # --profile (host only) / the package's own -funwind-tables / -fsanitize=address):
    # only release builds of plain C get the runtime's flags
    # (scripts/build-runtime.sh: Linux and x86_64 MinGW -fno-unwind-tables
    # -fno-asynchronous-unwind-tables, macOS -fno-asynchronous-unwind-tables),
    # and none for the MSVC ABI and Windows ARM64.
    MX="$OL/mx"
    mkdir -p "$MX/csrc"
    printf 'int mx_c(void) { return 1; }\n' > "$MX/csrc/g.c"
    printf 'extern "C" int mx_cc(void) { return 1; }\n' > "$MX/csrc/x.cc"
    printf 'extern "C" int mx_mm(void) { return 1; }\n' > "$MX/csrc/y.mm"
    printf 'fn main(w : World) -> Unit {\n  io_println(w, "mx")\n}\n' > "$MX/main.pion"
    cat > "$OL/drv/fakecc" <<FCEOF
#!/bin/sh
[ \$# = 0 ] && exit 0
[ "\$1" = version ] && { echo 0.17.1; exit 0; }
case " \$* " in *" -c "*) echo "\$*" >> "\$MX_LOG" ;; esac
exit 1
FCEOF
    chmod +x "$OL/drv/fakecc"
    python3 -S - "$PIONC" "$MX" "$OL/drv/fakecc" "$HOST_TARGET" <<'PYEOF' || fail "c_sources unwind-table matrix"
import os, subprocess, sys
pionc, template, fake, host = sys.argv[1:5]
UNW = {"linux": ["-fno-unwind-tables", "-fno-asynchronous-unwind-tables"], "apple": ["-fno-asynchronous-unwind-tables"]}
UNW["mingw"] = UNW["linux"]
host_kind = "apple" if host.endswith("_apple") else "linux"
targets = [("host", host_kind, []), ("amd64_sysv-gnu.2.28", "linux", ["--target", "amd64_sysv-gnu.2.28"]),
           ("arm64-musl", "linux", ["--target", "arm64-musl"]), ("amd64_win", "mingw", ["--target", "amd64_win"]),
           ("amd64_win mingw", "mingw", ["--target", "amd64_win"]), ("amd64_win msvc", "msvc", ["--target", "amd64_win"]),
           ("arm64_win mingw", "msvc", ["--target", "arm64_win"])]
modes = [("debug", [], []), ("release", ["--release"], []), ("release --profile", ["--release", "--profile"], []),
         ("own -funwind-tables", ["--release"], ["-funwind-tables"]), ("-fsanitize=address", ["--release"], ["-fsanitize=address"])]
from concurrent.futures import ThreadPoolExecutor
import shutil

def check(row):
    i, (tname, tkind, targs), (mname, margs, own) = row
    mx = shutil.copytree(template, template + "-" + str(i))
    flags = ", ".join('"%s"' % f for f in own)
    open(os.path.join(mx, "pion.toml"), "w").write(
        '[package]\nname = "mx"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/g.c", "csrc/x.cc", "csrc/y.mm"]\n'
        + ("cc_flags = [%s]\n" % flags if own else ""))
    log = os.path.join(mx, "log")
    env = dict(os.environ, MX_LOG=log, PION_ZIG=fake, PION_CACHE_DIR=os.path.join(mx, "cas"))
    if tname == "host":
        env.update(CC=fake, CXX=fake)
    if " " in tname:
        env.update(CC=fake, CXX=fake, PION_WIN_ABI=tname.split()[1])
    subprocess.run([pionc, "build"] + margs + targs + ["-o", os.path.join(mx, "o"), mx], env=env,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    seen = {}
    for line in open(log) if os.path.exists(log) else []:
        t = line.split()
        src = next((x for x in t if x.endswith(("g.c", "x.cc", "y.mm"))), None)
        if src:
            seen[os.path.basename(src)] = [x for x in t if "unwind-tables" in x and x not in own]
    for src, lang in (("g.c", "C"), ("x.cc", "C++"), ("y.mm", "ObjC++")):
        assert src in seen, (tname, mname, src, "not compiled")
        want = UNW.get(tkind, []) if (lang == "C" and margs and not own) else []
        assert seen[src] == want, (tname, mname, lang, seen[src], want)
    return len(seen)

cases = [(t, m) for t in targets for m in modes if t[0] == "host" or "--profile" not in m[1]]
with ThreadPoolExecutor(max_workers=4) as pool:
    rows = sum(pool.map(check, [(i, t, m) for i, (t, m) in enumerate(cases)]))
print("    unwind-table matrix: %d rows" % rows)
PYEOF
    echo "[PASS] c_sources defaults: release -Os (/O1 for cl.exe / clang-cl) and no unwind tables, debug neither, the package's -O2 / -funwind-tables win, in the cache key"
    # 3d. Dependencies (local path deps and external git deps) always share
    # release c_sources defaults across dev and --release so they hit the same
    # CAS key; root/tested packages keep dev defaults; [link.dep.<pkg>] -O0 wins.
    (
    unset COMPILER_PATH GCC_EXEC_PREFIX CCC_OVERRIDE_OPTIONS SOURCE_DATE_EPOCH
    DP="$OL/deps"
    mkdir -p "$DP/dep/csrc" "$DP/dep/src" "$DP/ext_repo/csrc" "$DP/ext_repo/src" "$DP/app/csrc" "$DP/app/src" "$DP/app_o0/src" "$DP/mix_dep/csrc" "$DP/mix_dep/src" "$DP/mix_app/src"
    REAL_CXX="$(command -v c++ || command -v g++ || command -v clang++ || true)"
    [ -n "$REAL_CXX" ] || fail "missing C++ compiler for mixed CC/CXX regression"
    cat > "$OL/drv/cxx" <<CXXEOF
#!/bin/sh
case " \$* " in *" -c "*) echo "\$*" >> "\$OL_CXX_LOG" ;; esac
exec "$REAL_CXX" "\$@"
CXXEOF
    chmod +x "$OL/drv/cxx"
    printf 'int dep_glue(void) { return 3; }\n' > "$DP/dep/csrc/dep_glue.c"
    printf 'extern "C" fn dep_glue() -> Int\npub fn dep_val() -> Int { unsafe { dep_glue() } }\n' > "$DP/dep/src/lib.pion"
    printf 'test "dep_own" { assert(dep_val() == 3, "dep") }\n' > "$DP/dep/src/dep_test.pion"
    printf '[package]\nname = "dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/dep_glue.c"]\n' > "$DP/dep/pion.toml"
    printf 'int ext_glue(void) { return 5; }\n' > "$DP/ext_repo/csrc/ext_glue.c"
    printf 'extern "C" fn ext_glue() -> Int\npub fn ext_val() -> Int { unsafe { ext_glue() } }\n' > "$DP/ext_repo/src/lib.pion"
    printf '[package]\nname = "ext_dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/ext_glue.c"]\n' > "$DP/ext_repo/pion.toml"
    git -C "$DP/ext_repo" init -q -b main
    git -C "$DP/ext_repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false add -A
    git -C "$DP/ext_repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm init
    EXT_REV="$(git -C "$DP/ext_repo" rev-parse HEAD)"
    printf 'int app_glue(void) { return 11; }\n' > "$DP/app/csrc/app_glue.c"
    printf 'int app_test_glue(void) { return 13; }\n' > "$DP/app/csrc/app_test_glue.c"
    printf 'import "dep"\nimport "ext_dep"\nextern "C" fn app_glue() -> Int\nfn main(w : World) -> Unit {\n  io_println(w, (dep::dep_val() + ext_dep::ext_val() + unsafe { app_glue() }).to_string())\n}\n' > "$DP/app/src/main.pion"
    printf 'extern "C" fn app_test_glue() -> Int\ntest "app_own" { assert(dep::dep_val() + ext_dep::ext_val() + unsafe { app_glue() } + unsafe { app_test_glue() } == 32, "app") }\n' > "$DP/app/src/app_test.pion"
    printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\next_dep = { git = "file://%s", rev = "%s" }\n\n[native]\nallow_deps = ["ext_dep"]\n\n[link]\nc_sources = ["csrc/app_glue.c"]\n\n[link.test]\nc_sources = ["csrc/app_test_glue.c"]\n' "$DP/ext_repo" "$EXT_REV" > "$DP/app/pion.toml"
    printf 'import "dep"\nfn main(w : World) -> Unit { io_println(w, dep::dep_val().to_string()) }\n' > "$DP/app_o0/src/main.pion"
    printf 'test "o0_own" { assert(dep::dep_val() == 3, "o0") }\n' > "$DP/app_o0/src/o0_test.pion"
    printf '[package]\nname = "app_o0"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n\n[link.dep.dep]\ncc_flags = ["-O0"]\n' > "$DP/app_o0/pion.toml"
    printf 'extern "C" int m_cc(void) { return 5; }\n' > "$DP/mix_dep/csrc/m.cc"
    printf 'int m_c(void) { return 2; }\n' > "$DP/mix_dep/csrc/m.c"
    printf 'extern "C" fn m_cc() -> Int\nextern "C" fn m_c() -> Int\npub fn mix_val() -> Int { unsafe { m_cc() + m_c() } }\n' > "$DP/mix_dep/src/lib.pion"
    printf '[package]\nname = "mix_dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/m.cc", "csrc/m.c"]\n' > "$DP/mix_dep/pion.toml"
    printf 'import "mix_dep"\nfn main(w : World) -> Unit { io_println(w, mix_dep::mix_val().to_string()) }\n' > "$DP/mix_app/src/main.pion"
    printf 'test "mix_own" { assert(mix_dep::mix_val() == 7, "mix") }\n' > "$DP/mix_app/src/mix_test.pion"
    printf '[package]\nname = "mix_app"\nversion = "0.1.0"\n\n[dependencies]\nmix_dep = { path = "../mix_dep" }\n' > "$DP/mix_app/pion.toml"
    olvl_src() {
      python3 -S - "$@" <<'PYEOF' || fail "dep c_sources flags ($1 $2): $(cat "$1" 2>/dev/null)"
import os, sys
log, pat, want, never = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
always = sys.argv[5:] if len(sys.argv) > 5 else []
lines = [l.split() for l in open(log) if pat in l] if os.path.exists(log) else []
if want == "__ABSENT__":
    if lines:
        print(("unexpected compile", pat, lines), file=sys.stderr)
        sys.exit(1)
else:
    if not lines:
        print(("not compiled", pat), file=sys.stderr)
        sys.exit(1)
    for t in lines:
        opts = [x for x in t if x.startswith(("-O", "/O"))]
        if (opts != [want]) if want else bool(opts):
            print((pat, want, opts, t), file=sys.stderr)
            sys.exit(1)
        for bad in never.split(","):
            if bad and bad in t:
                print((pat, bad, t), file=sys.stderr)
                sys.exit(1)
        for req in always:
            if req and req not in t:
                print((pat, req, t), file=sys.stderr)
                sys.exit(1)
PYEOF
    }
    cas_key_for() {
      python3 -S - "$1" "$2" <<'PYEOF' || fail "missing CAS key for $2 in $1: $(cat "$1" 2>/dev/null)"
import re, sys
trace, pat = sys.argv[1], sys.argv[2]
keys = []
for line in open(trace):
    if "[cas] cstub=" in line and pat in line:
        m = re.search(r"\bkey=([0-9a-f]+)", line)
        if m:
            keys.append(m.group(1))
if len(keys) != 1:
    print(("expected 1 CAS key", pat, keys), file=sys.stderr)
    sys.exit(1)
print(keys[0])
PYEOF
    }
    case "$HOST_TARGET" in
      *_apple) DEP_UNW="-fno-asynchronous-unwind-tables" ;;
      *) DEP_UNW="-fno-unwind-tables -fno-asynchronous-unwind-tables" ;;
    esac
    CAS_DP="$DP/cas"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_DP" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$DP/app_dbg" "$DP/app" >/dev/null 2>"$DP/dbg.trace" || fail "dep c_sources dev build"
    [ "$("$DP/app_dbg")" = 19 ] || fail "dep c_sources dev output"
    # shellcheck disable=SC2086
    olvl_src "$OL/log" "dep_glue.c" -Os -O0 $DEP_UNW
    # shellcheck disable=SC2086
    olvl_src "$OL/log" "ext_glue.c" -Os -O0 $DEP_UNW
    olvl_src "$OL/log" "app_glue.c" "" "-fno-unwind-tables,-fno-asynchronous-unwind-tables"
    KEY_DEP_DBG="$(cas_key_for "$DP/dbg.trace" "dep_glue.c")"
    KEY_EXT_DBG="$(cas_key_for "$DP/dbg.trace" "ext_glue.c")"
    KEY_APP_DBG="$(cas_key_for "$DP/dbg.trace" "app_glue.c")"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_DP" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build --release -o "$DP/app_rel" "$DP/app" >/dev/null 2>"$DP/rel.trace" || fail "dep c_sources release build"
    [ "$("$DP/app_rel")" = 19 ] || fail "dep c_sources release output"
    olvl_src "$OL/log" "dep_glue.c" __ABSENT__ ""
    olvl_src "$OL/log" "ext_glue.c" __ABSENT__ ""
    # shellcheck disable=SC2086
    olvl_src "$OL/log" "app_glue.c" -Os -O0 $DEP_UNW
    grep -Eq '\[cas\] cstub=.*dep_glue\.c HIT ' "$DP/rel.trace" || fail "dep_glue.c must HIT CAS between dev and --release"
    grep -Eq '\[cas\] cstub=.*ext_glue\.c HIT ' "$DP/rel.trace" || fail "ext_glue.c must HIT CAS between dev and --release"
    if grep -Eq '\[cas\] cstub=.*(dep_glue|ext_glue)\.c MISS ' "$DP/rel.trace"; then
      fail "dependency c_sources must not MISS on --release after dev build"
    fi
    [ "$(cas_key_for "$DP/rel.trace" "dep_glue.c")" = "$KEY_DEP_DBG" ] || fail "dep_glue.c CAS key mismatch between dev and --release"
    [ "$(cas_key_for "$DP/rel.trace" "ext_glue.c")" = "$KEY_EXT_DBG" ] || fail "ext_glue.c CAS key mismatch between dev and --release"
    [ "$(cas_key_for "$DP/rel.trace" "app_glue.c")" != "$KEY_APP_DBG" ] || fail "app_glue.c CAS key must differ between dev and --release"
    # pionc test (dev) on app reuses dep_glue.c, ext_glue.c, and app_glue.c from CAS; app's [link.test] stays dev.
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_DP" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" test --dev "$DP/app" >/dev/null 2>"$DP/test_app.trace" || fail "dep c_sources pionc test app"
    olvl_src "$OL/log" "dep_glue.c" __ABSENT__ ""
    olvl_src "$OL/log" "ext_glue.c" __ABSENT__ ""
    olvl_src "$OL/log" "app_test_glue.c" "" "-fno-unwind-tables,-fno-asynchronous-unwind-tables"
    grep -Eq '\[cas\] cstub=.*dep_glue\.c HIT ' "$DP/test_app.trace" || fail "pionc test app must HIT dep_glue.c"
    grep -Eq '\[cas\] cstub=.*ext_glue\.c HIT ' "$DP/test_app.trace" || fail "pionc test app must HIT ext_glue.c"
    [ "$(cas_key_for "$DP/test_app.trace" "app_glue.c")" = "$KEY_APP_DBG" ] || fail "pionc test app app_glue.c key must match dev build"
    # pionc test --deps (dev) on app runs dep_own and keeps dep_glue.c / ext_glue.c / app_glue.c on the same CAS keys.
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_DP" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" test --deps --dev --json "$DP/app" >"$DP/test_app_deps.json" 2>"$DP/test_app_deps.trace" || fail "dep c_sources pionc test --deps app"
    olvl_src "$OL/log" "dep_glue.c" __ABSENT__ ""
    olvl_src "$OL/log" "ext_glue.c" __ABSENT__ ""
    grep -Eq '\[cas\] cstub=.*dep_glue\.c HIT ' "$DP/test_app_deps.trace" || fail "pionc test --deps app must HIT dep_glue.c"
    grep -Eq '\[cas\] cstub=.*ext_glue\.c HIT ' "$DP/test_app_deps.trace" || fail "pionc test --deps app must HIT ext_glue.c"
    [ "$(cas_key_for "$DP/test_app_deps.trace" "app_glue.c")" = "$KEY_APP_DBG" ] || fail "pionc test --deps app app_glue.c key must match dev build"
    python3 -S - "$DP/test_app_deps.json" <<'PYEOF' || fail "pionc test --deps app did not run dep_own: $(cat "$DP/test_app_deps.json" 2>/dev/null)"
import json, sys
d = json.load(open(sys.argv[1]))
if not d.get("ok"):
    print(("not ok", d), file=sys.stderr)
    sys.exit(1)
found = False
def walk(x):
    global found
    if isinstance(x, dict):
        if x.get("name") == "dep_own":
            st = x.get("status")
            if st in ("pass", "passed", None) and x.get("ok", True):
                found = True
        for v in x.values():
            walk(v)
    elif isinstance(x, list):
        for v in x:
            walk(v)
walk(d)
if not found:
    print(("dep_own missing or failed", d), file=sys.stderr)
    sys.exit(1)
PYEOF
    # pionc test (dev) on dep itself keeps dep's own c_sources unoptimized.
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_DP" CC="$OL/drv/cc" "$PIONC" test --dev "$DP/dep" >/dev/null 2>&1 || fail "dep c_sources pionc test dep"
    olvl_src "$OL/log" "dep_glue.c" "" "-fno-unwind-tables,-fno-asynchronous-unwind-tables"
    # Downstream [link.dep.dep] cc_flags = ["-O0"] overrides dependency default -Os in both build and test.
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_DP" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$DP/app_o0_bin" "$DP/app_o0" >/dev/null 2>"$DP/o0.trace" || fail "app_o0 build"
    olvl_src "$OL/log" "dep_glue.c" -O0 -Os
    KEY_DEP_O0="$(cas_key_for "$DP/o0.trace" "dep_glue.c")"
    [ "$KEY_DEP_O0" != "$KEY_DEP_DBG" ] || fail "app_o0 dep_glue.c CAS key must differ from default -Os key"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_DP" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" test --dev "$DP/app_o0" >/dev/null 2>"$DP/o0_test.trace" || fail "app_o0 test"
    olvl_src "$OL/log" "dep_glue.c" __ABSENT__ ""
    grep -Eq '\[cas\] cstub=.*dep_glue\.c HIT ' "$DP/o0_test.trace" || fail "app_o0 test must HIT -O0 dep_glue.c"
    [ "$(cas_key_for "$DP/o0_test.trace" "dep_glue.c")" = "$KEY_DEP_O0" ] || fail "app_o0 test dep_glue.c CAS key must match o0 build"
    for n in cl clang-cl; do
      rm -f "$OL/log.$n"
      PION_CACHE_DIR="$DP/cas_$n" CC="$OL/drv/$n" CXX="$OL/drv/$n" "$PIONC" build -o "$DP/x_$n" "$DP/app" >/dev/null 2>&1 || true
      olvl_src "$OL/log.$n" "dep_glue.c" /O1 "-fno-unwind-tables,-fno-asynchronous-unwind-tables"
      olvl_src "$OL/log.$n" "ext_glue.c" /O1 "-fno-unwind-tables,-fno-asynchronous-unwind-tables"
      olvl_src "$OL/log.$n" "app_glue.c" "" "-fno-unwind-tables,-fno-asynchronous-unwind-tables"
      # Mixed CC (MSVC-style) + CXX (GNU-style) on a dependency with both .cc and .c:
      # .cc must get -Os (never /O1), .c must get /O1 and no unwind flags.
      for cmd in "build --jobs 1 -o $DP/mx_$n" "test --dev --jobs 1"; do
        rm -f "$OL/log.$n" "$OL/log.mix_cxx.$n"
        # shellcheck disable=SC2086
        PION_CACHE_DIR="$DP/cas_mix_${n}_$(echo "$cmd" | cut -d' ' -f1)" OL_CXX_LOG="$OL/log.mix_cxx.$n" CC="$OL/drv/$n" CXX="$OL/drv/cxx" "$PIONC" $cmd "$DP/mix_app" >/dev/null 2>&1 || true
        olvl_src "$OL/log.mix_cxx.$n" "m.cc" -Os "/O1,-fno-unwind-tables,-fno-asynchronous-unwind-tables"
        olvl_src "$OL/log.$n" "m.c" /O1 "-fno-unwind-tables,-fno-asynchronous-unwind-tables"
      done
      # Leading driver argument ("cl /nologo" / "clang-cl /nologo") must still skip unwind flags on amd64_win.
      rm -f "$OL/log.$n"
      PION_CACHE_DIR="$DP/cas_nologo_$n" CC="$OL/drv/$n /nologo" CXX="$OL/drv/$n /nologo" "$PIONC" build --target amd64_win -o "$DP/x_nologo_$n" "$DP/app" >/dev/null 2>&1 || true
      olvl_src "$OL/log.$n" "dep_glue.c" /O1 "-fno-unwind-tables,-fno-asynchronous-unwind-tables" "/nologo"
    done
    echo "[PASS] dependency c_sources share release defaults (-Os / /O1 + unwind) and CAS keys across dev, --release, and test; root/tested keep dev; [link.dep.<pkg>] -O0 wins; mixed CC/CXX and cl /nologo handled"
    ) || exit 1
    # 3e. Cross-depth & cross-worktree consumers inside a git repo share the
    #     same cstub CAS object (`declared_name|git:<sha256(common_dir)>:<rel>`),
    #     while distinct paths in the same repo and non-git directories stay
    #     isolated (`canon_id`). Also verify absolute `-idirafter`, env
    #     overrides, prefix-map boundary, `__TIMESTAMP__`, and header aliases
    #     (including `#/**/include`, `%:include`, and forced `-include`/`-imacros`).
    unset COMPILER_PATH GCC_EXEC_PREFIX CCC_OVERRIDE_OPTIONS SOURCE_DATE_EPOCH
    D3E="$OL/depth_idirafter"
    CAS_3E="$D3E/cas"
    mkdir -p "$D3E/repo/dep/csrc" "$D3E/repo/dep/src" "$D3E/repo/a/src" "$D3E/repo/x/y/src" \
      "$D3E/repo/other/dep/csrc" "$D3E/repo/other/dep/src" "$D3E/repo/other/app/src" \
      "$D3E/nongit/dep/csrc" "$D3E/nongit/dep/src" "$D3E/nongit/app/src" \
      "$D3E/nongit/other/csrc" "$D3E/nongit/other/src" "$D3E/nongit/other_app/src" \
      "$D3E/dbg_d1/dep/csrc" "$D3E/dbg_d1/dep/src" "$D3E/dbg_d1/app/src" \
      "$D3E/dbg_d2/dep/csrc" "$D3E/dbg_d2/dep/src" "$D3E/dbg_d2/app/src" \
      "$D3E/ia_split/csrc" "$D3E/ia_split/src" "$D3E/ia_join/csrc" "$D3E/ia_join/src" \
      "$D3E/ia_inc" "$D3E/ia_sys" "$D3E/ia_after" "$CAS_3E" \
      "$D3E/ws_cold/dep_a/csrc" "$D3E/ws_cold/dep_a/src" "$D3E/ws_cold/app_a/src" \
      "$D3E/ws_cold/dep_b/csrc" "$D3E/ws_cold/dep_b/src" "$D3E/ws_cold/app_b/src" \
      "$D3E/rel_ia/pkg/csrc" "$D3E/rel_ia/pkg/src" "$D3E/rel_ia/A/after" "$D3E/rel_ia/B/after" \
      "$D3E/env_ov/pkg/csrc" "$D3E/env_ov/pkg/src" "$D3E/env_ov/hdr" \
      "$D3E/sib/dep/csrc" "$D3E/sib/dep/src" "$D3E/sib/dep_extras" \
      "$D3E/ts/t1/csrc" "$D3E/ts/t1/src" "$D3E/ts/t2/csrc" "$D3E/ts/t2/src"
    cas_key_for_3e() {
      python3 -S - "$1" "$2" <<'PYEOF'
import re, sys
trace, pat = sys.argv[1], sys.argv[2]
keys = []
with open(trace, encoding="utf-8", errors="replace") as f:
    for line in f:
        if "[cas] cstub=" in line and pat in line:
            m = re.search(r"\bkey=([0-9a-f]+)", line)
            if m:
                keys.append(m.group(1))
if len(keys) != 1:
    print(("expected 1 CAS key", pat, keys), file=sys.stderr)
    sys.exit(1)
print(keys[0])
PYEOF
    }
    count_cc_3e() {
      python3 -S - "$1" "$2" <<'PYEOF'
import os, sys
log, pat = sys.argv[1], sys.argv[2]
if not os.path.exists(log):
    print(0)
    sys.exit(0)
with open(log, encoding="utf-8", errors="replace") as f:
    print(sum(1 for line in f if pat in line))
PYEOF
    }
    printf 'int cd_val(void) { return 41; }\n' > "$D3E/repo/dep/csrc/cd.c"
    printf 'extern "C" fn cd_val() -> Int\npub fn cd_get() -> Int { unsafe { cd_val() } }\n' > "$D3E/repo/dep/src/lib.pion"
    printf 'fn main(w : World) -> Unit { io_println(w, cd_get().to_string()) }\n' > "$D3E/repo/dep/src/main.pion"
    printf 'test "cd_self" { assert(cd_get() == 41, "cd_self") }\n' > "$D3E/repo/dep/src/lib_test.pion"
    printf '[package]\nname = "dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/cd.c"]\n' > "$D3E/repo/dep/pion.toml"
    printf 'import "dep"\nfn main(w : World) -> Unit { io_println(w, dep::cd_get().to_string()) }\n' > "$D3E/repo/a/src/main.pion"
    printf 'test "cd_a" { assert(dep::cd_get() == 41, "cd_a") }\n' > "$D3E/repo/a/src/a_test.pion"
    printf '[package]\nname = "app1"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n' > "$D3E/repo/a/pion.toml"
    printf 'import "dep"\nfn main(w : World) -> Unit { io_println(w, dep::cd_get().to_string()) }\n' > "$D3E/repo/x/y/src/main.pion"
    printf '[package]\nname = "app2"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../../dep" }\n' > "$D3E/repo/x/y/pion.toml"
    printf 'int cd_val(void) { return 41; }\n' > "$D3E/repo/other/dep/csrc/cd.c"
    printf 'extern "C" fn cd_val() -> Int\npub fn cd_get() -> Int { unsafe { cd_val() } }\n' > "$D3E/repo/other/dep/src/lib.pion"
    printf '[package]\nname = "dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/cd.c"]\n' > "$D3E/repo/other/dep/pion.toml"
    printf 'import "dep"\nfn main(w : World) -> Unit { io_println(w, dep::cd_get().to_string()) }\n' > "$D3E/repo/other/app/src/main.pion"
    printf '[package]\nname = "app3"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n' > "$D3E/repo/other/app/pion.toml"
    git -C "$D3E/repo" init -q
    git -C "$D3E/repo" add -A
    git -C "$D3E/repo" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false commit -q -m init
    git -C "$D3E/repo" worktree add -q --detach "$D3E/wt2" HEAD
    printf 'int cd_val(void) { return 41; }\n' > "$D3E/nongit/dep/csrc/cd.c"
    printf 'extern "C" fn cd_val() -> Int\npub fn cd_get() -> Int { unsafe { cd_val() } }\n' > "$D3E/nongit/dep/src/lib.pion"
    printf '[package]\nname = "dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/cd.c"]\n' > "$D3E/nongit/dep/pion.toml"
    printf 'import "dep"\nfn main(w : World) -> Unit { io_println(w, dep::cd_get().to_string()) }\n' > "$D3E/nongit/app/src/main.pion"
    printf '[package]\nname = "ng1"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n' > "$D3E/nongit/app/pion.toml"
    printf 'int cd_val(void) { return 41; }\n' > "$D3E/nongit/other/csrc/cd.c"
    printf 'extern "C" fn cd_val() -> Int\npub fn cd_get() -> Int { unsafe { cd_val() } }\n' > "$D3E/nongit/other/src/lib.pion"
    printf '[package]\nname = "dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/cd.c"]\n' > "$D3E/nongit/other/pion.toml"
    printf 'import "dep"\nfn main(w : World) -> Unit { io_println(w, dep::cd_get().to_string()) }\n' > "$D3E/nongit/other_app/src/main.pion"
    printf '[package]\nname = "ng2"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../other" }\n' > "$D3E/nongit/other_app/pion.toml"
    for dk in dbg_d1 dbg_d2; do
      printf 'int cd_val(void) { return 41; }\n' > "$D3E/$dk/dep/csrc/cd.c"
      printf 'extern "C" fn cd_val() -> Int\npub fn cd_get() -> Int { unsafe { cd_val() } }\n' > "$D3E/$dk/dep/src/lib.pion"
      printf '[package]\nname = "dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/cd.c"]\ncc_flags = ["-g"]\n' > "$D3E/$dk/dep/pion.toml"
      printf 'import "dep"\nfn main(w : World) -> Unit { io_println(w, dep::cd_get().to_string()) }\n' > "$D3E/$dk/app/src/main.pion"
      printf '[package]\nname = "%s_app"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n' "$dk" > "$D3E/$dk/app/pion.toml"
    done
    TZ=UTC touch -t 202001010000 "$D3E/repo/dep/csrc/cd.c" "$D3E/repo/other/dep/csrc/cd.c" "$D3E/wt2/dep/csrc/cd.c" \
      "$D3E/nongit/dep/csrc/cd.c" "$D3E/nongit/other/csrc/cd.c" "$D3E/dbg_d1/dep/csrc/cd.c" "$D3E/dbg_d2/dep/csrc/cd.c"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_a" "$D3E/repo/a" >/dev/null 2>"$D3E/a.trace" || fail "3e app1 build"
    OUT_3E="$("$D3E/bin_a")" || fail "3e app1 run"
    [ "$OUT_3E" = 41 ] || fail "3e app1 output: got '$OUT_3E'"
    [ "$(count_cc_3e "$OL/log" "cd.c")" = 1 ] || fail "3e app1 must compile cd.c once"
    if grep -q 'local:' "$D3E/a.trace"; then fail "3e app1 must be cacheable: $(cat "$D3E/a.trace")"; fi
    KEY_CD_A="$(cas_key_for_3e "$D3E/a.trace" "cd.c")" || fail "3e app1 key missing"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_xy" "$D3E/repo/x/y" >/dev/null 2>"$D3E/xy.trace" || fail "3e app2 build"
    OUT_3E="$("$D3E/bin_xy")" || fail "3e app2 run"
    [ "$OUT_3E" = 41 ] || fail "3e app2 output: got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*cd\.c HIT ' "$D3E/xy.trace" || fail "3e app2 must HIT cd.c across directory depth: $(cat "$D3E/xy.trace")"
    [ "$(count_cc_3e "$OL/log" "cd.c")" = 0 ] || fail "3e app2 must not recompile cd.c"
    KEY_CD_XY="$(cas_key_for_3e "$D3E/xy.trace" "cd.c")" || fail "3e app2 key missing"
    [ "$KEY_CD_XY" = "$KEY_CD_A" ] || fail "3e app2 key $KEY_CD_XY != app1 key $KEY_CD_A"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_wt2" "$D3E/wt2/x/y" >/dev/null 2>"$D3E/wt2.trace" || fail "3e wt2 app2 build"
    OUT_3E="$("$D3E/bin_wt2")" || fail "3e wt2 app2 run"
    [ "$OUT_3E" = 41 ] || fail "3e wt2 app2 output: got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*cd\.c HIT ' "$D3E/wt2.trace" || fail "3e wt2 app2 must HIT cd.c across linked worktree and depth: $(cat "$D3E/wt2.trace")"
    [ "$(count_cc_3e "$OL/log" "cd.c")" = 0 ] || fail "3e wt2 app2 must not recompile cd.c"
    KEY_CD_WT2="$(cas_key_for_3e "$D3E/wt2.trace" "cd.c")" || fail "3e wt2 key missing"
    [ "$KEY_CD_WT2" = "$KEY_CD_A" ] || fail "3e wt2 key $KEY_CD_WT2 != app1 key $KEY_CD_A"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build --release -o "$D3E/bin_dep_rel" "$D3E/repo/dep" >/dev/null 2>"$D3E/dep_rel.trace" || fail "3e dep release build"
    OUT_3E="$("$D3E/bin_dep_rel")" || fail "3e dep release run"
    [ "$OUT_3E" = 41 ] || fail "3e dep release output: got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*cd\.c HIT ' "$D3E/dep_rel.trace" || fail "3e dep --release must HIT cd.c: $(cat "$D3E/dep_rel.trace")"
    [ "$(count_cc_3e "$OL/log" "cd.c")" = 0 ] || fail "3e dep --release must not recompile cd.c"
    KEY_CD_DEP_REL="$(cas_key_for_3e "$D3E/dep_rel.trace" "cd.c")" || fail "3e dep release key missing"
    [ "$KEY_CD_DEP_REL" = "$KEY_CD_A" ] || fail "3e dep --release key $KEY_CD_DEP_REL != app1 key $KEY_CD_A"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" test --release "$D3E/repo/dep" >/dev/null 2>"$D3E/dep_test_rel.trace" || fail "3e dep test --release"
    grep -Eq '\[cas\] cstub=.*cd\.c HIT ' "$D3E/dep_test_rel.trace" || fail "3e dep test --release must HIT cd.c: $(cat "$D3E/dep_test_rel.trace")"
    [ "$(count_cc_3e "$OL/log" "cd.c")" = 0 ] || fail "3e dep test --release must not recompile cd.c"
    KEY_CD_DEP_TEST="$(cas_key_for_3e "$D3E/dep_test_rel.trace" "cd.c")" || fail "3e dep test key missing"
    [ "$KEY_CD_DEP_TEST" = "$KEY_CD_A" ] || fail "3e dep test --release key $KEY_CD_DEP_TEST != app1 key $KEY_CD_A"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" test --dev "$D3E/repo/a" >/dev/null 2>"$D3E/a_test.trace" || fail "3e app1 test --dev"
    grep -Eq '\[cas\] cstub=.*cd\.c HIT ' "$D3E/a_test.trace" || fail "3e app1 test --dev must HIT cd.c: $(cat "$D3E/a_test.trace")"
    [ "$(count_cc_3e "$OL/log" "cd.c")" = 0 ] || fail "3e app1 test --dev must not recompile cd.c"
    KEY_CD_A_TEST="$(cas_key_for_3e "$D3E/a_test.trace" "cd.c")" || fail "3e app1 test key missing"
    [ "$KEY_CD_A_TEST" = "$KEY_CD_A" ] || fail "3e app1 test --dev key $KEY_CD_A_TEST != app1 key $KEY_CD_A"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_other" "$D3E/repo/other/app" >/dev/null 2>"$D3E/other.trace" || fail "3e same-repo other dep build"
    OUT_3E="$("$D3E/bin_other")" || fail "3e same-repo other dep run"
    [ "$OUT_3E" = 41 ] || fail "3e same-repo other dep output: got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*cd\.c MISS ' "$D3E/other.trace" || fail "3e same-repo different rel path must MISS"
    if grep -q 'local:' "$D3E/other.trace"; then fail "3e other dep must be cacheable: $(cat "$D3E/other.trace")"; fi
    KEY_CD_OTHER="$(cas_key_for_3e "$D3E/other.trace" "cd.c")" || fail "3e other key missing"
    [ "$KEY_CD_OTHER" != "$KEY_CD_A" ] || fail "3e same-repo different rel path must have distinct key"
    rm -f "$OL/log"
    PION_CACHE_DIR="$D3E/cas_ng" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_ng1" "$D3E/nongit/app" >/dev/null 2>"$D3E/ng1.trace" || fail "3e non-git dep build"
    KEY_NG1="$(cas_key_for_3e "$D3E/ng1.trace" "cd.c")" || fail "3e ng1 key missing"
    PION_CACHE_DIR="$D3E/cas_ng" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_ng2" "$D3E/nongit/other_app" >/dev/null 2>"$D3E/ng2.trace" || fail "3e non-git other build"
    grep -Eq '\[cas\] cstub=.*cd\.c MISS ' "$D3E/ng2.trace" || fail "3e non-git distinct dirs with same declared name must MISS"
    KEY_NG2="$(cas_key_for_3e "$D3E/ng2.trace" "cd.c")" || fail "3e ng2 key missing"
    [ "$KEY_NG2" != "$KEY_NG1" ] || fail "3e non-git distinct dirs must have distinct keys"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_dbg1" "$D3E/dbg_d1/app" >/dev/null 2>"$D3E/dbg1.trace" || fail "3e dbg_d1 build"
    if grep -q 'local:' "$D3E/dbg1.trace"; then fail "3e dbg_d1 must be cacheable: $(cat "$D3E/dbg1.trace")"; fi
    KEY_DBG1="$(cas_key_for_3e "$D3E/dbg1.trace" "cd.c")" || fail "3e dbg_d1 key missing"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_dbg2" "$D3E/dbg_d2/app" >/dev/null 2>"$D3E/dbg2.trace" || fail "3e dbg_d2 build"
    OUT_3E="$("$D3E/bin_dbg2")" || fail "3e dbg_d2 run"
    [ "$OUT_3E" = 41 ] || fail "3e dbg_d2 output: got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*cd\.c MISS ' "$D3E/dbg2.trace" || fail "3e same-named -g dep at different path must MISS"
    if grep -q 'local:' "$D3E/dbg2.trace"; then fail "3e dbg_d2 must be cacheable: $(cat "$D3E/dbg2.trace")"; fi
    KEY_DBG2="$(cas_key_for_3e "$D3E/dbg2.trace" "cd.c")" || fail "3e dbg_d2 key missing"
    [ "$KEY_DBG2" != "$KEY_DBG1" ] || fail "3e same-named -g dep at different path must have distinct key"
    # Cold `pionc test --jobs 1` workspace with two distinct same-named `dep` packages.
    for side in a b; do
      if [ "$side" = a ]; then s_num=11; else s_num=22; fi
      printf '[package]\nname = "dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/stub.c"]\n' > "$D3E/ws_cold/dep_$side/pion.toml"
      printf '#include "value.h"\nint get_number(void) { return NUM; }\n' > "$D3E/ws_cold/dep_$side/csrc/stub.c"
      printf '#define NUM %s\n' "$s_num" > "$D3E/ws_cold/dep_$side/csrc/value.h"
      printf 'extern "C" fn get_number() -> Int\npub fn get() -> Int { unsafe { get_number() } }\n' > "$D3E/ws_cold/dep_$side/src/lib.pion"
      printf '[package]\nname = "app_%s"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep_%s" }\n' "$side" "$side" > "$D3E/ws_cold/app_$side/pion.toml"
      printf 'import "dep"\ntest "check_%s" { assert(dep::get() == %s, "expected %s") }\n' "$side" "$s_num" "$s_num" > "$D3E/ws_cold/app_$side/src/main_test.pion"
      TZ=UTC touch -t 202001010000 "$D3E/ws_cold/dep_$side/csrc/stub.c" "$D3E/ws_cold/dep_$side/csrc/value.h"
    done
    printf '[workspace]\nmembers = ["app_a", "app_b"]\n' > "$D3E/ws_cold/pion.toml"
    rm -f "$OL/log"
    PION_CACHE_DIR="$D3E/cas_ws_cold" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" test --jobs 1 "$D3E/ws_cold" >/dev/null 2>"$D3E/ws_cold.trace" || fail "3e cold workspace same-named deps test: $(cat "$D3E/ws_cold.trace")"
    [ "$(count_cc_3e "$OL/log" "stub.c")" = 2 ] || fail "3e cold workspace must compile both dep_a and dep_b stub.c"
    if grep -q 'local:' "$D3E/ws_cold.trace"; then fail "3e cold workspace must be cacheable: $(cat "$D3E/ws_cold.trace")"; fi
    # `-idirafter` split and joined forms: cache HIT, -I / -isystem / system order, and header edit MISS.
    printf '#define PICK_VAL 10\n' > "$D3E/ia_after/pick.h"
    printf '#define AFTER_VAL 5\n' > "$D3E/ia_after/only_after.h"
    printf '#define SYS_PICK 999\n' > "$D3E/ia_after/sys_pick.h"
    printf '#error idirafter_beat_system\n' > "$D3E/ia_after/errno.h"
    printf '#define SYS_PICK 3\n' > "$D3E/ia_sys/sys_pick.h"
    for ik in ia_split ia_join; do
      cat > "$D3E/$ik/csrc/ia.c" <<'CEOF'
#include <errno.h>
#include "pick.h"
#include "only_after.h"
#include "sys_pick.h"
int ia_val(void) { return PICK_VAL + AFTER_VAL + SYS_PICK; }
CEOF
      printf 'extern "C" fn ia_val() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { ia_val() }.to_string()) }\n' > "$D3E/$ik/src/main.pion"
      TZ=UTC touch -t 202001010000 "$D3E/$ik/csrc/ia.c"
    done
    printf '[package]\nname = "ia_split"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/ia.c"]\ncc_flags = ["-I%s/ia_inc", "-isystem", "%s/ia_sys", "-idirafter", "%s/ia_after"]\n' "$D3E" "$D3E" "$D3E" > "$D3E/ia_split/pion.toml"
    printf '[package]\nname = "ia_join"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/ia.c"]\ncc_flags = ["-I%s/ia_inc", "-isystem", "%s/ia_sys", "-idirafter%s/ia_after"]\n' "$D3E" "$D3E" "$D3E" > "$D3E/ia_join/pion.toml"
    TZ=UTC touch -t 202001010000 "$D3E/ia_after/pick.h" "$D3E/ia_after/only_after.h" "$D3E/ia_after/sys_pick.h" "$D3E/ia_after/errno.h" "$D3E/ia_sys/sys_pick.h" "$D3E/ia_after" "$D3E/ia_sys" "$D3E/ia_inc"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/ia_s1" "$D3E/ia_split" >/dev/null 2>"$D3E/ia_s1.trace" || fail "3e ia_split cold build"
    OUT_3E="$("$D3E/ia_s1")" || fail "3e ia_s1 run"
    [ "$OUT_3E" = 18 ] || fail "3e ia_split cold output: expected 18, got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*ia\.c MISS ' "$D3E/ia_s1.trace" || fail "3e ia_split cold must MISS"
    if grep -q 'hidden_input=' "$D3E/ia_s1.trace"; then
      fail "3e ia_split must not disable caching: $(cat "$D3E/ia_s1.trace")"
    fi
    KEY_IA_S1="$(cas_key_for_3e "$D3E/ia_s1.trace" "ia.c")" || fail "3e ia_split cold key missing"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/ia_s2" "$D3E/ia_split" >/dev/null 2>"$D3E/ia_s2.trace" || fail "3e ia_split warm build"
    OUT_3E="$("$D3E/ia_s2")" || fail "3e ia_s2 run"
    [ "$OUT_3E" = 18 ] || fail "3e ia_split warm output: got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*ia\.c HIT ' "$D3E/ia_s2.trace" || fail "3e ia_split warm must HIT: $(cat "$D3E/ia_s2.trace")"
    [ "$(count_cc_3e "$OL/log" "ia.c")" = 0 ] || fail "3e ia_split warm must not recompile ia.c"
    KEY_IA_S2="$(cas_key_for_3e "$D3E/ia_s2.trace" "ia.c")" || fail "3e ia_split warm key missing"
    [ "$KEY_IA_S2" = "$KEY_IA_S1" ] || fail "3e ia_split warm key mismatch"
    printf '#define PICK_VAL 20\n' > "$D3E/ia_inc/pick.h"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/ia_s3" "$D3E/ia_split" >/dev/null 2>"$D3E/ia_s3.trace" || fail "3e ia_split -I shadow build"
    OUT_3E="$("$D3E/ia_s3")" || fail "3e ia_s3 run"
    [ "$OUT_3E" = 28 ] || fail "3e ia_split -I must shadow -idirafter: expected 28, got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*ia\.c MISS ' "$D3E/ia_s3.trace" || fail "3e ia_split -I shadow must MISS"
    printf '#define AFTER_VAL 8\n' > "$D3E/ia_after/only_after.h"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/ia_s4" "$D3E/ia_split" >/dev/null 2>"$D3E/ia_s4.trace" || fail "3e ia_split header edit build"
    OUT_3E="$("$D3E/ia_s4")" || fail "3e ia_s4 run"
    [ "$OUT_3E" = 31 ] || fail "3e ia_split header edit output: expected 31, got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*ia\.c MISS ' "$D3E/ia_s4.trace" || fail "3e ia_split header edit must MISS"
    TZ=UTC touch -t 202001010000 "$D3E/ia_after/only_after.h" "$D3E/ia_inc/pick.h" "$D3E/ia_after" "$D3E/ia_inc"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/ia_j1" "$D3E/ia_join" >/dev/null 2>"$D3E/ia_j1.trace" || fail "3e ia_join cold build"
    OUT_3E="$("$D3E/ia_j1")" || fail "3e ia_j1 run"
    [ "$OUT_3E" = 31 ] || fail "3e ia_join cold output: expected 31, got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*ia\.c MISS ' "$D3E/ia_j1.trace" || fail "3e ia_join cold must MISS"
    if grep -q 'hidden_input=' "$D3E/ia_j1.trace"; then
      fail "3e ia_join must not disable caching: $(cat "$D3E/ia_j1.trace")"
    fi
    KEY_IA_J1="$(cas_key_for_3e "$D3E/ia_j1.trace" "ia.c")" || fail "3e ia_join cold key missing"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/ia_j2" "$D3E/ia_join" >/dev/null 2>"$D3E/ia_j2.trace" || fail "3e ia_join warm build"
    OUT_3E="$("$D3E/ia_j2")" || fail "3e ia_j2 run"
    [ "$OUT_3E" = 31 ] || fail "3e ia_join warm output: got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*ia\.c HIT ' "$D3E/ia_j2.trace" || fail "3e ia_join warm must HIT: $(cat "$D3E/ia_j2.trace")"
    [ "$(count_cc_3e "$OL/log" "ia.c")" = 0 ] || fail "3e ia_join warm must not recompile ia.c"
    KEY_IA_J2="$(cas_key_for_3e "$D3E/ia_j2.trace" "ia.c")" || fail "3e ia_join warm key missing"
    [ "$KEY_IA_J2" = "$KEY_IA_J1" ] || fail "3e ia_join warm key mismatch"
    printf '#define AFTER_VAL 9\n' > "$D3E/ia_after/only_after.h"
    rm -f "$OL/log"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/ia_j3" "$D3E/ia_join" >/dev/null 2>"$D3E/ia_j3.trace" || fail "3e ia_join header edit build"
    OUT_3E="$("$D3E/ia_j3")" || fail "3e ia_join header edit output: got '$OUT_3E'"
    [ "$OUT_3E" = 32 ] || fail "3e ia_join header edit output: expected 32, got '$OUT_3E'"
    grep -Eq '\[cas\] cstub=.*ia\.c MISS ' "$D3E/ia_j3.trace" || fail "3e ia_join header edit must MISS"
    # Relative `-idirafter` must bypass cache lookup and never mis-hit across cwds.
    printf '#define NUM 11\n' > "$D3E/rel_ia/A/after/rv.h"
    printf '#define NUM 22\n' > "$D3E/rel_ia/B/after/rv.h"
    printf '[package]\nname = "rel_ia"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/rv.c"]\ncc_flags = ["-idirafter", "after"]\n' > "$D3E/rel_ia/pkg/pion.toml"
    printf '#include <rv.h>\nint rv_val(void) { return NUM; }\n' > "$D3E/rel_ia/pkg/csrc/rv.c"
    printf 'extern "C" fn rv_val() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { rv_val() }.to_string()) }\n' > "$D3E/rel_ia/pkg/src/main.pion"
    TZ=UTC touch -t 202001010000 "$D3E/rel_ia/A/after/rv.h" "$D3E/rel_ia/B/after/rv.h" "$D3E/rel_ia/pkg/csrc/rv.c"
    (cd "$D3E/rel_ia/A" && PION_CACHE_DIR="$D3E/cas_rel_ia" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/rel_ia_a" ../pkg) >/dev/null 2>"$D3E/rel_ia_a.trace" || fail "3e rel_ia A build"
    OUT_3E="$("$D3E/rel_ia_a")" || fail "3e rel_ia A run"
    [ "$OUT_3E" = 11 ] || fail "3e rel_ia A output: expected 11, got '$OUT_3E'"
    grep -q 'local: hidden_input=flag -idirafter' "$D3E/rel_ia_a.trace" || fail "3e rel_ia A must be uncacheable: $(cat "$D3E/rel_ia_a.trace")"
    (cd "$D3E/rel_ia/B" && PION_CACHE_DIR="$D3E/cas_rel_ia" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/rel_ia_b" ../pkg) >/dev/null 2>"$D3E/rel_ia_b.trace" || fail "3e rel_ia B build"
    OUT_3E="$("$D3E/rel_ia_b")" || fail "3e rel_ia B run"
    [ "$OUT_3E" = 22 ] || fail "3e rel_ia B output: expected 22, got '$OUT_3E'"
    grep -q 'local: hidden_input=flag -idirafter' "$D3E/rel_ia_b.trace" || fail "3e rel_ia B must be uncacheable: $(cat "$D3E/rel_ia_b.trace")"
    # Environment overrides bypass warm cache HIT (COMPILER_PATH; plus CCC_OVERRIDE_OPTIONS with clang).
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build --release -o "$D3E/bin_env_warm" "$D3E/repo/dep" >/dev/null 2>"$D3E/env_warm.trace" || fail "3e dep release warm build"
    grep -Eq '\[cas\] cstub=.*cd\.c HIT ' "$D3E/env_warm.trace" || fail "3e dep release must HIT before COMPILER_PATH check: $(cat "$D3E/env_warm.trace")"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" COMPILER_PATH=/usr/bin "$PIONC" build --release -o "$D3E/bin_env_cp" "$D3E/repo/dep" >/dev/null 2>"$D3E/env_cp.trace" || fail "3e COMPILER_PATH build"
    grep -Eq '\[cas\] cstub=.*cd\.c MISS .*local: hidden_input=env COMPILER_PATH' "$D3E/env_cp.trace" || fail "3e COMPILER_PATH must bypass warm HIT: $(cat "$D3E/env_cp.trace")"
    if command -v clang >/dev/null 2>&1; then
      printf '#ifdef CHECK_3E\n#define NUM 22\n#else\n#define NUM 11\n#endif\n' > "$D3E/env_ov/hdr/ev.h"
      printf '[package]\nname = "env_ov"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/ev.c"]\ncc_flags = ["-idirafter", "%s/env_ov/hdr"]\n' "$D3E" > "$D3E/env_ov/pkg/pion.toml"
      printf '#include <ev.h>\nint ev_val(void) { return NUM; }\n' > "$D3E/env_ov/pkg/csrc/ev.c"
      printf 'extern "C" fn ev_val() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { ev_val() }.to_string()) }\n' > "$D3E/env_ov/pkg/src/main.pion"
      TZ=UTC touch -t 202001010000 "$D3E/env_ov/hdr/ev.h" "$D3E/env_ov/pkg/csrc/ev.c"
      PION_CACHE_DIR="$D3E/cas_env_clang" PION_CAS_TRACE=1 CC=clang "$PIONC" build -o "$D3E/env_ov1" "$D3E/env_ov/pkg" >/dev/null 2>"$D3E/env_ov1.trace" || fail "3e clang env cold build"
      OUT_3E="$("$D3E/env_ov1")" || fail "3e clang env cold run"
      [ "$OUT_3E" = 11 ] || fail "3e clang env cold output: expected 11, got '$OUT_3E'"
      if grep -q 'local:' "$D3E/env_ov1.trace"; then fail "3e clang env cold must be cacheable: $(cat "$D3E/env_ov1.trace")"; fi
      PION_CACHE_DIR="$D3E/cas_env_clang" PION_CAS_TRACE=1 CC=clang CCC_OVERRIDE_OPTIONS='#+-DCHECK_3E' "$PIONC" build -o "$D3E/env_ov2" "$D3E/env_ov/pkg" >/dev/null 2>"$D3E/env_ov2.trace" || fail "3e clang CCC_OVERRIDE_OPTIONS build"
      OUT_3E="$("$D3E/env_ov2")" || fail "3e clang CCC_OVERRIDE_OPTIONS run"
      [ "$OUT_3E" = 22 ] || fail "3e clang CCC_OVERRIDE_OPTIONS output: expected 22, got '$OUT_3E'"
      grep -q 'local: hidden_input=env CCC_OVERRIDE_OPTIONS' "$D3E/env_ov2.trace" || fail "3e CCC_OVERRIDE_OPTIONS must bypass HIT: $(cat "$D3E/env_ov2.trace")"
    fi
    # Trailing slash on `-ffile-prefix-map` keeps sibling `/dep_extras` untouched.
    printf 'static const char *sib_origin = __FILE__;\n' > "$D3E/sib/dep_extras/foreign.h"
    printf '[package]\nname = "sib"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/sib.c"]\ncc_flags = ["-I%s/sib/dep_extras"]\n' "$D3E" > "$D3E/sib/dep/pion.toml"
    printf '#include <foreign.h>\nint sib_val(void) { return (int)sib_origin[0]; }\n' > "$D3E/sib/dep/csrc/sib.c"
    printf 'extern "C" fn sib_val() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { sib_val() }.to_string()) }\n' > "$D3E/sib/dep/src/main.pion"
    TZ=UTC touch -t 202001010000 "$D3E/sib/dep_extras/foreign.h" "$D3E/sib/dep/csrc/sib.c"
    PION_CACHE_DIR="$CAS_3E" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_sib" "$D3E/sib/dep" >/dev/null 2>"$D3E/sib.trace" || fail "3e sibling prefix-map build"
    OUT_3E="$("$D3E/bin_sib")" || fail "3e sibling prefix-map run"
    [ "$OUT_3E" = 47 ] || fail "3e sibling prefix-map must keep /dep_extras untouched (expected 47, got '$OUT_3E')"
    # `__TIMESTAMP__` (literal and macro-pasted) depends on source mtime and must not be cached.
    for tk in t1 t2; do
      printf '[package]\nname = "ts"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/ts.c"]\n' > "$D3E/ts/$tk/pion.toml"
      printf "int ts_val(void) { return __TIMESTAMP__[23] - '0'; }\n" > "$D3E/ts/$tk/csrc/ts.c"
      printf 'extern "C" fn ts_val() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { ts_val() }.to_string()) }\n' > "$D3E/ts/$tk/src/main.pion"
    done
    TZ=UTC touch -t 202001010000 "$D3E/ts/t1/csrc/ts.c"
    TZ=UTC touch -t 202201010000 "$D3E/ts/t2/csrc/ts.c"
    TZ=UTC PION_CACHE_DIR="$D3E/cas_ts" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_ts1" "$D3E/ts/t1" >/dev/null 2>"$D3E/ts1.trace" || fail "3e timestamp t1 build"
    OUT_3E="$("$D3E/bin_ts1")" || fail "3e timestamp t1 run"
    [ "$OUT_3E" = 0 ] || fail "3e timestamp t1 output: expected 0, got '$OUT_3E'"
    grep -q 'local: hidden_input=timestamp' "$D3E/ts1.trace" || fail "3e timestamp t1 must be uncacheable: $(cat "$D3E/ts1.trace")"
    TZ=UTC PION_CACHE_DIR="$D3E/cas_ts" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_ts2" "$D3E/ts/t2" >/dev/null 2>"$D3E/ts2.trace" || fail "3e timestamp t2 build"
    OUT_3E="$("$D3E/bin_ts2")" || fail "3e timestamp t2 run"
    [ "$OUT_3E" = 2 ] || fail "3e timestamp t2 output: expected 2, got '$OUT_3E'"
    grep -q 'local: hidden_input=timestamp' "$D3E/ts2.trace" || fail "3e timestamp t2 must be uncacheable: $(cat "$D3E/ts2.trace")"
    for tk in p1 p2; do
      mkdir -p "$D3E/ts/$tk/csrc" "$D3E/ts/$tk/src"
      printf '[package]\nname = "tsp"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/tsp.c"]\n' > "$D3E/ts/$tk/pion.toml"
      printf "#define JOIN(a,b) a ## b\nint tsp_val(void) { return JOIN(__TIME,STAMP__)[23] - '0'; }\n" > "$D3E/ts/$tk/csrc/tsp.c"
      printf 'extern "C" fn tsp_val() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { tsp_val() }.to_string()) }\n' > "$D3E/ts/$tk/src/main.pion"
    done
    TZ=UTC touch -t 202001010000 "$D3E/ts/p1/csrc/tsp.c"
    TZ=UTC touch -t 202201010000 "$D3E/ts/p2/csrc/tsp.c"
    TZ=UTC PION_CACHE_DIR="$D3E/cas_tsp" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_tsp1" "$D3E/ts/p1" >/dev/null 2>"$D3E/tsp1.trace" || fail "3e pasted timestamp p1 build"
    OUT_3E="$("$D3E/bin_tsp1")" || fail "3e pasted timestamp p1 run"
    [ "$OUT_3E" = 0 ] || fail "3e pasted timestamp p1 output: expected 0, got '$OUT_3E'"
    grep -q 'local: hidden_input=timestamp' "$D3E/tsp1.trace" || fail "3e pasted timestamp p1 must be uncacheable: $(cat "$D3E/tsp1.trace")"
    TZ=UTC PION_CACHE_DIR="$D3E/cas_tsp" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/bin_tsp2" "$D3E/ts/p2" >/dev/null 2>"$D3E/tsp2.trace" || fail "3e pasted timestamp p2 build"
    OUT_3E="$("$D3E/bin_tsp2")" || fail "3e pasted timestamp p2 run"
    [ "$OUT_3E" = 2 ] || fail "3e pasted timestamp p2 output: expected 2, got '$OUT_3E'"
    grep -q 'local: hidden_input=timestamp' "$D3E/tsp2.trace" || fail "3e pasted timestamp p2 must be uncacheable: $(cat "$D3E/tsp2.trace")"
    # Cross-cwd relative `-I`, `-isystem`, and `CPATH` include cwd in the key and never mis-hit.
    mkdir -p "$D3E/rel_cwd/a/inc" "$D3E/rel_cwd/x/y/inc" "$D3E/rel_cwd/pkg_i/csrc" "$D3E/rel_cwd/pkg_i/src" \
      "$D3E/rel_cwd/pkg_sys/csrc" "$D3E/rel_cwd/pkg_sys/src" "$D3E/rel_cwd/pkg_cp/csrc" "$D3E/rel_cwd/pkg_cp/src"
    printf '#define NUM 11\n' > "$D3E/rel_cwd/a/inc/rw.h"
    printf '#define NUM 22\n' > "$D3E/rel_cwd/x/y/inc/rw.h"
    TZ=UTC touch -t 202001010000 "$D3E/rel_cwd/a/inc/rw.h" "$D3E/rel_cwd/x/y/inc/rw.h"
    for rk in pkg_i pkg_sys pkg_cp; do
      printf '#include <rw.h>\nint rw_val(void) { return NUM; }\n' > "$D3E/rel_cwd/$rk/csrc/rw.c"
      printf 'extern "C" fn rw_val() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { rw_val() }.to_string()) }\n' > "$D3E/rel_cwd/$rk/src/main.pion"
      TZ=UTC touch -t 202001010000 "$D3E/rel_cwd/$rk/csrc/rw.c"
    done
    printf '[package]\nname = "rw_i"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/rw.c"]\ncc_flags = ["-I", "inc"]\n' > "$D3E/rel_cwd/pkg_i/pion.toml"
    printf '[package]\nname = "rw_sys"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/rw.c"]\ncc_flags = ["-isystem", "inc"]\n' > "$D3E/rel_cwd/pkg_sys/pion.toml"
    printf '[package]\nname = "rw_cp"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/rw.c"]\n' > "$D3E/rel_cwd/pkg_cp/pion.toml"
    for rk in pkg_i pkg_sys pkg_cp; do
      if [ "$rk" = pkg_cp ]; then
        (cd "$D3E/rel_cwd/a" && PION_CACHE_DIR="$D3E/cas_rw_$rk" PION_CAS_TRACE=1 CPATH=inc CC="$OL/drv/cc" "$PIONC" build -o "$D3E/rw_${rk}_a" "../$rk") >/dev/null 2>"$D3E/rw_${rk}_a.trace" || fail "3e $rk a build"
        (cd "$D3E/rel_cwd/x/y" && PION_CACHE_DIR="$D3E/cas_rw_$rk" PION_CAS_TRACE=1 CPATH=inc CC="$OL/drv/cc" "$PIONC" build -o "$D3E/rw_${rk}_xy" "../../$rk") >/dev/null 2>"$D3E/rw_${rk}_xy.trace" || fail "3e $rk xy build"
      else
        (cd "$D3E/rel_cwd/a" && PION_CACHE_DIR="$D3E/cas_rw_$rk" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/rw_${rk}_a" "../$rk") >/dev/null 2>"$D3E/rw_${rk}_a.trace" || fail "3e $rk a build"
        (cd "$D3E/rel_cwd/x/y" && PION_CACHE_DIR="$D3E/cas_rw_$rk" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/rw_${rk}_xy" "../../$rk") >/dev/null 2>"$D3E/rw_${rk}_xy.trace" || fail "3e $rk xy build"
      fi
      OUT_3E="$("$D3E/rw_${rk}_a")" || fail "3e $rk a run"
      [ "$OUT_3E" = 11 ] || fail "3e $rk a output: expected 11, got '$OUT_3E'"
      OUT_3E="$("$D3E/rw_${rk}_xy")" || fail "3e $rk xy run"
      [ "$OUT_3E" = 22 ] || fail "3e $rk xy output: expected 22, got '$OUT_3E'"
      grep -Eq '\[cas\] cstub=.*rw\.c MISS ' "$D3E/rw_${rk}_xy.trace" || fail "3e $rk cross-cwd must MISS: $(cat "$D3E/rw_${rk}_xy.trace")"
    done
    # `CC="... -g"` retains absolute key and separates cwds (both roots MISS).
    (cd "$D3E/repo/a" && PION_CACHE_DIR="$D3E/cas_cc_g" PION_CAS_TRACE=1 CC="$OL/drv/cc -g" "$PIONC" build -o "$D3E/ccg_a" .) >/dev/null 2>"$D3E/ccg_a.trace" || fail "3e CC=-g a build"
    (cd "$D3E/repo/x/y" && PION_CACHE_DIR="$D3E/cas_cc_g" PION_CAS_TRACE=1 CC="$OL/drv/cc -g" "$PIONC" build -o "$D3E/ccg_xy" .) >/dev/null 2>"$D3E/ccg_xy.trace" || fail "3e CC=-g xy build"
    grep -Eq '\[cas\] cstub=.*cd\.c MISS ' "$D3E/ccg_xy.trace" || fail "3e CC=-g across cwds must MISS: $(cat "$D3E/ccg_xy.trace")"
    KEY_CCG_A="$(cas_key_for_3e "$D3E/ccg_a.trace" "cd.c")" || fail "3e CC=-g a key missing"
    KEY_CCG_XY="$(cas_key_for_3e "$D3E/ccg_xy.trace" "cd.c")" || fail "3e CC=-g xy key missing"
    [ "$KEY_CCG_A" != "$KEY_CCG_XY" ] || fail "3e CC=-g across cwds must have distinct keys"
    # `#pragma once` copy/symlink/hardlink header aliases: refuse caching & block reverse mis-hits
    # while ordinary distinct `#pragma once` headers stay cached across depths.
    for al_mode in sym_diff hard_diff sym_rev hard_rev copy_diff copy_rev sym_equal hard_equal; do
      mkdir -p "$D3E/alias/$al_mode/p1/csrc" "$D3E/alias/$al_mode/p1/src" \
        "$D3E/alias/$al_mode/p2/csrc" "$D3E/alias/$al_mode/p2/src"
      for ap in p1 p2; do
        printf '[package]\nname = "al"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/al.c"]\n' > "$D3E/alias/$al_mode/$ap/pion.toml"
        printf '#include "a.h"\n#include "b.h"\nint al_val(void) { return ACC; }\n' > "$D3E/alias/$al_mode/$ap/csrc/al.c"
        printf 'extern "C" fn al_val() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { al_val() }.to_string()) }\n' > "$D3E/alias/$al_mode/$ap/src/main.pion"
        printf '#pragma once\n#ifdef ACC\n#undef ACC\n#define ACC 22\n#else\n#define ACC 11\n#endif\n' > "$D3E/alias/$al_mode/$ap/csrc/a.h"
      done
      AL_T1=202001010000; AL_T2=202001010000
      case "$al_mode" in
        sym_diff)
          ln -s "$D3E/alias/$al_mode/p1/csrc/a.h" "$D3E/alias/$al_mode/p1/csrc/b.h"
          cp "$D3E/alias/$al_mode/p2/csrc/a.h" "$D3E/alias/$al_mode/p2/csrc/b.h"
          printf '/* indep */\n' >> "$D3E/alias/$al_mode/p2/csrc/b.h"
          AL_E1=11; AL_E2=22
          ;;
        hard_diff)
          ln "$D3E/alias/$al_mode/p1/csrc/a.h" "$D3E/alias/$al_mode/p1/csrc/b.h"
          cp "$D3E/alias/$al_mode/p2/csrc/a.h" "$D3E/alias/$al_mode/p2/csrc/b.h"
          printf '/* indep */\n' >> "$D3E/alias/$al_mode/p2/csrc/b.h"
          AL_E1=11; AL_E2=22
          ;;
        sym_rev)
          cp "$D3E/alias/$al_mode/p1/csrc/a.h" "$D3E/alias/$al_mode/p1/csrc/b.h"
          printf '/* indep */\n' >> "$D3E/alias/$al_mode/p1/csrc/b.h"
          ln -s "$D3E/alias/$al_mode/p2/csrc/a.h" "$D3E/alias/$al_mode/p2/csrc/b.h"
          AL_E1=22; AL_E2=11
          ;;
        hard_rev)
          cp "$D3E/alias/$al_mode/p1/csrc/a.h" "$D3E/alias/$al_mode/p1/csrc/b.h"
          printf '/* indep */\n' >> "$D3E/alias/$al_mode/p1/csrc/b.h"
          ln "$D3E/alias/$al_mode/p2/csrc/a.h" "$D3E/alias/$al_mode/p2/csrc/b.h"
          AL_E1=22; AL_E2=11
          ;;
        copy_diff)
          cp "$D3E/alias/$al_mode/p1/csrc/a.h" "$D3E/alias/$al_mode/p1/csrc/b.h"
          cp "$D3E/alias/$al_mode/p2/csrc/a.h" "$D3E/alias/$al_mode/p2/csrc/b.h"
          AL_T2=202001010001
          AL_E1=cold; AL_E2=22
          ;;
        copy_rev)
          cp "$D3E/alias/$al_mode/p1/csrc/a.h" "$D3E/alias/$al_mode/p1/csrc/b.h"
          cp "$D3E/alias/$al_mode/p2/csrc/a.h" "$D3E/alias/$al_mode/p2/csrc/b.h"
          AL_T1=202001010001
          AL_E1=22; AL_E2=cold
          ;;
        sym_equal)
          ln -s "$D3E/alias/$al_mode/p1/csrc/a.h" "$D3E/alias/$al_mode/p1/csrc/b.h"
          cp "$D3E/alias/$al_mode/p2/csrc/a.h" "$D3E/alias/$al_mode/p2/csrc/b.h"
          AL_T2=202001010001
          AL_E1=11; AL_E2=22
          ;;
        hard_equal)
          ln "$D3E/alias/$al_mode/p1/csrc/a.h" "$D3E/alias/$al_mode/p1/csrc/b.h"
          cp "$D3E/alias/$al_mode/p2/csrc/a.h" "$D3E/alias/$al_mode/p2/csrc/b.h"
          AL_T2=202001010001
          AL_E1=11; AL_E2=22
          ;;
      esac
      TZ=UTC touch -t 202001010000 "$D3E/alias/$al_mode/p1/csrc/al.c" "$D3E/alias/$al_mode/p1/csrc/a.h" \
        "$D3E/alias/$al_mode/p2/csrc/al.c" "$D3E/alias/$al_mode/p2/csrc/a.h"
      if [ ! -L "$D3E/alias/$al_mode/p1/csrc/b.h" ]; then TZ=UTC touch -t "$AL_T1" "$D3E/alias/$al_mode/p1/csrc/b.h"; fi
      if [ ! -L "$D3E/alias/$al_mode/p2/csrc/b.h" ]; then TZ=UTC touch -t "$AL_T2" "$D3E/alias/$al_mode/p2/csrc/b.h"; fi
      PION_CACHE_DIR="$D3E/cas_al_$al_mode" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/al_${al_mode}_1" "$D3E/alias/$al_mode/p1" >/dev/null 2>"$D3E/al_${al_mode}_1.trace" || fail "3e alias $al_mode p1 build"
      OUT_3E="$("$D3E/al_${al_mode}_1")" || fail "3e alias $al_mode p1 run"
      if [ "$AL_E1" = cold ]; then
        PION_CACHE_DIR="$D3E/cas_al_${al_mode}_cold1" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/al_${al_mode}_c1" "$D3E/alias/$al_mode/p1" >/dev/null 2>&1 || fail "3e alias $al_mode cold p1 build"
        COLD_3E="$("$D3E/al_${al_mode}_c1")" || fail "3e alias $al_mode cold p1 run"
        [ "$OUT_3E" = "$COLD_3E" ] || fail "3e alias $al_mode p1 output: expected cold $COLD_3E, got '$OUT_3E'"
      else
        [ "$OUT_3E" = "$AL_E1" ] || fail "3e alias $al_mode p1 output: expected $AL_E1, got '$OUT_3E'"
      fi
      PION_CACHE_DIR="$D3E/cas_al_$al_mode" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/al_${al_mode}_2" "$D3E/alias/$al_mode/p2" >/dev/null 2>"$D3E/al_${al_mode}_2.trace" || fail "3e alias $al_mode p2 build"
      OUT_3E="$("$D3E/al_${al_mode}_2")" || fail "3e alias $al_mode p2 run"
      if [ "$AL_E2" = cold ]; then
        PION_CACHE_DIR="$D3E/cas_al_${al_mode}_cold2" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/al_${al_mode}_c2" "$D3E/alias/$al_mode/p2" >/dev/null 2>&1 || fail "3e alias $al_mode cold p2 build"
        COLD_3E="$("$D3E/al_${al_mode}_c2")" || fail "3e alias $al_mode cold p2 run"
        [ "$OUT_3E" = "$COLD_3E" ] || fail "3e alias $al_mode p2 output: expected cold $COLD_3E, got '$OUT_3E'"
      else
        [ "$OUT_3E" = "$AL_E2" ] || fail "3e alias $al_mode p2 output: expected $AL_E2, got '$OUT_3E'"
      fi
      case "$al_mode" in
        sym_diff|hard_diff)
          grep -q 'local: hidden_input=header_alias' "$D3E/al_${al_mode}_1.trace" || fail "3e alias $al_mode p1 must report header_alias: $(cat "$D3E/al_${al_mode}_1.trace")"
          grep -Eq '\[cas\] cstub=.*al\.c MISS ' "$D3E/al_${al_mode}_2.trace" || fail "3e alias $al_mode p2 must MISS: $(cat "$D3E/al_${al_mode}_2.trace")"
          if grep -q 'local:' "$D3E/al_${al_mode}_2.trace"; then fail "3e alias $al_mode p2 must stay cacheable: $(cat "$D3E/al_${al_mode}_2.trace")"; fi
          ;;
        sym_rev|hard_rev)
          grep -Eq '\[cas\] cstub=.*al\.c MISS ' "$D3E/al_${al_mode}_1.trace" || fail "3e alias $al_mode p1 must MISS: $(cat "$D3E/al_${al_mode}_1.trace")"
          if grep -q 'local:' "$D3E/al_${al_mode}_1.trace"; then fail "3e alias $al_mode p1 must stay cacheable: $(cat "$D3E/al_${al_mode}_1.trace")"; fi
          grep -q 'local: hidden_input=header_alias' "$D3E/al_${al_mode}_2.trace" || fail "3e alias $al_mode p2 must report header_alias: $(cat "$D3E/al_${al_mode}_2.trace")"
          ;;
        copy_diff|copy_rev|sym_equal|hard_equal)
          grep -q 'local: hidden_input=header_alias' "$D3E/al_${al_mode}_1.trace" || fail "3e alias $al_mode p1 must report header_alias: $(cat "$D3E/al_${al_mode}_1.trace")"
          grep -q 'local: hidden_input=header_alias' "$D3E/al_${al_mode}_2.trace" || fail "3e alias $al_mode p2 must report header_alias: $(cat "$D3E/al_${al_mode}_2.trace")"
          ;;
      esac
    done
    # Ordinary `#pragma once` header stays cached across consumer depths.
    mkdir -p "$D3E/once_ok/dep/csrc" "$D3E/once_ok/dep/src" "$D3E/once_ok/a/src" "$D3E/once_ok/x/y/src"
    printf '[package]\nname = "once_dep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/o.c"]\n' > "$D3E/once_ok/dep/pion.toml"
    printf '#pragma once\n#define ONCE_VAL 77\n' > "$D3E/once_ok/dep/csrc/once.h"
    printf '#include "once.h"\n#include "once.h"\nint once_get(void) { return ONCE_VAL; }\n' > "$D3E/once_ok/dep/csrc/o.c"
    printf 'extern "C" fn once_get() -> Int\npub fn get() -> Int { unsafe { once_get() } }\n' > "$D3E/once_ok/dep/src/lib.pion"
    printf '[package]\nname = "oa"\nversion = "0.1.0"\n\n[dependencies]\nonce_dep = { path = "../dep" }\n' > "$D3E/once_ok/a/pion.toml"
    printf '[package]\nname = "oy"\nversion = "0.1.0"\n\n[dependencies]\nonce_dep = { path = "../../dep" }\n' > "$D3E/once_ok/x/y/pion.toml"
    for op in a x/y; do
      printf 'import "once_dep"\nfn main(w : World) -> Unit { io_println(w, once_dep::get().to_string()) }\n' > "$D3E/once_ok/$op/src/main.pion"
    done
    TZ=UTC touch -t 202001010000 "$D3E/once_ok/dep/csrc/once.h" "$D3E/once_ok/dep/csrc/o.c"
    git -C "$D3E/once_ok" init -q
    git -C "$D3E/once_ok" add -A
    git -C "$D3E/once_ok" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false commit -q -m init
    PION_CACHE_DIR="$D3E/cas_once_ok" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/once_a" "$D3E/once_ok/a" >/dev/null 2>"$D3E/once_a.trace" || fail "3e once_ok a build"
    OUT_3E="$("$D3E/once_a")" || fail "3e once_ok a run"
    [ "$OUT_3E" = 77 ] || fail "3e once_ok a output: $OUT_3E"
    if grep -q 'local:' "$D3E/once_a.trace"; then fail "3e once_ok a must stay cacheable: $(cat "$D3E/once_a.trace")"; fi
    PION_CACHE_DIR="$D3E/cas_once_ok" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/once_y" "$D3E/once_ok/x/y" >/dev/null 2>"$D3E/once_y.trace" || fail "3e once_ok x/y build"
    OUT_3E="$("$D3E/once_y")" || fail "3e once_ok x/y run"
    [ "$OUT_3E" = 77 ] || fail "3e once_ok x/y output: $OUT_3E"
    grep -Eq '\[cas\] cstub=.*o\.c HIT ' "$D3E/once_y.trace" || fail "3e once_ok x/y must HIT: $(cat "$D3E/once_y.trace")"
    # Forced `-include`/`-imacros`, `#/**/include`, and `%:include` header-alias guards
    # even inside a shared git repository with linked worktrees.
    for h_mode in forced_include forced_imacros comment_inc digraph_inc; do
      mkdir -p "$D3E/hg/$h_mode/repo/csrc" "$D3E/hg/$h_mode/repo/src"
      printf '#pragma once\n#ifdef ACC\n#undef ACC\n#define ACC 22\n#else\n#define ACC 11\n#endif\n' > "$D3E/hg/$h_mode/repo/csrc/a.h"
      cp "$D3E/hg/$h_mode/repo/csrc/a.h" "$D3E/hg/$h_mode/repo/csrc/b.h"
      case "$h_mode" in
        forced_include)
          printf '[package]\nname = "hg"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/h.c"]\ncc_flags = ["-include", "%s/hg/%s/repo/csrc/b.h"]\n' "$D3E" "$h_mode" > "$D3E/hg/$h_mode/repo/pion.toml"
          printf '#include "a.h"\nint h_val(void) { return ACC; }\n' > "$D3E/hg/$h_mode/repo/csrc/h.c"
          ;;
        forced_imacros)
          printf '[package]\nname = "hg"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/h.c"]\ncc_flags = ["-imacros", "%s/hg/%s/repo/csrc/b.h"]\n' "$D3E" "$h_mode" > "$D3E/hg/$h_mode/repo/pion.toml"
          printf '#include "a.h"\nint h_val(void) { return ACC; }\n' > "$D3E/hg/$h_mode/repo/csrc/h.c"
          ;;
        comment_inc)
          printf '[package]\nname = "hg"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/h.c"]\n' > "$D3E/hg/$h_mode/repo/pion.toml"
          printf '#/**/include "a.h"\n#/**/include "b.h"\nint h_val(void) { return ACC; }\n' > "$D3E/hg/$h_mode/repo/csrc/h.c"
          ;;
        digraph_inc)
          printf '[package]\nname = "hg"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/h.c"]\n' > "$D3E/hg/$h_mode/repo/pion.toml"
          printf '%%:include "a.h"\n%%:include "b.h"\nint h_val(void) { return ACC; }\n' > "$D3E/hg/$h_mode/repo/csrc/h.c"
          ;;
      esac
      printf 'extern "C" fn h_val() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { h_val() }.to_string()) }\n' > "$D3E/hg/$h_mode/repo/src/main.pion"
      TZ=UTC touch -t 202001010000 "$D3E/hg/$h_mode/repo/csrc/a.h" "$D3E/hg/$h_mode/repo/csrc/b.h" "$D3E/hg/$h_mode/repo/csrc/h.c"
      PION_CACHE_DIR="$D3E/cas_hg_$h_mode" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/hg_$h_mode" "$D3E/hg/$h_mode/repo" >/dev/null 2>"$D3E/hg_$h_mode.trace" || fail "3e hg $h_mode build"
      grep -q 'local: hidden_input=header_alias' "$D3E/hg_$h_mode.trace" || fail "3e hg $h_mode must report header_alias: $(cat "$D3E/hg_$h_mode.trace")"
    done
    # P1-1: fixed absolute paths into worktree A via CC, CPATH, -include,
    # literal #include, and __has_include must not cross-hit between A and B.
    mkdir -p "$D3E/p11/a/dep/csrc" "$D3E/p11/a/dep/inc" "$D3E/p11/a/dep/src"
    printf '#define VAL 11\nstatic inline int f_abs(void) { return __FILE__[0] == 47; }\n' > "$D3E/p11/a/dep/inc/fixed.h"
    printf '#include "fixed.h"\nint p11_v(void) { return f_abs() ? 22 : 11; }\n' > "$D3E/p11/a/dep/csrc/s.c"
    printf 'extern "C" fn p11_v() -> Int\npub fn v() -> Int { unsafe { p11_v() } }\nfn main(w : World) -> Unit { io_println(w, v().to_string()) }\ntest "p11" { assert(v() == 11, "p11") }\n' > "$D3E/p11/a/dep/src/lib.pion"
    printf '[package]\nname = "p11d"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/s.c"]\n' > "$D3E/p11/a/dep/pion.toml"
    git -C "$D3E/p11/a" init -q
    git -C "$D3E/p11/a" add -A
    git -C "$D3E/p11/a" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false commit -q -m init
    git -C "$D3E/p11/a" worktree add -q --detach "$D3E/p11/b" HEAD
    # Case: CC extra -idirafter pointing into A/dep/inc (A -> B and B -> A).
    CAS_P11_CC="$D3E/cas_p11_cc"
    CC_P11="$OL/drv/cc -idirafter $D3E/p11/a/dep/inc"
    PION_CACHE_DIR="$CAS_P11_CC" CC="$CC_P11" "$PIONC" build -o "$D3E/p11_cc_a1" "$D3E/p11/a/dep" >/dev/null 2>&1 || fail "3e p11 cc a1"
    PION_CACHE_DIR="$CAS_P11_CC" CC="$CC_P11" "$PIONC" build -o "$D3E/p11_cc_b1" "$D3E/p11/b/dep" >/dev/null 2>&1 || fail "3e p11 cc b1"
    PION_CACHE_DIR="$CAS_P11_CC" CC="$CC_P11" "$PIONC" build -o "$D3E/p11_cc_a2" "$D3E/p11/a/dep" >/dev/null 2>&1 || fail "3e p11 cc a2"
    [ "$("$D3E/p11_cc_a1")" = 11 ] || fail "3e p11 cc a1 out"
    [ "$("$D3E/p11_cc_b1")" = 22 ] || fail "3e p11 cc b1 out"
    [ "$("$D3E/p11_cc_a2")" = 11 ] || fail "3e p11 cc a2 out"
    # Case: CPATH pointing into A/dep/inc.
    CAS_P11_CP="$D3E/cas_p11_cp"
    PION_CACHE_DIR="$CAS_P11_CP" CPATH="$D3E/p11/a/dep/inc" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p11_cp_a" "$D3E/p11/a/dep" >/dev/null 2>&1 || fail "3e p11 cpath a"
    PION_CACHE_DIR="$CAS_P11_CP" CPATH="$D3E/p11/a/dep/inc" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p11_cp_b" "$D3E/p11/b/dep" >/dev/null 2>&1 || fail "3e p11 cpath b"
    [ "$("$D3E/p11_cp_a")" = 11 ] || fail "3e p11 cpath a out"
    [ "$("$D3E/p11_cp_b")" = 22 ] || fail "3e p11 cpath b out"
    # Case: -include pointing into A/dep/inc/fixed.h + test --dev --jobs 1.
    printf '[package]\nname = "p11i"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/s.c"]\ncc_flags = ["-include", "%s/p11/a/dep/inc/fixed.h"]\n' "$D3E" > "$D3E/p11/a/dep/pion.toml"
    cp "$D3E/p11/a/dep/pion.toml" "$D3E/p11/b/dep/pion.toml"
    printf 'int p11_v(void) { return f_abs() ? 22 : 11; }\n' > "$D3E/p11/a/dep/csrc/s.c"
    cp "$D3E/p11/a/dep/csrc/s.c" "$D3E/p11/b/dep/csrc/s.c"
    CAS_P11_INC="$D3E/cas_p11_inc"
    PION_CACHE_DIR="$CAS_P11_INC" CC="$OL/drv/cc" "$PIONC" test --dev --jobs 1 "$D3E/p11/a/dep" >/dev/null 2>&1 || fail "3e p11 -include test a must pass"
    if PION_CACHE_DIR="$CAS_P11_INC" CC="$OL/drv/cc" "$PIONC" test --dev --jobs 1 "$D3E/p11/b/dep" >/dev/null 2>&1; then
      fail "3e p11 -include test b must fail (no false pass from A)"
    fi
    # Case: literal #include "/A/..." + __has_include("/A/...") absent -> create.
    printf '[package]\nname = "p11l"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/s.c"]\n' > "$D3E/p11/a/dep/pion.toml"
    cp "$D3E/p11/a/dep/pion.toml" "$D3E/p11/b/dep/pion.toml"
    printf '#include "%s/p11/a/dep/inc/fixed.h"\n#if __has_include("%s/p11/a/dep/inc/later.h")\nint p11_v(void) { return 33; }\n#else\nint p11_v(void) { return f_abs() ? 22 : 11; }\n#endif\n' "$D3E" "$D3E" > "$D3E/p11/a/dep/csrc/s.c"
    cp "$D3E/p11/a/dep/csrc/s.c" "$D3E/p11/b/dep/csrc/s.c"
    CAS_P11_LIT="$D3E/cas_p11_lit"
    PION_CACHE_DIR="$CAS_P11_LIT" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p11_lit_a" "$D3E/p11/a/dep" >/dev/null 2>&1 || fail "3e p11 lit a"
    PION_CACHE_DIR="$CAS_P11_LIT" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p11_lit_b" "$D3E/p11/b/dep" >/dev/null 2>&1 || fail "3e p11 lit b"
    [ "$("$D3E/p11_lit_a")" = 11 ] || fail "3e p11 lit a out"
    [ "$("$D3E/p11_lit_b")" = 22 ] || fail "3e p11 lit b out"
    printf '#define LATER 1\n' > "$D3E/p11/a/dep/inc/later.h"
    PION_CACHE_DIR="$CAS_P11_LIT" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p11_lit_b2" "$D3E/p11/b/dep" >/dev/null 2>&1 || fail "3e p11 lit b2"
    [ "$("$D3E/p11_lit_b2")" = 33 ] || fail "3e p11 lit b2 out after later.h created"
    # P1-2: -idirafter dir symlink, file symlink, and -I/-idirafter dedup.
    mkdir -p "$D3E/p12/late" "$D3E/p12/third" "$D3E/p12/pkg/csrc" "$D3E/p12/pkg/src"
    printf '#define C_VAL 11\n' > "$D3E/p12/late/choice.h"
    printf '#define C_VAL 22\n' > "$D3E/p12/third/choice.h"
    ln -s "$D3E/p12/late" "$D3E/p12/early"
    printf '#include <choice.h>\nint p12_v(void) { return C_VAL; }\n' > "$D3E/p12/pkg/csrc/s.c"
    printf 'extern "C" fn p12_v() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { p12_v() }.to_string()) }\n' > "$D3E/p12/pkg/src/main.pion"
    printf '[package]\nname = "p12"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/s.c"]\ncc_flags = ["-idirafter", "%s/p12/early"]\n' "$D3E" > "$D3E/p12/pkg/pion.toml"
    PION_CACHE_DIR="$D3E/cas_p12_dir" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p12_d1" "$D3E/p12/pkg" >/dev/null 2>"$D3E/p12_d1.trace" || fail "3e p12 dir 1"
    [ "$("$D3E/p12_d1")" = 11 ] || fail "3e p12 dir 1 out"
    PION_CACHE_DIR="$D3E/cas_p12_dir" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p12_d2" "$D3E/p12/pkg" >/dev/null 2>"$D3E/p12_d2.trace" || fail "3e p12 dir 2"
    grep -Eq '\[cas\] cstub=.*s\.c HIT ' "$D3E/p12_d2.trace" || fail "3e p12 unchanged symlink dir must HIT"
    rm "$D3E/p12/early"
    ln -s "$D3E/p12/third" "$D3E/p12/early"
    PION_CACHE_DIR="$D3E/cas_p12_dir" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p12_d3" "$D3E/p12/pkg" >/dev/null 2>&1 || fail "3e p12 dir 3"
    [ "$("$D3E/p12_d3")" = 22 ] || fail "3e p12 retargeted symlink dir must produce 22"
    # File symlink early_f/choice.h -> late/choice.h -> third/choice.h.
    rm "$D3E/p12/early"
    mkdir -p "$D3E/p12/early_f"
    ln -s "$D3E/p12/late/choice.h" "$D3E/p12/early_f/choice.h"
    printf '[package]\nname = "p12"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/s.c"]\ncc_flags = ["-idirafter", "%s/p12/early_f"]\n' "$D3E" > "$D3E/p12/pkg/pion.toml"
    PION_CACHE_DIR="$D3E/cas_p12_f" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p12_f1" "$D3E/p12/pkg" >/dev/null 2>"$D3E/p12_f1.trace" || fail "3e p12 file 1"
    [ "$("$D3E/p12_f1")" = 11 ] || fail "3e p12 file 1 out"
    PION_CACHE_DIR="$D3E/cas_p12_f" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p12_f2" "$D3E/p12/pkg" >/dev/null 2>"$D3E/p12_f2.trace" || fail "3e p12 file 2"
    grep -Eq '\[cas\] cstub=.*s\.c HIT ' "$D3E/p12_f2.trace" || fail "3e p12 unchanged header symlink must HIT: $(cat "$D3E/p12_f2.trace")"
    rm "$D3E/p12/early_f/choice.h"
    ln -s "$D3E/p12/third/choice.h" "$D3E/p12/early_f/choice.h"
    PION_CACHE_DIR="$D3E/cas_p12_f" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p12_f3" "$D3E/p12/pkg" >/dev/null 2>&1 || fail "3e p12 file 3"
    [ "$("$D3E/p12_f3")" = 22 ] || fail "3e p12 retargeted header symlink must produce 22"
    # -I early -idirafter late dedup.
    ln -s "$D3E/p12/late" "$D3E/p12/early"
    printf '[package]\nname = "p12"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/s.c"]\ncc_flags = ["-I", "%s/p12/early", "-idirafter", "%s/p12/late"]\n' "$D3E" "$D3E" > "$D3E/p12/pkg/pion.toml"
    PION_CACHE_DIR="$D3E/cas_p12_dup" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p12_dup1" "$D3E/p12/pkg" >/dev/null 2>&1 || fail "3e p12 dup 1"
    [ "$("$D3E/p12_dup1")" = 11 ] || fail "3e p12 dup 1 out"
    rm "$D3E/p12/early"
    ln -s "$D3E/p12/third" "$D3E/p12/early"
    PION_CACHE_DIR="$D3E/cas_p12_dup" CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p12_dup2" "$D3E/p12/pkg" >/dev/null 2>&1 || fail "3e p12 dup 2"
    [ "$("$D3E/p12_dup2")" = 22 ] || fail "3e p12 dup 2 out"
    # P1-3: -std=c11 ??=include, ??=import, and non-nested #/* one /* two */include.
    for p13_m in tri_inc tri_imp nested_cmt; do
      mkdir -p "$D3E/p13/$p13_m/csrc" "$D3E/p13/$p13_m/src" "$D3E/p13/$p13_m/abs"
      printf '#pragma once\n#ifdef ACC\n#undef ACC\n#define ACC 22\n#else\n#define ACC 11\n#endif\n' > "$D3E/p13/$p13_m/csrc/a.h"
      ln "$D3E/p13/$p13_m/csrc/a.h" "$D3E/p13/$p13_m/csrc/b.h"
      case "$p13_m" in
        tri_inc) printf '??=include "a.h"\n??=include "b.h"\nint p13_v(void) { return ACC; }\n' > "$D3E/p13/$p13_m/csrc/s.c" ;;
        tri_imp) printf '??=import "a.h"\n??=import "b.h"\nint p13_v(void) { return ACC; }\n' > "$D3E/p13/$p13_m/csrc/s.c" ;;
        nested_cmt) printf '#/* one /* two */include "a.h"\n#/* one /* two */include "b.h"\nint p13_v(void) { return ACC; }\n' > "$D3E/p13/$p13_m/csrc/s.c" ;;
      esac
      printf '[package]\nname = "p13"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/s.c"]\ncc_flags = ["-std=c11", "-idirafter", "%s/p13/%s/abs"]\n' "$D3E" "$p13_m" > "$D3E/p13/$p13_m/pion.toml"
      printf 'extern "C" fn p13_v() -> Int\nfn main(w : World) -> Unit { io_println(w, unsafe { p13_v() }.to_string()) }\n' > "$D3E/p13/$p13_m/src/main.pion"
      PION_CACHE_DIR="$D3E/cas_p13_$p13_m" PION_CAS_TRACE=1 CC="$OL/drv/cc" "$PIONC" build -o "$D3E/p13_${p13_m}_1" "$D3E/p13/$p13_m" >/dev/null 2>"$D3E/p13_${p13_m}_1.trace" || fail "3e p13 $p13_m 1"
      case "$p13_m" in
        tri_inc|tri_imp) grep -q 'local: hidden_input=directive' "$D3E/p13_${p13_m}_1.trace" || fail "3e p13 $p13_m must report directive: $(cat "$D3E/p13_${p13_m}_1.trace")" ;;
        nested_cmt) grep -q 'local: hidden_input=header_alias' "$D3E/p13_${p13_m}_1.trace" || fail "3e p13 $p13_m must report header_alias: $(cat "$D3E/p13_${p13_m}_1.trace")" ;;
      esac
    done
    echo "[PASS] cross-depth cstub CAS reuse, cold workspace isolation, -idirafter (abs/rel/order/edit/symlink/dedup), rel -I/-isystem/CPATH cwd key, CC=-g, fixed abs paths (A<->B), env override, prefix-map boundary, __TIMESTAMP__ (literal & pasted), ??= trigraphs, non-nested comments, and header aliases"
    # Android ELF targets keep per-function and per-data sections in their
    # resolved runtime C flags (even though they take the legacy fallback in
    # drv_rt_resolve_cflags); Apple targets do not.
    for at in android_arm64 android_x64; do
      ADJ="$(CC="$OL/drv/cc" "$PIONC" doctor --target "$at" --json)"
      printf '%s' "$ADJ" | python3 -S -c '
import json, sys
t = json.load(sys.stdin)["targets"][0]
fl = t["rt_cflags"]
assert t["ready"] and "-ffunction-sections" in fl and "-fdata-sections" in fl, (t["target"], fl)
' || fail "Android runtime flags for $at: $ADJ"
    done
    IDJ="$(CC="$OL/drv/cc" "$PIONC" doctor --target ios_arm64 --json)"
    printf '%s' "$IDJ" | python3 -S -c '
import json, sys
t = json.load(sys.stdin)["targets"][0]
fl = t["rt_cflags"]
assert t["ready"] and "-ffunction-sections" not in fl and "-fdata-sections" not in fl, (t["target"], fl)
' || fail "iOS runtime flags unexpectedly got section flags: $IDJ"
    echo "[PASS] Android runtime flags keep -ffunction-sections -fdata-sections (iOS unchanged)"
    ;;
esac

# ---------------------------------------------------------------- 4. Zig
ZIG="${PION_ZIG:-$(command -v zig 2>/dev/null || true)}"
if [ -z "$ZIG" ]; then
  echo "[SKIP] Zig not found: cross builds with Zig not exercised"
  echo "[SUMMARY] cross_toolchain: specs, diagnostics and options PASS; Zig section skipped"
  exit 0
fi
export PION_ZIG="$ZIG"
unset CC CXX AR || true

# A CC wrapper hides Zig. A host ar can accept ARM64 COFF without
# indexing main, so check the linker member before any external ranlib.
cat > "$TMP_DIR/win-cc" <<EOF_CC
#!/bin/sh
exec "$ZIG" cc -target aarch64-windows-gnu "\$@"
EOF_CC
chmod +x "$TMP_DIR/win-cc"
CC="$TMP_DIR/win-cc" "$PIONC" build --target arm64_win --emit-staticlib "$TMP_DIR/win.a" \
  "$ROOT_DIR/benchmarks/pion/hello.pion"
python3 -S - "$TMP_DIR/win.a" <<'PYEOF'
import sys
a = open(sys.argv[1], 'rb').read()
assert a[8:10] == b'/ '
size = int(a[56:66])
assert b'main\0' in a[68:68+size]
PYEOF

# 4a. one command, five targets (PION_CROSS_E2E_TARGETS narrows the list; CI
#     builds only what its host runs, the full list runs on developer hosts).
DIST="$TMP_DIR/dist"
TARGETS="${PION_CROSS_E2E_TARGETS:-amd64_sysv-gnu.2.28,arm64-gnu.2.28,amd64_sysv-musl,amd64_win,arm64_win}"
MULTI_JSON="$("$PIONC" build --target "$TARGETS" --out-dir "$DIST" --json "$PKG")" || fail "multi-target build: $MULTI_JSON"
printf '%s' "$MULTI_JSON" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] is True, d
names = [t["target"] for t in d["targets"]]
assert names == sys.argv[1].split(","), names
for t in d["targets"]:
    assert t["ok"] and t["bytes"] > 0 and t["exit_code"] == 0, t
' "$TARGETS" || fail "multi-target json: $MULTI_JSON"
python3 -S - "$DIST" <<'PYEOF' || fail "artifact headers"
import os, struct, sys
d = sys.argv[1]
def elf(path, machine, static):
    b = open(path, "rb").read()
    assert b[:4] == b"\x7fELF", path
    assert struct.unpack_from("<H", b, 18)[0] == machine, (path, "machine")
    phoff = struct.unpack_from("<Q", b, 32)[0]
    phentsize, phnum = struct.unpack_from("<HH", b, 54)
    types = [struct.unpack_from("<I", b, phoff + i * phentsize)[0] for i in range(phnum)]
    has_interp = 3 in types
    has_dynamic = 2 in types
    assert (not has_interp and not has_dynamic) if static else has_interp, (path, types)
def pe(path, machine):
    b = open(path, "rb").read()
    assert b[:2] == b"MZ", path
    off = struct.unpack_from("<I", b, 0x3C)[0]
    assert b[off:off + 4] == b"PE\0\0", path
    assert struct.unpack_from("<H", b, off + 4)[0] == machine, (path, "machine")
checks = {
    "xapp-amd64_sysv-gnu.2.28": lambda p: elf(p, 62, False),
    "xapp-arm64-gnu.2.28": lambda p: elf(p, 183, False),
    "xapp-amd64_sysv-musl": lambda p: elf(p, 62, True),
    "xapp-arm64-musl": lambda p: elf(p, 183, True),
    "xapp-amd64_win.exe": lambda p: pe(p, 0x8664),
    "xapp-arm64_win.exe": lambda p: pe(p, 0xAA64),
}
for f in os.listdir(d):
    checks[f](os.path.join(d, f))
PYEOF
# Post-link checks with the built-in reader: glibc floor, fully static musl,
# Windows machine types with system DLLs only.
for f in "$DIST"/*; do
  case "$f" in
    *-gnu.2.28) "$PIONC" diag deps --allow-system --max-glibc 2.28 "$f" >/dev/null || fail "$f: glibc floor 2.28 / system libs" ;;
    *-musl) "$PIONC" diag deps --static "$f" >/dev/null || fail "$f is not fully static" ;;
    *.exe)
      WJ="$("$PIONC" diag deps --json --allow-system "$f")" || fail "$f imports: $WJ"
      case "$f" in *amd64_win.exe) M=x86_64 ;; *) M=arm64 ;; esac
      printf '%s' "$WJ" | grep -q "\"machine\":\"$M\"" || fail "$f machine: $WJ"
      ;;
  esac
done
echo "[PASS] one command, $(echo "$TARGETS" | tr ',' '\n' | wc -l | tr -d ' ') cross targets: $(cd "$DIST" && for f in *; do printf '%s=%s ' "$f" "$(wc -c < "$f" | tr -d ' ')"; done)"

# Symbol tables like native builds: glibc Zig links keep `.symtab` (so
# `diag native-size` works) unless --strip.
for f in "$DIST"/*-gnu.2.28; do
  [ -f "$f" ] || continue
  "$PIONC" diag native-size --json "$f" >/dev/null || fail "$f lost its symbol table"
done
G1="${TARGETS%%,*}"
"$PIONC" build --strip --target "$G1" -o "$TMP_DIR/stripped-$G1" "$PKG"
if "$PIONC" diag native-size --json "$TMP_DIR/stripped-$G1" >/dev/null 2>&1; then
  fail "--strip kept the symbol table of $G1"
fi
echo "[PASS] glibc cross links keep the symbol table; --strip removes it"

# PION_TARGET (no libc suffix) selects a cross target like --target does:
# cross runtime, cross driver.
# (Windows only when this run builds Windows targets anyway: a cold MinGW
# CRT costs CI tens of seconds.)
PION_TARGET="$FOREIGN" "$PIONC" build -o "$TMP_DIR/envt-$FOREIGN" "$PKG" 2>"$TMP_DIR/envt.err" || fail "PION_TARGET=$FOREIGN: $(tail -5 "$TMP_DIR/envt.err")"
case "$FOREIGN" in arm64) FOREIGN_TRIPLE=aarch64-linux-gnu ;; *) FOREIGN_TRIPLE=x86_64-linux-gnu ;; esac
PION_TARGET="$FOREIGN_TRIPLE" "$PIONC" build -o "$TMP_DIR/envt-alias" "$PKG" 2>"$TMP_DIR/envt.err" || fail "PION_TARGET=$FOREIGN_TRIPLE: $(tail -5 "$TMP_DIR/envt.err")"
case ",$TARGETS," in
  *,amd64_win,*)
    PION_TARGET=x86_64-windows-gnu "$PIONC" build -o "$TMP_DIR/envt-win" "$PKG" 2>"$TMP_DIR/envt.err" || fail "PION_TARGET=x86_64-windows-gnu: $(tail -5 "$TMP_DIR/envt.err")"
    [ -f "$TMP_DIR/envt-win.exe" ] || fail "PION_TARGET=x86_64-windows-gnu did not produce an .exe"
    ;;
esac
# CXX alone does not switch the C side off its cross driver.
CXX=c++ "$PIONC" build --target "$FOREIGN" -o "$TMP_DIR/cxx-only" "$PKG" 2>"$TMP_DIR/envt.err" || fail "CXX-only cross build: $(tail -5 "$TMP_DIR/envt.err")"
echo "[PASS] PION_TARGET cross builds and CXX-only environments"

# A wrapper need not reveal its implementation. On Darwin, a bare Apple ar
# can discard every ELF member with exit status 0. Use even a renamed Zig.
case "$HOST_TARGET" in
  *_apple)
    cat > "$TMP_DIR/wrapped-cc" <<EOF_CC
#!/bin/sh
exec "$ZIG" cc -target "$FOREIGN_TRIPLE" "\$@"
EOF_CC
    cat > "$TMP_DIR/renamed-zig" <<EOF_ZIG
#!/bin/sh
echo "\$*" >> "$TMP_DIR/ar.log"
exec "$ZIG" "\$@"
EOF_ZIG
    chmod +x "$TMP_DIR/wrapped-cc" "$TMP_DIR/renamed-zig"
    echo 'pub fn main(world : World) -> Int { 0 }' > "$TMP_DIR/wrapped.pion"
    CC="$TMP_DIR/wrapped-cc" PION_ZIG="$TMP_DIR/renamed-zig" "$PIONC" build --target "$FOREIGN" \
      --emit-staticlib "$TMP_DIR/wrapped.a" "$TMP_DIR/wrapped.pion"
    grep -q '^ar --format=gnu rcsD ' "$TMP_DIR/ar.log" || fail "wrapped CC did not use Zig ar"
    "$ZIG" ar t "$TMP_DIR/wrapped.a" | grep -q '\.o$' || fail "no ELF member in wrapped.a"
    ;;
esac

# 4a'. A cross build that fails in a package's c_sources or at the link names
# the package and its [link.<os>] libs with a stable code.
set +e
OUT="$("$PIONC" build --target "$FOREIGN" -o "$TMP_DIR/nat" "$NAT" 2>&1)"
RC=$?
set -e
[ "$RC" = 1 ] || fail "cross build with a missing header succeeded"
printf '%s' "$OUT" | grep -q 'error\[E_CROSS_C_SOURCE\]: c_source `.*csrc/glue.c` of package `natproj` does not compile for target' || fail "E_CROSS_C_SOURCE: $OUT"
printf '#include <stdint.h>\nint nat_glue(void) { return 1; }\n' > "$NAT/csrc/glue.c"
# The link failure itself comes from a Zig whose link step fails the way a
# missing library does (a real one would first build the target's libc,
# tens of seconds on a cold Zig cache, only to fail).
mkdir -p "$TMP_DIR/zigfail"
cat > "$TMP_DIR/zigfail/zig" <<EOF
#!/bin/sh
case " \$* " in
  *" -c "*|*" version "*|" ar "*) exec "$ZIG" "\$@" ;;
esac
[ "\$1" = cc ] || [ "\$1" = c++ ] || exec "$ZIG" "\$@"
echo "ld.lld: error: unable to find library -lxnosuchlib_e2e" >&2
exit 1
EOF
chmod +x "$TMP_DIR/zigfail/zig"
set +e
OUT="$(PION_ZIG="$TMP_DIR/zigfail/zig" "$PIONC" build --target "$FOREIGN" -o "$TMP_DIR/nat" "$NAT" 2>&1)"
RC=$?
set -e
[ "$RC" = 1 ] || fail "cross build with a missing system library succeeded"
printf '%s' "$OUT" | grep -q 'error\[E_CROSS_LINK\]: linking for target .* packages linking system libraries: `natproj` (\[link.linux\] libs = \["xnosuchlib_e2e"\])' || fail "E_CROSS_LINK: $OUT"
echo "[PASS] cross c_sources / link failures name the package and its system libraries"

# 4b. cache keys: same spec hits; glibc floor / Zig version miss.
CK="${TARGETS%%-*}"
rt_count() {
  find "$PION_CACHE_DIR/obj" -name "pion_rt_${CK}_*.a" | wc -l | tr -d ' '
}
bin_trace() {
  PION_CAS_TRACE=1 "$PIONC" build --target "$1" -o "$TMP_DIR/k" "$PKG" 2>&1 | grep '^\[cas\] bin=' | head -1
}
# The first build after a cold Zig cache may re-key its C objects (Zig fills
# its own header cache meanwhile); from then on the same spec must hit.
bin_trace $CK-gnu.2.28 >/dev/null
RT0="$(rt_count)"
case "$(bin_trace $CK-gnu.2.28)" in *HIT*) ;; *) fail "same spec did not hit" ;; esac
[ "$(rt_count)" = "$RT0" ] || fail "same spec rebuilt the runtime"
case "$(bin_trace $CK-gnu.2.31)" in *MISS*) ;; *) fail "glibc floor change hit" ;; esac
[ "$(rt_count)" = "$((RT0 + 1))" ] || fail "glibc floor change reused the runtime"
mkdir -p "$TMP_DIR/zig2"
cat > "$TMP_DIR/zig2/zig" <<EOF
#!/bin/sh
if [ "\$1" = version ]; then echo 0.0.0-pion-e2e; exit 0; fi
exec "$ZIG" "\$@"
EOF
chmod +x "$TMP_DIR/zig2/zig"
case "$(PION_ZIG="$TMP_DIR/zig2/zig" bin_trace $CK-gnu.2.28)" in *MISS*) ;; *) fail "Zig version change hit" ;; esac
[ "$(rt_count)" = "$((RT0 + 2))" ] || fail "Zig version change reused the runtime"
echo "[PASS] cross cache keys (hit / glibc floor / Zig version)"

# 4c. runtime flag table == build-runtime.sh --print-flags --target.
FLAG_TARGETS="amd64_sysv arm64 rv64 amd64_win arm64_win"
case "$HOST_TARGET" in arm64_apple|amd64_apple) FLAG_TARGETS="$FLAG_TARGETS $HOST_TARGET" ;; esac
# The targets are independent (~2 s each): probe them in parallel, compare after.
_flag_pids=""
for t in $FLAG_TARGETS; do
  (
    DJ="$("$PIONC" doctor --target "$t" --json)"
    printf '%s' "$DJ" | python3 -S -c '
import json, sys
t = json.load(sys.stdin)["targets"][0]
assert t["ready"], t
w = open(sys.argv[1], "w")
w.write("#!/bin/sh\nexec " + " ".join("\x27" + a + "\x27" for a in t["cc_command"]) + " \"$@\"\n")
open(sys.argv[2], "w").write(" ".join(t["rt_cflags"]) + "\n")
' "$TMP_DIR/cc-$t" "$TMP_DIR/pionc-flags-$t"
    chmod +x "$TMP_DIR/cc-$t"
    # The deployment-target flag is pionc's target flag (drv_target_cc_flags), not a runtime flag.
    (cd "$TMP_DIR" && CC="$TMP_DIR/cc-$t" sh "$ROOT_DIR/scripts/build-runtime.sh" --print-flags --target "$t") |
      tr ' ' '\n' | grep -v '^-mmacosx-version-min=' | tr '\n' ' ' | sed 's/ $//' > "$TMP_DIR/script-flags-$t"
    echo >> "$TMP_DIR/script-flags-$t"
  ) 2> "$TMP_DIR/flag-err-$t" &
  _flag_pids="$_flag_pids $!:$t"
done
for pt in $_flag_pids; do
  t="${pt#*:}"
  wait "${pt%%:*}" || { cat "$TMP_DIR/flag-err-$t" >&2; fail "runtime flag probe for $t failed"; }
  cmp -s "$TMP_DIR/pionc-flags-$t" "$TMP_DIR/script-flags-$t" ||
    fail "runtime flags for $t: pionc '$(cat "$TMP_DIR/pionc-flags-$t")' vs build-runtime.sh '$(cat "$TMP_DIR/script-flags-$t")'"
done
echo "[PASS] cross runtime flags == build-runtime.sh --print-flags --target ($FLAG_TARGETS)"

# 4d. run what this host can run; float output must match the native build.
case "$HOST_TARGET" in
  amd64_sysv|arm64)
    "$PIONC" build -o "$TMP_DIR/native" "$PKG"
    NATIVE_OUT="$("$TMP_DIR/native")"
    for v in gnu.2.28 musl; do
      "$PIONC" build --target "$HOST_TARGET-$v" -o "$TMP_DIR/run-$v" "$PKG"
      GOT="$("$TMP_DIR/run-$v")"
      [ "$GOT" = "$NATIVE_OUT" ] || fail "$HOST_TARGET-$v output '$GOT' != native '$NATIVE_OUT'"
    done
    # Float parity on an existing float E2E program (p92 math primitives).
    awk '/^cat > "\$TMP_DIR\/math_test.pion" <</{f=1;next} f&&/^EOF$/{exit} f' \
      "$ROOT_DIR/tests/e2e/p92_math_wasm_paths/run_e2e.sh" > "$TMP_DIR/math_test.pion"
    [ -s "$TMP_DIR/math_test.pion" ] || fail "could not extract the p92 float program"
    "$PIONC" build -o "$TMP_DIR/math_native" "$TMP_DIR/math_test.pion"
    "$PIONC" build --target "$HOST_TARGET-musl" -o "$TMP_DIR/math_musl" "$TMP_DIR/math_test.pion"
    "$PIONC" build --target "$HOST_TARGET-gnu.2.28" -o "$TMP_DIR/math_glibc" "$TMP_DIR/math_test.pion"
    "$TMP_DIR/math_native" > "$TMP_DIR/math_native.out"
    "$TMP_DIR/math_musl" > "$TMP_DIR/math_musl.out"
    "$TMP_DIR/math_glibc" > "$TMP_DIR/math_glibc.out"
    # IEEE arithmetic, sqrt, rounding, Pion's own number formatting and the
    # runtime's math (built with -ffp-contract=off) must match the native
    # build byte for byte. Transcendental results come from the C library's
    # libm and may differ in the last ulp / NaN sign: musl has its own libm,
    # and a `-gnu.2.28` floor binds the pre-2.29 symbol versions of
    # exp/log/pow and the SVID-wrapper asin/acos.
    libm_only_diff() {
      python3 -S - "$1" "$2" <<'PYEOF'
import re, sys
a = open(sys.argv[1]).read().splitlines()
b = open(sys.argv[2]).read().splitlines()
assert len(a) == len(b), (len(a), len(b))
libm = re.compile(r"^[dfm]_(cbrt|exp|expm1|ln|log|log2|log10|log1p|pow|sin|cos|tan|asin|acos|atan|atan2|sinh|cosh|tanh|hypot)_")
diff = [x.split("=")[0] for x, y in zip(a, b) if x != y]
bad = [k for k in diff if not libm.match(k)]
assert not bad, "non-libm float output differs: %s" % bad
print(",".join(diff) or "none")
PYEOF
    }
    # With the host's own glibc version as the floor, zig binds the same
    # libm symbol versions as the native link: byte for byte, libm included.
    HOST_GLIBC="$(getconf GNU_LIBC_VERSION 2>/dev/null | sed -n 's/^glibc \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')"
    if [ -n "$HOST_GLIBC" ]; then
      "$PIONC" build --target "$HOST_TARGET-gnu.$HOST_GLIBC" -o "$TMP_DIR/math_hostglibc" "$TMP_DIR/math_test.pion"
      "$TMP_DIR/math_hostglibc" > "$TMP_DIR/math_hostglibc.out"
      cmp "$TMP_DIR/math_native.out" "$TMP_DIR/math_hostglibc.out" ||
        fail "float output: native vs zig $HOST_TARGET-gnu.$HOST_GLIBC (same glibc) differs"
      echo "[PASS] zig $HOST_TARGET-gnu.$HOST_GLIBC float output == native byte for byte ($(wc -l < "$TMP_DIR/math_native.out" | tr -d ' ') lines)"
    fi
    GLIBC_DIFF="$(libm_only_diff "$TMP_DIR/math_native.out" "$TMP_DIR/math_glibc.out")" || fail "float output: native vs zig glibc 2.28"
    MUSL_DIFF="$(libm_only_diff "$TMP_DIR/math_native.out" "$TMP_DIR/math_musl.out")" || fail "float output: native vs zig musl"
    echo "[PASS] $HOST_TARGET-gnu.2.28 / -musl run; float output == native ($(wc -l < "$TMP_DIR/math_native.out" | tr -d ' ') lines) except libm results: glibc 2.28 [$GLIBC_DIFF], musl [$MUSL_DIFF]"
    ;;
  *) echo "[SKIP] host $HOST_TARGET cannot run the Linux artifacts" ;;
esac
# 4e. std/tls + std/fetch cross builds: no OpenSSL headers or libraries are
#     needed (zig sees only its own headers), the glibc-floor build NEEDs only
#     glibc's libraries and completes an https:// request on this (newer)
#     system by loading its libssl at run time; the static musl build serves
#     http:// and fails https:// with the "statically linked" error.
case "$HOST_TARGET" in
  amd64_sysv|arm64)
    T4E0=$(date +%s)
    # std/fetch honours the proxy environment, loopback included: clear it.
    unset http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY
    PROBE="$ROOT_DIR/std/tls/e2e/probe"
    "$PIONC" build --target "$HOST_TARGET-gnu.2.28" -o "$TMP_DIR/tls-gnu" "$PROBE" ||
      fail "std/fetch probe: $HOST_TARGET-gnu.2.28 build"
    "$PIONC" build --target "$HOST_TARGET-musl" -o "$TMP_DIR/tls-musl" "$PROBE" ||
      fail "std/fetch probe: $HOST_TARGET-musl build"
    python3 -S - "$TMP_DIR/tls-gnu" "$TMP_DIR/tls-musl" <<'PYEOF' || fail "std/fetch probe NEEDED entries"
import struct, sys
def needed(path):
    b = open(path, "rb").read()
    shoff = struct.unpack_from("<Q", b, 40)[0]
    shentsize, shnum = struct.unpack_from("<HH", b, 58)
    secs = [struct.unpack_from("<IIQQQQIIQQ", b, shoff + i * shentsize) for i in range(shnum)]
    out = []
    for s in secs:
        if s[1] != 6:  # SHT_DYNAMIC
            continue
        strtab = secs[s[6]]
        for off in range(s[4], s[4] + s[5], 16):
            tag, val = struct.unpack_from("<qQ", b, off)
            if tag == 0:
                break
            if tag == 1:  # DT_NEEDED
                o = strtab[4] + val
                out.append(b[o:b.index(b"\0", o)].decode())
    return out
gnu = needed(sys.argv[1])
ok = ("libc.so.", "libm.so.", "libdl.so.", "libpthread.so.", "librt.so.", "ld-linux")
assert gnu and all(n.startswith(ok) for n in gnu), gnu
assert needed(sys.argv[2]) == [], "musl build is not static"
print("gnu.2.28 NEEDED: " + " ".join(gnu))
PYEOF
    cat > "$TMP_DIR/tls_req.cnf" <<'CNFEOF'
[req]
distinguished_name = dn
x509_extensions = v3_ext
prompt = no

[dn]
CN = localhost

[v3_ext]
subjectAltName = DNS:localhost
CNFEOF
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
      -config "$TMP_DIR/tls_req.cnf" -keyout "$TMP_DIR/tls_key.pem" -out "$TMP_DIR/tls_cert.pem" 2>/dev/null
    cat > "$TMP_DIR/tls_srv.py" <<'PYEOF'
import http.server, ssl, sys, threading
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", "8")
        self.end_headers()
        self.wfile.write(b"plain-ok")
    def log_message(self, *a):
        pass
class S(http.server.ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        pass
plain = S(("127.0.0.1", 0), H)
tls = S(("127.0.0.1", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(sys.argv[1], sys.argv[2])
tls.socket = ctx.wrap_socket(tls.socket, server_side=True)
threading.Thread(target=tls.serve_forever, daemon=True).start()
print(plain.server_address[1], tls.server_address[1], flush=True)
plain.serve_forever()
PYEOF
    # The ports arrive through a FIFO the shell opens before Python starts: a
    # server that dies early closes it and `read` sees EOF.
    mkfifo "$TMP_DIR/tls_ports"
    python3 -SI "$TMP_DIR/tls_srv.py" "$TMP_DIR/tls_cert.pem" "$TMP_DIR/tls_key.pem" > "$TMP_DIR/tls_ports" &
    TLS_SRV=$!
    trap 'kill "$TLS_SRV" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT
    HP="" TP=""
    read HP TP < "$TMP_DIR/tls_ports" || true
    [ -n "$TP" ] || fail "std/fetch probe: test server reported no ports"
    SSL_CERT_FILE="$TMP_DIR/tls_cert.pem" "$TMP_DIR/tls-gnu" fetch "https://localhost:$TP/" ||
      fail "$HOST_TARGET-gnu.2.28 https:// request"
    "$TMP_DIR/tls-gnu" fetch "http://127.0.0.1:$HP/" || fail "$HOST_TARGET-gnu.2.28 http:// request"
    "$TMP_DIR/tls-musl" unavailable "$HP" "$TMP_DIR/tls_cert.pem" "$TMP_DIR/tls_key.pem" "statically linked" ||
      fail "$HOST_TARGET-musl TLS-unsupported error"
    kill "$TLS_SRV" 2>/dev/null || true
    echo "[PASS] std/fetch over std/tls: $HOST_TARGET-gnu.2.28 builds without OpenSSL, NEEDs glibc only, https:// 200 via run-time libssl; $HOST_TARGET-musl static: http:// 200, https:// unsupported ($(( $(date +%s) - T4E0 ))s)"
    ;;
esac
echo "[SUMMARY] cross_toolchain: all sections PASS"
