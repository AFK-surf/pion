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
. "$(dirname -- "$0")/../lib.sh"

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
e2e_seed_ccver "$PION_CACHE_DIR"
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

ct_setup_optlvl_drivers() {
    OL="$TMP_DIR/$1"
    mkdir -p "$OL/drv" "$OL/own/csrc" "$OL/plain/csrc"
    # A shell may split a long argument list across writes (at 1024 bytes
    # on macOS). Give each compiler process its own file, then concatenate
    # after the build so concurrent C and C++ commands cannot interleave.
    collect_cc_log() {
      for part in "$1".part.*; do
        [ -f "$part" ] || continue
        cat "$part" >> "$1" && rm "$part" || fail "collect compiler log $part"
      done
    }
    REAL_CC="$(command -v cc)"
    cat > "$OL/drv/cc" <<CCEOF
#!/bin/sh
case " \$* " in *" -c "*) printf '%s\n' "\$*" >> "$OL/log.part.\$\$" ;; esac
exec "$REAL_CC" "\$@"
CCEOF
    # A cl.exe / clang-cl stand-in: answers the version probe, logs a
    # compile and fails it (the flags are what is checked).
    for n in cl clang-cl; do
      cat > "$OL/drv/$n" <<CLEOF
#!/bin/sh
[ \$# = 0 ] && { echo "Microsoft (R) C/C++ Optimizing Compiler Version 19.40.0 for x64" >&2; exit 0; }
printf '%s\n' "\$*" >> "$OL/log.$n.part.\$\$"
exit 1
CLEOF
    done
    chmod +x "$OL/drv/cc" "$OL/drv/cl" "$OL/drv/clang-cl"
}

ct_setup_natproj() {
  NAT="$TMP_DIR/natproj"
  rm -rf "$NAT"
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
}

cross_core_cases() {
e2e_seed_ccver "$PION_CACHE_DIR"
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
ct_setup_natproj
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
    ct_setup_optlvl_drivers optlvl
    for d in own plain; do
      printf 'int %s_glue(void) { return 7; }\n' "$d" > "$OL/$d/csrc/glue.c"
      printf 'extern "C" fn %s_glue() -> Int\n\nfn main(w : World) -> Unit {\n  io_println(w, unsafe { %s_glue() }.to_string())\n}\n' "$d" "$d" > "$OL/$d/main.pion"
    done
    printf '[package]\nname = "own"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/glue.c"]\ncc_flags = ["-O2", "-funwind-tables"]\n' > "$OL/own/pion.toml"
    printf '[package]\nname = "plain"\nversion = "0.1.0"\n\n[link]\nc_sources = ["csrc/glue.c"]\n' > "$OL/plain/pion.toml"
    # olvl <log> <the one -O*/ /O* flag of every glue.c compile, "" for none> <flag never present> [<flag always present>]
    olvl() {
      collect_cc_log "$1"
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
    # and none for the MSVC ABI and Windows ARM64. -fstack-clash-protection is in
    # every compile by Zig for Linux and in no other one: Windows compilers do
    # the like by themselves, and nobody knows the host's stand-in.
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
case " \$* " in *" -c "*) printf '%s\n' "\$*" >> "\$MX_LOG.part.\$\$" ;; esac
exit 1
FCEOF
    chmod +x "$OL/drv/fakecc"
    ln -s fakecc "$OL/drv/zig"
    python3 -S - "$PIONC" "$MX" "$OL/drv/fakecc" "$HOST_TARGET" <<'PYEOF' || fail "c_sources unwind-table matrix"
import os, subprocess, sys
from pathlib import Path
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
    env = dict(os.environ, MX_LOG=log, PION_ZIG=os.path.join(os.path.dirname(fake), "zig"), PION_CACHE_DIR=os.path.join(mx, "cas"))
    if tname == "host":
        env.update(CC=fake, CXX=fake)
    if " " in tname:
        env.update(CC=fake, CXX=fake, PION_WIN_ABI=tname.split()[1])
    subprocess.run([pionc, "build"] + margs + targs + ["-o", os.path.join(mx, "o"), mx], env=env,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    seen, probes = {}, {}
    parts = Path(mx).glob("log.part.*")
    for line in (line for part in parts for line in part.read_text().splitlines()):
        t = line.split()
        src = next((x for x in t if x.endswith(("g.c", "x.cc", "y.mm"))), None)
        if src:
            seen[os.path.basename(src)] = [x for x in t if "unwind-tables" in x and x not in own]
            probes[os.path.basename(src)] = t.count("-fstack-clash-protection")
    for src, lang in (("g.c", "C"), ("x.cc", "C++"), ("y.mm", "ObjC++")):
        assert src in seen, (tname, mname, src, "not compiled")
        want = UNW.get(tkind, []) if (lang == "C" and margs and not own) else []
        assert seen[src] == want, (tname, mname, lang, seen[src], want)
        assert probes[src] == (1 if tkind == "linux" and tname != "host" else 0), (tname, mname, lang, "stack probes", probes[src])
    return len(seen)

cases = [(t, m) for t in targets for m in modes if t[0] == "host" or "--profile" not in m[1]]
with ThreadPoolExecutor(max_workers=2) as pool:
    rows = sum(pool.map(check, [(i, t, m) for i, (t, m) in enumerate(cases)]))
print("    unwind-table matrix: %d rows" % rows)
PYEOF
    echo "[PASS] c_sources defaults: release -Os (/O1 for cl.exe / clang-cl) and no unwind tables, debug neither, the package's -O2 / -funwind-tables win, in the cache key"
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

}

cross_dep_defaults_cases() {
  case "$HOST_TARGET" in
    amd64_win|arm64_win) return 0 ;;
  esac
  ct_setup_optlvl_drivers optlvl_dep
    # 3d. Dependencies (local path deps and external git deps) always share
    # release c_sources defaults across dev and --release so they hit the same
    # CAS key; root/tested packages keep dev defaults; [link.dep.<pkg>] -O0 wins.
    (
    unset COMPILER_PATH GCC_EXEC_PREFIX CCC_OVERRIDE_OPTIONS
    DP="$OL/deps"
    mkdir -p "$DP/dep/csrc" "$DP/dep/src" "$DP/ext_repo/csrc" "$DP/ext_repo/src" "$DP/app/csrc" "$DP/app/src" "$DP/app_o0/src" "$DP/mix_dep/csrc" "$DP/mix_dep/src" "$DP/mix_app/src"
    REAL_CXX="$(command -v c++ || command -v g++ || command -v clang++ || true)"
    [ -n "$REAL_CXX" ] || fail "missing C++ compiler for mixed CC/CXX regression"
    cat > "$OL/drv/cxx" <<CXXEOF
#!/bin/sh
case " \$* " in *" -c "*) printf '%s\n' "\$*" >> "\$OL_CXX_LOG.part.\$\$" ;; esac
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
      collect_cc_log "$1"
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
}

