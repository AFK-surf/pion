#!/bin/sh
# Wave K1-A: Windows COFF per-symbol section GC, same-section jump tables (COFF
# and Mach-O), Mach-O text `.subsections_via_symbols`, c_sources section flags,
# and multi-package local-symbol isolation E2E test.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
. "$ROOT_DIR/scripts/bg-lib.sh"
TMP="$(mktemp -d)"
BIGOBJ_PID=""
CBIG_PID=""
cleanup() {
  bg_kill "$BIGOBJ_PID" "$CBIG_PID"
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export PION_CACHE_DIR="$TMP/cas"
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
IS_NATIVE_WIN=0
IS_NATIVE_MSVC=0
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*)
    IS_NATIVE_WIN=1
    case "${CC:-}" in
      *clang-cl*|*clang-cl.exe|*clang-cl.EXE) IS_NATIVE_MSVC=1 ;;
    esac
    if [ "${PION_WIN_ABI:-}" = "msvc" ]; then
      IS_NATIVE_MSVC=1
    fi
    ;;
esac
IS_NATIVE_MINGW=0
if [ "$IS_NATIVE_WIN" -eq 1 ] && [ "$IS_NATIVE_MSVC" -eq 0 ]; then
  IS_NATIVE_MINGW=1
fi
MINGW_CC=""
if command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
  MINGW_CC="x86_64-w64-mingw32-gcc"
elif [ "$IS_NATIVE_WIN" -eq 1 ] && command -v gcc >/dev/null 2>&1; then
  # `grep -qiE 'x86_64.*mingw'` on `gcc -dumpmachine`, in the shell.
  case "$(gcc -dumpmachine 2>/dev/null || :)" in
    *[xX]86_64*[mM][iI][nN][gG][wW]*) MINGW_CC="gcc" ;;
  esac
fi
MINGW_NM="x86_64-w64-mingw32-nm"
command -v "$MINGW_NM" >/dev/null 2>&1 || MINGW_NM="nm"
MINGW_AR="x86_64-w64-mingw32-ar"
command -v "$MINGW_AR" >/dev/null 2>&1 || MINGW_AR="ar"

