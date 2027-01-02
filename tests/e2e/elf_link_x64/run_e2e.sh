#!/bin/sh
# E2E: Built-in Linux x86_64 ELF64 PIE dynamic linker (`compiler/src/cli/elf_link.pion`).
# Verifies pure-Pion `build` (dev & --release), `run`, `test`, multithreaded TLS,
# on-demand libm.so.6 DT_NEEDED, readelf/ldd/size hygiene under a PATH with NO
# cc/gcc/clang/ld, plus `PION_NO_ELF_LINK=1` and `c_sources`/external-flag fail-open.
set -eu

if [ "$(uname -s)" != "Linux" ] || [ "$(uname -m)" != "x86_64" ]; then
  echo "[PASS] elf_link_x64 skipped on $(uname -s)/$(uname -m)"
  exit 0
fi

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(cd "$(dirname "$PIONC")" && pwd)/$(basename "$PIONC")" ;;
esac

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
PIONC_DIR="$(dirname "$PIONC")"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_elf_link_x64.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

# Locate QBE and runtime archive alongside the given pionc binary.
QBE_BIN="${PION_QBE:-}"
if [ -z "$QBE_BIN" ] && [ -x "$PIONC_DIR/qbe" ]; then
  QBE_BIN="$PIONC_DIR/qbe"
fi
if [ -z "$QBE_BIN" ]; then
  QBE_BIN="$(command -v qbe || true)"
fi
[ -n "$QBE_BIN" ] && [ -x "$QBE_BIN" ] || {
  echo "FAIL: qbe binary not found" >&2
  exit 1
}

# Build a strictly stripped PATH containing no cc/gcc/clang/ld/as/ar.
NOCC_BIN="$TMP_DIR/nocc_bin"
mkdir -p "$NOCC_BIN"
for tool in sh env dirname basename pwd ls cat cp mv rm mkdir chmod mktemp grep awk sed head tail wc sort true false id uname touch stat readlink date printf tr cut tee; do
  tp="$(command -v "$tool" 2>/dev/null || true)"
  if [ -n "$tp" ]; then
    ln -sf "$tp" "$NOCC_BIN/$tool"
  fi
done
ln -sf "$QBE_BIN" "$NOCC_BIN/qbe"
if PATH="$NOCC_BIN" command -v cc >/dev/null 2>&1 ||
  PATH="$NOCC_BIN" command -v gcc >/dev/null 2>&1 ||
  PATH="$NOCC_BIN" command -v clang >/dev/null 2>&1 ||
  PATH="$NOCC_BIN" command -v ld >/dev/null 2>&1; then
  echo "FAIL: stripped PATH still exposes a compiler/linker" >&2
  exit 1
fi

CAS_NOCC="$TMP_DIR/cas_nocc"
CAS_FB="$TMP_DIR/cas_fb"
mkdir -p "$CAS_NOCC" "$CAS_FB"

# Copy runtime archive beside a pionc alias if needed (normal out/ already has it).
RT_LIB=""
for cand in "$PIONC_DIR/libpionrt.a" "$ROOT_DIR/out/libpionrt.a"; do
  if [ -f "$cand" ]; then RT_LIB="$cand"; break; fi
done
[ -n "$RT_LIB" ] || {
  echo "FAIL: libpionrt.a not found" >&2
  exit 1
}

# --- 1. hello (build dev + --release, run, test) with NO cc/gcc/clang/ld ---
HELLO_PKG="$TMP_DIR/hello"
mkdir -p "$HELLO_PKG/src"
cat > "$HELLO_PKG/pion.toml" <<'EOF'
[package]
name = "el_hello"
version = "0.1.0"
EOF
printf 'hello elf_link ' > "$HELLO_PKG/src/greeting.txt"
cat > "$HELLO_PKG/src/main.pion" <<'EOF'
let GREETING : String = include_str("greeting.txt")

fn add(a : Int, b : Int) -> Int { a + b }

pub fn main(world : World) -> Int {
  io_println(world, GREETING + add(20, 22).to_string())
  0
}

test "el_hello_add" {
  if add(19, 23) != 42 { panic("bad sum") }
}
EOF

env -u CC -u LD -u AR PATH="$NOCC_BIN" PION_CACHE_DIR="$CAS_NOCC" PION_QBE="$NOCC_BIN/qbe" PION_RT_LIB="$RT_LIB" \
  "$PIONC" build -o "$TMP_DIR/hello_dev" "$HELLO_PKG"