e2e_pair cross_core_cases cross_dep_defaults_cases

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
printf '%s\n' "\$*" >> "$TMP_DIR/ar.log.part.\$\$"
exec "$ZIG" "\$@"
EOF_ZIG
    chmod +x "$TMP_DIR/wrapped-cc" "$TMP_DIR/renamed-zig"
    echo 'pub fn main(world : World) -> Int { 0 }' > "$TMP_DIR/wrapped.pion"
    CC="$TMP_DIR/wrapped-cc" PION_ZIG="$TMP_DIR/renamed-zig" "$PIONC" build --target "$FOREIGN" \
      --emit-staticlib "$TMP_DIR/wrapped.a" "$TMP_DIR/wrapped.pion"
    grep -q '^ar --format=gnu rcsD ' "$TMP_DIR/ar.log".part.* || fail "wrapped CC did not use Zig ar"
    "$ZIG" ar t "$TMP_DIR/wrapped.a" | grep -q '\.o$' || fail "no ELF member in wrapped.a"
    ;;
esac

# 4a'. A cross build that fails in a package's c_sources or at the link names
# the package and its [link.<os>] libs with a stable code.
ct_setup_natproj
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
# 4f. x86_64-linux-musl runtime-dispatched AVX2/ERMS memcpy/memmove/memset:
#     verify exhaustive correctness (0..512 KiB, overlaps 1..256 B, alignments 0..63,
#     SSE2/AVX2/ERMS modes) and confirm the musl archive includes pion_musl_x64_mem.o.
if [ "$HOST_TARGET" = "amd64_sysv" ] && [ -f "$ROOT_DIR/runtime/pion_musl_x64_mem.c" ] && [ -f "$ROOT_DIR/runtime/test_musl_x64_mem.c" ]; then
  "$ZIG" cc -target x86_64-linux-musl -std=c11 -O2 -fno-builtin -fno-unwind-tables -fno-asynchronous-unwind-tables \
    -Wall -Wextra -Werror -c "$ROOT_DIR/runtime/pion_musl_x64_mem.c" -o "$TMP_DIR/pion_musl_x64_mem.o" ||
    fail "compile runtime/pion_musl_x64_mem.c for x86_64-linux-musl"
  "$ZIG" cc -target x86_64-linux-musl -std=c11 -O2 -fno-builtin -static -Wall -Wextra -Werror \
    "$ROOT_DIR/runtime/test_musl_x64_mem.c" "$TMP_DIR/pion_musl_x64_mem.o" -o "$TMP_DIR/test_musl_x64_mem" ||
    fail "link runtime/test_musl_x64_mem.c for x86_64-linux-musl"
  "$TMP_DIR/test_musl_x64_mem" || fail "runtime/test_musl_x64_mem failed"
  # Confirm pionc's cached amd64_sysv-musl runtime archive contains pion_musl_x64_mem.o.
  MUSL_HAS_MEM=0
  for _ar in "$PION_CACHE_DIR"/obj/pion_rt_amd64_sysv_*.a; do
    [ -f "$_ar" ] || continue
    if "$ZIG" ar t "$_ar" | grep -q '^pion_musl_x64_mem\.o$'; then
      MUSL_HAS_MEM=1
      break
    fi
  done
  [ "$MUSL_HAS_MEM" -eq 1 ] || fail "cached amd64_sysv-musl libpionrt.a missing pion_musl_x64_mem.o"
  echo "[PASS] x86_64-linux-musl AVX2/ERMS memops exhaustive test and archive membership"
fi
echo "[SUMMARY] cross_toolchain: all sections PASS"