# Every external command costs a fork plus an exec under MSYS2 (two Windows
# processes, tens of ms each on a loaded runner, ~580 processes for this script
# once). The helpers below do in the shell what gives the same answer there.
#
# put <file>: `cat > file` for a here-document, in the shell.
put() {
  while IFS= read -r _l; do printf '%s\n' "$_l"; done > "$1"
}
CR=$(printf '\r')
NL='
'
# nocr <text>: sets NOCR to what `printf '%s' text | tr -d '\r'` inside `$(...)`
# gives (every CR removed, then trailing newlines dropped).
nocr() {
  NOCR=$1
  while :; do
    case $NOCR in
      *"$CR"*) NOCR=${NOCR%%"$CR"*}${NOCR#*"$CR"} ;;
      *) break ;;
    esac
  done
  while :; do
    case $NOCR in
      *"$NL") NOCR=${NOCR%"$NL"} ;;
      *) break ;;
    esac
  done
}
# n_entries <dir>: sets N_ENTRIES to the line count of `ls -1 dir` (names not
# starting with a dot).
n_entries() {
  N_ENTRIES=0
  for _e in "$1"/*; do
    [ -e "$_e" ] || [ -L "$_e" ] || continue
    N_ENTRIES=$((N_ENTRIES + 1))
  done
}
# n_lines <file>: sets N_LINES to `wc -l < file` (0 for a missing file).
n_lines() {
  N_LINES=0
  [ -f "$1" ] || return 0
  while IFS= read -r _l; do N_LINES=$((N_LINES + 1)); done < "$1"
}

WS="$TMP/ws"
PURE_AB="$TMP/pure_ab"
CAS_AB="$TMP/cas_ab"
CBIG="$TMP/c_bigobj_pkg"
CL_DIR="$TMP/cl_shim_bin"
CL_PKG="$TMP/cl_pkg"
CLANG_OBJ="$TMP/clang_obj"
WMONO_WS="$TMP/wmono_ws"
WMONO_CAS="$TMP/wmono_cas"
WMONO_CAS_ASM="$TMP/wmono_cas_asm"
# Every directory of the script, made by one mkdir.
mkdir -p "$WS/pkg_a/src" "$WS/pkg_a/csrc" "$WS/pkg_b/src" "$WS/app/src" \
  "$PURE_AB/src" "$CAS_AB" "$CBIG/src" "$CBIG/csrc" "$CL_DIR" "$CL_PKG/src" "$CLANG_OBJ" \
  "$WMONO_WS/lib/src" "$WMONO_WS/pkg_a/src" "$WMONO_WS/pkg_b/src" "$WMONO_WS/app/src" \
  "$WMONO_CAS" "$WMONO_CAS_ASM"

put "$WS/pkg_a/pion.toml" <<'EOF'
[package]
name = "pkg_a"
version = "0.1.0"

[link]
c_sources = ["csrc/stub.c"]
EOF

put "$WS/pkg_a/csrc/stub.c" <<'EOF'
#include <stdint.h>

int64_t k1a_live_c_fn(int64_t x) {
    return x * 3 + 7;
}

static const unsigned char k1a_dead_c_blob[65536] = { 1, 2, 3, 4 };

int64_t k1a_dead_c_bloat_fn(int64_t x) {
    int64_t acc = x;
    for (int i = 0; i < 65536; i++) {
        acc += k1a_dead_c_blob[i];
    }
    return acc;
}
EOF

put "$WS/pkg_a/src/lib.pion" <<'EOF'
extern "C" fn k1a_live_c_fn(x : Int) -> Int
extern "C" fn k1a_dead_c_bloat_fn(x : Int) -> Int

pub trait Scorer {
  score(self : Self) -> Int
}

pub struct LiveScorer {
  base : Int
}

impl Scorer for LiveScorer {
  fn score(self : LiveScorer) -> Int {
    self.base + 10
  }
}

fn init_magic() -> Int {
  40 + 2
}

pub let MAGIC : Int = init_magic()

fn priv_tag() -> String {
  "priv_a"
}

fn dead_priv_local_fn(x : Int) -> Int {
  let mut acc = x
  let mut i = 0
  while i < 16 {
    acc = acc * 5 + i
    i = i + 1
  }
  acc
}

pub fn live_msg() -> String {
  "alpha_from_a:" + priv_tag()
}

pub fn live_match_jtbl(k : Int) -> Int {
  match k {
    0 => 100
    1 => 101
    2 => 102
    3 => 103
    4 => 104
    5 => 105
    6 => 106
    7 => 107
    8 => 108
    9 => 109
    _ => 999
  }
}

pub fn live_vtable_and_closure(b : Int) -> Int {
  let s : dyn Scorer = LiveScorer::{ base: b }
  let f = fn(x : Int) -> Int { x + MAGIC }
  f(s.score()) + unsafe { k1a_live_c_fn(5) }
}

pub fn dead_match_jtbl_fn(k : Int) -> Int {
  match k {
    0 => unsafe { k1a_dead_c_bloat_fn(0) }
    1 => unsafe { k1a_dead_c_bloat_fn(1) }
    2 => unsafe { k1a_dead_c_bloat_fn(2) }
    3 => unsafe { k1a_dead_c_bloat_fn(3) }
    4 => unsafe { k1a_dead_c_bloat_fn(4) }
    5 => unsafe { k1a_dead_c_bloat_fn(5) }
    6 => unsafe { k1a_dead_c_bloat_fn(6) }
    7 => unsafe { k1a_dead_c_bloat_fn(7) }
    8 => unsafe { k1a_dead_c_bloat_fn(8) }
    9 => unsafe { k1a_dead_c_bloat_fn(9) }
    _ => unsafe { k1a_dead_c_bloat_fn(99) }
  }
}
EOF

# Append 120 dead bloat functions in pkg_a so Pion dead-code GC alone saves >32KB
# even without assembler symbol-table bloat (direct COFF emits compact .text COMDATs).
# Written by the shell itself (no python3 start).
_i=0
while [ "$_i" -lt 120 ]; do
  printf '\npub fn dead_bloat_fn_%d(x : Int) -> Int {\n  let mut acc = x\n' "$_i"
  _j=0
  while [ "$_j" -lt 24 ]; do
    printf '  acc = acc * 3 + %d\n' $((_i * 13 + _j))
    _j=$((_j + 1))
  done
  printf '  acc\n}\n'
  _i=$((_i + 1))
done >> "$WS/pkg_a/src/lib.pion"

put "$WS/pkg_b/pion.toml" <<'EOF'
[package]
name = "pkg_b"
version = "0.1.0"
EOF

put "$WS/pkg_b/src/lib.pion" <<'EOF'
fn priv_tag() -> String {
  "priv_b"
}

pub fn live_msg() -> String {
  "beta_from_b:" + priv_tag()
}

pub fn dead_pkg_b_fn(x : Int) -> Int {
  x * 17 + 31
}
EOF

# app_toml [<link section> <flag>]: writes app/pion.toml, with that one link flag
# when given (the no-GC variants below; called without arguments to restore it).
app_toml() {
  put "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
pkg_a = { path = "../pkg_a" }
pkg_b = { path = "../pkg_b" }
EOF
  if [ $# -eq 2 ]; then
    printf '\n[%s]\nflags = ["%s"]\n' "$1" "$2" >> "$WS/app/pion.toml"
  fi
}
app_toml

put "$WS/app/src/main.pion" <<'EOF'
import "pkg_a"
import "pkg_b"

pub fn main(world : World) -> Int {
  let a = pkg_a::live_msg()
  let b = pkg_b::live_msg()
  let m3 = pkg_a::live_match_jtbl(3)
  let md = pkg_a::live_match_jtbl(42)
  let vc = pkg_a::live_vtable_and_closure(5)
  io_println(world, a + "|" + b + "|" + m3.to_string() + "|" + md.to_string() + "|" + vc.to_string())
  0
}
EOF

# 1. Verify QBE text assembly invariants across targets (both MinGW and MSVC/--seh COFF)
#    and Apple `.subsections_via_symbols`: four asm builds, then one python3 checks all
#    four (and, with a MinGW compiler, writes the two big-obj inputs launched below).
for WIN_ABI_MODE in mingw msvc; do
  PION_WIN_ABI="$WIN_ABI_MODE" "$PIONC" build --target amd64_win --emit-asm "$TMP/pkg_a_win_${WIN_ABI_MODE}.s" "$WS/pkg_a/src/lib.pion"
done
WIN_ASM="$TMP/pkg_a_win_mingw.s"

MAC_ARM_ASM="$TMP/pkg_a_arm64_apple.s"
MAC_X64_ASM="$TMP/pkg_a_amd64_apple.s"
"$PIONC" build --target arm64_apple --emit-asm "$MAC_ARM_ASM" "$WS/pkg_a/src/lib.pion"
"$PIONC" build --target amd64_apple --emit-asm "$MAC_X64_ASM" "$WS/pkg_a/src/lib.pion"
BIGOBJ_S=""
CBIG_C=""
if [ -n "$MINGW_CC" ]; then
  BIGOBJ_S="$TMP/bigobj.s"
  CBIG_C="$CBIG/csrc/big.c"
fi
python3 -S - "$TMP/pkg_a_win_mingw.s" "$TMP/pkg_a_win_msvc.s" "$MAC_ARM_ASM" "$MAC_X64_ASM" "$BIGOBJ_S" "$CBIG_C" <<'PYEOF'
import re, sys

def check_win(path, mode):
    lines = open(path).read().splitlines()
    msvc = mode == "msvc"
    # The text checks (one `grep` per line each, before).
    if msvc:
        if not any('.section .text,"xr",one_only,' in l for l in lines):
            sys.exit('FAIL: amd64_win msvc asm missing inline COMDAT .section .text,"xr",one_only,<sym>')
        if any(re.match(r'\.section \.(text|data|rdata|bss)\$', l) for l in lines):
            sys.exit("FAIL: amd64_win msvc asm must not emit per-symbol COFF group $suffix (bloats MSVC COFFGRP in .rdata)")
        if any(l == ".section .rdata" for l in lines):
            sys.exit("FAIL: amd64_win msvc jump table must stay in function section, not bare .rdata")
    else:
        if not any(".section .text$" in l for l in lines):
            sys.exit("FAIL: amd64_win mingw asm missing .section .text$")
        if not any(l == ".linkonce one_only" for l in lines):
            sys.exit("FAIL: amd64_win mingw asm missing .linkonce one_only")
        if any(re.match(r'\.section \.rdata($|[^$])', l) for l in lines):
            sys.exit("FAIL: amd64_win mingw jump table must stay in function section, not bare .rdata")
    if any(l == ".previous" for l in lines):
        sys.exit(f"FAIL: amd64_win ({mode}) asm must not emit .previous")
    # Every COFF per-symbol section (both exported `.globl` and non-exported local)
    # MUST carry COMDAT `one_only` (inline `.section .<base>,"<flags>",one_only,<sym>`
    # under MSVC/--seh for associative .pdata/.xdata without COFFGRP bloat, or
    # `.section .<base>$<sym>,"<flags>"` + `.linkonce one_only` for MinGW GNU as) so
    # MSVC `/OPT:REF` and MinGW `--gc-sections` GC both dead exports and dead locals.
    found_local = False
    found_export = False
    found_jtbl = False
    for idx, line in enumerate(lines):
        if msvc:
            m = re.match(r'^\.section \.(?:text|data|rdata|bss),"[a-z]+",one_only,(\S+)$', line)
            if line.startswith('.section .text,') or line.startswith('.section .data,') or line.startswith('.section .rdata,') or line.startswith('.section .bss,'):
                if not m:
                    sys.exit(f"FAIL: unexpected MSVC COFF section syntax: {line!r}")
                sym = m.group(1)
                window = lines[idx + 1 : min(idx + 5, len(lines))]
                if f"{sym}:" not in window:
                    sys.exit(f"FAIL: MSVC COFF COMDAT key {sym!r} does not match following label in {window!r}")
                is_globl = any(w.startswith(".globl ") for w in window)
                if is_globl:
                    found_export = True
                else:
                    found_local = True
        else:
            m = re.match(r'^\.section \.(?:text|data|rdata|bss)\$([^,]+),"[a-z]+"$', line)
            if line.startswith('.section .text$') or line.startswith('.section .data$') or line.startswith('.section .rdata$') or line.startswith('.section .bss$'):
                if not m:
                    sys.exit(f"FAIL: unexpected MinGW COFF section syntax: {line!r}")
                nxt = lines[idx + 1] if idx + 1 < len(lines) else ""
                if nxt != ".linkonce one_only":
                    sys.exit(f"FAIL: COFF section {line} missing .linkonce one_only (got {nxt!r})")
                window = lines[idx + 1 : min(idx + 5, len(lines))]
                is_globl = any(w.startswith(".globl ") for w in window)
                if is_globl:
                    found_export = True
                else:
                    found_local = True
        if line.startswith('Ljt') or line.startswith('.Ljt'):
            found_jtbl = True
            for k in range(idx - 1, max(-1, idx - 6), -1):
                if lines[k].startswith(".section .rdata"):
                    sys.exit(f"FAIL: amd64_win jump table switched to .rdata before {line}: {lines[k]!r}")
                if lines[k].startswith(".section .text"):
                    break
            for j in range(idx + 1, min(idx + 30, len(lines))):
                if lines[j] == ".text":
                    sys.exit("FAIL: amd64_win jump table switched back to .text")
                if lines[j].startswith("Lbb") or lines[j].startswith(".Lbb"):
                    break
    assert found_local, f"FAIL: no local COFF section found in amd64_win ({mode}) asm"
    assert found_export, f"FAIL: no exported COFF section found in amd64_win ({mode}) asm"
    assert found_jtbl, f"FAIL: no jump table found in amd64_win ({mode}) asm"

check_win(sys.argv[1], "mingw")
check_win(sys.argv[2], "msvc")
for path, name in ((sys.argv[3], "arm64_apple"), (sys.argv[4], "amd64_apple")):
    lines = open(path).read().splitlines()
    if ".subsections_via_symbols" not in lines:
        sys.exit(f"FAIL: {name} asm missing .subsections_via_symbols")
    tables = [i for i, l in enumerate(lines) if re.match(r"Ljt\d+:$", l)]
    if not tables:
        sys.exit(f"FAIL: no jump table found in {name} asm")
    for i in tables:
        # The last label before it that the linker sees, and what lies between.
        sym = max(k for k in range(i) if re.match(r"_\w+:$", lines[k]))
        for l in lines[sym:i]:
            if l.startswith(".section ") or l in (".text", ".data"):
                sys.exit(f"FAIL: {name} jump table must stay in function section: {l!r} after {lines[sym]!r}")

# Inputs of the two >65,279-section COFF big-obj background builds (MinGW only).
if sys.argv[5]:
    # GNU as walks the whole section list for each `.linkonce`, so 66,000 of them
    # cost ~40 s of CPU (without them: under 1 s). Every 100th section carries it,
    # and so do the last 800, past section 65,279 (checked on the object below).
    with open(sys.argv[5], "w") as f:
        for i in range(66000):
            once = ".linkonce one_only\n" if i % 100 == 0 or i >= 65200 else ""
            f.write(f'.section .text$f_{i},"xr"\n{once}.globl f_{i}\nf_{i}:\n\tret\n')
        f.write('.section .text$main,"xr"\n.linkonce one_only\n.globl main\nmain:\n\tcall f_0\n\txorl %eax,%eax\n\tret\n')
if sys.argv[6]:
    with open(sys.argv[6], "w") as f:
        f.write("#include <stdint.h>\nint64_t cbig_live(void) { return 42; }\n")
        for i in range(65600):
            f.write(f"int cbig_d_{i} = {i + 1};\n")
        for i in range(16):
            f.write(f"int cbig_f_{i}(void) {{ return cbig_d_{i}; }}\n")
PYEOF
echo "[PASS] p98: QBE amd64_win COFF sections/jump-tables + Apple .subsections_via_symbols/jump-tables"

# Launch the two >65,279-section COFF big-obj background builds before section 2
# so they overlap sections 2-5 and join at the end.
if [ -n "$MINGW_CC" ]; then
  bg_start "$TMP/bigobj.log" sh -euc '
    "$3" -Wa,-mbig-obj -c "$1/bigobj.s" -o "$1/bigobj.o"
    # A big-obj with COMDAT sections on both sides of the 65,279 limit of standard COFF.
    python3 -S - "$1/bigobj.o" <<'\''PYEOF'\''
import struct, sys
with open(sys.argv[1], "rb") as f:
    d = f.read(56 + 40 * 70000)
sig1, sig2, ver = struct.unpack_from("<HHH", d, 0)
assert sig1 == 0 and sig2 == 0xFFFF and ver >= 2, "FAIL: bigobj.o is not a COFF BigObj"
nsec = struct.unpack_from("<I", d, 44)[0]
comdat = [i + 1 for i in range(nsec) if struct.unpack_from("<I", d, 56 + 40 * i + 36)[0] & 0x1000]
low = sum(n <= 65279 for n in comdat)
high = len(comdat) - low
assert nsec > 66000 and low >= 600 and high >= 700, f"FAIL: bigobj.o: {nsec} sections, COMDAT {low} up to 65279 and {high} past it"
PYEOF
    "$2" rcs "$1/libbigobj.a" "$1/bigobj.o"
    "$3" -Wl,--gc-sections "$1/bigobj.o" -o "$1/bigobj.exe"
  ' bigobj "$TMP" "$MINGW_AR" "$MINGW_CC"
  BIGOBJ_PID="$BG_PID"

  # Real manifest `c_sources` >65,600-section COFF big-obj via `pionc build --target amd64_win`
  # (big.c written by the section 1 python3 above).
  put "$CBIG/pion.toml" <<'EOF'
[package]
name = "c_bigobj_pkg"
version = "0.1.0"

[link]
c_sources = ["csrc/big.c"]
EOF
  put "$CBIG/src/main.pion" <<'EOF'
extern "C" fn cbig_live() -> Int

pub fn main(world : World) -> Int {
  io_println(world, unsafe { cbig_live() }.to_string())
  0
}
EOF
  CBIG_RT_LIB=""
  if [ "$IS_NATIVE_MINGW" -eq 1 ] && [ -n "${PION_RT_LIB:-}" ] && [ -f "$PION_RT_LIB" ]; then
    CBIG_RT_LIB="$PION_RT_LIB"
  fi
  bg_start "$TMP/cbig.log" sh -euc '
    if [ -n "$5" ]; then
      PION_RT_LIB="$5" CC="$4" PION_CACHE_DIR="$1/cas_cbig" \
        "$2" build --release --target amd64_win -o "$1/c_bigobj.exe" "$3"
    else
      env -u PION_RT_LIB CC="$4" PION_CACHE_DIR="$1/cas_cbig" \
        "$2" build --release --target amd64_win -o "$1/c_bigobj.exe" "$3"
    fi
    # Confirm big.c genuinely exceeds the 65,279-section standard COFF limit (COFF BigObj).
    python3 -S - "$1/cas_cbig" <<'\''PYEOF'\''
import glob, os, struct, sys
max_sec = 0
for p in glob.glob(os.path.join(sys.argv[1], "**", "*.o"), recursive=True):
    with open(p, "rb") as f:
        hdr = f.read(56)
    if len(hdr) >= 56:
        sig1, sig2, ver = struct.unpack_from("<HHH", hdr, 0)
        if sig1 == 0 and sig2 == 0xFFFF and ver >= 2:
            nsec = struct.unpack_from("<I", hdr, 44)[0]
            if nsec > max_sec:
                max_sec = nsec
assert max_sec > 65279, f"FAIL: expected COFF BigObj (>65279 sections) in {sys.argv[1]}, max={max_sec}"
print(f"p98 c_bigobj COFF BigObj verified: {max_sec} sections (>65279)")
PYEOF
  ' cbig "$TMP" "$PIONC" "$CBIG" "$MINGW_CC" "$CBIG_RT_LIB"
  CBIG_PID="$BG_PID"
fi

# 2. Native host build & run + GC effectiveness check.
HOST_BIN="$TMP/app_gc"
if [ "$IS_NATIVE_WIN" -eq 1 ]; then
  HOST_BIN="$TMP/app_gc.exe"
fi
"$PIONC" build --release -o "$HOST_BIN" "$WS/app"
HOST_OUT=$("$HOST_BIN") || :
nocr "$HOST_OUT"
HOST_OUT=$NOCR
WANT_OUT="alpha_from_a:priv_a|beta_from_b:priv_b|103|999|79"
if [ "$HOST_OUT" != "$WANT_OUT" ]; then
  echo "FAIL: p98 host output mismatch: got='$HOST_OUT' want='$WANT_OUT'" >&2
  exit 1
fi

# has_any <text> <name>...: `printf '%s' text | grep -q 'name1\|name2...'` for
# literal names (no BRE metacharacters), in the shell.
has_any() {
  _txt=$1
  shift
  for _n in "$@"; do
    case $_txt in *"$_n"*) return 0 ;; esac
  done
  return 1
}
HOST_NM_OK=0
if command -v nm >/dev/null 2>&1; then
  case "$UNAME_S" in
    MINGW*|MSYS*|CYGWIN*)
      if [ "${PION_WIN_ABI:-}" = "msvc" ]; then
        DEAD_SYMS="dead_bloat_fn_0 dead_match_jtbl_fn dead_priv_local_fn k1a_dead_c_bloat_fn"
      else
        # MinGW GCC's default PE linker script KEEP()s `.pdata*` for C sources.
        DEAD_SYMS="dead_bloat_fn_0 dead_match_jtbl_fn dead_priv_local_fn"
      fi
      ;;
    *)
      DEAD_SYMS="dead_bloat_fn_0 dead_match_jtbl_fn dead_priv_local_fn k1a_dead_c_bloat_fn"
      ;;
  esac
  # Fails closed: a failing nm stops the script (set -e), as `nm > file` did.
  HOST_NM=$(nm --defined-only "$HOST_BIN")
  # shellcheck disable=SC2086
  if has_any "$HOST_NM" $DEAD_SYMS; then
    echo "FAIL: dead symbols survived in GC'd native binary" >&2
    exit 1
  fi
  HOST_NM_OK=1
fi

# On ELF/Linux or Windows, compare against no-GC link flag.
case "$UNAME_S" in
  Linux*|MINGW*|MSYS*|CYGWIN*)
    NOGC_FLAG="-Wl,--no-gc-sections"
    case "${CC:-}" in
      *clang-cl*|*clang-cl.exe|*clang-cl.EXE) NOGC_FLAG="-Wl,/OPT:NOREF" ;;
    esac
    if [ "${PION_WIN_ABI:-}" = "msvc" ]; then
      NOGC_FLAG="-Wl,/OPT:NOREF"
    fi
    app_toml link "$NOGC_FLAG"
    HOST_NOGC="$TMP/app_nogc"
    if [ "$IS_NATIVE_WIN" -eq 1 ]; then
      HOST_NOGC="$TMP/app_nogc.exe"
    fi
    "$PIONC" build --release -o "$HOST_NOGC" "$WS/app"
    app_toml
    # `$((...))` drops the padding of `wc -c` (no `tr`).
    SZ_GC=$(($(wc -c < "$HOST_BIN")))
    SZ_NOGC=$(($(wc -c < "$HOST_NOGC")))
    DIFF_SZ=$((SZ_NOGC - SZ_GC))
    echo "[PASS] p98: native GC size=${SZ_GC}B vs no-GC(${NOGC_FLAG})=${SZ_NOGC}B (saved ${DIFF_SZ}B)"
    if [ "$DIFF_SZ" -lt 32768 ]; then
      echo "FAIL: expected >=32KB savings from section GC (saved ${DIFF_SZ}B)" >&2
      exit 1
    fi
    ;;
  *)
    echo "[PASS] p98: native macOS dead_strip verified (out=$HOST_OUT)"
    ;;
esac

# 2b. Shared CAS A -> B -> B verification on a minimal pure-Pion package
# (zero c_sources, zero extra link flags) using a native compiled C wrapper
# (works on Linux, macOS, and Windows CreateProcessA) that counts LINK calls only.
put "$PURE_AB/pion.toml" <<'EOF'
[package]
name = "pure_ab"
version = "0.1.0"
EOF
put "$PURE_AB/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, "pure_ab_ok")
  0
}
EOF
# What decides a pure package's binary key, printed when a bin count is wrong.
ab_dump() {
  echo "  LIBRARY_PATH='${LIBRARY_PATH-<unset>}' CC='${CC-<unset>}' (ORIG_CC='$ORIG_CC'); $CAS_AB/bin:" >&2
  for _e in "$CAS_AB/bin"/*; do echo "    ${_e##*/}" >&2; done
}
ORIG_CC="${CC:-cc}"
put "$TMP/cc_wrap_b.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <process.h>
#else
#include <unistd.h>
#endif