[ "$("$TMP_DIR/hello_dev")" = "hello elf_link 42" ] || {
  echo "FAIL 1a: unexpected hello dev output" >&2
  exit 1
}

env -u CC -u LD -u AR PATH="$NOCC_BIN" PION_CACHE_DIR="$CAS_NOCC" PION_QBE="$NOCC_BIN/qbe" PION_RT_LIB="$RT_LIB" \
  "$PIONC" build --release -o "$TMP_DIR/hello_rel" "$HELLO_PKG"
[ "$("$TMP_DIR/hello_rel")" = "hello elf_link 42" ] || {
  echo "FAIL 1b: unexpected hello release output" >&2
  exit 1
}

# Pure-Pion `run` without any cc on PATH uses elf_link_x64.
RUN_OUT="$(env -u CC -u LD -u AR PATH="$NOCC_BIN" PION_CACHE_DIR="$CAS_NOCC" PION_QBE="$NOCC_BIN/qbe" PION_RT_LIB="$RT_LIB" \
  "$PIONC" run "$HELLO_PKG")"
[ "$RUN_OUT" = "hello elf_link 42" ] || {
  echo "FAIL 1c: unexpected hello run output: $RUN_OUT" >&2
  exit 1
}

# Explicit CC must opt out of elf_link_x64 and invoke the user's CC driver.
if CC_ERR="$(PATH="$NOCC_BIN" CC=/nonexistent/cc PION_CACHE_DIR="$CAS_NOCC" PION_QBE="$NOCC_BIN/qbe" PION_RT_LIB="$RT_LIB" \
  "$PIONC" run "$HELLO_PKG" 2>&1)"; then
  echo "FAIL 1c-cc: expected explicit CC=/nonexistent/cc to fail, got ok: $CC_ERR" >&2
  exit 1
fi
printf '%s\n' "$CC_ERR" | grep -q 'linker failed with exit code 127' || {
  echo "FAIL 1c-cc: expected exit code 127 from CC=/nonexistent/cc, got: $CC_ERR" >&2
  exit 1
}

env -u CC -u LD -u AR PATH="$NOCC_BIN" PION_CACHE_DIR="$CAS_NOCC" PION_QBE="$NOCC_BIN/qbe" PION_RT_LIB="$RT_LIB" \
  "$PIONC" test "$HELLO_PKG" > "$TMP_DIR/hello_test.out"

# Verify minimal section headers allow GNU `size -B` to report non-zero text+rodata.
if command -v size >/dev/null 2>&1; then
  HELLO_TEXT="$(size -B "$TMP_DIR/hello_rel" | awk 'NR==2 {print $1}')"
  case "$HELLO_TEXT" in
    ''|0|*[!0-9]*)
      echo "FAIL 1d: size -B reported invalid text size '$HELLO_TEXT' on hello_rel" >&2
      exit 1
      ;;
  esac
fi

# hello must not pull libm.so.6 unnecessarily.
if command -v readelf >/dev/null 2>&1; then
  if readelf -d "$TMP_DIR/hello_rel" | grep -q 'libm\.so\.6'; then
    echo "FAIL 1e: hello_rel unexpectedly lists libm.so.6 in DT_NEEDED" >&2
    exit 1
  fi
  if readelf -sW "$TMP_DIR/hello_rel" | grep -qE 'UND (realpath|memcpy|posix_spawn|posix_spawnp|pthread_cond_wait)$'; then
    echo "FAIL 1f: multi-versioned glibc symbol left unversioned in hello_rel" >&2
    exit 1
  fi
fi

# --- 2. Multithreaded scope/spawn + Channel + Mutex + TLS under stripped PATH ---
MT_PKG="$TMP_DIR/mt_tls"
mkdir -p "$MT_PKG/src"
cat > "$MT_PKG/pion.toml" <<'EOF'
[package]
name = "el_mt_tls"
version = "0.1.0"
EOF
cat > "$MT_PKG/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let ch : Channel[Int] = Channel::new(8)
  let mu = Mutex::new(0)
  scope(world, fn(s) {
    let mut t = 0
    while t < 4 {
      let tid = t + 1
      let _ = spawn(s, fn() {
        let mut sum = 0
        let mut i = 1
        while i <= 100 {
          sum = sum + tid * i
          i = i + 1
        }
        mu.update(fn(c) { c + sum })
        let _ = ch.send(sum)
      })
      t = t + 1
    }
  })
  let mut got = 0
  let mut k = 0
  while k < 4 {
    got = got + ch.recv().unwrap_or(0)
    k = k + 1
  }
  let total = mu.lock()
  mu.unlock(total)
  io_println(world, "mt " + got.to_string() + " " + total.to_string())
  0
}
EOF

