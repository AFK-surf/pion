#!/bin/sh
# P124: Windows on ARM64 (`arm64_win`): QBE target, pionc cross builds,
# PE/COFF + unwind validation and real execution.
#   vendor/qbe/arm64/{targ,emit,abi}.c  T_arm64_win: COFF sections (shared
#             with amd64_win), no symbol underscore, adrp + add :lo12:
#             addressing (constant offsets added separately), x18 (TEB) never
#             written (the store-offset scratch is x17 / v31 as on Apple),
#             callee saves right above x29/x30 so every save is sp-relative
#             (<= 504), frames of 4 KB or more probe each page below sp with
#             x16 / x17 before allocating, variadic calls pass every argument
#             in x0-x7 then 8-byte stack slots (floats as bits), variadic
#             callees home x0-x7 next to the caller's stack arguments with a
#             char * va_list, and --seh describes every prologue / epilogue
#             instruction with ARM64 `.seh_*` directives.
# Verifies:
#   1. fixture.il (variadic callees / callers, 70 KB / 600 KB / 20 MB (not run) / 1 KB frames,
#      dynamic alloca, every callee-saved register live across a call, jump
#      table, symbol offsets beyond 4095, saturating fcvtzs; with and
#      without --seh) and the whole compiler (bootstrap seed, --seh)
#      compiled for arm64_win: check_arm64_win.py asm (no x18 / w18
#      anywhere, prologue / epilogue shape, probes, saves, one exact .seh
#      directive per frame instruction); 6 mutants rejected. `pionc build --target arm64_win
#      --emit-asm` of a program passes too.
#   2. With an ARM64 Windows toolchain (native Windows ARM64: clang / lld-link;
#      elsewhere PION_ARM64_WIN_CC = a MinGW driver such as llvm-mingw's
#      aarch64-w64-mingw32-clang or a `zig cc -target aarch64-windows-gnu`
#      wrapper, PION_ARM64_WIN_MSVC_CC = a driver for aarch64-pc-windows-msvc,
#      PION_ARM64_WIN_AR, PION_ARM64_WIN_LLD_LINK; PION_REQUIRE_ARM64_WIN=1
#      to insist): the --seh text assembled as an MSVC COFF object decodes
#      to .pdata / .xdata whose unwind codes replay to every prologue and
#      epilogue (a patched .xdata is rejected), lld-link /OPT:REF keeps the
#      .pdata of live functions only, and `pionc build --target arm64_win`
#      links a PE32+ ARM64 console .exe with a 16 MB stack and an
#      --emit-staticlib archive of ARM64 COFF members.
#   3. Execution: on Linux ARM64 the same text runs as ELF (fixed-argument
#      arm64_win calls are plain AAPCS64; variadic calls stay QBE -> QBE);
#      on Windows ARM64 natively, plus C <-> QBE variadic calls and a C++
#      exception thrown through arm64_win frames (--seh) that restores
#      x19-x28 / d8-d15 from the unwind codes. cs_call.S checks every
#      callee-saved register and sp around each call.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p124_arm64_win"
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
[ -x "$QBE" ] || QBE="$QBE.exe"
TMP_DIR=$(mktemp -d)
# P124_KEEP_DIR=<dir>: keep the generated text / objects / images there.
seed_pid=
hello_pid=
cleanup() {
  trap '' HUP INT TERM
  if [ -n "$hello_pid" ]; then
    kill -TERM "$hello_pid" 2>/dev/null || true
    wait "$hello_pid" 2>/dev/null || true
  fi
  if [ -n "$seed_pid" ]; then
    kill -TERM "$seed_pid" 2>/dev/null || true
    wait "$seed_pid" 2>/dev/null || true
  fi
  if [ -n "${P124_KEEP_DIR:-}" ]; then
    mkdir -p "$P124_KEEP_DIR" && cp "$TMP_DIR"/fix*.s "$TMP_DIR"/*.obj "$TMP_DIR"/*.exe "$P124_KEEP_DIR"/ 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CHK="python3 -E $DIR/check_arm64_win.py"
T=$(printf '\t')
fail() {
  echo "FAIL: p124 $*" >&2
  exit 1
}
[ -x "$QBE" ] || fail "QBE binary not found at $QBE"

HOST_S=$(uname -s)
HOST_M=$(uname -m)
NATIVE_WIN=0
case "$HOST_S" in
  MINGW*|MSYS*|CYGWIN*|*_NT-*)
    # an ARM64 host (MSYS `uname -s` ends in -ARM64 there, while the
    # x86_64-emulated MSYS shell sees PROCESSOR_ARCHITECTURE=AMD64) with an
    # ARM64 toolchain (an x64 one would build x64)
    . "$ROOT_DIR/scripts/win-arch.sh"
    case "$HOST_S:${PROCESSOR_ARCHITEW6432:-}:${PROCESSOR_ARCHITECTURE:-}" in
      *-ARM64:*|*:ARM64:*|*:ARM64)
        [ "$(pion_win_arch "${CC:-clang}")" = aarch64 ] && NATIVE_WIN=1 ;;
    esac
    ;;
esac
LINUX_A64=0
if [ "$HOST_S" = Linux ] && { [ "$HOST_M" = aarch64 ] || [ "$HOST_M" = arm64 ]; }; then
  LINUX_A64=1
fi

usable_cpus() {
  if [ "$(uname -s)" = Darwin ]; then
    _n=$(/usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 1)
  else
    _n=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo "${NUMBER_OF_PROCESSORS:-1}")
  fi
  if [ -r /sys/fs/cgroup/cpu.max ]; then
    _cg=$(awk 'NR==1 && $1 != "max" && $2 > 0 { q=int($1/$2); if (q<1) q=1; print q }' /sys/fs/cgroup/cpu.max 2>/dev/null || true)
    if [ -n "$_cg" ] && [ "$_cg" -lt "$_n" ] 2>/dev/null; then _n="$_cg"; fi
  fi
  case "$_n" in ""|*[!0-9]*) _n=1 ;; esac
  [ "$_n" -ge 1 ] || _n=1
  printf '%s\n' "$_n"
}
P124_CPUS=$(usable_cpus)
P124_JOBS=1
if [ "$P124_CPUS" -ge 4 ]; then
  P124_JOBS=4
elif [ "$P124_CPUS" -ge 2 ]; then
  P124_JOBS=2
fi
P124_COFF_JOBS="$P124_JOBS"
[ "$P124_COFF_JOBS" -gt 3 ] && P124_COFF_JOBS=3

# ---------------------------------------------------------------------------
# 1. QBE arm64_win text
# ---------------------------------------------------------------------------
echo "=== P124 [1/3] arm64_win text: x18, frames, probes, .seh directives ==="
# the whole compiler (bootstrap seed) as arm64_win (P124_SKIP_SEED=1: skip when
# seed --seh is already covered elsewhere — e.g. Windows ARM64 native self-host
# in test-windows.sh, or macOS verify-all.sh where test-linux.sh covers the seed)
if [ "${P124_SKIP_SEED:-0}" != 1 ]; then
  mkdir "$TMP_DIR/seed"
  (
    # Defer cancellation until the active foreground command has been reaped.
    trap 'exit 143' TERM
    TMP_DIR="$TMP_DIR/seed"
    gzip -dc "$ROOT_DIR/bootstrap/pionc-seed.ssa.gz" > "$TMP_DIR/seed.ssa"
    # (--seh checks a superset: the same frames plus one directive per frame
    # instruction; the instruction stream does not depend on --seh, see above)
    if [ "$P124_JOBS" -le 1 ]; then
      "$QBE" --seh -t arm64_win -o "$TMP_DIR/seedseh.s" "$TMP_DIR/seed.ssa"
      $CHK asm "$TMP_DIR/seedseh.s" --seh
    else
      python3 -E - "$TMP_DIR/seed.ssa" "$TMP_DIR" "$QBE" "$DIR/check_arm64_win.py" "$P124_JOBS" <<'PY'
import os, re, signal, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

ssa_path, outdir, qbe, chk, k = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])
data = open(ssa_path, "rb").read()
# Split strictly at top-level declarations; keep any `type` defs in every chunk,
# `data`/`section` defs in chunk 0 once, and balance functions by byte length.
type_parts = []
data_parts = []
fn_parts = []
n = len(data)
pos = 0
while pos < n:
    # Skip blank/comment lines at top level.
    while pos < n and data[pos] in (10, 13):
        pos += 1
    if pos >= n:
        break
    line_end = data.find(b"\n", pos)
    if line_end == -1:
        line_end = n
    if data[pos:pos + 1] == b"#":
        pos = line_end + 1
        continue
    is_fn = data.startswith(b"function ", pos) or data.startswith(b"export function ", pos)
    is_type = data.startswith(b"type ", pos)
    if b"{" in data[pos:line_end]:
        # Advance to matching closing '}' at column 0 (newline + '}').
        end = pos
        depth = 0
        while end < n:
            le = data.find(b"\n", end)
            if le == -1:
                le = n
            chunk = data[end:le]
            depth += chunk.count(b"{") - chunk.count(b"}")
            end = le + 1
            if depth == 0:
                break
        if depth != 0:
            raise SystemExit(f"FAIL: p124 seed.ssa unclosed block near byte {pos}")
        blk = data[pos:end]
        pos = end
    else:
        blk = data[pos:min(n, line_end + 1)]
        pos = line_end + 1
    if is_fn:
        fn_parts.append(blk)
    elif is_type:
        type_parts.append(blk)
    else:
        data_parts.append(blk)

if len(fn_parts) < k:
    k = max(1, len(fn_parts))
data_bytes = b"".join(data_parts)
type_bytes = b"".join(type_parts)
sizes = [0] * k
chunks = [[] for _ in range(k)]
if data_bytes:
    sizes[0] = len(data_bytes) // 2
for blk in sorted(fn_parts, key=len, reverse=True):
    idx = min(range(k), key=sizes.__getitem__)
    chunks[idx].append(blk)
    sizes[idx] += len(blk)

ssa_paths = []
for i in range(k):
    p = os.path.join(outdir, f"seed_{i}.ssa")
    with open(p, "wb") as wf:
        if type_bytes:
            wf.write(type_bytes)
        if i == 0 and data_bytes:
            wf.write(data_bytes)
        for blk in chunks[i]:
            wf.write(blk)
    ssa_paths.append((i, p))
del data, fn_parts, data_parts, data_bytes, chunks

active = set()
def handle_term(_sig, _frm):
    for p in list(active):
        try:
            p.terminate()
        except OSError:
            pass
    for p in list(active):
        try:
            p.wait(timeout=5)
        except Exception:
            pass
    sys.exit(143)
signal.signal(signal.SIGTERM, handle_term)

def run_chunk(item):
    i, sp = item
    out_s = os.path.join(outdir, f"seed_{i}.s")
    p1 = subprocess.Popen([qbe, "--seh", "-t", "arm64_win", "-o", out_s, sp], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    active.add(p1)
    try:
        o1, e1 = p1.communicate()
    finally:
        active.discard(p1)
    if p1.returncode != 0:
        raise RuntimeError(f"FAIL: p124 qbe seed chunk {i} exit {p1.returncode}: {e1}{o1}")
    p2 = subprocess.Popen([sys.executable, "-E", chk, "asm", out_s, "--seh"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    active.add(p2)
    try:
        o2, e2 = p2.communicate()
    finally:
        active.discard(p2)
    if p2.returncode != 0:
        raise RuntimeError(f"FAIL: p124 check seed chunk {i} exit {p2.returncode}: {e2}{o2}")
    return o2.strip()

with ThreadPoolExecutor(max_workers=k) as pool:
    outs = list(pool.map(run_chunk, ssa_paths))
tot_fn = 0
tot_probe = 0
for o in outs:
    m = re.search(r": (\d+) arm64_win functions \((\d+) probed frames\), seh=1$", o)
    if not m:
        raise SystemExit(f"FAIL: p124 unexpected seed chunk check output: {o}")
    tot_fn += int(m.group(1))
    tot_probe += int(m.group(2))
print(f"[ok] {outdir}/seedseh.s: {tot_fn} arm64_win functions ({tot_probe} probed frames), seh=1")
PY
    fi
  ) >"$TMP_DIR/seed.log" 2>&1 &
  seed_pid=$!
fi

"$QBE" -t arm64_win -o "$TMP_DIR/fix.s" "$DIR/fixture.il"
"$QBE" --seh -t arm64_win -o "$TMP_DIR/fixseh.s" "$DIR/fixture.il"
$CHK asm "$TMP_DIR/fix.s"
$CHK asm "$TMP_DIR/fixseh.s" --seh
# the layout does not depend on --seh: same instructions
grep -v '^[[:space:]]*\.seh_' "$TMP_DIR/fixseh.s" > "$TMP_DIR/fixseh_noseh.s"
[ "$(grep -c -E '^[[:space:]]+[a-z]' "$TMP_DIR/fix.s")" -eq "$(grep -c -E '^[[:space:]]+[a-z]' "$TMP_DIR/fixseh_noseh.s")" ] \
  || fail "--seh changes the instruction count"
for f in p124_big p124_huge p124_giant; do
  grep -A40 "^$f:" "$TMP_DIR/fixseh.s" | grep -q 'ldr'"$T"'xzr, \[x17\]' || fail "$f: no probe loop"
done
grep -A60 '^p124_giant:' "$TMP_DIR/fixseh.s" | grep -q 'sub'"$T"'sp, sp, x16' || fail "p124_giant: no x16 allocation"
grep -q 'stp'"$T"'x0, x1, \[x16, #0\]' "$TMP_DIR/fix.s" || fail "variadic callee does not home x0-x7"
grep -A30 '^p124_dyn:' "$TMP_DIR/fix.s" | grep -q 'ldr'"$T"'xzr, \[sp\]' || fail "p124_dyn: dynamic allocation not probed"
grep -q 'fmov'"$T"'x[0-7], d' "$TMP_DIR/fix.s" || fail "variadic double not passed in a general register"
# a variadic call / function uses no FP registers at all, named doubles included
# the variadic home area counts towards the probe threshold: p124_vbig
# (frame + 16 < 4096 <= 64 + frame + 16) probes before `sub sp, sp, #64`
sed -n '/^p124_vbig:/,/end function p124_vbig/p' "$TMP_DIR/fix.s" | head -n 2 | grep -q 'mov'"$T"'x16, #' \
  || fail "p124_vbig: home area + frame >= 4 KB not probed from the entry sp"
sed -n '/^p124_vbig:/,/end function p124_vbig/p' "$TMP_DIR/fix.s" | head -n 2 | grep -Eq 'x16, #(409[6-9]|41[0-5][0-9])$' \
  || fail "p124_vbig: not the 4096..4159-byte boundary case"
# symbol offsets beyond 24 bits: a full constant through a scratch register
sed -n '/^p124_bigoff:/,/end function p124_bigoff/p' "$TMP_DIR/fix.s" | grep -q 'movk'"$T"'x1[67], #' \
  || fail "p124_bigoff: large symbol offset not materialized"
grep -B14 'bl'"$T"'p124_vmix' "$TMP_DIR/fix.s" | grep -q 'fmov'"$T"'x0, d' || fail "named double of a variadic call not in x0"
sed -n '/^p124_vmix:/,/end function p124_vmix/p' "$TMP_DIR/fix.s" | grep -q 'fmov'"$T"'d[0-9]*, x0' || fail "p124_vmix: named double parameter not read from x0"

# pionc: --target arm64_win --emit-asm needs no Windows toolchain
# Overlap hello.pion compilation with the 6 mutant checks when multiple CPUs are available.
cat > "$TMP_DIR/hello.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let mut acc = 0L
  let mut i = 0L
  while i < 1000L {
    acc = acc + i * 3L
    i = i + 1L
  }
  io_println(world, "hello arm64_win " + acc.to_string())
  0
}
EOF
hello_pid=
if [ "$P124_JOBS" -ge 2 ]; then
  (
    "$PIONC" build --target arm64_win --emit-asm "$TMP_DIR/hello.s" "$TMP_DIR/hello.pion"
    $CHK asm "$TMP_DIR/hello.s"
  ) > "$TMP_DIR/hello.log" 2>&1 &
  hello_pid=$!
fi

# mutants: each must be rejected (POSIX awk via ENVIRON; avoids GNU-only sed 0,/pat/)
mutant() {
  name="$1"
  mode="$2"
  pat="$3"
  rep="${4:-}"
  _M_MODE="$mode" _M_PAT="$pat" _M_REP="$rep" awk '
    BEGIN { mode = ENVIRON["_M_MODE"]; pat = ENVIRON["_M_PAT"]; rep = ENVIRON["_M_REP"] }
    mode == "sub1" && !done && $0 ~ pat { sub(pat, rep); done = 1 }
    mode == "del1" && !done && $0 ~ pat { done = 1; next }
    mode == "delall" && $0 ~ pat { next }
    { print }
  ' "$TMP_DIR/fixseh.s" > "$TMP_DIR/mut.s"
  if cmp -s "$TMP_DIR/mut.s" "$TMP_DIR/fixseh.s"; then
    fail "mutant $name did not change the text"
  fi
  if $CHK asm "$TMP_DIR/mut.s" --seh > "$TMP_DIR/mut.log" 2>&1; then
    fail "mutant $name accepted"
  fi
  echo "  [mutant rejected] $name: $(tail -n 1 "$TMP_DIR/mut.log" | cut -c1-110)"
}
mutant x18-scratch sub1 'str'"$T"'x2, \[x29, ' 'str'"$T"'x2, [x18, '
mutant wrong-save-offset sub1 '\.seh_save_regp x19, 16' '.seh_save_regp x19, 24'
mutant dropped-seh del1 '\.seh_set_fp'
mutant no-probe delall 'ldr'"$T"'xzr, \[x17\]'
mutant lost-restore del1 'ldp'"$T"'x21, x22, \[sp, #32\]'
mutant short-epilogue sub1 'add'"$T"'sp, sp, #17, lsl #12' 'add'"$T"'sp, sp, #16, lsl #12'

if [ -n "$hello_pid" ]; then
  hrc=0
  wait "$hello_pid" || hrc=$?
  hello_pid=
  cat "$TMP_DIR/hello.log"
  [ "$hrc" -eq 0 ] || exit "$hrc"
else
  "$PIONC" build --target arm64_win --emit-asm "$TMP_DIR/hello.s" "$TMP_DIR/hello.pion"
  $CHK asm "$TMP_DIR/hello.s"
fi

# 1b. Direct PE/COFF object emission (`qbe --obj [--seh] -t arm64_win`), zero assembler needed
echo "=== P124 [1b/3] direct arm64_win PE/COFF (--obj / --obj-batch / SEH / BIGOBJ) ==="
python3 -SE - "$DIR" "$QBE" "$TMP_DIR" "$P124_COFF_JOBS" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import struct, subprocess, sys
sys.path.insert(0, sys.argv[1])
import check_arm64_win as chk

qbe, tmp, jobs = sys.argv[2], sys.argv[3], int(sys.argv[4])

def check_fix_direct():
    subprocess.run([qbe, "-t", "arm64_win", "--obj", "-o", f"{tmp}/fix_direct.obj", f"{sys.argv[1]}/fixture.il"], check=True)
    co_noseh = chk.Coff(open(f"{tmp}/fix_direct.obj", "rb").read())
    assert not [s for s in co_noseh.secs if s["name"] in (".pdata", ".xdata", ".llvm_addrsig")], "unexpected .pdata/.xdata/.llvm_addrsig without --seh"
    return None

def check_fixseh_direct():
    subprocess.run([qbe, "--seh", "-t", "arm64_win", "--obj", "-o", f"{tmp}/fixseh_direct.obj", f"{sys.argv[1]}/fixture.il"], check=True)
    import io, contextlib
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        chk.cmd_obj(f"{tmp}/fixseh_direct.obj", f"{tmp}/fixseh.s")
    return buf.getvalue().rstrip("\n")

def check_edge_epi():
    ext_il = f"{tmp}/edge_epi.il"
    with open(ext_il, "w") as f:
        f.write("export function w $p124_noreturn() {\n@start\n\thlt\n}\n")
        f.write("export function w $p124_branch_ret(w %x, l %p) {\n@start\n")
        for i in range(4):
            f.write(f"\t%c{i} =w ceqw %x, {i}\n\tjnz %c{i}, @r{i}, @n{i}\n@r{i}\n\tstorew {i + 1}, %p\n\tret {i}\n@n{i}\n")
        f.write("\tstorew 99, %p\n\tret 99\n}\n")
    subprocess.run([qbe, "--seh", "-t", "arm64_win", "-o", f"{tmp}/edge_epi.s", ext_il], check=True)
    subprocess.run([qbe, "--seh", "-t", "arm64_win", "--obj-batch", ext_il, f"{tmp}/edge_epi.obj"], check=True)
    import io, contextlib
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        chk.cmd_obj(f"{tmp}/edge_epi.obj", f"{tmp}/edge_epi.s")
    return buf.getvalue().rstrip("\n")

def check_bigobj():
    big_il = f"{tmp}/bigobj.il"
    with open(big_il, "w") as f:
        for i in range(22000):
            f.write(f"export function w $bf_{i}(w %x) {{\n@start\n\tret %x\n}}\n")
    subprocess.run([qbe, "--seh", "-t", "arm64_win", "--obj", "-o", f"{tmp}/bigobj.obj", big_il], check=True)
    co_big = chk.Coff(open(f"{tmp}/bigobj.obj", "rb").read())
    assert co_big.bigobj and len(co_big.secs) == 66001 and len(co_big.syms) == 22000 * 7 + 2
    assert [s for s in co_big.secs if s["name"] == ".llvm_addrsig"], "missing .llvm_addrsig in BIGOBJ"
    return None

def check_huge_seh():
    huge_il = f"{tmp}/huge_seh.il"
    with open(huge_il, "w") as f:
        f.write("export function w $p124_over_1mb(w %x, l %p) {\n@start\n")
        # 270,000 stores = 1,080,000+ bytes (> 1,048,572 B ARM64 .xdata single-fragment cap)
        f.write("\tstorew %x, %p\n" * 270000)
        f.write("\tret %x\n}\n")
    subprocess.run([qbe, "--seh", "-t", "arm64_win", "--obj", "-o", f"{tmp}/huge_seh.obj", huge_il], check=True)
    co_h = chk.Coff(open(f"{tmp}/huge_seh.obj", "rb").read())
    pds = [s for s in co_h.secs if s["name"] == ".pdata"]
    xds = [s for s in co_h.secs if s["name"] == ".xdata"]
    assert len(pds) == 1 and pds[0]["size"] == 16 and len(xds) == 1
    pb = co_h.body(pds[0])
    w0_a, w1_a, w0_b, w1_b = struct.unpack_from("<IIII", pb, 0)
    assert w0_a == 0 and w1_a == 0 and w0_b == 0xFFFFC and w1_b > 0, (w0_a, w1_a, hex(w0_b), w1_b)
    xb = co_h.body(xds[0])
    h_b = struct.unpack_from("<I", xb, w1_b)[0]
    nep_b = (h_b >> 22) & 0x1F
    assert nep_b == 1 and xb[w1_b + 8] == 0xE5, (nep_b, hex(xb[w1_b + 8]))
    # Verify DTYPE_FUNCTION (0x20) on function symbol
    fn_syms = [s for s in co_h.syms if s and s["name"] == "p124_over_1mb"]
    assert len(fn_syms) == 1 and fn_syms[0]["type"] == 0x20, fn_syms
    return None

def check_addrsig_qu():
    qu_il = f"{tmp}/addrsig_qu.il"
    with open(qu_il, "w") as f:
        for i in range(60):
            f.write(f"export function w $qfn_{i}(w %x) {{\n@start\n\t%r =w add %x, {i}\n\tret %r\n}}\n")
        f.write('data $qp = { l $"foo bar" }\n')
        f.write('export function w $"foo bar"(w %x) {\n@start\n\t%r =w add %x, 42\n\tret %r\n}\n')
        f.write('export function w $"code addr"(w %x) {\n@start\n\t%r =w add %x, 43\n\tret %r\n}\n')
        f.write('export function l $qentry() {\n@start\n\t%p =l copy $qp\n\t%c =l copy $"code addr"\n\t%r =l add %p, %c\n\tret %r\n}\n')
    subprocess.run([qbe, "--seh", "-t", "arm64_win", "-o", f"{tmp}/addrsig_qu.s", qu_il], check=True)
    qu_asm = open(f"{tmp}/addrsig_qu.s").read()
    for want in ('.addrsig_sym "foo bar"', '.addrsig_sym "code addr"', '.addrsig_sym qp'):
        assert want in qu_asm, (want, qu_asm[-400:])
    subprocess.run([qbe, "--seh", "-t", "arm64_win", "--obj", "-o", f"{tmp}/addrsig_qu.obj", qu_il], check=True)
    co_qu = chk.Coff(open(f"{tmp}/addrsig_qu.obj", "rb").read())
    as_sec = [s for s in co_qu.secs if s["name"] == ".llvm_addrsig"]
    assert len(as_sec) == 1 and as_sec[0]["chars"] == 0x00100800, as_sec
    raw = co_qu.body(as_sec[0])
    assert any(x >= 0x80 for x in raw), raw
    idxs, pos = [], 0
    while pos < len(raw):
        v, sh = 0, 0
        while True:
            c = raw[pos]; pos += 1
            v |= (c & 0x7F) << sh
            if not (c & 0x80):
                break
            sh += 7
        idxs.append(v)
    as_names = {co_qu.syms[k]["name"] for k in idxs}
    assert any(k >= 128 for k in idxs), idxs
    for want in ("foo bar", "code addr", "qp"):
        assert want in as_names, (want, as_names)
    return None

fns = [check_fixseh_direct, check_edge_epi, check_fix_direct, check_bigobj, check_huge_seh, check_addrsig_qu]
if jobs <= 1:
    outs = [fn() for fn in fns]
else:
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        outs = list(pool.map(lambda f: f(), fns))
for o in outs:
    if o:
        print(o)
print("[ok] direct arm64_win COFF: no-SEH 0 .pdata/.llvm_addrsig, 0-epi noreturn, --obj-batch, BIGOBJ 66,001 sections, >1MB split SEH (0xE5 end_c), DTYPE_FUNCTION 0x20, .llvm_addrsig quoted+ULEB128")
PY

# ---------------------------------------------------------------------------
# 2. COFF / PE with a Windows ARM64 toolchain
# ---------------------------------------------------------------------------
echo "=== P124 [2/3] COFF .pdata/.xdata, lld-link /OPT:REF, pionc PE builds ==="
MINGW_CC="${PION_ARM64_WIN_CC:-}"
MSVC_CC="${PION_ARM64_WIN_MSVC_CC:-}"
LLD_LINK="${PION_ARM64_WIN_LLD_LINK:-}"
WIN_AR="${PION_ARM64_WIN_AR:-}"
MSVC_TARGET_FLAG=""
if [ "$NATIVE_WIN" -eq 1 ]; then
  [ -n "$MINGW_CC" ] || MINGW_CC=clang
  if [ -z "$MSVC_CC" ]; then
    MSVC_CC=clang
    MSVC_TARGET_FLAG="--target=aarch64-pc-windows-msvc"
  fi
  [ -n "$LLD_LINK" ] || LLD_LINK=lld-link
fi
if [ -z "$MSVC_CC" ] || [ -z "$MINGW_CC" ]; then
  if [ "${PION_REQUIRE_ARM64_WIN:-0}" = 1 ]; then
    fail "no Windows ARM64 toolchain (PION_ARM64_WIN_CC / PION_ARM64_WIN_MSVC_CC)"
  fi
  echo "NOTE: no Windows ARM64 toolchain; skipping COFF / PE checks (set PION_ARM64_WIN_CC / PION_ARM64_WIN_MSVC_CC)"
else
  # 2a. MSVC-flavoured COFF object from the --seh text
  $MSVC_CC $MSVC_TARGET_FLAG -c -x assembler -o "$TMP_DIR/fixseh.obj" "$TMP_DIR/fixseh.s"
  $CHK obj "$TMP_DIR/fixseh.obj" "$TMP_DIR/fixseh.s"
  # a patched .xdata (first unwind code of the first entry) must be rejected
  python3 -SE - "$TMP_DIR/fixseh.obj" "$TMP_DIR/mut.obj" <<'EOF'
import struct, sys
d = bytearray(open(sys.argv[1], "rb").read())
nsec, opt = struct.unpack_from("<H", d, 2)[0], struct.unpack_from("<H", d, 16)[0]
for i in range(nsec):
    o = 20 + opt + 40 * i
    if d[o:o + 8].rstrip(b"\0") == b".xdata":
        ptr = struct.unpack_from("<I", d, o + 20)[0]
        h = struct.unpack_from("<I", d, ptr)[0]
        skip = 4 + (4 if (h >> 22) == 0 else 0)
        if not (h >> 21) & 1:
            skip += 4 * ((h >> 22) & 0x1F)
        # turn the first code (set_fp, 0xE1) into a nop (0xE3)
        assert d[ptr + skip] == 0xE1, hex(d[ptr + skip])
        d[ptr + skip] = 0xE3
        break
open(sys.argv[2], "wb").write(bytes(d))
EOF
  if $CHK obj "$TMP_DIR/mut.obj" "$TMP_DIR/fixseh.s" > "$TMP_DIR/mut.log" 2>&1; then
    fail "patched .xdata accepted"
  fi
  echo "  [mutant rejected] patched-xdata: $(tail -n 1 "$TMP_DIR/mut.log" | cut -c1-110)"
  # independent decoders when the LLVM tools are around (both clang-assembled and qbe --obj direct COFF)
  READOBJ="${PION_ARM64_WIN_READOBJ:-llvm-readobj}"
  if command -v "$READOBJ" >/dev/null 2>&1; then
    for _obj in "$TMP_DIR/fixseh.obj" "$TMP_DIR/fixseh_direct.obj"; do
      "$READOBJ" --unwind "$_obj" > "$TMP_DIR/unwind.txt" 2>&1
      if grep -qi 'warning\|error' "$TMP_DIR/unwind.txt"; then
        grep -i 'warning\|error' "$TMP_DIR/unwind.txt" | head -5 >&2
        fail "llvm-readobj --unwind reports problems on $(basename "$_obj")"
      fi
      NRF=$(grep -c 'RuntimeFunction {' "$TMP_DIR/unwind.txt" || true)
      NFN=$(grep -c '\.seh_proc ' "$TMP_DIR/fixseh.s")
      [ "$NRF" -eq "$NFN" ] || fail "llvm-readobj --unwind ($(basename "$_obj")): $NRF RuntimeFunctions, want $NFN"
      echo "  [ok] $READOBJ --unwind ($(basename "$_obj")): $NRF RuntimeFunctions decoded without warnings"
    done
    "$READOBJ" --unwind "$TMP_DIR/huge_seh.obj" > "$TMP_DIR/unwind_huge.txt" 2>&1
    if grep -qi 'warning\|error' "$TMP_DIR/unwind_huge.txt"; then
      grep -i 'warning\|error' "$TMP_DIR/unwind_huge.txt" | head -5 >&2
      fail "llvm-readobj --unwind reports problems on huge_seh.obj"
    fi
    NRF_H=$(grep -c 'RuntimeFunction {' "$TMP_DIR/unwind_huge.txt" || true)
    [ "$NRF_H" -eq 2 ] || fail "llvm-readobj --unwind (huge_seh.obj): $NRF_H RuntimeFunctions, want 2"
    echo "  [ok] $READOBJ --unwind (huge_seh.obj): $NRF_H split RuntimeFunctions decoded without warnings"
  fi
  OBJDUMP="${PION_ARM64_WIN_OBJDUMP:-llvm-objdump}"
  if command -v "$OBJDUMP" >/dev/null 2>&1; then
    for _obj in "$TMP_DIR/fixseh.obj" "$TMP_DIR/fixseh_direct.obj"; do
      "$OBJDUMP" -d "$_obj" > "$TMP_DIR/dis.txt"
      grep -q 'ldr[[:space:]]*xzr, \[x17\]' "$TMP_DIR/dis.txt" || fail "objdump ($(basename "$_obj")): probe loop missing"
      if grep -E '\b[xw]18\b' "$TMP_DIR/dis.txt"; then
        fail "objdump ($(basename "$_obj")): x18 referenced in arm64_win code"
      fi
      echo "  [ok] $OBJDUMP -d ($(basename "$_obj")): $(grep -c '^[[:space:]]*[0-9a-f]*:' "$TMP_DIR/dis.txt") instructions, zero x18/w18"
    done
  fi
  # 2b. lld-link /OPT:REF keeps exactly the live functions' .pdata (both clang-assembled and direct COFF)
  if [ -n "$LLD_LINK" ] && command -v "$LLD_LINK" >/dev/null 2>&1; then
    for _obj in "$TMP_DIR/fixseh.obj" "$TMP_DIR/fixseh_direct.obj"; do
      "$LLD_LINK" -nologo -entry:p124_callv -subsystem:console -nodefaultlib -opt:ref -opt:noicf \
        -out:"$TMP_DIR/optref.exe" "$_obj"
      NP=$($CHK pdata-count "$TMP_DIR/optref.exe")
      # p124_callv, p124_vsum, p124_vdsum, p124_vmix
      [ "$NP" -eq 4 ] || fail "lld-link /OPT:REF ($(basename "$_obj")) kept $NP .pdata entries, want 4"
      $CHK pe "$TMP_DIR/optref.exe"
      echo "  [ok] lld-link /OPT:REF ($(basename "$_obj")): 4 live functions, 4 .pdata entries (dead functions dropped with theirs)"
    done
  elif [ "${PION_REQUIRE_ARM64_WIN:-0}" = 1 ]; then
    fail "lld-link not found"
  fi
  # 2b'. the GNU-format ARM64 libpionrt.a resolves through its archive index
  # for lld-link (MSVC flavour) as for the MinGW driver (2c / test-windows)
  WRT="${P124_WIN_RT_LIB:-}"
  if [ -z "$WRT" ] && [ "$NATIVE_WIN" -eq 1 ]; then
    WRT="${PION_RT_LIB:-}"
  fi
  if [ -n "$WRT" ] && [ -n "$LLD_LINK" ] && command -v "$LLD_LINK" >/dev/null 2>&1; then
    printf 'export function l $p124_rt_user() {\n@start\n\t%%a =l call $pion_str_eq(l 0, l 0)\n\tret %%a\n}\n' > "$TMP_DIR/userc.il"
    "$QBE" -t arm64_win -o "$TMP_DIR/userc.s" "$TMP_DIR/userc.il"
    $MSVC_CC $MSVC_TARGET_FLAG -c -x assembler -o "$TMP_DIR/userc.obj" "$TMP_DIR/userc.s"
    # (`-opt` spelling: MSYS would rewrite `/opt` arguments into paths)
    # only the archive lookup is under test: CRT / Win32 imports stay unresolved
    "$LLD_LINK" -nologo -entry:p124_rt_user -subsystem:console -nodefaultlib -force:unresolved -verbose \
      -out:"$TMP_DIR/rtlink.exe" "$TMP_DIR/userc.obj" "$WRT" > "$TMP_DIR/rtlink.log" 2>&1 || true
    grep -q 'Loaded .*pion_rt\.o.* for pion_str_eq' "$TMP_DIR/rtlink.log" \
      || { tail -n 20 "$TMP_DIR/rtlink.log" >&2; fail "lld-link did not resolve pion_str_eq from $WRT"; }
    echo "  [ok] lld-link resolved pion_str_eq through the GNU-format index of $(basename "$WRT") ($(wc -c < "$WRT" | tr -d ' ') B)"
  fi
  # 2c. pionc --target arm64_win with the MinGW driver: .exe + staticlib
  if [ "$NATIVE_WIN" -eq 1 ]; then
    XCC=""
  else
    XCC="$MINGW_CC"
  fi
  (
    unset PION_RT_LIB PION_TARGET || true
    [ -z "$XCC" ] || export CC="$XCC"
    [ -z "$WIN_AR" ] || export AR="$WIN_AR"
    "$PIONC" build --target arm64_win -o "$TMP_DIR/hello.exe" "$TMP_DIR/hello.pion"
    "$PIONC" build --target arm64_win --emit-staticlib "$TMP_DIR/libhello.a" "$TMP_DIR/hello.pion"
  )
  [ -s "$TMP_DIR/hello.exe" ] || fail "pionc did not write hello.exe"
  $CHK pe "$TMP_DIR/hello.exe" --stack 16777216
  python3 -SE - "$TMP_DIR/libhello.a" <<'EOF'
import struct, sys
d = open(sys.argv[1], "rb").read()
assert d[:8] == b"!<arch>\n", "not an ar archive"
o, n = 8, 0
while o < len(d):
    name = d[o:o + 16].rstrip()
    size = int(d[o + 48:o + 58])
    body = d[o + 60:o + 60 + size]
    if name not in (b"/", b"//", b"/SYM64/") and not name.startswith(b"__.SYMDEF"):
        m = struct.unpack_from("<H", body, 0)[0]
        assert m == 0xAA64, "member %r machine 0x%04x" % (name, m)
        n += 1
    o += 60 + size + (size & 1)
assert n >= 1, "no object members"
print("[ok] %s: %d ARM64 COFF member(s)" % (sys.argv[1], n))
EOF
  if [ "$NATIVE_WIN" -eq 1 ]; then
    OUT=$("$TMP_DIR/hello.exe" | tr -d '\r')
    [ "$OUT" = "hello arm64_win 1498500" ] || fail "hello.exe printed '$OUT'"
    echo "  [ok] hello.exe (native ARM64) -> $OUT"
  fi
fi

# ---------------------------------------------------------------------------
# 3. Execution
# ---------------------------------------------------------------------------
echo "=== P124 [3/3] execution ==="
if [ "$LINUX_A64" -eq 1 ]; then
  CC_BIN="${CC:-cc}"
  $CHK elf "$TMP_DIR/fix.s" "$TMP_DIR/fix_elf.s"
  "$CC_BIN" -O1 -o "$TMP_DIR/p124_elf" "$DIR/driver.c" "$DIR/cs_call.S" "$TMP_DIR/fix_elf.s"
  "$TMP_DIR/p124_elf" > "$TMP_DIR/run.log" || { cat "$TMP_DIR/run.log"; fail "Linux ARM64 run"; }
  tail -n 1 "$TMP_DIR/run.log"
  grep -q '^P124 OK$' "$TMP_DIR/run.log" || fail "Linux ARM64 run"
  echo "  [ok] arm64_win code ran on Linux ARM64 as ELF ($(grep -c '^ok ' "$TMP_DIR/run.log") checks)"
elif [ "$NATIVE_WIN" -eq 1 ]; then
  clang -O1 -o "$TMP_DIR/p124.exe" "$DIR/driver.c" "$DIR/cs_call.S" "$TMP_DIR/fix.s"
  "$TMP_DIR/p124.exe" | tr -d '\r' > "$TMP_DIR/run.log" || { cat "$TMP_DIR/run.log"; fail "Windows ARM64 run"; }
  grep -q '^P124 OK$' "$TMP_DIR/run.log" || { cat "$TMP_DIR/run.log"; fail "Windows ARM64 run"; }
  echo "  [ok] native Windows ARM64 run (text .s, $(grep -c '^ok ' "$TMP_DIR/run.log") checks)"
  clang -O1 -o "$TMP_DIR/p124_direct.exe" "$DIR/driver.c" "$DIR/cs_call.S" "$TMP_DIR/fix_direct.obj"
  "$TMP_DIR/p124_direct.exe" | tr -d '\r' > "$TMP_DIR/run_direct.log" || { cat "$TMP_DIR/run_direct.log"; fail "Windows ARM64 direct COFF run"; }
  grep -q '^P124 OK$' "$TMP_DIR/run_direct.log" || { cat "$TMP_DIR/run_direct.log"; fail "Windows ARM64 direct COFF run"; }
  echo "  [ok] native Windows ARM64 run (direct COFF .obj, $(grep -c '^ok ' "$TMP_DIR/run_direct.log") checks)"
  clang++ -O1 -DP124_CXX -x c "$DIR/driver.c" -x assembler-with-cpp "$DIR/cs_call.S" -x assembler "$TMP_DIR/fixseh.s" \
    -x c++ "$DIR/exc.cpp" -o "$TMP_DIR/p124_cxx.exe"
  "$TMP_DIR/p124_cxx.exe" | tr -d '\r' > "$TMP_DIR/run_cxx.log" || { cat "$TMP_DIR/run_cxx.log"; fail "Windows ARM64 C++ unwind run"; }
  grep -q '^ok cxx catch mask = 0$' "$TMP_DIR/run_cxx.log" || { cat "$TMP_DIR/run_cxx.log"; fail "C++ exception through arm64_win frames"; }
  grep -q '^P124 OK$' "$TMP_DIR/run_cxx.log" || { cat "$TMP_DIR/run_cxx.log"; fail "Windows ARM64 C++ run"; }
  echo "  [ok] C++ exception unwound through --seh arm64_win text frames, callee-saved registers intact"
  clang++ -O1 -DP124_CXX -x c "$DIR/driver.c" -x assembler-with-cpp "$DIR/cs_call.S" -x none "$TMP_DIR/fixseh_direct.obj" \
    -x c++ "$DIR/exc.cpp" -o "$TMP_DIR/p124_cxx_direct.exe"
  "$TMP_DIR/p124_cxx_direct.exe" | tr -d '\r' > "$TMP_DIR/run_cxx_direct.log" || { cat "$TMP_DIR/run_cxx_direct.log"; fail "Windows ARM64 C++ direct COFF unwind run"; }
  grep -q '^ok cxx catch mask = 0$' "$TMP_DIR/run_cxx_direct.log" || { cat "$TMP_DIR/run_cxx_direct.log"; fail "C++ exception through direct COFF arm64_win frames"; }
  grep -q '^P124 OK$' "$TMP_DIR/run_cxx_direct.log" || { cat "$TMP_DIR/run_cxx_direct.log"; fail "Windows ARM64 C++ direct COFF run"; }
  echo "  [ok] C++ exception unwound through --seh direct COFF arm64_win frames, callee-saved registers intact"
else
  echo "NOTE: not an ARM64 host; execution runs on Linux ARM64 / Windows ARM64"
fi
if [ -n "$seed_pid" ]; then
  rc=0
  wait "$seed_pid" || rc=$?
  seed_pid=
  cat "$TMP_DIR/seed.log"
  [ "$rc" -eq 0 ] || exit "$rc"
fi
echo "P124 arm64_win: OK"