int main(int argc, char **argv) {
    const char *real_cc = getenv("P98_REAL_CC");
    const char *log_path = getenv("P98_WRAP_LOG");
    if (!real_cc || !*real_cc) real_cc = "cc";
    int has_out = 0, is_nonlink = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-o") == 0 || strncmp(argv[i], "/Fe", 3) == 0) has_out = 1;
        if (strcmp(argv[i], "-c") == 0 || strcmp(argv[i], "-S") == 0 ||
            strcmp(argv[i], "-E") == 0 || strcmp(argv[i], "-dumpmachine") == 0)
            is_nonlink = 1;
    }
    if (has_out && !is_nonlink && log_path && *log_path) {
        FILE *f = fopen(log_path, "a");
        if (f) { fputs("LINK\n", f); fclose(f); }
    }
    char **nargv = (char **)malloc((size_t)(argc + 1) * sizeof(char *));
    if (!nargv) return 127;
    nargv[0] = (char *)real_cc;
    for (int i = 1; i < argc; i++) nargv[i] = argv[i];
    nargv[argc] = NULL;
#ifdef _WIN32
    int rc = (int)_spawnvp(_P_WAIT, real_cc, (const char *const *)nargv);
    free(nargv);
    return rc < 0 ? 127 : rc;
#else
    execvp(real_cc, nargv);
    perror("execvp");
    return 127;
#endif
}
EOF
CC_WRAP="$TMP/cc_wrap_b"
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*) CC_WRAP="$TMP/cc_wrap_b.exe" ;;
esac
"$ORIG_CC" -O1 "$TMP/cc_wrap_b.c" -o "$CC_WRAP"
CC_WRAP_LOG="$TMP/cc_wrap_b.log"
if [ "$UNAME_S" = "Darwin" ]; then
  OUT_A=$(PION_CACHE_DIR="$CAS_AB" env -u CC "$PIONC" run --release "$PURE_AB") || :
  nocr "$OUT_A"
  OUT_A=$NOCR
else
  OUT_A=$(PION_NO_ELF_LINK=1 PION_CACHE_DIR="$CAS_AB" "$PIONC" run --release "$PURE_AB") || :
  nocr "$OUT_A"
  OUT_A=$NOCR
fi
if [ "$OUT_A" != "pure_ab_ok" ]; then
  echo "FAIL: CAS A run output mismatch: '$OUT_A'" >&2
  exit 1
fi
n_entries "$CAS_AB/bin"
N_BIN_A=$N_ENTRIES
OUT_B1=$(PION_NO_ELF_LINK=1 PION_CACHE_DIR="$CAS_AB" P98_REAL_CC="$ORIG_CC" P98_WRAP_LOG="$CC_WRAP_LOG" CC="$CC_WRAP" "$PIONC" run --release "$PURE_AB") || :
nocr "$OUT_B1"
OUT_B1=$NOCR
if [ "$OUT_B1" != "pure_ab_ok" ]; then
  echo "FAIL: CAS B1 run output mismatch: '$OUT_B1'" >&2
  exit 1
fi
n_entries "$CAS_AB/bin"
N_BIN_B1=$N_ENTRIES
n_lines "$CC_WRAP_LOG"
WLOG_B1=$N_LINES
OUT_B2=$(PION_NO_ELF_LINK=1 PION_CACHE_DIR="$CAS_AB" P98_REAL_CC="$ORIG_CC" P98_WRAP_LOG="$CC_WRAP_LOG" CC="$CC_WRAP" "$PIONC" run --release "$PURE_AB") || :
nocr "$OUT_B2"
OUT_B2=$NOCR
if [ "$OUT_B2" != "pure_ab_ok" ]; then
  echo "FAIL: CAS B2 run output mismatch: '$OUT_B2'" >&2
  exit 1
fi
n_entries "$CAS_AB/bin"
N_BIN_B2=$N_ENTRIES
n_lines "$CC_WRAP_LOG"
WLOG_B2=$N_LINES
if [ "$N_BIN_A" -ne 1 ] || [ "$N_BIN_B1" -ne 2 ] || [ "$N_BIN_B2" -ne 2 ]; then
  echo "FAIL: shared CAS A->B->B bin counts expected 1->2->2, got ${N_BIN_A}->${N_BIN_B1}->${N_BIN_B2}" >&2
  ab_dump
  exit 1
fi
if [ "$WLOG_B1" -ne 1 ] || [ "$WLOG_B2" -ne 1 ]; then
  echo "FAIL: shared CAS A->B->B LINK count expected 1->1, got ${WLOG_B1}->${WLOG_B2}" >&2
  exit 1