env -u CC -u LD -u AR PATH="$NOCC_BIN" PION_CACHE_DIR="$CAS_NOCC" PION_QBE="$NOCC_BIN/qbe" PION_RT_LIB="$RT_LIB" \
  "$PIONC" build --release -o "$TMP_DIR/mt_rel" "$MT_PKG"
MT_OUT="$("$TMP_DIR/mt_rel")"
[ "$MT_OUT" = "mt 50500 50500" ] || {
  echo "FAIL 2a: unexpected mt output: '$MT_OUT'" >&2
  exit 1
}

if command -v readelf >/dev/null 2>&1; then
  PHDRS="$(readelf -lW "$TMP_DIR/mt_rel")"
  N_LOAD="$(printf '%s\n' "$PHDRS" | awk '$1 == "LOAD" { c++ } END { print c + 0 }')"
  [ "$N_LOAD" -eq 4 ] || {
    echo "FAIL 2b: expected 4 LOAD segments, got $N_LOAD" >&2
    exit 1
  }
  if printf '%s\n' "$PHDRS" | awk '$1 == "LOAD" && $0 ~ /RWE/ { found=1 } END { exit !found }'; then
    echo "FAIL 2c: found RWE LOAD segment" >&2
    exit 1
  fi
  printf '%s\n' "$PHDRS" | awk '$1 == "TLS" { found=1 } END { exit !found }' || {
    echo "FAIL 2d: missing PT_TLS segment" >&2
    exit 1
  }
  printf '%s\n' "$PHDRS" | awk '$1 == "GNU_STACK" && $0 ~ / RW / { found=1 } END { exit !found }' || {
    echo "FAIL 2e: PT_GNU_STACK must be RW (non-executable)" >&2
    exit 1
  }
  printf '%s\n' "$PHDRS" | awk '$1 == "GNU_RELRO" { found=1 } END { exit !found }' || {
    echo "FAIL 2f: missing PT_GNU_RELRO segment" >&2
    exit 1
  }
  if readelf -d "$TMP_DIR/mt_rel" | grep -qE 'RPATH|RUNPATH'; then
    echo "FAIL 2g: unexpected RPATH/RUNPATH in output" >&2
    exit 1
  fi
  readelf -p .pion.prov "$TMP_DIR/mt_rel" | grep -q '"linker_kind":"elf_link_x64"' || {
    echo "FAIL 2i: missing .pion.prov linker_kind=elf_link_x64" >&2
    exit 1
  }
  if readelf -sW "$TMP_DIR/mt_rel" | grep -q 'UND pthread_cond_wait$'; then
    echo "FAIL 2j: pthread_cond_wait must be versioned to GLIBC_2.3.2" >&2
    exit 1
  fi
  if command -v objdump >/dev/null 2>&1 && command -v nm >/dev/null 2>&1; then
    python3 -S - "$TMP_DIR/mt_rel" <<'PY'
import re, subprocess, sys
path = sys.argv[1]
sec_out = subprocess.check_output(["readelf", "-SW", path], text=True)
got_lo = got_hi = None
for line in sec_out.splitlines():
    m = re.search(r"\]\s+\.got\s+\S+\s+([0-9a-fA-F]+)\s+[0-9a-fA-F]+\s+([0-9a-fA-F]+)", line)
    if m:
        got_lo = int(m.group(1), 16)
        got_hi = got_lo + int(m.group(2), 16)
        break