fi
if [ "$UNAME_S" = "Darwin" ]; then
  OUT_C=$(PION_CACHE_DIR="$CAS_AB" CC=cc "$PIONC" run --release "$PURE_AB") || :
  nocr "$OUT_C"
  OUT_C=$NOCR
  n_entries "$CAS_AB/bin"
  N_BIN_C=$N_ENTRIES
  if [ "$OUT_C" != "pure_ab_ok" ] || [ "$N_BIN_C" -ne 3 ]; then
    echo "FAIL: macOS unset CC (apple_ld) vs CC=cc expected 3rd bin key, got ${N_BIN_C}" >&2
    ab_dump
    exit 1
  fi
fi
echo "[PASS] p98: shared CAS A->B->B pure-pkg driver-key isolation & hot hit (bins=${N_BIN_A}->${N_BIN_B1}->${N_BIN_B2}, LINK=${WLOG_B1}->${WLOG_B2})"

# 3. Cross-target Windows COFF verification (MinGW + Clang MSVC assembler/lld-link).
# The PE checks of sections 3 and 4 (stack headers, local isolation, dead data GC,
# linker diagnostics) run in one python3 at the end of section 4: each adds a record
# to PE_CHECKS and its [PASS] line to PE_PASS, printed once that python3 passed.
PE_CHECKS=""
PE_PASS=""
pe_check() {
  PE_CHECKS="${PE_CHECKS}$*${NL}"
}
pe_pass() {
  PE_PASS="${PE_PASS}$1${NL}"
}
CLANG_BIN="$(command -v clang 2>/dev/null || true)"
if [ -z "$CLANG_BIN" ] && [ -x "/c/Program Files/LLVM/bin/clang.exe" ]; then
  CLANG_BIN="/c/Program Files/LLVM/bin/clang.exe"
fi

QBE_BIN="${PION_QBE:-$ROOT_DIR/out/qbe}"
if [ "$UNAME_S" = Linux ] && [ "$(uname -m)" = x86_64 ]; then
  python3 -S "$ROOT_DIR/tests/e2e/p98_section_gc/jcc.py" "$QBE_BIN" "$TMP"
fi
if [ -x "$QBE_BIN" ]; then
  put "$TMP/dup1.ssa" <<'EOF'
export function w $dup_strong() {
@s
  ret 1
}
export function w $main() {
@s
  %r =w call $dup_strong()
  ret %r
}
EOF
  put "$TMP/dup2.ssa" <<'EOF'
export function w $dup_strong() {
@s
  ret 2
}
EOF
  "$QBE_BIN" -t amd64_win -o "$TMP/dup1.s" "$TMP/dup1.ssa"
  "$QBE_BIN" -t amd64_win -o "$TMP/dup2.s" "$TMP/dup2.ssa"

  # Same-named non-exported local `.data$pion_str_0_hdr` with `.linkonce one_only`
  # across two COFF objects must stay isolated (distinguishable first bytes
  # 'A' vs 'B') while an unreferenced 64 KB local dead data section is GC'd.
  put "$TMP/loc1.ssa" <<'EOF'
data $pion_str_0_hdr = { b "AAA_LOCAL_1111", b 0 }
data $dead_local_blob = { b "DEAD_LOCAL_BLOB_SENTINEL", z 65536 }
export function l $get_a() {
@s
  ret $pion_str_0_hdr
}
export function w $main() {
@s
  %a =l call $get_a()
  %b =l call $get_b()
  %x =l loadub %a
  %y =l loadub %b
  %x1000 =l mul %x, 1000
  %z =l add %x1000, %y
  %r =w copy %z
  ret %r
}
EOF
  put "$TMP/loc2.ssa" <<'EOF'
data $pion_str_0_hdr = { b "BBB_LOCAL_2222", b 0 }
export function l $get_b() {
@s
  ret $pion_str_0_hdr
}
EOF
  "$QBE_BIN" -t amd64_win -o "$TMP/loc1.s" "$TMP/loc1.ssa"
  "$QBE_BIN" -t amd64_win -o "$TMP/loc2.s" "$TMP/loc2.ssa"
fi

# One clang (MSVC COFF, -mbig-obj) assembles pkg_a's amd64_win .s and, with QBE,
# the four objects section 4 links with both lld-link and link.exe: <name>.o in
# $CLANG_OBJ (clang names each output after its input when given no -o).
# HAS_QBE is decided before any `cd`: QBE_BIN may be a path relative to the caller.
HAS_QBE=0
[ -x "$QBE_BIN" ] && HAS_QBE=1
if [ -n "$CLANG_BIN" ]; then
  _pwd=$PWD
  cd "$CLANG_OBJ"
  if [ "$HAS_QBE" -eq 1 ]; then
    "$CLANG_BIN" --target=x86_64-pc-windows-msvc -Wa,-mbig-obj -c "$WIN_ASM" "$TMP/dup1.s" "$TMP/dup2.s" "$TMP/loc1.s" "$TMP/loc2.s"
  else
    "$CLANG_BIN" --target=x86_64-pc-windows-msvc -Wa,-mbig-obj -c "$WIN_ASM"
  fi
  cd "$_pwd"
  echo "[PASS] p98: clang --target=x86_64-pc-windows-msvc -Wa,-mbig-obj assembled amd64_win .s"
fi

if [ -n "$MINGW_CC" ]; then
  if [ "$IS_NATIVE_MINGW" -eq 1 ]; then
    # Reuse the section-2 native GC binary ($HOST_BIN, already verified against
    # WANT_OUT) and warm CAS/PION_RT_LIB, while still exercising fail-closed
    # MINGW_NM --defined-only and explicit `[link.windows]` + `--target amd64_win`.
    # When MINGW_NM is the very `nm` section 2 ran on $HOST_BIN, its output is
    # reused (same command, same file).
    if [ "$MINGW_NM" = "nm" ] && [ "$HOST_NM_OK" -eq 1 ]; then
      WIN_NM=$HOST_NM
    else
      WIN_NM=$("$MINGW_NM" --defined-only "$HOST_BIN")
    fi
    if has_any "$WIN_NM" dead_bloat_fn_0 dead_match_jtbl_fn dead_priv_local_fn; then
      echo "FAIL: dead Pion symbols survived in MinGW amd64_win .exe" >&2
      exit 1
    fi
    app_toml link.windows "-Wl,--no-gc-sections"
    WIN_NOGC="$TMP/app_win_nogc.exe"
    CC="$MINGW_CC" "$PIONC" build --release --target amd64_win -o "$WIN_NOGC" "$WS/app"
    app_toml
    WSZ_NOGC=$(($(wc -c < "$WIN_NOGC")))
    WDIFF=$((WSZ_NOGC - SZ_GC))
    echo "[PASS] p98: MinGW native amd64_win ([link.windows] + --target amd64_win) GC=${SZ_GC}B vs no-GC=${WSZ_NOGC}B (saved ${WDIFF}B)"
    if [ "$WDIFF" -lt 32768 ]; then
      echo "FAIL: expected >=32KB savings on MinGW amd64_win (saved ${WDIFF}B)" >&2
      exit 1
    fi
  else
    WIN_EXE="$TMP/app_win_gc.exe"
    env -u PION_RT_LIB CC="$MINGW_CC" "$PIONC" build --release --target amd64_win -o "$WIN_EXE" "$WS/app"
    # MinGW GCC's default PE linker script KEEP()s `.pdata*` for C sources unless
    # compiled with `-fno-asynchronous-unwind-tables`, so check Pion QBE symbols here.
    WIN_NM=$("$MINGW_NM" --defined-only "$WIN_EXE")
    if has_any "$WIN_NM" dead_bloat_fn_0 dead_match_jtbl_fn dead_priv_local_fn; then
      echo "FAIL: dead Pion symbols survived in MinGW amd64_win .exe" >&2
      exit 1
    fi
    app_toml link.windows "-Wl,--no-gc-sections"
    WIN_NOGC="$TMP/app_win_nogc.exe"
    env -u PION_RT_LIB CC="$MINGW_CC" "$PIONC" build --release --target amd64_win -o "$WIN_NOGC" "$WS/app"
    app_toml
    WSZ_GC=$(($(wc -c < "$WIN_EXE")))
    WSZ_NOGC=$(($(wc -c < "$WIN_NOGC")))
    WDIFF=$((WSZ_NOGC - WSZ_GC))
    echo "[PASS] p98: MinGW cross amd64_win GC=${WSZ_GC}B vs no-GC=${WSZ_NOGC}B (saved ${WDIFF}B)"
    if [ "$WDIFF" -lt 32768 ]; then
      echo "FAIL: expected >=32KB savings on MinGW amd64_win (saved ${WDIFF}B)" >&2
      exit 1
    fi
  fi

  if [ -x "$QBE_BIN" ]; then
    # One driver assembles the four objects into $TMP (dup1.o dup2.o loc1.o loc2.o).
    _pwd=$PWD
    cd "$TMP"
    "$MINGW_CC" -Wa,-mbig-obj -c "$TMP/dup1.s" "$TMP/dup2.s" "$TMP/loc1.s" "$TMP/loc2.s"
    cd "$_pwd"
    # Positive control: dup1.o alone MUST link cleanly, and -Xlinker --stack -Xlinker 33554432,65536 sets PE32+ header.
    "$MINGW_CC" -Wl,--gc-sections -Xlinker --stack -Xlinker 33554432,65536 "$TMP/dup1.o" -o "$TMP/dup_ok.exe"
    pe_check "stack|dup_ok.exe|mingw"
    # Negative check: dup1.o + dup2.o MUST fail and explicitly name dup_strong.
    if "$MINGW_CC" -Wl,--gc-sections "$TMP/dup1.o" "$TMP/dup2.o" -o "$TMP/dup.exe" 2>"$TMP/dup_err.txt"; then
      echo "FAIL: duplicate strong symbol unexpectedly linked cleanly on MinGW" >&2
      exit 1
    fi
    pe_check "dup_err|dup_err.txt|MinGW"
    pe_pass "[PASS] p98: duplicate strong symbol rejected on MinGW COFF (single-obj OK, dup named dup_strong)"

    "$MINGW_CC" -Wl,--gc-sections "$TMP/loc1.o" "$TMP/loc2.o" -o "$TMP/loc_gc.exe"
    "$MINGW_CC" -Wl,--no-gc-sections "$TMP/loc1.o" "$TMP/loc2.o" -o "$TMP/loc_nogc.exe"
    pe_check "loc_mingw|loc_gc.exe|loc_nogc.exe"
    pe_pass "[PASS] p98: same-name local .linkonce one_only binding verified (get_a->AAA, get_b->BBB) & 64KB dead local data GC'd"
  fi
fi

# 4. MSVC lld-link & link.exe verification (runs whenever clang + lld-link / link.exe are available).
LLD_LINK="$(command -v lld-link 2>/dev/null || command -v lld-link-19 2>/dev/null || true)"
if [ -z "$LLD_LINK" ] && [ -x "/c/Program Files/LLVM/bin/lld-link.exe" ]; then
  LLD_LINK="/c/Program Files/LLVM/bin/lld-link.exe"
fi
MSVC_LINK=""
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*)
    VSWHERE="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
    if [ -x "$VSWHERE" ]; then
      VS_PATH=$("$VSWHERE" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>/dev/null) || :
      nocr "$VS_PATH"
      VS_PATH=$NOCR
      if [ -n "$VS_PATH" ]; then
        if command -v cygpath >/dev/null 2>&1; then
          VS_PATH_U="$(cygpath -u "$VS_PATH")"
        else
          VS_PATH_U="$VS_PATH"
        fi
        # The newest toolset's link.exe (VC/Tools/MSVC/<version>/bin/Hostx64/x64): the
        # last match of a sorted glob, as `find | sort | tail -n 1` gave, without
        # walking the whole toolset tree.
        for _l in "$VS_PATH_U"/VC/Tools/MSVC/*/bin/Hostx64/x64/link.exe; do
          [ -e "$_l" ] && MSVC_LINK=$_l
        done
      fi
    fi
    ;;
esac

if command -v cygpath >/dev/null 2>&1; then
  TMP_NAT="$(cygpath -w "$TMP")"
  NAT_SEP='\'
else
  TMP_NAT="$TMP"
  NAT_SEP='/'
fi
# The four MSVC COFF objects assembled once by clang in section 3.
COBJ_NAT="${TMP_NAT}${NAT_SEP}clang_obj${NAT_SEP}"

run_msvc_linker_checks() {
  LNAME="$1"
  LBIN="$2"
  MSYS2_ARG_CONV_EXCL="*" "$LBIN" /NOLOGO "/OUT:${TMP_NAT}${NAT_SEP}dup_${LNAME}_ok.exe" /ENTRY:main /SUBSYSTEM:CONSOLE /OPT:REF /OPT:NOICF /INCREMENTAL:NO "${COBJ_NAT}dup1.o"
  if MSYS2_ARG_CONV_EXCL="*" "$LBIN" /NOLOGO "/OUT:${TMP_NAT}${NAT_SEP}dup_${LNAME}_fail.exe" /ENTRY:main /SUBSYSTEM:CONSOLE /OPT:REF /OPT:NOICF /INCREMENTAL:NO "${COBJ_NAT}dup1.o" "${COBJ_NAT}dup2.o" >"$TMP/dup_${LNAME}_err.txt" 2>&1; then
    echo "FAIL: duplicate strong symbol unexpectedly linked cleanly on ${LNAME}" >&2
    exit 1
  fi
  pe_check "dup_err|dup_${LNAME}_err.txt|${LNAME}"
  MSYS2_ARG_CONV_EXCL="*" "$LBIN" /NOLOGO "/OUT:${TMP_NAT}${NAT_SEP}loc_${LNAME}_gc.exe" /ENTRY:main /SUBSYSTEM:CONSOLE /OPT:REF /OPT:NOICF /INCREMENTAL:NO "${COBJ_NAT}loc1.o" "${COBJ_NAT}loc2.o"
  MSYS2_ARG_CONV_EXCL="*" "$LBIN" /NOLOGO "/OUT:${TMP_NAT}${NAT_SEP}loc_${LNAME}_nogc.exe" /ENTRY:main /SUBSYSTEM:CONSOLE /OPT:NOREF /OPT:NOICF /INCREMENTAL:NO "${COBJ_NAT}loc1.o" "${COBJ_NAT}loc2.o"
  pe_check "loc_msvc|loc_${LNAME}_gc.exe|loc_${LNAME}_nogc.exe|${LNAME}"
  # Real link with unpacked `-Wl,/OPT:REF -Wl,/OPT:ICF`, `-Wl,/OPT:NOREF -Wl,/INCREMENTAL:NO`,
  # and `/STACK:33554432,65536` (verified against PE32+ Optional Header).
  MSYS2_ARG_CONV_EXCL="*" "$LBIN" /NOLOGO "/OUT:${TMP_NAT}${NAT_SEP}stack_rc_${LNAME}.exe" /ENTRY:main /SUBSYSTEM:CONSOLE /STACK:33554432,65536 /OPT:REF /OPT:NOICF /INCREMENTAL:NO "${COBJ_NAT}dup1.o"
  pe_check "stack|stack_rc_${LNAME}.exe|${LNAME}_direct"
  if [ "$LNAME" = "lld" ]; then
    MSYS2_ARG_CONV_EXCL="*" "$CLANG_BIN" --target=x86_64-pc-windows-msvc -fuse-ld=lld -nostdlib \
      -Wl,/ENTRY:main -Wl,/SUBSYSTEM:CONSOLE -Wl,/OPT:REF -Wl,/OPT:ICF -Wl,/INCREMENTAL:NO \
      "${COBJ_NAT}dup1.o" -o "${TMP_NAT}${NAT_SEP}opt_combo_${LNAME}.exe"
    MSYS2_ARG_CONV_EXCL="*" "$CLANG_BIN" --target=x86_64-pc-windows-msvc -fuse-ld=lld -nostdlib \
      -Wl,/ENTRY:main -Wl,/SUBSYSTEM:CONSOLE -Wl,/OPT:NOREF -Wl,/INCREMENTAL:NO \
      "${COBJ_NAT}dup1.o" -o "${TMP_NAT}${NAT_SEP}opt_noref_${LNAME}.exe"
    MSYS2_ARG_CONV_EXCL="*" "$CLANG_BIN" --target=x86_64-pc-windows-msvc -fuse-ld=lld -nostdlib \
      -Wl,/ENTRY:main -Wl,/SUBSYSTEM:CONSOLE -Xlinker /STACK:33554432,65536 -Wl,/OPT:REF -Wl,/OPT:NOICF -Wl,/INCREMENTAL:NO \
      "${COBJ_NAT}dup1.o" -o "${TMP_NAT}${NAT_SEP}stack_rc_clang_${LNAME}.exe"
    pe_check "stack|stack_rc_clang_${LNAME}.exe|${LNAME}_clang_xlinker"
  fi
  pe_pass "[PASS] p98: ${LNAME} MSVC COFF dup_strong rejection + local isolation + /OPT:REF 64KB dead data GC + /STACK:33554432,65536 PE32+ header"
}

RAN_LLD_LINK=0
RAN_MSVC_LINK=0
if [ -n "$CLANG_BIN" ] && [ -x "$QBE_BIN" ]; then
  if [ -n "$LLD_LINK" ]; then
    run_msvc_linker_checks lld "$LLD_LINK"
    RAN_LLD_LINK=1
  fi
  if [ -n "$MSVC_LINK" ] && [ -x "$MSVC_LINK" ]; then
    run_msvc_linker_checks msvc "$MSVC_LINK"
    RAN_MSVC_LINK=1
  fi
fi

# The PE checks of sections 3 and 4, one record per line (files relative to $TMP): `stack|<exe>|<label>`
# (PE32+ stack reserve/commit), `dup_err|<log>|<linker>` (the duplicate-symbol error
# names dup_strong), `loc_mingw|<gc exe>|<no-gc exe>`, `loc_msvc|<gc>|<no-gc>|<linker>`.
if [ -n "$PE_CHECKS" ]; then
  python3 -S - "$UNAME_S" "$TMP" "$PE_CHECKS" <<'PYEOF'
import os, re, struct, subprocess, sys
uname_s = sys.argv[1]
on_windows = uname_s.startswith(("MINGW", "MSYS", "CYGWIN"))

def check_stack(exe, label):
    data = open(exe, "rb").read()
    assert data[:2] == b"MZ", f"FAIL({label}): not MZ PE"
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    assert data[pe_off:pe_off + 4] == b"PE\0\0", f"FAIL({label}): missing PE signature"
    opt_off = pe_off + 24
    magic = struct.unpack_from("<H", data, opt_off)[0]
    assert magic == 0x20B, f"FAIL({label}): expected PE32+ magic 0x20B, got {hex(magic)}"
    reserve, commit = struct.unpack_from("<QQ", data, opt_off + 72)
    assert reserve == 33554432 and commit == 65536, \
        f"FAIL({label}): expected stack reserve=33554432 commit=65536, got reserve={reserve} commit={commit}"

def check_dup_err(log, lname):
    txt = open(log, "rb").read()
    if b"dup_strong" not in txt:
        sys.exit(f"FAIL: {lname} duplicate strong symbol error did not name dup_strong: {txt.decode(errors='replace')}")

def check_loc_mingw(gc_exe, nogc_exe):
    gc_bytes = open(gc_exe, "rb").read()
    nogc_sz = os.path.getsize(nogc_exe)
    pos_a = gc_bytes.find(b"AAA_LOCAL_1111")
    pos_b = gc_bytes.find(b"BBB_LOCAL_2222")
    assert pos_a >= 0, "FAIL: loc1 local string missing"
    assert pos_b >= 0, "FAIL: loc2 local string missing (merged across .o!)"
    assert pos_a != pos_b, "FAIL: local strings aliased to same offset"
    assert b"DEAD_LOCAL_BLOB_SENTINEL" not in gc_bytes, "FAIL: dead local 64KB data survived GC"
    assert nogc_sz - len(gc_bytes) >= 65536, f"FAIL: expected >=64KB savings from local dead data GC (saved {nogc_sz - len(gc_bytes)}B)"
    if on_windows:
        rc = subprocess.run([gc_exe]).returncode
        assert rc == 65066, f"FAIL: expected exit code 65066 (ord('A')*1000+ord('B')), got {rc}"
        return
    dis = subprocess.check_output(["x86_64-w64-mingw32-objdump", "-d", gc_exe], text=True)
    dat = subprocess.check_output(["x86_64-w64-mingw32-objdump", "-s", "-j", ".data", gc_exe], text=True)
    mem = {}
    for line in dat.splitlines():
        m = re.match(r"^\s*([0-9a-fA-F]+)\s+((?:[0-9a-fA-F]{8}\s+){1,4})", line)
        if not m:
            continue
        va = int(m.group(1), 16)
        hex_str = "".join(m.group(2).split())
        raw = bytes.fromhex(hex_str)
        for off, b in enumerate(raw):
            mem[va + off] = b
    def read_cstr(va):
        out = bytearray()
        while va in mem and mem[va] != 0 and len(out) < 64:
            out.append(mem[va])
            va += 1
        return bytes(out)
    cur_fn = None
    fn_va = {}
    for line in dis.splitlines():
        mf = re.match(r"^[0-9a-fA-F]+\s+<([^>]+)>:", line)
        if mf:
            cur_fn = mf.group(1)
            continue
        if cur_fn in ("get_a", "get_b") and "lea" in line and "%rip" in line and "#" in line:
            mt = re.search(r"#\s*([0-9a-fA-F]+)", line)
            if mt and cur_fn not in fn_va:
                fn_va[cur_fn] = int(mt.group(1), 16)
    assert "get_a" in fn_va and "get_b" in fn_va, f"FAIL: could not resolve RIP targets for get_a/get_b: {fn_va}"
    sa = read_cstr(fn_va["get_a"])
    sb = read_cstr(fn_va["get_b"])
    assert sa == b"AAA_LOCAL_1111", f"FAIL: get_a resolved to {sa!r}, expected b'AAA_LOCAL_1111'"
    assert sb == b"BBB_LOCAL_2222", f"FAIL: get_b resolved to {sb!r}, expected b'BBB_LOCAL_2222'"

def check_loc_msvc(gc_exe, nogc_exe, lname):
    gc_bytes = open(gc_exe, "rb").read()
    nogc_sz = os.path.getsize(nogc_exe)
    assert b"AAA_LOCAL_1111" in gc_bytes, f"FAIL: {lname} loc1 local string missing"
    assert b"BBB_LOCAL_2222" in gc_bytes, f"FAIL: {lname} loc2 local string missing"
    assert b"DEAD_LOCAL_BLOB_SENTINEL" not in gc_bytes, f"FAIL: {lname} dead local 64KB data survived /OPT:REF"
    assert nogc_sz - len(gc_bytes) >= 65536, f"FAIL: {lname} expected >=64KB savings (saved {nogc_sz - len(gc_bytes)}B)"
    if on_windows:
        rc = subprocess.run([gc_exe]).returncode
        assert rc == 65066, f"FAIL: {lname} expected exit code 65066, got {rc}"

checks = {"stack": check_stack, "dup_err": check_dup_err, "loc_mingw": check_loc_mingw, "loc_msvc": check_loc_msvc}
n = 0
tmp = sys.argv[2]
for rec in sys.argv[3].splitlines():
    if rec:
        kind, *args = rec.split("|")
        # File names are relative to $TMP (passed on its own so MSYS2 converts it for
        # the native Windows python3); the last field of `stack`/`dup_err`/`loc_msvc`
        # is a label.
        n_files = {"stack": 1, "dup_err": 1, "loc_mingw": 2, "loc_msvc": 2}[kind]
        args = [os.path.join(tmp, a) for a in args[:n_files]] + args[n_files:]
        checks[kind](*args)
        n += 1
assert n > 0, "FAIL: no PE check records"
PYEOF
  printf '%s' "$PE_PASS"
fi
if [ "${CI:-}" = "true" ] || [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  case "$UNAME_S" in
    MINGW*|MSYS*|CYGWIN*)
      if [ "$RAN_LLD_LINK" -ne 1 ] || [ "$RAN_MSVC_LINK" -ne 1 ]; then
        echo "FAIL: Windows CI requires BOTH lld-link (ran=${RAN_LLD_LINK}) and Microsoft link.exe (ran=${RAN_MSVC_LINK}) to pass (clang=${CLANG_BIN:-none} lld-link=${LLD_LINK:-none} link.exe=${MSVC_LINK:-none})" >&2
        exit 1
      fi
      ;;
  esac
fi

# 5. End-to-end pion.toml -> pionc build --target amd64_win -> clang-cl /link forwarding
# verified via native C `clang-cl` shim invoking `clang --driver-mode=cl -###`.
if [ -n "$CLANG_BIN" ]; then
  put "$TMP/clang_cl_shim.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <process.h>
/* Quote a single argv element using Microsoft CRT CommandLineToArgvW rules so
 * _spawnvp preserves spaces/quotes (e.g. C:\Program Files\LLVM\bin\clang.exe). */