assert got_lo is not None, "missing .got section"
nm_out = subprocess.check_output(["nm", "-S", "-n", path], text=True)
targets = ("pion_rc_inc", "pion_rc_dec", "pion_cur_tid", "pion_rc_param_owner", "pion_set_cur_tid", "pion_destroy_obj")
syms = {}
lines = nm_out.splitlines()
for idx, line in enumerate(lines):
    p = line.split()
    if len(p) >= 3 and p[-1] in targets:
        addr = int(p[0], 16)
        sz = int(p[1], 16) if len(p) == 4 else (int(lines[idx + 1].split()[0], 16) - addr if idx + 1 < len(lines) else 0)
        syms[p[-1]] = (addr, sz)
if "pion_destroy_obj" not in syms:
    sys.exit("FAIL 2k: missing pion_destroy_obj in mt_rel")
checked = 0
for name in targets:
    if name not in syms:
        continue
    addr, sz = syms[name]
    dis = subprocess.check_output(["objdump", "-d", f"--start-address={addr}", f"--stop-address={addr + sz}", path], text=True)
    saw_le = False
    for dl in dis.splitlines():
        hm = re.search(r"#\s*([0-9a-fA-F]+)\b", dl)
        if hm and "(%rip)" in dl:
            target = int(hm.group(1), 16)
            if got_lo <= target < got_hi:
                sys.exit(f"FAIL 2k: {name} still loads from .got ({hex(target)} in [{hex(got_lo)}, {hex(got_hi)})): {dl}")
        if re.search(r"\bcall\s+\*\(%rax\)", dl):
            sys.exit(f"FAIL 2k: {name} still has unrelaxed TLSDESC call *(%rax): {dl}")
        if re.search(r"\bmov\s+\$0xffffffff[0-9a-f]{8},%r", dl):
            saw_le = True
    if not saw_le:
        sys.exit(f"FAIL 2k: {name} missing relaxed LE tpoff immediate:\n{dis}")
    checked += 1
if checked == 0:
    sys.exit("FAIL 2k: found none of the hot RC/TLS functions in mt_rel")
PY
  fi
fi
if command -v ldd >/dev/null 2>&1; then
  LDD_OUT="$(ldd "$TMP_DIR/mt_rel")"
  if printf '%s\n' "$LDD_OUT" | grep -q 'not found'; then
    echo "FAIL 2h: unresolved shared library in ldd: $LDD_OUT" >&2
    exit 1
  fi
fi

# --- 3. Floating-point / libm on-demand DT_NEEDED + multi-file package ---
MATH_PKG="$TMP_DIR/math_pkg"
mkdir -p "$MATH_PKG/src"
cat > "$MATH_PKG/pion.toml" <<'EOF'
[package]
name = "el_math"
version = "0.1.0"
EOF
cat > "$MATH_PKG/src/helper.pion" <<'EOF'
fn compute_norm(x : Double, y : Double) -> Double {
  (x * x + y * y).sqrt() + x.sin() * x.sin() + x.cos() * x.cos()
}
EOF
cat > "$MATH_PKG/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let v = compute_norm(3.0, 4.0)
  let r = v.floor().to_int()
  io_println(world, "math " + r.to_string())
  0
}
EOF

env -u CC -u LD -u AR PATH="$NOCC_BIN" PION_CACHE_DIR="$CAS_NOCC" PION_QBE="$NOCC_BIN/qbe" PION_RT_LIB="$RT_LIB" \
  "$PIONC" build --release -o "$TMP_DIR/math_rel" "$MATH_PKG"
MATH_OUT="$("$TMP_DIR/math_rel")"
[ "$MATH_OUT" = "math 6" ] || {
  echo "FAIL 3a: unexpected math output: '$MATH_OUT'" >&2
  exit 1
}
if command -v readelf >/dev/null 2>&1; then
  readelf -d "$TMP_DIR/math_rel" | grep -q 'libm\.so\.6' || {
    echo "FAIL 3b: math_rel missing on-demand libm.so.6 in DT_NEEDED" >&2
    exit 1
  }
fi

# --- 4. Opt-out (PION_NO_ELF_LINK=1) and fail-open (c_sources, [link] flags/libs) ---
REAL_CC="$(command -v "${CC:-cc}")"
CC_LOG="$TMP_DIR/cc_calls.log"
CC_WRAP="$TMP_DIR/cc_wrap.sh"
cat > "$CC_WRAP" <<EOF
#!/bin/sh
echo "cc_called" >> "$CC_LOG"
exec "$REAL_CC" "\$@"
EOF
chmod +x "$CC_WRAP"