static char *quote_win_arg(const char *arg) {
    int need_quote = (*arg == '\0');
    for (const char *p = arg; *p; p++) {
        if (*p == ' ' || *p == '\t' || *p == '"') {
            need_quote = 1;
            break;
        }
    }
    if (!need_quote) {
        size_t len = strlen(arg);
        char *out = (char *)malloc(len + 1);
        if (!out) return NULL;
        memcpy(out, arg, len + 1);
        return out;
    }
    size_t cap = strlen(arg) * 2 + 3;
    char *out = (char *)malloc(cap);
    if (!out) return NULL;
    char *w = out;
    *w++ = '"';
    for (const char *p = arg; *p; ) {
        size_t bs = 0;
        while (*p == '\\') { bs++; p++; }
        if (*p == '\0') {
            for (size_t i = 0; i < bs * 2; i++) *w++ = '\\';
            break;
        } else if (*p == '"') {
            for (size_t i = 0; i < bs * 2 + 1; i++) *w++ = '\\';
            *w++ = '"';
            p++;
        } else {
            for (size_t i = 0; i < bs; i++) *w++ = '\\';
            *w++ = *p++;
        }
    }
    *w++ = '"';
    *w = '\0';
    return out;
}
#else
#include <sys/wait.h>
#include <unistd.h>
#endif

int main(int argc, char **argv) {
    int is_compile = 0;
    const char *out_path = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-c") == 0) is_compile = 1;
        if (strcmp(argv[i], "-o") == 0 && i + 1 < argc) out_path = argv[i + 1];
    }
    if (is_compile) {
        if (out_path) {
            FILE *f = fopen(out_path, "wb");
            if (f) { fputs("OBJ", f); fclose(f); }
        }
        return 0;
    }
    const char *argv_log = getenv("P98_CL_ARGV_LOG");
    if (argv_log && *argv_log) {
        FILE *f = fopen(argv_log, "w");
        if (f) {
            for (int i = 1; i < argc; i++) {
                fputs(argv[i], f);
                fputc('\n', f);
            }
            fclose(f);
        }
    }
    const char *dry_log = getenv("P98_CL_DRY_LOG");
    const char *real_clang = getenv("P98_REAL_CLANG");
    if (!real_clang || !*real_clang) real_clang = "clang";
    char **nargv = (char **)malloc((size_t)(argc + 5) * sizeof(char *));
    if (!nargv) return 127;
    int k = 0;
    nargv[k++] = (char *)real_clang;
    nargv[k++] = "--driver-mode=cl";
    nargv[k++] = "--target=x86_64-pc-windows-msvc";
    nargv[k++] = "-###";
    for (int i = 1; i < argc; i++) nargv[k++] = argv[i];
    nargv[k] = NULL;
    int rc = 0;
#ifdef _WIN32
    if (dry_log && *dry_log) freopen(dry_log, "w", stderr);
    char **qargv = (char **)malloc((size_t)(k + 1) * sizeof(char *));
    if (!qargv) { free(nargv); return 127; }
    for (int i = 0; i < k; i++) {
        qargv[i] = quote_win_arg(nargv[i]);
        if (!qargv[i]) {
            for (int j = 0; j < i; j++) free(qargv[j]);
            free(qargv);
            free(nargv);
            return 127;
        }
    }
    qargv[k] = NULL;
    rc = (int)_spawnvp(_P_WAIT, real_clang, (const char *const *)qargv);
    for (int i = 0; i < k; i++) free(qargv[i]);
    free(qargv);
#else
    pid_t pid = fork();
    if (pid == 0) {
        if (dry_log && *dry_log) {
            if (!freopen(dry_log, "w", stderr)) _exit(126);
        }
        execvp(real_clang, nargv);
        _exit(127);
    }
    int st = 0;
    if (pid > 0 && waitpid(pid, &st, 0) > 0 && WIFEXITED(st)) {
        rc = WEXITSTATUS(st);
    } else {
        rc = 127;
    }
#endif
    free(nargv);
    if (rc == 0 && out_path) {
        FILE *f = fopen(out_path, "wb");
        if (f) { fputs("EXE", f); fclose(f); }
    }
    return rc;
}
EOF
  CL_SHIM="$CL_DIR/clang-cl"
  case "$UNAME_S" in
    MINGW*|MSYS*|CYGWIN*) CL_SHIM="$CL_DIR/clang-cl.exe" ;;
  esac
  "$ORIG_CC" -O1 "$TMP/clang_cl_shim.c" -o "$CL_SHIM"
  DUMMY_RT="$TMP/dummy_win_rt.a"
  printf '!<arch>\n' > "$DUMMY_RT"
  put "$CL_PKG/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, "cl_ok")
  0
}
EOF
  CLANG_BIN_NAT="$CLANG_BIN"
  if command -v cygpath >/dev/null 2>&1; then
    CLANG_BIN_NAT="$(cygpath -w "$CLANG_BIN")"
  fi
  CL_CASES="bare_noref multi_wl stack_rc wl_stack_map wl_stack_rc_map"
  for CASE in $CL_CASES; do
    if [ "$CASE" = "bare_noref" ]; then
      FLAGS_LINE='flags = ["/OPT:NOREF"]'
    elif [ "$CASE" = "multi_wl" ]; then
      FLAGS_LINE='flags = ["-Wl,/OPT:NOREF,/INCREMENTAL:NO"]'
    elif [ "$CASE" = "stack_rc" ]; then
      FLAGS_LINE='flags = ["/STACK:33554432,65536"]'
    elif [ "$CASE" = "wl_stack_map" ]; then
      FLAGS_LINE='flags = ["-Wl,--stack,33554432,/MAP"]'
    else
      FLAGS_LINE='flags = ["-Wl,--stack,33554432,65536,/MAP"]'
    fi
    put "$CL_PKG/pion.toml" <<EOF
[package]
name = "cl_pkg"
version = "0.1.0"

[link.windows]
$FLAGS_LINE
EOF
    # Each case writes logs of its own name ($TMP is fresh): all five are checked
    # by one python3 after the loop.
    CL_ARGV_LOG_NAT="${TMP_NAT}${NAT_SEP}cl_argv_${CASE}.log"
    CL_DRY_LOG_NAT="${TMP_NAT}${NAT_SEP}cl_dry_${CASE}.log"
    PION_CACHE_DIR="$TMP/cas_cl_shared" \
      PION_RT_LIB="$DUMMY_RT" \
      P98_REAL_CLANG="$CLANG_BIN_NAT" \
      P98_CL_ARGV_LOG="$CL_ARGV_LOG_NAT" \
      P98_CL_DRY_LOG="$CL_DRY_LOG_NAT" \
      CC="$CL_SHIM" \
      "$PIONC" build --release --target amd64_win -o "$TMP/cl_out_${CASE}.exe" "$CL_PKG"
  done
  # shellcheck disable=SC2086
  python3 -S - "$TMP" $CL_CASES <<'PYEOF'
import os, sys
tmp = sys.argv[1]
for case in sys.argv[2:]:
    argv_lines = [l.strip() for l in open(os.path.join(tmp, f"cl_argv_{case}.log")).read().splitlines() if l.strip()]
    dry_txt = open(os.path.join(tmp, f"cl_dry_{case}.log")).read()
    assert "/link" in argv_lines, f"FAIL({case}): /link missing from clang-cl argv: {argv_lines}"
    link_idx = argv_lines.index("/link")
    before = [a.upper() for a in argv_lines[:link_idx]]
    after = [a.upper() for a in argv_lines[link_idx + 1:]]
    for a in before:
        assert not a.startswith("/OPT:") and not a.startswith("-OPT:") and not a.startswith("/INCREMENTAL") and not a.startswith("-INCREMENTAL") and not a.startswith("/STACK:") and not a.startswith("-STACK:"), \
            f"FAIL({case}): linker opt leaked before /link: {argv_lines}"
    assert "argument unused during compilation" not in dry_txt, \
        f"FAIL({case}): clang --driver-mode=cl reported unused argument:\n{dry_txt}"
    dry_up = dry_txt.upper()
    if case == "stack_rc":
        assert "/STACK:33554432,65536" in after, f"FAIL({case}): intact /STACK:33554432,65536 missing after /link: {after}"
        assert "65536" not in before and "65536" not in after, f"FAIL({case}): comma-split 65536 leaked into argv: {argv_lines}"
        assert "/STACK:16777216" not in after, f"FAIL({case}): conflicting default /STACK:16777216 after /link: {after}"
        assert "/STACK:33554432,65536" in dry_up, f"FAIL({case}): clang -### linker line missing /STACK:33554432,65536:\n{dry_txt}"
    elif case == "wl_stack_map":
        assert "/STACK:33554432" in after, f"FAIL({case}): /STACK:33554432 missing after /link: {after}"
        assert "/MAP" in after, f"FAIL({case}): standalone /MAP missing after /link: {after}"
        assert "/STACK:16777216" not in after, f"FAIL({case}): conflicting default /STACK:16777216 after /link: {after}"
        assert '"/MAP"' in dry_up or " /MAP" in dry_up, f"FAIL({case}): clang -### linker line missing /MAP:\n{dry_txt}"
        assert "/STACK:33554432" in dry_up, f"FAIL({case}): clang -### linker line missing /STACK:33554432:\n{dry_txt}"
    elif case == "wl_stack_rc_map":
        assert "/STACK:33554432,65536" in after, f"FAIL({case}): intact /STACK:33554432,65536 missing after /link: {after}"
        assert "/MAP" in after, f"FAIL({case}): standalone /MAP missing after /link: {after}"
        assert "65536" not in before and "65536" not in after, f"FAIL({case}): comma-split 65536 leaked into argv: {argv_lines}"
        assert "/STACK:16777216" not in after, f"FAIL({case}): conflicting default /STACK:16777216 after /link: {after}"
        assert '"/MAP"' in dry_up or " /MAP" in dry_up, f"FAIL({case}): clang -### linker line missing /MAP:\n{dry_txt}"
        assert "/STACK:33554432,65536" in dry_up, f"FAIL({case}): clang -### linker line missing /STACK:33554432,65536:\n{dry_txt}"
    else:
        assert "/OPT:NOREF" in after, f"FAIL({case}): /OPT:NOREF missing after /link: {after}"
        assert "/OPT:REF" not in after, f"FAIL({case}): conflicting /OPT:REF after /link: {after}"
        assert "/INCREMENTAL:NO" in after, f"FAIL({case}): /INCREMENTAL:NO missing after /link: {after}"
        assert "/OPT:NOREF" in dry_up, f"FAIL({case}): clang -### linker line missing /OPT:NOREF:\n{dry_txt}"
        assert '"/OPT:REF"' not in dry_up and " /OPT:REF" not in dry_up, \
            f"FAIL({case}): clang -### linker line unexpectedly has /OPT:REF:\n{dry_txt}"
PYEOF
  echo "[PASS] p98: pion.toml -> pionc -> clang-cl /link forwarding verified via clang --driver-mode=cl -### (5 cases incl. /STACK:reserve,commit & trailing /MAP)"
fi

# Join the two big-obj builds of section 3.
if [ -n "$CBIG_PID" ]; then
  if ! bg_join "$CBIG_PID" "$TMP/cbig.log"; then
    CBIG_PID=""
    echo "FAIL: p98: c_sources >65,600-section COFF big-obj build failed" >&2
    exit 1
  fi
  CBIG_PID=""
  echo "[PASS] p98: real manifest c_sources >65,600-section COFF big-obj compiled & linked via pionc"
fi
if [ -n "$BIGOBJ_PID" ]; then
  if ! bg_join "$BIGOBJ_PID" "$TMP/bigobj.log"; then
    BIGOBJ_PID=""
    echo "FAIL: p98: 66,000-section COFF big-obj assemble/archive/GC-link failed" >&2
    exit 1
  fi
  BIGOBJ_PID=""
  echo "[PASS] p98: 66,000-section COFF big-obj assembled, archived, and GC-linked"
fi

# ---------------------------------------------------------------------------
# Cross-package generic monomorphization weak/COMDAT link-time deduplication
# ---------------------------------------------------------------------------

put "$WMONO_WS/pion.toml" << 'EOF'
[workspace]
members = ["lib", "pkg_a", "pkg_b", "app"]
EOF

put "$WMONO_WS/lib/pion.toml" << 'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF

put "$WMONO_WS/lib/src/lib.pion" << 'EOF'
pub struct Box[T] {
  pub item : T
}

pub fn Box::tag_with[T : Eq](self : Box[T], other : T, prefix : String, render : (T) -> String) -> String {
  let label = if self.item == other { prefix + "=:" } else { prefix + ":" }
  let f = fn(s : String) -> String { label + s }
  f(render(self.item))
}

pub fn pair_eq[T : Eq](a : T, b : T) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < 3 {
    let _note = "pair_eq"
    if a == b { acc = acc + 1 }
    i = i + 1
  }
  if acc > 0 { 1 } else { 0 }
}

pub fn same[T : Eq](a : T, b : T) -> Bool {
  a == b
}
EOF

put "$WMONO_WS/pkg_a/pion.toml" << 'EOF'
[package]
name = "pkg_a"
version = "0.1.0"

[dependencies]
lib = { path = "../lib" }
EOF

put "$WMONO_WS/pkg_a/src/lib.pion" << 'EOF'
import "lib"

pub fn run_a(x : String, n : Int) -> String {
  let b = lib::Box::{ item: x }
  let s = b.tag_with("other", "A", fn(v : String) -> String { v + "!" })
  let e1 = lib::pair_eq(s, s)
  let e2 = lib::pair_eq(n, 7)
  s + "#" + (e1 + e2).to_string() + "#" + tally(n, 2)
}

pub fn same_fn_a() -> (Int, Int) -> Bool {
  lib::same
}
EOF

# A second unit of pkg_a: synthesized `Map[Int, Int]` / radix helpers used from
# several objects and packages (weak, one copy after the link).
put "$WMONO_WS/pkg_a/src/tally.pion" << 'EOF'
pub fn tally(n : Int, mul : Int) -> String {
  let m : Map[Int, Int] = Map::new()
  m.set(n, n * mul)
  m.set(n + 1, 1)
  m.remove(n + 1)
  m.get(n).unwrap_or(-1).to_string() + ":" + (n + 8).to_string(radix=16) + ":" + m.keys().length().to_string()
}
EOF

put "$WMONO_WS/pkg_b/pion.toml" << 'EOF'
[package]
name = "pkg_b"
version = "0.1.0"

[dependencies]
lib = { path = "../lib" }
EOF

put "$WMONO_WS/pkg_b/src/lib.pion" << 'EOF'
import "lib"

pub fn run_b(x : String, n : Int) -> String {
  let b = lib::Box::{ item: x }
  let s = b.tag_with("lo", "B", fn(v : String) -> String { v + "?" })
  let e1 = lib::pair_eq(s, "nope")
  let e2 = lib::pair_eq(n, 9)
  let m : Map[Int, Int] = Map::new()
  m.set(n, n * 3)
  s + "#" + (e1 + e2).to_string() + "#" + m.get(n).unwrap_or(-1).to_string() + ":" + (n + 8).to_string(radix=16)
}

pub fn same_fn_b() -> (Int, Int) -> Bool {
  lib::same
}
EOF

put "$WMONO_WS/app/pion.toml" << 'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
pkg_a = { path = "../pkg_a" }
pkg_b = { path = "../pkg_b" }
EOF

put "$WMONO_WS/app/src/main.pion" << 'EOF'
import "pkg_a"
import "pkg_b"

pub fn main(world : World) -> Int {
  let a = pkg_a::run_a("hi", 7)
  let b = pkg_b::run_b("lo", 9)
  // One instance of `lib::same[Int]` reached from two packages: the same
  // function value on every backend (one weak definition after the link).
  let fa = pkg_a::same_fn_a()
  let fb = pkg_b::same_fn_b()
  io_println(world, a + "|" + b + "|" + physical_equal(fa, fb).to_string() + fa(3, 3).to_string() + fb(3, 4).to_string())
  0
}
EOF

WMONO_EXPECT="A:hi!#2#14:f:1|B=:lo?#1#27:11|truetruefalse"
WMONO_DEV="$TMP/wmono_dev"
WMONO_REL="$TMP/wmono_rel"
WMONO_ASM="$TMP/wmono_asm"
if [ "$IS_NATIVE_WIN" -eq 1 ]; then
  WMONO_DEV="$WMONO_DEV.exe"
  WMONO_REL="$WMONO_REL.exe"
  WMONO_ASM="$WMONO_ASM.exe"
fi

PION_NO_ELF_LINK=1 PION_CACHE_DIR="$WMONO_CAS" "$PIONC" build "$WMONO_WS/app" -o "$WMONO_DEV"
WMONO_GOT_DEV=$("$WMONO_DEV") || :
nocr "$WMONO_GOT_DEV"
WMONO_GOT_DEV=$NOCR
if [ "$WMONO_GOT_DEV" != "$WMONO_EXPECT" ]; then
  echo "FAIL: p98 weak mono dev output: got '$WMONO_GOT_DEV', want '$WMONO_EXPECT'" >&2
  exit 1
fi