extract_key() {
  awk '/\[cas\] bin=.* (MISS|HIT) key=/ { sub(/.*key=/, ""); print $1; exit }' "$1"
}

# 4a. PION_NO_ELF_LINK=1 falls back to CC wrapper and uses a distinct CAS key.
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_FB" PION_QBE="$QBE_BIN" PION_RT_LIB="$RT_LIB" \
  "$PIONC" build -o "$TMP_DIR/k_elf" "$HELLO_PKG" 2> "$TMP_DIR/k_elf.err"
K_ELF="$(extract_key "$TMP_DIR/k_elf.err")"
: > "$CC_LOG"
PION_CAS_TRACE=1 PION_NO_ELF_LINK=1 CC="$CC_WRAP" PION_CACHE_DIR="$CAS_FB" PION_QBE="$QBE_BIN" PION_RT_LIB="$RT_LIB" \
  "$PIONC" build -o "$TMP_DIR/k_cc" "$HELLO_PKG" 2> "$TMP_DIR/k_cc.err"
K_CC="$(extract_key "$TMP_DIR/k_cc.err")"
[ -s "$CC_LOG" ] || {
  echo "FAIL 4a: PION_NO_ELF_LINK=1 did not invoke CC wrapper" >&2
  exit 1
}
[ -n "$K_ELF" ] && [ -n "$K_CC" ] && [ "$K_ELF" != "$K_CC" ] || {
  echo "FAIL 4b: expected distinct CAS keys (elf=$K_ELF cc=$K_CC)" >&2
  exit 1
}
[ "$("$TMP_DIR/k_cc")" = "hello elf_link 42" ] || {
  echo "FAIL 4c: fallback hello output mismatch" >&2
  exit 1
}

# 4d. c_sources package auto fail-opens to CC wrapper.
CPKG="$TMP_DIR/cstub_pkg"
mkdir -p "$CPKG/src"
cat > "$CPKG/pion.toml" <<'EOF'
[package]
name = "el_cstub"
version = "0.1.0"

[link]
c_sources = ["src/helper.c"]
EOF
cat > "$CPKG/src/helper.c" <<'EOF'
long el_c_mul(long a, long b) { return a * b; }
EOF
cat > "$CPKG/src/main.pion" <<'EOF'
extern "C" fn el_c_mul(a : Int, b : Int) -> Int = "el_c_mul"
pub fn main(world : World) -> Int {
  io_println(world, "cstub " + (unsafe { el_c_mul(6, 7) }).to_string())
  0
}
EOF
: > "$CC_LOG"
CC="$CC_WRAP" PION_CACHE_DIR="$CAS_FB" PION_QBE="$QBE_BIN" PION_RT_LIB="$RT_LIB" \
  "$PIONC" build -o "$TMP_DIR/cstub_bin" "$CPKG"
[ -s "$CC_LOG" ] || {
  echo "FAIL 4d: c_sources package did not fail open to CC" >&2
  exit 1
}
[ "$("$TMP_DIR/cstub_bin")" = "cstub 42" ] || {
  echo "FAIL 4e: c_sources output mismatch" >&2
  exit 1
}

# 4f. External [link] libs package auto fail-opens to CC wrapper.
LPKG="$TMP_DIR/ext_lib_pkg"
mkdir -p "$LPKG/src"
cat > "$LPKG/pion.toml" <<'EOF'
[package]
name = "el_extlib"
version = "0.1.0"

[link]
libs = ["m"]
EOF
cp "$HELLO_PKG/src/main.pion" "$HELLO_PKG/src/greeting.txt" "$LPKG/src/"
: > "$CC_LOG"
CC="$CC_WRAP" PION_CACHE_DIR="$CAS_FB" PION_QBE="$QBE_BIN" PION_RT_LIB="$RT_LIB" \
  "$PIONC" build -o "$TMP_DIR/extlib_bin" "$LPKG"
[ -s "$CC_LOG" ] || {
  echo "FAIL 4f: [link] libs package did not fail open to CC" >&2
  exit 1
}
[ "$("$TMP_DIR/extlib_bin")" = "hello elf_link 42" ] || {
  echo "FAIL 4g: [link] libs output mismatch" >&2
  exit 1
}

echo "[PASS] elf_link_x64 (no-cc build/run/test, MT+TLS, libm DT_NEEDED, size/readelf/ldd, opt-out & fail-open)"