PION_NO_ELF_LINK=1 PION_CACHE_DIR="$WMONO_CAS" "$PIONC" build --release "$WMONO_WS/app" -o "$WMONO_REL"
WMONO_GOT_REL=$("$WMONO_REL") || :
nocr "$WMONO_GOT_REL"
WMONO_GOT_REL=$NOCR
if [ "$WMONO_GOT_REL" != "$WMONO_EXPECT" ]; then
  echo "FAIL: p98 weak mono release output: got '$WMONO_GOT_REL', want '$WMONO_EXPECT'" >&2
  exit 1
fi

PION_NO_ELF_LINK=1 PION_CACHE_DIR="$WMONO_CAS_ASM" PION_NO_DIRECT_OBJ=1 "$PIONC" build "$WMONO_WS/app" -o "$WMONO_ASM"
WMONO_GOT_ASM=$("$WMONO_ASM") || :
nocr "$WMONO_GOT_ASM"
WMONO_GOT_ASM=$NOCR
if [ "$WMONO_GOT_ASM" != "$WMONO_EXPECT" ]; then
  echo "FAIL: p98 weak mono PION_NO_DIRECT_OBJ=1 output: got '$WMONO_GOT_ASM', want '$WMONO_EXPECT'" >&2
  exit 1
fi

if [ "$IS_NATIVE_WIN" -eq 0 ] && command -v nm >/dev/null 2>&1; then
  # One `nm -A` over every object (two on Darwin, whose weak checks read `nm -m`)
  # and one over the three binaries, each read by one awk: the same per-object and
  # per-binary line matches as one nm + grep per object, check and binary before.
  # nm errors are ignored as before (`nm ... 2>/dev/null | grep`).
  WMONO_OBJS=""
  for obj in "$WMONO_CAS"/obj/*.o; do
    [ -f "$obj" ] || continue
    WMONO_OBJS="${WMONO_OBJS}${obj}${NL}"
  done
  # Prints "<objects with a weak __mono_> <objects with a weak vmap_set_vm_Int_Int>
  # <first object with a local pion_vmap_ helper, or ->". Lines are `<obj>:<nm line>`
  # (GNU) or `<obj>: <nm line>` (llvm-nm); `@@PLAIN` starts Darwin's plain `nm -A`.
  WMONO_OBJ_AWK='
    BEGIN {
      n = split(ENVIRON["P98_OBJS"], list, "\n"); plain = (darwin == 0)
      for (i = 1; i <= n; i++) if (list[i] != "") { file[++nf] = list[i] }
    }
    $0 == "@@PLAIN" { plain = 1; next }
    {
      f = ""
      for (i = 1; i <= nf; i++) {
        p = file[i] ":"
        if (substr($0, 1, length(p)) == p) { f = file[i]; rest = substr($0, length(p) + 1); break }
      }
      if (f == "") next
      sub(/^ /, "", rest)
      if (darwin) {
        if (!plain) {
          if (rest ~ /weak private external.*__mono_/) mono[f] = 1
          if (rest ~ /weak private external _pion_vmap_set_vm_Int_Int$/) vmap[f] = 1
          next
        }
      } else {
        if (rest ~ / [Ww] .*__mono_/) mono[f] = 1
        if (rest ~ / [Ww] pion_vmap_set_vm_Int_Int$/) vmap[f] = 1
      }
      if (rest ~ / t _?pion_vmap_/ && !(f in loc)) loc[f] = 1
    }
    END {
      m = 0; v = 0; l = "-"
      for (i = 1; i <= nf; i++) {
        if (file[i] in mono) m++
        if (file[i] in vmap) v++
        if (l == "-" && (file[i] in loc)) l = file[i]
      }
      print m, v, l
    }'
  WMONO_DARWIN=0
  [ "$UNAME_S" = "Darwin" ] && WMONO_DARWIN=1
  if [ -n "$WMONO_OBJS" ]; then
    # shellcheck disable=SC2086
    WMONO_OBJ_RES=$(
      IFS=$NL
      set -f
      {
        if [ "$WMONO_DARWIN" -eq 1 ]; then
          nm -A -m $WMONO_OBJS 2>/dev/null || :
          echo "@@PLAIN"
        fi
        nm -A $WMONO_OBJS 2>/dev/null || :
      } | P98_OBJS="$WMONO_OBJS" awk -v darwin="$WMONO_DARWIN" "$WMONO_OBJ_AWK"
    )
  else
    WMONO_OBJ_RES="0 0 -"
  fi
  WMONO_OBJ_CNT=${WMONO_OBJ_RES%% *}
  WVMAP_OBJ_CNT=${WMONO_OBJ_RES#* }
  WVMAP_LOCAL_OBJ=${WVMAP_OBJ_CNT#* }
  WVMAP_OBJ_CNT=${WVMAP_OBJ_CNT%% *}
  if [ "$WVMAP_LOCAL_OBJ" != "-" ]; then
    echo "FAIL: p98 weak vmap: local vmap helper in $WVMAP_LOCAL_OBJ" >&2
    nm "$WVMAP_LOCAL_OBJ" | grep pion_vmap_ >&2
    exit 1
  fi
  if [ "$WVMAP_OBJ_CNT" -lt 2 ]; then
    echo "FAIL: p98 weak vmap expected >= 2 .o files with a weak pion_vmap_set_vm_Int_Int, found $WVMAP_OBJ_CNT" >&2
    exit 1
  fi
  if [ "$WMONO_OBJ_CNT" -lt 2 ]; then
    echo "FAIL: p98 weak mono expected >= 2 weak .o files, found $WMONO_OBJ_CNT" >&2
    exit 1
  fi
  # Per binary, in order: "<chunk-prefixed mono lines> <count of each sym below>".
  WMONO_SYMS="tag_with__mono_ pair_eq__mono_Int pair_eq__mono_String pion_vmap_set_vm_Int_Int$ __pion_int_to_str_radix$"
  WMONO_BIN_RES=$(nm -A "$WMONO_DEV" "$WMONO_REL" "$WMONO_ASM" 2>/dev/null | awk \
    -v b1="$WMONO_DEV" -v b2="$WMONO_REL" -v b3="$WMONO_ASM" -v syms="$WMONO_SYMS" '
    BEGIN { bin[1] = b1; bin[2] = b2; bin[3] = b3; ns = split(syms, sym, " ") }
    {
      k = 0
      for (i = 1; i <= 3; i++) {
        p = bin[i] ":"
        if (substr($0, 1, length(p)) == p) { k = i; rest = substr($0, length(p) + 1); break }
      }
      if (k == 0) next
      sub(/^ /, "", rest)
      if (rest ~ /pion_pkg_u[0-9a-f]+_.*__mono_/) dup[k]++
      for (j = 1; j <= ns; j++) if (rest ~ (" [TtWw] .*" sym[j])) cnt[k, j]++
    }
    END {
      for (i = 1; i <= 3; i++) {
        line = dup[i] + 0
        for (j = 1; j <= ns; j++) line = line " " (cnt[i, j] + 0)
        print line
      }
    }') || :
  _k=0
  for bin in "$WMONO_DEV" "$WMONO_REL" "$WMONO_ASM"; do
    _k=$((_k + 1))
    # Line _k of the awk result.
    _r=$WMONO_BIN_RES
    _i=1
    while [ "$_i" -lt "$_k" ]; do _r=${_r#*"$NL"}; _i=$((_i + 1)); done
    _r=${_r%%"$NL"*}
    # shellcheck disable=SC2086
    set -- $_r
    DUP_PREF=${1:-0}
    if [ "$DUP_PREF" -ne 0 ]; then
      echo "FAIL: p98 weak mono found $DUP_PREF chunk-prefixed mono syms in $bin" >&2
      nm "$bin" | grep -E "pion_pkg_u[0-9a-f]+_.*__mono_" >&2 || true
      exit 1
    fi
    shift || :
    for sym in $WMONO_SYMS; do
      CNT=${1:-0}
      shift || :
      if [ "$CNT" -ne 1 ]; then
        echo "FAIL: p98 weak mono expected 1 definition of '${sym}' in $bin, found $CNT" >&2
        nm "$bin" | grep "__mono_" >&2 || true
        exit 1
      fi
    done
  done
fi

WMONO_ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ "$IS_NATIVE_WIN" -eq 0 ] && [ -n "$WMONO_ASAN_RT" ] && [ -f "$WMONO_ASAN_RT" ]; then
  WMONO_CC="${CC:-cc}"
  if [ -f "${WMONO_ASAN_RT}.cc" ]; then
    WMONO_CC="$(cat "${WMONO_ASAN_RT}.cc")"
  fi
  printf '#!/bin/sh\nexec "%s" -fsanitize=address "$@"\n' "$WMONO_CC" > "$TMP/wmono_cc_asan.sh"
  chmod +x "$TMP/wmono_cc_asan.sh"
  WMONO_ASAN="$TMP/wmono_asan"
  CC="$TMP/wmono_cc_asan.sh" PION_RT_LIB="$WMONO_ASAN_RT" PION_CACHE_DIR="$WMONO_CAS" "$PIONC" build "$WMONO_WS/app" -o "$WMONO_ASAN"
  WMONO_GOT_ASAN=$("$WMONO_ASAN") || :
  nocr "$WMONO_GOT_ASAN"
  WMONO_GOT_ASAN=$NOCR
  if [ "$WMONO_GOT_ASAN" != "$WMONO_EXPECT" ]; then
    echo "FAIL: p98 weak mono ASan output: got '$WMONO_GOT_ASAN', want '$WMONO_EXPECT'" >&2
    exit 1
  fi
fi

WMONO_WASM="$TMP/wmono.wasm"
PION_CACHE_DIR="$WMONO_CAS" "$PIONC" build --target wasm32 "$WMONO_WS/app" -o "$WMONO_WASM"
if [ ! -s "$WMONO_WASM" ]; then
  echo "FAIL: p98 weak mono wasm32 output missing or empty" >&2
  exit 1
fi
if command -v node >/dev/null 2>&1; then
  for WFLAG in "" --release; do
    PION_CACHE_DIR="$WMONO_CAS" PION_NO_WASM_OPT=1 "$PIONC" build $WFLAG --target wasm32 "$WMONO_WS/app" -o "$WMONO_WASM"
    WMONO_GOT_WASM=$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$WMONO_WASM") || :
    nocr "$WMONO_GOT_WASM"
    if [ "$NOCR" != "$WMONO_EXPECT" ]; then
      echo "FAIL: p98 weak mono wasm32 ${WFLAG:-dev} output: got '$NOCR', want '$WMONO_EXPECT'" >&2
      exit 1
    fi
  done
fi
echo "[PASS] p98: cross-package weak mono + vmap/radix helper dedup (dev + --release + PION_NO_DIRECT_OBJ=1 + nm unique + wasm32 run)"

echo "ALL p98_section_gc CHECKS PASSED!"
