#!/bin/sh
# P144 E2E: unit action cache + QBE chunk splitting on both the multi-file
# (unit) build path and multi-package Native workspaces.
#   1. A unit whose SSA reaches the chunk threshold is cut into several QBE
#      chunk objects listed by its `objs-v2` manifest (`<unit key>.objs`, a
#      record of the package's `usig/<key>.rec`);
#      the binary behaves exactly like the unsplit `--emit-ssa` build.
#   2. A warm rebuild reuses every chunk (no new objects).
#   3. Editing one function late OR early (with a new string literal & closure)
#      in the big unit recompiles only the chunks whose SSA changed.
#   4. A chunk object evicted, truncated (12 B), or bit-flipped behind the
#      manifest's back, or a corrupt/swapped manifest, self-heals cleanly,
#      also when the manifest names the damaged chunk's digest.
#   5. A package without `main` keeps one object per unit.
#   6. Multi-package Native workspace (two parallel large deps `big_a`, `big_b`
#      + `app`):
#      - Real worker dispatch (`dag_worker_dispatched >= 1`), byte-identical
#        `.objs` and `.o` across `--jobs 1` vs `--jobs 4`.
#      - `$` inside `extern "C"` export/import symbol names stays unmangled.
#      - Warm rebuild hits 100% with zero QBE invocations.
#      - Late & early edits reuse unchanged chunks.
#      - Stale valid `.objs` swap, 12-byte truncated chunk, and same-size
#        bit-flipped chunk all self-heal on first rebuild.
#      - `--emit-staticlib -> --emit-obj -> --emit-staticlib` yields byte-identical
#        multi-member archives (`--emit-obj` CAS key isolation).
#      - `PION_KEEP_NATIVE_SSA=1` after a warm cache populates `ssa/*.ssa`
#        without leaving `*.ssa.tmp.*` in `obj/`.
#      - Concurrent low-quota build (`PION_CACHE_MAX_MB=1`) cannot evict chunks
#        pinned by an in-flight build paused before linking (POSIX FIFO).
#      - Newline in `PION_CACHE_DIR` succeeds identically on `--jobs 4` (POSIX).
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:-}"
if [ -z "$PIONC" ]; then
  echo "usage: $0 <pionc>" >&2
  exit 1
fi
case "$PIONC" in
  /*|[A-Za-z]:/*|[A-Za-z]:\\*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac

IS_WIN=0
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) IS_WIN=1 ;;
esac

SHARD_IDX=0
SHARD_CNT=1
if [ -n "${PION_SHARD:-}" ]; then
  case "$PION_SHARD" in
    */*)
      SHARD_IDX="${PION_SHARD%%/*}"
      SHARD_CNT="${PION_SHARD#*/}"
      ;;
    *)
      echo "FAIL: p144 invalid PION_SHARD=$PION_SHARD (expected i/N)" >&2
      exit 2
      ;;
  esac
  case "$SHARD_IDX" in ""|*[!0-9]*|0?*) echo "FAIL: p144 invalid PION_SHARD=$PION_SHARD" >&2; exit 2 ;; esac
  case "$SHARD_CNT" in ""|*[!0-9]*|0*) echo "FAIL: p144 invalid PION_SHARD=$PION_SHARD" >&2; exit 2 ;; esac
  if [ "${#SHARD_IDX}" -gt 9 ] || [ "${#SHARD_CNT}" -gt 9 ]; then
    echo "FAIL: p144 out-of-range PION_SHARD=$PION_SHARD (exceeds 9 digits)" >&2
    exit 2
  fi
  if [ "$SHARD_CNT" -lt 1 ] || [ "$SHARD_IDX" -ge "$SHARD_CNT" ]; then
    echo "FAIL: p144 out-of-range PION_SHARD=$PION_SHARD (need 0 <= i < N, N >= 1)" >&2
    exit 2
  fi
fi
# 4 independent shard buckets (unsharded runs all 4 sequentially):
#   0: unit path (sections 1-5) + POSIX unit nw>1 pin protection (6j3)
#   1: workspace core (sections 6, 6b warm trace, 6c-6i)
#   2: POSIX workspace pin/unpinnable (6j, 6j2), zero-QBE warm (6b), lib delivery (6j4) & newline CAS (6k)
#   3: POSIX workspace staticlib/fallback/publish-lock/republish-race (6j5, 6j5b, 6j5c, 6j6)
# Note: shards 2 and 3 are POSIX-only (IS_WIN=0); Windows executes shards 0 and 1.
shard_has() {
  [ "$SHARD_CNT" -le 1 ] || [ $(( $1 % SHARD_CNT )) -eq "$SHARD_IDX" ]
}

strip_cr() {
  tr -d '\r'
}
CR="$(printf '\r')"
count_o_into() {
  _co_n=0
  for _co_f in "$2"/*.o; do
    [ -e "$_co_f" ] || continue
    _co_n=$((_co_n + 1))
  done
  eval "$1=\$_co_n"
}

TMP_DIR="$(mktemp -d)"
FIX_DIR="$TMP_DIR"
ACTIVE_FIFO_RELEASE=""
ACTIVE_BG_PID=""
EXTRA_BG_PIDS=""
p144_copy_tree() {
  _ct_src="${1%/.}"
  _ct_dst="${2%/}"
  rm -rf "$_ct_dst"
  if [ "$IS_WIN" -eq 0 ]; then
    cp -cR "$_ct_src" "$_ct_dst" 2>/dev/null && return 0
    rm -rf "$_ct_dst"
    cp -R --reflink=auto "$_ct_src" "$_ct_dst" 2>/dev/null && return 0
    rm -rf "$_ct_dst"
  fi
  cp -R "$_ct_src" "$_ct_dst"
}
release_fifo_nonblock() {
  _rf="$1"
  [ -n "$_rf" ] && [ -p "$_rf" ] || return 0
  python3 -S - "$_rf" <<'PYEOF' >/dev/null 2>&1 || true
import errno, os, sys
try:
    fd = os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK)
except OSError:
    raise SystemExit(0)
try:
    os.write(fd, b"go\n")
finally:
    os.close(fd)
PYEOF
}
p144_wait_fifo() {
  python3 -S - "$1" "$2" <<'PYEOF'
import errno, os, select, sys, time
fifo, pid = sys.argv[1], int(sys.argv[2])
rfd = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
buf = b""
deadline = time.monotonic() + 30.0
try:
    while b"\n" not in buf:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise SystemExit(f"timed out waiting on {fifo}")
        r, _, _ = select.select([rfd], [], [], min(0.1, rem))
        if r:
            try:
                chunk = os.read(rfd, 256)
            except OSError as e:
                if e.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    continue
                raise
            if chunk:
                buf += chunk
                continue
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            raise SystemExit(f"process {pid} exited before signaling {fifo}")
finally:
    os.close(rfd)
sys.stdout.write(buf.decode("utf-8", errors="replace").splitlines()[0] + "\n")
PYEOF
}
p144_sub_cleanup() {
  release_fifo_nonblock "$ACTIVE_FIFO_RELEASE"
  if [ -n "$ACTIVE_BG_PID" ]; then
    kill "$ACTIVE_BG_PID" >/dev/null 2>&1 || true
    wait "$ACTIVE_BG_PID" >/dev/null 2>&1 || true
  fi
  for _ebg_p in $EXTRA_BG_PIDS; do
    [ -n "$_ebg_p" ] || continue
    kill "$_ebg_p" >/dev/null 2>&1 || true
    wait "$_ebg_p" >/dev/null 2>&1 || true
  done
  EXTRA_BG_PIDS=""
}
cleanup_tmp() {
  p144_sub_cleanup
  chmod -R u+rwx "$FIX_DIR" 2>/dev/null || true
  rm -rf "$FIX_DIR"
}
trap cleanup_tmp EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
OBJ="$PION_CACHE_DIR/obj"

echo "=== E2E: p144_unit_chunk_action_cache (shard ${SHARD_IDX}/${SHARD_CNT}) ==="

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Helper python snippet for parsing and validating `objs-v2` manifests.
cat > "$TMP_DIR/objs_helper.py" <<'PY'
import hashlib, os

def parse_objs_v2(path, expect_unit_key=None):
    with open(path, "r", encoding="utf-8") as f:
        txt = f.read()
    nl = txt.find("\n")
    if nl <= 0:
        raise ValueError(f"missing header newline in {path}")
    hdr = txt[:nl].split("\t")
    body = txt[nl + 1:]
    if len(hdr) != 3 or hdr[0] != "objs-v2":
        raise ValueError(f"bad objs-v2 header in {path}: {hdr!r}")
    ukey, mac = hdr[1], hdr[2]
    if expect_unit_key is not None and ukey != expect_unit_key:
        raise ValueError(f"unit key mismatch: {ukey} != {expect_unit_key}")
    want_mac = hashlib.sha256(f"objs-v2|{ukey}|{body}".encode("utf-8")).hexdigest()
    if mac != want_mac:
        raise ValueError(f"mac mismatch in {path}: {mac} != {want_mac}")
    if not body.endswith("\n"):
        raise ValueError(f"missing trailing newline in {path}")
    entries = []
    for line in body[:-1].split("\n"):
        cols = line.split("\t")
        if len(cols) != 3:
            raise ValueError(f"bad entry in {path}: {line!r}")
        k, sz_s, sha = cols
        sz = int(sz_s)
        assert (len(k) == 64 or (len(k) == 65 and k[0] == "p")) and sz >= 64 and len(sha) == 64  # `p`: portable class
        entries.append((k, sz, sha))
    assert len(entries) >= 1
    return ukey, entries

def keys_of(path):
    _, entries = parse_objs_v2(path, expect_unit_key=os.path.basename(path)[:-5])
    return [k for k, _, _ in entries]
PY

# Helper: probe the content-addressed local `data $pion_str_*_hdr` symbol for
# `"pad_0"` in <0.3s so workspace shards do not depend on building `app/ref.ssa`.
DOLLAR_LOCAL_SYM=""
probe_dollar_local_sym() {
  if [ -n "$DOLLAR_LOCAL_SYM" ]; then
    return 0
  fi
  mkdir -p "$TMP_DIR/dollar_probe"
  cat > "$TMP_DIR/dollar_probe/main.pion" <<'PION'
pub fn main(world : World) -> Int {
  let _s = "pad_0"
  io_println(world, _s)
  0
}
PION
  PION_CACHE_DIR="$TMP_DIR/cas_dollar_probe" "$PIONC" build --emit-ssa "$TMP_DIR/dollar_probe.ssa" -o "$TMP_DIR/dollar_probe_bin" "$TMP_DIR/dollar_probe" > /dev/null
  DOLLAR_LOCAL_SYM="$(python3 -S - "$TMP_DIR/dollar_probe.ssa" <<'PY'
import re, sys
txt = open(sys.argv[1], "r", encoding="utf-8", errors="ignore").read()
m = re.search(r'\bdata \$(pion_str_[0-9a-zA-Z_]+_hdr)\b', txt)
assert m, "could not find local pion_str_*_hdr symbol in dollar_probe.ssa"
print(m.group(1))
PY
)"
}

EVICT_DIR="$FIX_DIR/evictor_pkg"
setup_evictor_pkg() {
  if [ -f "$EVICT_DIR/pion.toml" ]; then
    return 0
  fi
  mkdir -p "$EVICT_DIR/src"
  cat > "$EVICT_DIR/pion.toml" <<'TOML'
[package]
name = "evictor_pkg"
version = "0.1.0"
TOML
  cat > "$EVICT_DIR/src/main.pion" <<'PION'
pub fn main(world : World) -> Int {
  io_println(world, "evictor_ok")
  0
}
PION
}

CC_BARRIER="$FIX_DIR/cc_barrier.sh"
setup_cc_barrier() {
  if [ -x "$CC_BARRIER" ]; then
    return 0
  fi
  REAL_CC="${CC:-cc}"
  cat > "$CC_BARRIER" <<CCWRAP
#!/bin/sh
if [ -n "\${UNIT_CC_BARRIER:-}" ] && [ ! -f "\$UNIT_CC_BARRIER/fired" ]; then
  for _a in "\$@"; do
    case "\$_a" in
      *"\${UNIT_CC_CAS:-}/obj/"*.o)
        : > "\$UNIT_CC_BARRIER/fired"
        printf 'cc_ready\n' > "\$UNIT_CC_BARRIER/ready.fifo"
        cat "\$UNIT_CC_BARRIER/release.fifo" > /dev/null
        break
        ;;
    esac
  done
fi
exec "$REAL_CC" "\$@"
CCWRAP
  chmod +x "$CC_BARRIER"
}

WS_DIR="$FIX_DIR/ws"
setup_ws() {
  _ws_last="$1"
  _ws_early="$2"
  probe_dollar_local_sym
  if [ ! -f "$WS_DIR/pion.toml" ]; then
    mkdir -p "$WS_DIR/big_a/src" "$WS_DIR/big_b/src" "$WS_DIR/app/src"
    cat > "$WS_DIR/pion.toml" <<'TOML'
[workspace]
members = ["big_a", "big_b", "app"]
TOML
    cat > "$WS_DIR/big_a/pion.toml" <<'TOML'
[package]
name = "big_a"
version = "0.1.0"
TOML
    cat > "$WS_DIR/big_b/pion.toml" <<'TOML'
[package]
name = "big_b"
version = "0.1.0"
TOML
    cat > "$WS_DIR/app/pion.toml" <<'TOML'
[package]
name = "app"
version = "0.1.0"

[dependencies]
big_a = { path = "../big_a" }
big_b = { path = "../big_b" }
TOML
    cat > "$WS_DIR/app/src/main.pion" <<'PION'
import "big_a"
import "big_b"

pub fn main(world : World) -> Int {
  let argc = world_args(world).length()
  let a = big_a::gen_all(argc)
  let b = big_b::gen_all(argc)
  let d = big_a::call_dollar_pair(argc)
  io_println(world, "ws_a=" + a.to_string() + " ws_b=" + b.to_string() + " dollar=" + d.to_string())
  0
}

test "links split workspace deps and dollar C ABI" {
  if big_a::gen_all(1) <= 0 || big_b::gen_all(1) <= 0 {
    panic("expected positive gen_all")
  }
  if big_a::call_dollar_pair(5) != 68 {
    panic("unexpected dollar C ABI result")
  }
}
PION
    gen 19 0 "$DOLLAR_LOCAL_SYM" "provider" > "$WS_DIR/big_b/src/lib.pion"
  fi
  gen "$_ws_last" "$_ws_early" "$DOLLAR_LOCAL_SYM" "caller" > "$WS_DIR/big_a/src/lib.pion"
}

# gen.pion: GEN_FNS functions (half private, with their own string data), all but the
# first with a literal of GEN_PAD more bytes, so the unit's SSA is past the 4 MiB chunk
# threshold (4.7 MiB); a MiB of literals takes a quarter of the time a MiB of functions
# takes to compile. The functions alone are 2.4 MiB: past the 2 MiB from which they get
# chunks of their own, and enough for two of those (the first closes at a name anchor after
# 1.5 MiB), so an edit of the first function and one of the last touch different chunks.
GEN_FNS=1400
GEN_PAD=1400
gen() {
  python3 -S - "$1" "${2:-0}" "${3:-}" "${4:-}" "$GEN_FNS" "$GEN_PAD" <<'PY'
import sys
last = int(sys.argv[1])
early = int(sys.argv[2])
pkg_tag = sys.argv[3]
dollar_mode = sys.argv[4]
n = int(sys.argv[5])
pad = "." * int(sys.argv[6])
out = []
if dollar_mode == "caller":
    # `dollar_sym` is an actual local `data $pion_str_*_hdr` symbol emitted in
    # this package's SSA (`"pad_0"`). Declaring `extern "C"` export/import
    # containing `$<dollar_sym>` proves QBE identifier scanning consumes
    # internal `$` as part of the token without mangling C ABI symbols.
    out.append(f'extern "C" fn c_imp_dollar(x : Int) -> Int = "ext${pkg_tag}"\n')
    out.append(f'pub extern "C" fn c_exp_dollar(x : Int) -> Int = "stable${pkg_tag}" {{\n  let _s = "pad_0"\n  x + 41 + _s.length() - 5\n}}\n')
    out.append('pub fn call_dollar_pair(x : Int) -> Int {\n  unsafe { c_exp_dollar(x) + c_imp_dollar(x) }\n}\n')
elif dollar_mode == "provider":
    out.append(f'pub extern "C" fn c_prov_dollar(x : Int) -> Int = "ext${pkg_tag}" {{\n  x + 17\n}}\n')
# Exhaustive matches spread over every chunk whose last arm still tests (a
# `Bool` payload): each needs the unit's one cold non-exhaustive trap helper
# (`$__pion_rtw2_nx_trap`), which chunking must keep defined once and reachable
# from the other chunks. They add 0.
out.append("enum GShape {\n  GA\n  GB\n  GC(Bool)\n}\n")
for k in range(n):
    vis = "pub " if k % 2 == 0 else ""
    c = last if k == n - 1 else k * 7 + 3
    extra = ""
    nx = ""
    if k % 100 == 0:
        nx = f'  let gs = [GA, GB, GC(true)][if x > 1000000000 {{ 1 }} else {{ 0 }}]\n  acc = acc + match gs {{\n    GA => 0\n    GB => {k}\n    GC(true) => 1\n    GC(false) => 2\n  }}\n'
    if k == 0 and early != 0:
        extra = f'  let f = fn(z : Int) -> Int {{ z + {early} }}; let _es = "early_edit_str_{early}"; acc = acc + f(_es.length())\n'
    out.append(f"""{vis}fn gen_{k}(x : Int) -> Int {{
  let s = "{dollar_mode}_gen_{k}_" + x.to_string()
  let mut acc = x + {c}
{extra}{nx}  let mut i = 0
  while i < 6 {{
    acc = (acc * 31 + s.length() + i) % 1000003
    if acc % 7 == 3 {{
      acc = acc + "pad_{k}{pad if k else ''}".length()
    }}
    i = i + 1
  }}
  acc
}}
""")
# Keep every call and reduction in order without making the dispatcher
# itself one basic block of GEN_FNS calls on every cold compile.
step = 100
for start in range(0, n, step):
    out.append(f"fn part_{start}(x : Int, initial : Int) -> Int {{\n  let mut t = initial\n")
    for k in range(start, min(start + step, n)):
        out.append(f"  t = (t + gen_{k}(x)) % 1000000007\n")
    out.append("  t\n}\n")
out.append("pub fn gen_all(x : Int) -> Int {\n  let mut t = 0\n")
for start in range(0, n, step):
    out.append(f"  t = part_{start}(x, t)\n")
out.append("  t\n}\n")
sys.stdout.write("".join(out))
PY
}

LIB_DIR="$FIX_DIR/lib"
setup_lib() {
  if [ -f "$LIB_DIR/extra.pion" ]; then
    return 0
  fi
  mkdir -p "$LIB_DIR"
  if [ "${1:-}" = "reuse-app" ] && [ -f "$FIX_DIR/app/gen.pion" ]; then
    cp "$FIX_DIR/app/gen.pion" "$LIB_DIR/gen.pion"
  else
    gen 12345 77 > "$LIB_DIR/gen.pion"
  fi
  cat > "$LIB_DIR/extra.pion" <<'PION'
pub fn lib_extra(x : Int) -> Int {
  gen_all(x) + 1
}
PION
}

expected_ws_out() {
  python3 -S - "$1" "$2" "$GEN_FNS" "$GEN_PAD" <<'PY'
import sys
last, early, n, pad = map(int, sys.argv[1:5])
def gen_all(l, e, mode, x=1):
    t = 0
    for k in range(n):
        s_len = len(f"{mode}_gen_{k}_{x}")
        c = l if k == n - 1 else k * 7 + 3
        acc = x + c
        if k == 0 and e != 0:
            acc += len(f"early_edit_str_{e}") + e
        pad_len = len(f"pad_{k}") + (pad if k else 0)
        for i in range(6):
            acc = (acc * 31 + s_len + i) % 1000003
            if acc % 7 == 3:
                acc += pad_len
        t = (t + acc) % 1000000007
    return t
a = gen_all(last, early, "caller", 1)
b = gen_all(19, 0, "provider", 1)
print(f"ws_a={a} ws_b={b} dollar=60")
PY
}

WS_OUT_EARLY=""
WS_EXPECTED_EARLY=""

if shard_has 0; then
# A plain multi-file directory takes the unit path (one unit per file).
mkdir -p "$TMP_DIR/app"
cat > "$TMP_DIR/app/main.pion" <<'PION'
pub fn main(world : World) -> Int {
  io_println(world, "sum=" + gen_all(world_args(world).length()).to_string())
  0
}
PION
gen 11 > "$TMP_DIR/app/gen.pion"

nobj() {
  count_o_into _no_cnt "$OBJ"
  printf '%s\n' "$_no_cnt"
}

# Both builds read the same immutable sources. The unsplit reference has
# its own CAS and output files. Join it before the next source edit.
build_pair() {
  PION_CACHE_DIR="$TMP_DIR/cas_ref" "$PIONC" build --emit-ssa "$TMP_DIR/ref.ssa" -o "$TMP_DIR/ref" "$TMP_DIR/app" > /dev/null &
  ACTIVE_BG_PID=$!
  "$PIONC" build -o "$1" "$TMP_DIR/app"
  ref_rc=0
  wait "$ACTIVE_BG_PID" || ref_rc=$?
  ACTIVE_BG_PID=""
  [ "$ref_rc" = 0 ] || fail "unsplit reference build failed ($ref_rc)"
}

# 1. Cold build: the big unit is split, the binary matches the reference.
build_pair "$TMP_DIR/app1"
OUT1="$("$TMP_DIR/app1" | strip_cr)"
REF1="$("$TMP_DIR/ref" | strip_cr)"
[ "$OUT1" = "$REF1" ] || fail "split build output ($OUT1) != unsplit reference ($REF1)"
unit_recs_open "$PION_CACHE_DIR"
python3 -S - "$OBJ" "$TMP_DIR" "$PION_CACHE_DIR.recs" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import parse_objs_v2
obj, recs = sys.argv[1], sys.argv[3]
mans = [f for f in os.listdir(recs) if f.endswith(".objs")]
assert len(mans) == 2, f"expected 2 unit manifests, got {mans}"
counts = []
for m in mans:
    _, entries = parse_objs_v2(os.path.join(recs, m), expect_unit_key=m[:-5])
    counts.append(len(entries))
    for k, sz, _ in entries:
        p = os.path.join(obj, k + ".o")
        assert os.path.isfile(p) and os.path.getsize(p) == sz, f"manifest {m} bad chunk {k}.o"
counts.sort()
assert counts[0] == 1 and counts[1] >= 2, f"expected one split unit, chunk counts {counts}"
PY
# The split unit's chunks share one `$__pion_rtw2_nx_trap` helper (renamed with the
# package prefix like any chunk-crossing local): one chunk defines it, every
# other chunk with an exhaustive match references it.
if command -v nm >/dev/null 2>&1 && [ "$IS_WIN" = 0 ]; then
  python3 -S - "$OBJ" "$TMP_DIR" "$PION_CACHE_DIR.recs" <<'PY'
import os, subprocess, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import parse_objs_v2
obj, recs = sys.argv[1], sys.argv[3]
for m in os.listdir(recs):
    if not m.endswith(".objs"):
        continue
    _, entries = parse_objs_v2(os.path.join(recs, m), expect_unit_key=m[:-5])
    if len(entries) < 2:
        continue
    defs, refs = 0, 0
    for k, _, _ in entries:
        for line in subprocess.run(["nm", os.path.join(obj, k + ".o")], capture_output=True, text=True).stdout.splitlines():
            parts = line.split()
            if not parts or not parts[-1].endswith("__pion_rtw2_nx_trap"):
                continue
            assert parts[-1] != "__pion_rtw2_nx_trap" and parts[-1] != "___pion_rtw2_nx_trap", f"chunk {k}: unrenamed trap helper {parts[-1]}"
            if parts[-2] == "U":
                refs += 1
            else:
                defs += 1
    assert defs == 1 and refs >= 1, f"split unit {m}: trap helper defined {defs}x, referenced from {refs} other chunk(s)"
PY
fi
N1="$(nobj)"
echo "cold: $OUT1, $N1 objects"

# 2. Warm rebuild: everything reused.
"$PIONC" build -o "$TMP_DIR/app2" "$TMP_DIR/app"
[ "$("$TMP_DIR/app2" | strip_cr)" = "$OUT1" ] || fail "warm rebuild output changed"
[ "$(nobj)" = "$N1" ] || fail "warm rebuild created objects ($N1 -> $(nobj))"

# 3. Edit the last function: only the chunks whose SSA changed recompile.
CHUNKS="$(python3 -S - "$OBJ" "$TMP_DIR" "$PION_CACHE_DIR.recs" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
obj, recs = sys.argv[1], sys.argv[3]
print(max(len(keys_of(os.path.join(recs, m))) for m in os.listdir(recs) if m.endswith(".objs")))
PY
)"
gen 12345 > "$TMP_DIR/app/gen.pion"
build_pair "$TMP_DIR/app3"
OUT3="$("$TMP_DIR/app3" | strip_cr)"
REF3="$("$TMP_DIR/ref" | strip_cr)"
[ "$OUT3" = "$REF3" ] || fail "edited split build output ($OUT3) != unsplit reference ($REF3)"
[ "$OUT3" != "$OUT1" ] || fail "edit did not change the output"
NEW3=$(( $(nobj) - N1 ))
echo "edit: $OUT3, $NEW3 new objects for a unit of $CHUNKS chunks"
[ "$NEW3" -ge 1 ] && [ "$NEW3" -lt "$CHUNKS" ] || fail "edit recompiled $NEW3 objects, expected 1..$((CHUNKS - 1))"

# 3b. Edit the very first function (gen_0) with a brand-new string literal and
#     closure: per-function %tN/label numbering + content-addressed literals +
#     per-fn closure symbols keep later chunks byte-identical (1..2 new objects).
N3="$(nobj)"
# Record manifests present before 3b so 4c targets 3b's exact manifest
# (3's stale manifest can also reference the unchanged last chunk $VICTIM).
unit_recs_open "$PION_CACHE_DIR"
PRE_3B_MANS="$(python3 -S - "$PION_CACHE_DIR.recs" <<'PY'
import os, sys
print(" ".join(sorted(f for f in os.listdir(sys.argv[1]) if f.endswith(".objs"))))
PY
)"
gen 12345 77 > "$TMP_DIR/app/gen.pion"
build_pair "$TMP_DIR/app3b"
OUT3B="$("$TMP_DIR/app3b" | strip_cr)"
REF3B="$("$TMP_DIR/ref" | strip_cr)"
[ "$OUT3B" = "$REF3B" ] || fail "early-edited split build output ($OUT3B) != unsplit reference ($REF3B)"
[ "$OUT3B" != "$OUT3" ] || fail "early edit did not change the output"
NEW3B=$(( $(nobj) - N3 ))
echo "early edit: $OUT3B, $NEW3B new objects for a unit of $CHUNKS chunks"
[ "$NEW3B" -ge 1 ] && [ "$NEW3B" -le 2 ] || fail "early edit recompiled $NEW3B objects, expected 1..2"
OUT3="$OUT3B"

# 4a/4b/4c are mutually independent post-3b checks; snapshot the post-3b CAS
# so 4a/4b/4c overlap with each other and with section 5 (lib) + 6j3 (pin).
unit_recs_open "$PION_CACHE_DIR"
python3 -S - "$OBJ" "$TMP_DIR" "$PION_CACHE_DIR.recs" "$E2E_DIR" "$PRE_3B_MANS" <<'PY' > "$TMP_DIR/s0_victim.out"
import os, sys
sys.stdout.reconfigure(newline="\n")
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
obj, recs = sys.argv[1], sys.argv[3]
pre = set(sys.argv[5].split())
sys.path.insert(0, sys.argv[4])
sys.dont_write_bytecode = True
import unit_recs
cur_mans = [f for f in unit_recs.read(os.path.dirname(obj)) if f.endswith(".objs")]
added = [f for f in cur_mans if f not in pre]
assert len(added) == 1, f"expected 1 new .objs after early edit 3b, got {added}"
victim = keys_of(os.path.join(recs, added[0]))[-1]
assert len(keys_of(os.path.join(recs, added[0]))) > 1
print(victim)
print(added[0])
PY
VICTIM=""; VICTIM_MAN=""
{ IFS= read -r VICTIM || true; IFS= read -r VICTIM_MAN || true; } < "$TMP_DIR/s0_victim.out"
VICTIM="${VICTIM%"$CR"}"; VICTIM_MAN="${VICTIM_MAN%"$CR"}"
unit_recs_close "$PION_CACHE_DIR"
S0_4B_CAS="$TMP_DIR/cas_s0_4b"
S0_4C_CAS="$TMP_DIR/cas_s0_4c"
p144_copy_tree "$PION_CACHE_DIR" "$S0_4B_CAS"
p144_copy_tree "$PION_CACHE_DIR" "$S0_4C_CAS"

# 4a. A chunk object evicted behind the manifest's back is rebuilt.
(
  rm -f "$OBJ/$VICTIM.o"
  "$PIONC" build -o "$TMP_DIR/app4" "$TMP_DIR/app"
  [ "$("$TMP_DIR/app4" | strip_cr)" = "$OUT3" ] || fail "rebuild after a lost chunk object changed the output"
  [ -s "$OBJ/$VICTIM.o" ] || fail "lost chunk object $VICTIM.o was not rebuilt"
) > "$TMP_DIR/s0_4a.log" 2>&1 &
S0_4A_PID=$!

# 4b. A corrupt manifest is a miss, never trusted.
(
  PION_CACHE_DIR="$S0_4B_CAS"
  export PION_CACHE_DIR
  unit_recs_open "$PION_CACHE_DIR"
  for m in "$PION_CACHE_DIR.recs"/*.objs; do
    printf 'not-a-key\n' > "$m"
  done
  unit_recs_close "$PION_CACHE_DIR"
  "$PIONC" build -o "$TMP_DIR/app5" "$TMP_DIR/app"
  [ "$("$TMP_DIR/app5" | strip_cr)" = "$OUT3" ] || fail "rebuild after corrupt manifests changed the output"
  unit_recs_open "$PION_CACHE_DIR"
  python3 -S - "$PION_CACHE_DIR/obj" "$TMP_DIR" "$PION_CACHE_DIR.recs" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import parse_objs_v2
obj, recs = sys.argv[1], sys.argv[3]
valid = []
for m in os.listdir(recs):
    if m.endswith(".objs"):
        try:
            parse_objs_v2(os.path.join(recs, m), expect_unit_key=m[:-5])
            valid.append(m)
        except Exception:
            pass
assert len(valid) == 2, f"expected the 2 current unit manifests rewritten as objs-v2, got {valid}"
PY
) > "$TMP_DIR/s0_4b.log" 2>&1 &
S0_4B_PID=$!

# 4c. A damaged chunk whose digest was written into the manifest without its
#     checksum: the manifest vouches for nothing, and the chunk is made again.
(
  PION_CACHE_DIR="$S0_4C_CAS"
  export PION_CACHE_DIR
  OBJ="$PION_CACHE_DIR/obj"
  unit_recs_open "$PION_CACHE_DIR"
  python3 -S - "$OBJ" "$PION_CACHE_DIR.recs" "$VICTIM" "$TMP_DIR/victim.o" "$VICTIM_MAN" <<'PY'
import hashlib, os, sys
obj, recs, key, keep, target_man = sys.argv[1:]
path = os.path.join(obj, key + ".o")
with open(path, "rb") as f:
    good = f.read()
with open(keep, "wb") as f:
    f.write(good)
bad = bytes(len(good))
os.remove(path)
with open(path, "wb") as f:
    f.write(bad)
old, new = (hashlib.sha256(b).hexdigest().encode() for b in (good, bad))
man_path = os.path.join(recs, target_man)
with open(man_path, "rb") as f:
    text = f.read()
assert old in text, f"expected {target_man} to name {key}"
with open(man_path, "wb") as f:
    f.write(text.replace(old, new))
PY
  unit_recs_close "$PION_CACHE_DIR"
  "$PIONC" build -o "$TMP_DIR/app6" "$TMP_DIR/app"
  [ "$("$TMP_DIR/app6" | strip_cr)" = "$OUT3" ] || fail "rebuild after a damaged chunk and manifest changed the output"
  cmp "$TMP_DIR/victim.o" "$OBJ/$VICTIM.o" || fail "damaged chunk $VICTIM.o was reused"
) > "$TMP_DIR/s0_4c.log" 2>&1 &
S0_4C_PID=$!
EXTRA_BG_PIDS="$S0_4A_PID $S0_4B_PID $S0_4C_PID"

# 5. No `main`: one object per unit (app/gen.pion already holds gen 12345 77).
setup_lib reuse-app
s0_lib_case() {
  if [ "$TMP_DIR" != "$FIX_DIR" ]; then
    ACTIVE_FIFO_RELEASE=""; ACTIVE_BG_PID=""; EXTRA_BG_PIDS=""
    trap p144_sub_cleanup EXIT
  fi
  LIB_CAS="$TMP_DIR/cas_lib"
  PION_CACHE_DIR="$LIB_CAS" "$PIONC" build "$LIB_DIR" > /dev/null
  unit_recs_open "$LIB_CAS"
  python3 -S - "$LIB_CAS/obj" "$FIX_DIR" "$LIB_CAS.recs" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
obj, recs = sys.argv[1], sys.argv[3]
mans = [f for f in os.listdir(recs) if f.endswith(".objs")]
assert mans, "library build wrote no unit manifests"
for m in mans:
    keys = keys_of(os.path.join(recs, m))
    assert len(keys) == 1, f"library unit {m} was split: {keys}"
PY
}

# 5b / 6j3. POSIX-only unit (`nw > 1`) pin protection.
s0_pin_case() {
  [ "$IS_WIN" -eq 0 ] && command -v mkfifo >/dev/null 2>&1 || return 0
  if [ "$TMP_DIR" != "$FIX_DIR" ]; then
    ACTIVE_FIFO_RELEASE=""; ACTIVE_BG_PID=""; EXTRA_BG_PIDS=""
    trap p144_sub_cleanup EXIT
  fi
  # 6j3. Multi-file unit (`nw > 1`, `--jobs 4`) concurrent low-quota FIFO test:
  #      pause Build A right before linking via a `CC` wrapper while Build B
  #      aggressively prunes the shared CAS at 1 MiB.
  UNIT_PIN_CAS="$TMP_DIR/cas_unit_pin"
  UNIT_BAR="$TMP_DIR/unit_bar"
  mkdir -p "$UNIT_PIN_CAS" "$UNIT_BAR"
  mkfifo "$UNIT_BAR/ready.fifo" "$UNIT_BAR/release.fifo"
  PION_NO_ELF_LINK=1 UNIT_CC_CAS="$UNIT_PIN_CAS" UNIT_CC_BARRIER="$UNIT_BAR" CC="$CC_BARRIER" PION_CACHE_DIR="$UNIT_PIN_CAS" \
    "$PIONC" build --jobs 4 -o "$TMP_DIR/unit_pin_a" "$FIX_DIR/app" >"$TMP_DIR/unit_pin_a.out" 2>"$TMP_DIR/unit_pin_a.err" &
  UNIT_A_PID="$!"
  ACTIVE_FIFO_RELEASE="$UNIT_BAR/release.fifo"
  ACTIVE_BG_PID="$UNIT_A_PID"
  _UA="$(p144_wait_fifo "$UNIT_BAR/ready.fifo" "$UNIT_A_PID")" || fail "multi-file unit nw>1 build A failed before ready barrier"
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$UNIT_PIN_CAS" \
    "$PIONC" build --jobs 2 -o "$TMP_DIR/unit_pin_ev" "$EVICT_DIR" >"$TMP_DIR/unit_pin_ev.out" 2>"$TMP_DIR/unit_pin_ev.err"
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$UNIT_PIN_CAS" \
    "$PIONC" cache prune > /dev/null
  printf 'go\n' > "$UNIT_BAR/release.fifo"
  ACTIVE_FIFO_RELEASE=""
  if ! wait "$UNIT_A_PID"; then
    ACTIVE_BG_PID=""
    cat "$TMP_DIR/unit_pin_a.err" >&2
    fail "multi-file unit nw>1 build A lost chunks under concurrent low-quota eviction"
  fi
  ACTIVE_BG_PID=""
  [ "$("$TMP_DIR/unit_pin_a" | strip_cr)" = "$OUT3" ] || fail "multi-file unit nw>1 pinned build A output mismatch"
  echo "multi-file unit nw>1 concurrent low-quota pin protection: PASS"
}
if [ "$IS_WIN" -eq 0 ] && command -v mkfifo >/dev/null 2>&1; then
  setup_evictor_pkg
  setup_cc_barrier
fi
_s0_rc=0
e2e_pair s0_lib_case s0_pin_case || _s0_rc=$?
wait "$S0_4A_PID" || _s0_rc=$?
wait "$S0_4B_PID" || _s0_rc=$?
wait "$S0_4C_PID" || _s0_rc=$?
EXTRA_BG_PIDS=""
cat "$TMP_DIR/s0_4a.log" "$TMP_DIR/s0_4b.log" "$TMP_DIR/s0_4c.log"
[ "$_s0_rc" -eq 0 ] || fail "shard 0 checks (4a-4c/5/6j3) failed (exit $_s0_rc)"
fi # shard_has 0

if shard_has 1; then
# 6. Multi-package Native workspace with TWO parallel large deps (`big_a` &
#    `big_b`, forcing actual worker dispatch) plus small `app`, and `$` in
#    C ABI export/import symbols.
setup_ws 11 0

WS_CAS4="$TMP_DIR/cas_ws4"
WS_CAS1="$TMP_DIR/cas_ws1"
WS_METRICS="$TMP_DIR/ws_scale.jsonl"
WS_J1_DIR="$TMP_DIR/ws_j1"
p144_copy_tree "$WS_DIR" "$WS_J1_DIR"
PION_CACHE_DIR="$WS_CAS1" "$PIONC" build --jobs 1 -o "$TMP_DIR/ws_app1" "$WS_J1_DIR/app" >"$TMP_DIR/ws_app1.out" 2>"$TMP_DIR/ws_app1.err" &
WS_APP1_PID="$!"
ACTIVE_BG_PID="$WS_APP1_PID"
PION_SCALE_METRICS_OUT="$WS_METRICS" PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4" "$WS_DIR/app"
WS_OUT4="$("$TMP_DIR/ws_app4" | strip_cr)"
case "$WS_OUT4" in
  *"dollar=60"*) ;;
  *) fail "ws dollar C ABI output mismatch: $WS_OUT4" ;;
esac

# Verify `--jobs 4` worker dispatch & extract `big_a`'s manifest immediately
# while `--jobs 1` finishes on its isolated copy `WS_J1_DIR`; byte-for-byte
# j4==j1 parity is checked on `S6_CMP_CAS` right after `ws_app1` exits.
S6_CMP_CAS="$TMP_DIR/cas_ws4_cmp"
p144_copy_tree "$WS_CAS4" "$S6_CMP_CAS"
python3 -S - "$S6_CMP_CAS/obj" "$WS_METRICS" "$TMP_DIR" "$DOLLAR_LOCAL_SYM" <<'PY' > "$TMP_DIR/p144_s6_j4.out"
import json, os, sys
sys.stdout.reconfigure(newline="\n")
sys.path.insert(0, sys.argv[3])
from objs_helper import keys_of, parse_objs_v2
o4, mpath, _, lsym_s = sys.argv[1:5]
rows = [json.loads(line) for line in open(mpath) if line.strip()]
dispatched = sum(r.get("dag_worker_dispatched", 0) for r in rows)
assert dispatched >= 1, f"expected >= 1 dispatched workspace pkg worker, got {rows}"

m4 = sorted(f for f in os.listdir(o4) if f.endswith(".objs"))
assert len(m4) == 2, f"expected 2 .objs manifests, got j4={m4}"
total_chunks = 0
min_chunks = 999
for mf in m4:
    _, entries = parse_objs_v2(os.path.join(o4, mf), expect_unit_key=mf[:-5])
    assert len(entries) >= 2, f"expected split manifest {mf}, got {len(entries)}"
    total_chunks += len(entries)
    if len(entries) < min_chunks:
        min_chunks = len(entries)

o4_all = sorted(f for f in os.listdir(o4) if f.endswith(".o"))
assert len(o4_all) == total_chunks + 1, f"expected {total_chunks+1} .o files, got j4={len(o4_all)}"
lsym = lsym_s.encode("ascii")
want_stable = b"stable$" + lsym
want_ext = b"ext$" + lsym
found_stable = False
found_ext = False
stable_objs = set()
for of in o4_all:
    d4 = open(os.path.join(o4, of), "rb").read()
    assert b"stable$pion_pkg_u" not in d4, f"mangled export symbol in {of}"
    assert b"ext$pion_pkg_u" not in d4, f"mangled import symbol in {of}"
    if want_stable in d4:
        found_stable = True
        stable_objs.add(of[:-2])
    if want_ext in d4:
        found_ext = True
assert found_stable and found_ext, f"expected unmangled dollar symbols (stable={found_stable}, ext={found_ext})"
prev_man = ""
for m in m4:
    if any(k in stable_objs for k in keys_of(os.path.join(o4, m))):
        prev_man = m
        break
assert prev_man, "could not find big_a manifest holding stable$ symbol"
print(min_chunks)
print(len(o4_all))
print(prev_man)
PY
WS_CHUNKS=""; WS_N1=""; PREV_BIG_A_MAN=""
{ IFS= read -r WS_CHUNKS || true; IFS= read -r WS_N1 || true; IFS= read -r PREV_BIG_A_MAN || true; } < "$TMP_DIR/p144_s6_j4.out"
WS_CHUNKS="${WS_CHUNKS%"$CR"}"; WS_N1="${WS_N1%"$CR"}"; PREV_BIG_A_MAN="${PREV_BIG_A_MAN%"$CR"}"

# Snapshot post-6 state so 6b-6d and 6i overlap 6e-6g (and tail of ws_app1)
# without mutating shared CAS/workspace.
S6B_CAS="$TMP_DIR/cas_ws4_6b"
S6B_WS="$TMP_DIR/ws_6b"
S6B_LOG="$TMP_DIR/s6b.log"
S6I_CAS="$TMP_DIR/cas_ws4_6i"
S6I_WS="$TMP_DIR/ws_6i"
S6I_LOG="$TMP_DIR/s6i.log"
p144_copy_tree "$WS_CAS4" "$S6B_CAS"
p144_copy_tree "$WS_DIR" "$S6B_WS"
p144_copy_tree "$WS_CAS4" "$S6I_CAS"
p144_copy_tree "$WS_DIR" "$S6I_WS"
(
  # 6i. `pionc test` and `pionc cache prune` work cleanly with split workspaces.
  PION_CACHE_DIR="$S6I_CAS" "$PIONC" test --jobs 4 "$S6I_WS/app" > /dev/null
  PION_CACHE_DIR="$S6I_CAS" "$PIONC" cache prune > /dev/null
) > "$S6I_LOG" 2>&1 &
S6I_PID="$!"
(
  WS_CAS4="$S6B_CAS"
  WS_DIR="$S6B_WS"
# 6b. Warm workspace rebuild reuses 100% with ZERO QBE invocations.
PION_CAS_TRACE=1 PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_warm" "$WS_DIR/app" 2>"$TMP_DIR/ws_warm.trace"
WS_OUT_WARM="$("$TMP_DIR/ws_app4_warm")"
WS_OUT_WARM="${WS_OUT_WARM%"$CR"}"
[ "$WS_OUT_WARM" = "$WS_OUT4" ] || fail "ws warm rebuild output changed"
count_o_into WS_N_WARM "$WS_CAS4/obj"
[ "$WS_N_WARM" = "$WS_N1" ] || fail "ws warm rebuild created objects ($WS_N1 -> $WS_N_WARM)"
if grep -q ' MISS ' "$TMP_DIR/ws_warm.trace"; then
  cat "$TMP_DIR/ws_warm.trace" >&2
  fail "ws warm rebuild had unexpected CAS MISS"
fi

# 6c. `--emit-staticlib -> --emit-obj -> --emit-staticlib` in a shared CAS must
#     produce byte-identical multi-member archives (CAS key isolation).
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/lib_a1.a" "$WS_DIR/big_a"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 1 --emit-obj "$TMP_DIR/big_a_single.o" "$WS_DIR/big_a"
# `MallocPreScribble=1` makes Darwin's allocator fill fresh blocks with 0xaa,
# so an archiver that leaks uninitialized index slack fails here every time
# (harmless elsewhere).
MallocPreScribble=1 PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/lib_a2.a" "$WS_DIR/big_a"
[ -s "$TMP_DIR/big_a_single.o" ] || fail "--emit-obj on big_a did not emit a single .o"
python3 -S - "$TMP_DIR/lib_a1.a" "$TMP_DIR/lib_a2.a" <<'PY'
import hashlib, sys
b1 = open(sys.argv[1], "rb").read()
b2 = open(sys.argv[2], "rb").read()
assert b1 == b2, f"staticlib archive changed after --emit-obj: {hashlib.sha256(b1).hexdigest()} != {hashlib.sha256(b2).hexdigest()}"
# Count ar member headers (each member ends its 60-byte header with b"`\n")
assert b1.startswith(b"!<arch>\n")
pos = 8
members = 0
while pos + 60 <= len(b1):
    hdr = b1[pos:pos + 60]
    assert hdr[58:60] == b"`\n", f"bad ar header at {pos}"
    name = hdr[0:16].decode("ascii", errors="ignore").strip()
    size = int(hdr[48:58].decode("ascii").strip())
    if name not in ("/", "//", "__.SYMDEF", "__.SYMDEF SORTED", "#1/16", "#1/20"):
        members += 1
    pos += 60 + size + (size & 1)
assert members >= 2, f"expected multi-member split staticlib archive, got {members} members"
# A BSD `__.SYMDEF*` index must not carry stray bytes: Apple's cctools archivers
# pad its name table with uninitialized heap bytes, which pionc zeroes so the
# archive is a pure function of its members (checked directly, not by luck).
hdr = b1[8:68]
name, pay = hdr[0:16].rstrip(b" "), 68
if name.startswith(b"#1/"):
    ext = int(name[3:])
    name, pay = b1[68:68 + ext].rstrip(b"\0"), 68 + ext
if name in (b"__.SYMDEF", b"__.SYMDEF SORTED", b"__.SYMDEF_64", b"__.SYMDEF_64 SORTED"):
    w = 8 if name.startswith(b"__.SYMDEF_64") else 4
    rd = lambda o: int.from_bytes(b1[o:o + w], "little")
    end = 68 + int(hdr[48:58])
    ents = rd(pay)
    tab = pay + w + ents
    ssz = rd(tab)
    s0 = tab + w
    used = bytearray(ssz)
    for e in range(pay + w, tab, 2 * w):
        j = rd(e)
        while j < ssz:
            used[j] = 1
            if b1[s0 + j] == 0:
                break
            j += 1
    stray = [i for i in range(s0, end) if (i - s0 >= ssz or not used[i - s0]) and b1[i] != 0]
    assert not stray, f"__.SYMDEF index has {len(stray)} stray non-zero slack bytes at {stray[:8]}"
PY

# 6d. Warm cache + `PION_KEEP_NATIVE_SSA=1` must populate `ssa/*.ssa` and leave
#     zero `*.ssa.tmp.*` files inside `obj/`.
PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_keep_ssa" "$WS_DIR/app"
WS_OUT_KEEP="$("$TMP_DIR/ws_keep_ssa")"
WS_OUT_KEEP="${WS_OUT_KEEP%"$CR"}"
[ "$WS_OUT_KEEP" = "$WS_OUT4" ] || fail "keep_native_ssa build output changed"
python3 -S - "$WS_CAS4" <<'PY'
import os, sys
cas = sys.argv[1]
ssas = [f for f in os.listdir(os.path.join(cas, "ssa")) if f.endswith(".ssa") and os.path.getsize(os.path.join(cas, "ssa", f)) > 0]
assert len(ssas) >= 3, f"expected >= 3 persisted .ssa files under PION_KEEP_NATIVE_SSA=1, got {ssas}"
bad_obj_tmps = [f for f in os.listdir(os.path.join(cas, "obj")) if ".ssa.tmp." in f]
assert not bad_obj_tmps, f"found leaked chunk temp files in obj/: {bad_obj_tmps}"
PY
) > "$S6B_LOG" 2>&1 &
S6B_PID="$!"
EXTRA_BG_PIDS="$S6B_PID $S6I_PID"

# 6e. Late edit in `big_a`: only changed chunk(s) of `big_a` recompile; save
#     previous manifest to test stale-manifest swap rejection in 6f.
python3 -S - "$WS_CAS4/obj" "$PREV_BIG_A_MAN" "$FIX_DIR" <<'PY' > "$TMP_DIR/p144_meta.out"
import os, sys
sys.stdout.reconfigure(newline="\n")
sys.path.insert(0, sys.argv[3])
from objs_helper import keys_of
obj, man = sys.argv[1], sys.argv[2]
print(" ".join(sorted(f for f in os.listdir(obj) if f.endswith(".objs"))))
print(" ".join(keys_of(os.path.join(obj, man))))
PY
{ IFS= read -r PREV_MANS; IFS= read -r WS_PREV_KEYS; } < "$TMP_DIR/p144_meta.out"
PREV_MANS="${PREV_MANS%"$CR"}"
WS_PREV_KEYS="${WS_PREV_KEYS%"$CR"}"
cp "$WS_CAS4/obj/$PREV_BIG_A_MAN" "$TMP_DIR/stale_big_a.objs"
gen 12345 0 "$DOLLAR_LOCAL_SYM" "caller" > "$WS_DIR/big_a/src/lib.pion"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_edit" "$WS_DIR/app"
WS_OUT_EDIT="$("$TMP_DIR/ws_app4_edit" | strip_cr)"
[ "$WS_OUT_EDIT" != "$WS_OUT4" ] || fail "ws late edit did not change output"
python3 -S - "$WS_CAS4/obj" "$PREV_MANS" "$WS_PREV_KEYS" "$FIX_DIR" <<'PY' > "$TMP_DIR/p144_meta.out"
import os, sys
sys.stdout.reconfigure(newline="\n")
sys.path.insert(0, sys.argv[4])
from objs_helper import keys_of
obj, prev_mans, prev_keys = sys.argv[1], set(sys.argv[2].split()), set(sys.argv[3].split())
added = sorted(f for f in os.listdir(obj) if f.endswith(".objs") and f not in prev_mans)
assert len(added) == 1, f"expected 1 new .objs after editing big_a, got {added}"
cur = keys_of(os.path.join(obj, added[0]))
print(added[0])
print(len([k for k in cur if k not in prev_keys]))
PY
{ IFS= read -r CUR_BIG_A_MAN; IFS= read -r WS_NEW_EDIT; } < "$TMP_DIR/p144_meta.out"
CUR_BIG_A_MAN="${CUR_BIG_A_MAN%"$CR"}"
WS_NEW_EDIT="${WS_NEW_EDIT%"$CR"}"
echo "ws late edit: $WS_OUT_EDIT, $WS_NEW_EDIT new chunks in big_a"
[ "$WS_NEW_EDIT" -ge 1 ] && [ "$WS_NEW_EDIT" -lt "$WS_CHUNKS" ] || fail "ws late edit recompiled $WS_NEW_EDIT chunks, expected 1..$((WS_CHUNKS - 1))"

# 6f. Stale valid `.objs` manifest from previous version copied onto current
#     package key MUST be rejected (never silently link old code!).
cp "$TMP_DIR/stale_big_a.objs" "$WS_CAS4/obj/$CUR_BIG_A_MAN"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_stale_swap" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_stale_swap" | strip_cr)" = "$WS_OUT_EDIT" ] || fail "stale .objs manifest silently linked old code!"

# 6g. Early edit in `big_a` (new string literal + closure): <= 2 chunks recompile.
python3 -S - "$WS_CAS4/obj" "$CUR_BIG_A_MAN" "$FIX_DIR" <<'PY' > "$TMP_DIR/p144_meta.out"
import os, sys
sys.stdout.reconfigure(newline="\n")
sys.path.insert(0, sys.argv[3])
from objs_helper import keys_of
obj, man = sys.argv[1], sys.argv[2]
print(" ".join(sorted(f for f in os.listdir(obj) if f.endswith(".objs"))))
print(" ".join(keys_of(os.path.join(obj, man))))
PY
{ IFS= read -r PREV_MANS2; IFS= read -r WS_PREV_KEYS2; } < "$TMP_DIR/p144_meta.out"
PREV_MANS2="${PREV_MANS2%"$CR"}"
WS_PREV_KEYS2="${WS_PREV_KEYS2%"$CR"}"
gen 12345 77 "$DOLLAR_LOCAL_SYM" "caller" > "$WS_DIR/big_a/src/lib.pion"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_early" "$WS_DIR/app"
WS_OUT_EARLY="$("$TMP_DIR/ws_app4_early" | strip_cr)"
WS_EXPECTED_EARLY="$(expected_ws_out 12345 77)"
[ "$WS_OUT_EARLY" != "$WS_OUT_EDIT" ] || fail "ws early edit did not change output"
[ "$WS_OUT_EARLY" = "$WS_EXPECTED_EARLY" ] || fail "ws early edit ($WS_OUT_EARLY) != expected ($WS_EXPECTED_EARLY)"
python3 -S - "$WS_CAS4/obj" "$PREV_MANS2" "$WS_PREV_KEYS2" "$FIX_DIR" <<'PY' > "$TMP_DIR/p144_meta.out"
import os, sys
sys.stdout.reconfigure(newline="\n")
sys.path.insert(0, sys.argv[4])
from objs_helper import keys_of
obj, prev_mans, prev_keys = sys.argv[1], set(sys.argv[2].split()), set(sys.argv[3].split())
added = sorted(f for f in os.listdir(obj) if f.endswith(".objs") and f not in prev_mans)
assert len(added) == 1, f"expected 1 new .objs after early-editing big_a, got {added}"
cur = keys_of(os.path.join(obj, added[0]))
print(added[0])
print(len([k for k in cur if k not in prev_keys]))
print(cur[-1])
PY
{ IFS= read -r EARLY_MAN; IFS= read -r WS_NEW_EARLY; IFS= read -r WS_VICTIM; } < "$TMP_DIR/p144_meta.out"
EARLY_MAN="${EARLY_MAN%"$CR"}"
WS_NEW_EARLY="${WS_NEW_EARLY%"$CR"}"
WS_VICTIM="${WS_VICTIM%"$CR"}"
echo "ws early edit: $WS_OUT_EARLY, $WS_NEW_EARLY new chunks in big_a"
[ "$WS_NEW_EARLY" -ge 1 ] && [ "$WS_NEW_EARLY" -le 2 ] || fail "ws early edit recompiled $WS_NEW_EARLY chunks, expected 1..2"

# Join ws_app1 (and verify byte-for-byte j4==j1 parity), 6b-6d, and 6i before 6h*.
if ! wait "$WS_APP1_PID"; then
  ACTIVE_BG_PID=""
  cat "$TMP_DIR/ws_app1.err" >&2
  fail "ws --jobs 1 build failed"
fi
ACTIVE_BG_PID=""
WS_OUT1="$("$TMP_DIR/ws_app1" | strip_cr)"
[ "$WS_OUT4" = "$WS_OUT1" ] || fail "ws --jobs 4 ($WS_OUT4) != --jobs 1 ($WS_OUT1)"
python3 -S - "$S6_CMP_CAS/obj" "$WS_CAS1/obj" <<'PY'
import hashlib, os, sys
o4, o1 = sys.argv[1], sys.argv[2]
m4 = sorted(f for f in os.listdir(o4) if f.endswith(".objs"))
m1 = sorted(f for f in os.listdir(o1) if f.endswith(".objs"))
assert len(m4) == 2 and m4 == m1, f"expected 2 matching .objs manifests, got j4={m4} j1={m1}"
for mf in m4:
    b4 = open(os.path.join(o4, mf), "rb").read()
    b1 = open(os.path.join(o1, mf), "rb").read()
    assert b4 == b1, f"manifest bytes differ between j4 and j1 for {mf}"
o4_all = sorted(f for f in os.listdir(o4) if f.endswith(".o"))
o1_all = sorted(f for f in os.listdir(o1) if f.endswith(".o"))
assert o4_all == o1_all, f"expected matching .o sets, got j4={len(o4_all)} j1={len(o1_all)}"
for of in o4_all:
    d4 = open(os.path.join(o4, of), "rb").read()
    d1 = open(os.path.join(o1, of), "rb").read()
    assert hashlib.sha256(d4).hexdigest() == hashlib.sha256(d1).hexdigest(), f"object bytes differ between j4 and j1 for {of}"
PY
echo "ws cold: $WS_OUT4, $WS_N1 objects (2 split deps, >= $WS_CHUNKS chunks each + 1 app)"

_s6b_rc=0
wait "$S6B_PID" || _s6b_rc=$?
_s6i_rc=0
wait "$S6I_PID" || _s6i_rc=$?
EXTRA_BG_PIDS=""
cat "$S6B_LOG" "$S6I_LOG"
[ "$_s6b_rc" -eq 0 ] || fail "ws 6b-6d checks failed (exit $_s6b_rc)"
[ "$_s6i_rc" -eq 0 ] || fail "ws 6i checks failed (exit $_s6i_rc)"

# Snapshot post-6g state into 4 balanced isolated lanes (zero shared mutable CAS):
#   W1 (bg): 6h evicted chunk
#   W2 (bg): 6h 12B truncation + 6h bit-flip & warm HIT trace
#   W4 (bg): 6h3 cross-pkg-key 128B trunc (isolated ws_6h3 copy)
#   W3 (fg): 6h2 coexisting missing+bit-flip & warm HIT
S6W1_CAS="$TMP_DIR/cas_ws4_w1"
S6W2_CAS="$TMP_DIR/cas_ws4_w2"
S6W4_CAS="$TMP_DIR/cas_ws4_w4"
S6W1_LOG="$TMP_DIR/s6w1.log"
S6W2_LOG="$TMP_DIR/s6w2.log"
S6W4_LOG="$TMP_DIR/s6w4.log"
S6W4_WS="$TMP_DIR/ws_6h3"
p144_copy_tree "$WS_CAS4" "$S6W1_CAS"
p144_copy_tree "$WS_CAS4" "$S6W2_CAS"
p144_copy_tree "$WS_CAS4" "$S6W4_CAS"
p144_copy_tree "$WS_DIR" "$S6W4_WS"

# 6h (part 1) in isolated W1 (read-only $WS_DIR).
(
  WS_CAS4="$S6W1_CAS"
# 6h. Evicted chunk, 12-byte truncated chunk, AND same-size 1-byte bit-flipped
#     chunk MUST all self-heal on the very first rebuild!
rm -f "$WS_CAS4/obj/$WS_VICTIM.o"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_evict" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_evict" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "ws rebuild after evicted chunk changed output"
[ -s "$WS_CAS4/obj/$WS_VICTIM.o" ] || fail "ws evicted chunk $WS_VICTIM.o was not rebuilt"
) > "$S6W1_LOG" 2>&1 &
S6W1_PID="$!"

# 6h (part 2): 12-byte truncation + same-size 1-byte bit-flip + warm HIT trace in isolated W2.
(
  WS_CAS4="$S6W2_CAS"
# 12-byte truncation self-heal:
printf '123456789012' > "$WS_CAS4/obj/$WS_VICTIM.o"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_trunc" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_trunc" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "ws rebuild after 12B truncated chunk failed"
[ "$(wc -c < "$WS_CAS4/obj/$WS_VICTIM.o" | tr -d ' \t\r')" -ge 64 ] || fail "truncated chunk did not self-heal"

# Same-size 1-byte bit-flip self-heal:
python3 -S - "$WS_CAS4/obj/$WS_VICTIM.o" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
b[0] ^= 0xFF
open(p, "wb").write(b)
PY
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_flip" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_flip" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "ws rebuild after same-size bit-flipped chunk failed"
# Verify the rewritten `objs-v2` manifest SHA matches the actual disk `.o` SHA
# (no stale in-process sha_memo written back) AND the immediate next rebuild is
# a 100% warm HIT (zero QBE invocations).
python3 -S - "$WS_CAS4/obj" "$EARLY_MAN" "$TMP_DIR" <<'PY'
import hashlib, os, sys
sys.path.insert(0, sys.argv[3])
from objs_helper import parse_objs_v2
obj, man = sys.argv[1], sys.argv[2]
_, entries = parse_objs_v2(os.path.join(obj, man), expect_unit_key=man[:-5])
for k, sz, sha in entries:
    p = os.path.join(obj, k + ".o")
    data = open(p, "rb").read()
    assert len(data) == sz, f"manifest size mismatch for {k}: {len(data)} != {sz}"
    got_sha = hashlib.sha256(data).hexdigest()
    assert got_sha == sha, f"manifest sha mismatch for {k}: {got_sha} != {sha}"
PY
rm -f "$WS_CAS4/bin"/*
WARM_AFTER_FLIP="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_flip_warm" "$WS_DIR/app" 2>&1)"
echo "$WARM_AFTER_FLIP" | grep -q 'pkg=big_a HIT' || fail "expected big_a HIT immediately after bit-flip heal, got: $WARM_AFTER_FLIP"
echo "$WARM_AFTER_FLIP" | grep -q 'pkg=big_b HIT' || fail "expected big_b HIT immediately after bit-flip heal, got: $WARM_AFTER_FLIP"
! echo "$WARM_AFTER_FLIP" | grep -q 'pkg=.*MISS' || fail "unexpected pkg MISS after bit-flip heal: $WARM_AFTER_FLIP"
) > "$S6W2_LOG" 2>&1 &
S6W2_PID="$!"

# 6h3. Cross-pkg-key incremental reuse with a 128-byte truncated unchanged chunk in isolated W4:
#      truncating chunk 1 (>= 64 B) and then editing the LAST function of big_a
#      changes pkg_key; `.cmeta` verification MUST reject the 128 B corrupt chunk
#      and recompile it on the very first build instead of baking 128 into objs-v2.
(
  WS_CAS4="$S6W4_CAS"
  WS_DIR="$S6W4_WS"
python3 -S - "$WS_CAS4/obj" "$EARLY_MAN" "$FIX_DIR" <<'PY' > "$TMP_DIR/p144_meta_w4.out"
import os, sys
sys.stdout.reconfigure(newline="\n")
sys.path.insert(0, sys.argv[3])
from objs_helper import keys_of
obj, man = sys.argv[1], sys.argv[2]
ks = keys_of(os.path.join(obj, man))
target = ks[1] if len(ks) > 2 else ks[0]
p = os.path.join(obj, target + ".o")
orig_sz = os.path.getsize(p)
assert orig_sz > 1024, f"expected large chunk, got {orig_sz}"
with open(p, "r+b") as f:
    f.truncate(128)
print(target)
print(" ".join(sorted(f for f in os.listdir(obj) if f.endswith(".objs"))))
PY
{ IFS= read -r TRUNC_CHUNK; IFS= read -r PREV_MANS3; } < "$TMP_DIR/p144_meta_w4.out"
TRUNC_CHUNK="${TRUNC_CHUNK%"$CR"}"
PREV_MANS3="${PREV_MANS3%"$CR"}"
gen 54321 77 "$DOLLAR_LOCAL_SYM" "caller" > "$WS_DIR/big_a/src/lib.pion"
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_xpkg_trunc" "$WS_DIR/app"
WS_OUT_XPKG="$("$TMP_DIR/ws_app4_xpkg_trunc" | strip_cr)"
[ "$WS_OUT_XPKG" != "$WS_OUT_EARLY" ] || fail "cross-pkg-key edit did not change output"
python3 -S - "$WS_CAS4/obj" "$PREV_MANS3" "$TRUNC_CHUNK" "$TMP_DIR" <<'PY'
import hashlib, os, sys
sys.path.insert(0, sys.argv[4])
from objs_helper import parse_objs_v2
obj, prev_s, trunc_k = sys.argv[1], sys.argv[2], sys.argv[3]
prev = set(prev_s.split())
added = sorted(f for f in os.listdir(obj) if f.endswith(".objs") and f not in prev)
assert len(added) == 1, f"expected 1 new .objs after cross-pkg-key edit, got {added}"
_, entries = parse_objs_v2(os.path.join(obj, added[0]), expect_unit_key=added[0][:-5])
found = False
for k, sz, sha in entries:
    p = os.path.join(obj, k + ".o")
    data = open(p, "rb").read()
    assert len(data) == sz and hashlib.sha256(data).hexdigest() == sha
    if k == trunc_k:
        assert sz > 1024, f"128 B truncated chunk {k} was accepted into new manifest! sz={sz}"
        found = True
assert found, f"expected healed chunk {trunc_k} in new manifest {added[0]}"
PY
echo "ws cross-pkg-key 128B truncated chunk self-heal: PASS"
) > "$S6W4_LOG" 2>&1 &
S6W4_PID="$!"
EXTRA_BG_PIDS="$S6W1_PID $S6W2_PID $S6W4_PID"

# 6h2. Coexisting missing chunk + same-size bit-flipped chunk under the SAME
#      package key MUST both self-heal in a single rebuild (no `all_ok &&` short-circuit).
python3 -S - "$WS_CAS4/obj" "$EARLY_MAN" "$TMP_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[3])
from objs_helper import keys_of
obj, man = sys.argv[1], sys.argv[2]
ks = keys_of(os.path.join(obj, man))
assert len(ks) >= 2
os.remove(os.path.join(obj, ks[0] + ".o"))
p1 = os.path.join(obj, ks[1] + ".o")
b = bytearray(open(p1, "rb").read())
b[0] ^= 0xFF
open(p1, "wb").write(b)
PY
PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_coexist" "$WS_DIR/app"
[ "$("$TMP_DIR/ws_app4_coexist" | strip_cr)" = "$WS_OUT_EARLY" ] || fail "ws rebuild after coexisting missing+bit-flipped chunks failed"
rm -f "$WS_CAS4/bin"/*
WARM_AFTER_COEXIST="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$WS_CAS4" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_app4_coexist_warm" "$WS_DIR/app" 2>&1)"
echo "$WARM_AFTER_COEXIST" | grep -q 'pkg=big_a HIT' || fail "expected big_a HIT after coexisting heal, got: $WARM_AFTER_COEXIST"
! echo "$WARM_AFTER_COEXIST" | grep -q 'pkg=.*MISS' || fail "unexpected pkg MISS after coexisting heal: $WARM_AFTER_COEXIST"

_s6w_rc=0
wait "$S6W1_PID" || _s6w_rc=$?
wait "$S6W2_PID" || _s6w_rc=$?
wait "$S6W4_PID" || _s6w_rc=$?
EXTRA_BG_PIDS=""
cat "$S6W1_LOG" "$S6W2_LOG" "$S6W4_LOG"
[ "$_s6w_rc" -eq 0 ] || fail "ws 6h/6h3 checks failed (exit $_s6w_rc)"
fi # shard_has 1

if shard_has 2; then
if [ "$IS_WIN" -eq 0 ]; then
  setup_ws 12345 77
  [ -n "$WS_EXPECTED_EARLY" ] || WS_EXPECTED_EARLY="$(expected_ws_out 12345 77)"
  if command -v mkfifo >/dev/null 2>&1; then
    setup_evictor_pkg
  fi
  setup_lib
fi
s2_half_a() {
  [ "$TMP_DIR" = "$FIX_DIR" ] || trap p144_sub_cleanup EXIT
  if [ "$IS_WIN" -eq 0 ] && command -v mkfifo >/dev/null 2>&1; then
  PIN_CAS="$TMP_DIR/cas_pin_race"
  BAR_DIR="$TMP_DIR/sf_barrier"
  mkdir -p "$PIN_CAS" "$BAR_DIR"
  mkfifo "$BAR_DIR/ready.fifo" "$BAR_DIR/release.fifo"
  PION_TEST_CAS_SF_BARRIER="$BAR_DIR" \
  PION_TEST_CAS_SF_BARRIER_PKG="app" \
  PION_CACHE_DIR="$PIN_CAS" \
    "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_pin_a" "$WS_DIR/app" >"$TMP_DIR/pin_a.out" 2>"$TMP_DIR/pin_a.err" &
  PIN_A_PID="$!"
  ACTIVE_FIFO_RELEASE="$BAR_DIR/release.fifo"
  ACTIVE_BG_PID="$PIN_A_PID"
  # Wait until Build A finishes compiling big_a & big_b chunks and pauses before `app`.
  _PA_PID="$(p144_wait_fifo "$BAR_DIR/ready.fifo" "$PIN_A_PID")" || fail "pinned build A failed before ready barrier"
  # Verify Build A already flushed its chunk keys to a live persistent pin file.
  python3 -S - "$PIN_CAS/pins" <<'PY'
import os, sys
pdir = sys.argv[1]
pins = [f for f in os.listdir(pdir) if f.endswith(".pin") and os.path.getsize(os.path.join(pdir, f)) > 0]
assert pins, f"expected non-empty persistent .pin file before link, got {os.listdir(pdir)}"
PY
  # Run a concurrent low-quota build B on the same workspace + CAS (1 MiB cap,
  # singleflight disabled on B so B does not block on A's paused `app` lock),
  # plus a 1 MiB `evictor_pkg` build and `cache prune` to force aggressive eviction.
  PION_CAS_SINGLEFLIGHT=0 PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$PIN_CAS" \
    "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_pin_b" "$WS_DIR/app" >"$TMP_DIR/pin_b.out" 2>"$TMP_DIR/pin_b.err"
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$PIN_CAS" \
    "$PIONC" build --jobs 2 -o "$TMP_DIR/ws_pin_ev" "$EVICT_DIR" >"$TMP_DIR/pin_ev.out" 2>"$TMP_DIR/pin_ev.err"
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$PIN_CAS" \
    "$PIONC" cache prune > /dev/null
  # Release Build A; all of A's chunks must still be pinned and present for linking!
  printf 'go\n' > "$BAR_DIR/release.fifo"
  ACTIVE_FIFO_RELEASE=""
  if ! wait "$PIN_A_PID"; then
    ACTIVE_BG_PID=""
    cat "$TMP_DIR/pin_a.err" >&2
    fail "concurrent low-quota build evicted pinned chunks of in-flight build A"
  fi
  ACTIVE_BG_PID=""
  WS_PIN_A_OUT="$("$TMP_DIR/ws_pin_a" | strip_cr)"
  WS_PIN_B_OUT="$("$TMP_DIR/ws_pin_b" | strip_cr)"
  [ "$WS_PIN_A_OUT" = "$WS_EXPECTED_EARLY" ] || fail "in-flight pinned build A ($WS_PIN_A_OUT) != expected ($WS_EXPECTED_EARLY)"
  [ "$WS_PIN_B_OUT" = "$WS_EXPECTED_EARLY" ] || fail "concurrent build B ($WS_PIN_B_OUT) != expected ($WS_EXPECTED_EARLY)"
  [ "$WS_PIN_A_OUT" = "$WS_PIN_B_OUT" ] || fail "in-flight pinned build A ($WS_PIN_A_OUT) != build B ($WS_PIN_B_OUT)"
  if [ -n "$WS_OUT_EARLY" ]; then
    [ "$WS_PIN_A_OUT" = "$WS_OUT_EARLY" ] || fail "in-flight pinned build A output mismatch"
  fi
  echo "ws concurrent low-quota pin protection: PASS"

  # 6j2. Unpinnable `pins` (regular file, root-safe even with CAP_DAC_OVERRIDE;
  #      `obj/` still writable): Build A MUST NOT publish unpinned shared
  #      chunks/manifests or lose link inputs to a concurrent `PION_CACHE_MAX_MB=1`
  #      evictor B, and must clean up its `priv_obj/` stage cleanly on exit.
  RO_PIN_CAS="$TMP_DIR/cas_ro_pins"
  RO_BAR_DIR="$TMP_DIR/sf_barrier_ro"
  mkdir -p "$RO_PIN_CAS" "$RO_BAR_DIR"
  printf 'not-a-dir' > "$RO_PIN_CAS/pins"
  mkfifo "$RO_BAR_DIR/ready.fifo" "$RO_BAR_DIR/release.fifo"
  PION_TEST_CAS_SF_BARRIER="$RO_BAR_DIR" \
  PION_TEST_CAS_SF_BARRIER_PKG="app" \
  PION_CACHE_DIR="$RO_PIN_CAS" \
    "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_ro_pin_a" "$WS_DIR/app" >"$TMP_DIR/ro_pin_a.out" 2>"$TMP_DIR/ro_pin_a.err" &
  RO_A_PID="$!"
  ACTIVE_FIFO_RELEASE="$RO_BAR_DIR/release.fifo"
  ACTIVE_BG_PID="$RO_A_PID"
  _RO_PID="$(p144_wait_fifo "$RO_BAR_DIR/ready.fifo" "$RO_A_PID")" || fail "unpinnable build A failed before ready barrier"
  # While Build A is paused, verify NO unpinned `.o`/`.objs` were published to shared obj/
  # and NO private `.tmp.` files were left in shared obj/.
  python3 -S - "$RO_PIN_CAS" <<'PY'
import os, sys
cas = sys.argv[1]
d = os.path.join(cas, "obj")
if os.path.isdir(d):
    shared = [f for f in os.listdir(d) if (f.endswith(".o") or f.endswith(".objs")) and ".tmp." not in f]
    assert shared == [], f"unpinnable pins published unpinned shared objects: {shared}"
    tmps = [f for f in os.listdir(d) if ".tmp." in f]
    assert tmps == [], f"unpinnable pins left .tmp. files in shared obj/: {tmps}"
pdir = os.path.join(cas, "priv_obj")
assert os.path.isdir(pdir), "expected kernel-locked priv_obj/ stage for unpinnable build"
stages = [f for f in os.listdir(pdir) if f.startswith(".pion_ws.")]
assert stages, f"expected live .pion_ws.* private stage in {pdir}"
PY
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$RO_PIN_CAS" \
    "$PIONC" build --jobs 2 -o "$TMP_DIR/ws_ro_pin_ev" "$EVICT_DIR" >"$TMP_DIR/ro_pin_ev.out" 2>"$TMP_DIR/ro_pin_ev.err"
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$RO_PIN_CAS" \
    "$PIONC" cache prune >"$TMP_DIR/ro_prune.out" 2>"$TMP_DIR/ro_prune.err"
  printf 'go\n' > "$RO_BAR_DIR/release.fifo"
  ACTIVE_FIFO_RELEASE=""
  if ! wait "$RO_A_PID"; then
    ACTIVE_BG_PID=""
    cat "$TMP_DIR/ro_pin_a.err" >&2
    fail "unpinnable pins build A failed after concurrent low-quota eviction"
  fi
  ACTIVE_BG_PID=""
  WS_RO_PIN_A_OUT="$("$TMP_DIR/ws_ro_pin_a" | strip_cr)"
  [ "$WS_RO_PIN_A_OUT" = "$WS_EXPECTED_EARLY" ] || fail "unpinnable pins build A ($WS_RO_PIN_A_OUT) != expected ($WS_EXPECTED_EARLY)"
  if [ -n "$WS_OUT_EARLY" ]; then
    [ "$WS_RO_PIN_A_OUT" = "$WS_OUT_EARLY" ] || fail "unpinnable pins build A output mismatch"
  fi
  python3 -S - "$RO_PIN_CAS" <<'PY'
import os, sys
cas = sys.argv[1]
d = os.path.join(cas, "obj")
if os.path.isdir(d):
    left = [f for f in os.listdir(d) if ".tmp." in f]
    assert left == [], f"unpinnable pins build A leaked .tmp. objects in obj/: {left}"
pdir = os.path.join(cas, "priv_obj")
if os.path.isdir(pdir):
    left_s = [f for f in os.listdir(pdir) if f != ".gc.lock"]
    assert left_s == [], f"unpinnable pins build A leaked priv_obj stage: {left_s}"
PY
  echo "ws unpinnable pins private stage under low-quota eviction: PASS"

  fi
# 6k. POSIX-only: embedded newline in `PION_CACHE_DIR` succeeds on `--jobs 4`.
if [ "$IS_WIN" -eq 0 ]; then
  NL_CAS="$(printf '%s/cas_nl\npart2' "$TMP_DIR")"
  mkdir -p "$NL_CAS"
  PION_CACHE_DIR="$NL_CAS" "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/lib_nl.a" "$WS_DIR/big_a"
  [ -s "$TMP_DIR/lib_nl.a" ] || fail "newline PION_CACHE_DIR failed on --jobs 4"
  echo "ws newline PION_CACHE_DIR --jobs 4: PASS"
fi
}
s2_half_b() {
  [ "$TMP_DIR" = "$FIX_DIR" ] || trap p144_sub_cleanup EXIT
  if [ "$IS_WIN" -eq 0 ] && command -v mkfifo >/dev/null 2>&1; then
  # 6b-noexec. POSIX-only: copy QBE to a non-executable path with the same content SHA-256;
  # cold build primes CAS, then chmod 0444 proves warm rebuild NEVER execs QBE.
  # Runs before 6j2b so SYM_CAS can clone the primed objects instead of cold-building twice.
  NOEXEC_CAS=""
  if [ -n "${PION_QBE:-}" ] && [ -f "$PION_QBE" ]; then
    NOEXEC_QBE="$TMP_DIR/qbe_noexec"
    cp "$PION_QBE" "$NOEXEC_QBE"
    chmod 0755 "$NOEXEC_QBE"
    NOEXEC_CAS="$TMP_DIR/cas_noexec"
    PION_QBE="$NOEXEC_QBE" PION_CACHE_DIR="$NOEXEC_CAS" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_ne1" "$WS_DIR/app"
    chmod 0444 "$NOEXEC_QBE"
    PION_QBE="$NOEXEC_QBE" PION_CACHE_DIR="$NOEXEC_CAS" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_ne2" "$WS_DIR/app"
    WS_NE1_OUT="$("$TMP_DIR/ws_ne1" | strip_cr)"
    WS_NE2_OUT="$("$TMP_DIR/ws_ne2" | strip_cr)"
    [ "$WS_NE1_OUT" = "$WS_EXPECTED_EARLY" ] || fail "warm zero-QBE cold seed ($WS_NE1_OUT) != expected ($WS_EXPECTED_EARLY)"
    [ "$WS_NE2_OUT" = "$WS_NE1_OUT" ] || fail "warm zero-QBE rebuild output changed"
    if [ -n "$WS_OUT_EARLY" ]; then
      [ "$WS_NE2_OUT" = "$WS_OUT_EARLY" ] || fail "warm zero-QBE rebuild output mismatch"
    fi
    chmod 0755 "$NOEXEC_QBE"
    echo "ws warm zero-QBE rebuild: PASS"
  fi

  # 6j2b. Warm chunked workspace + symlinked `pins` dir + 2 modified large deps
  #       (`big_a` & `big_b` both MISS with warm chunk `.o` HITs under `--jobs 4`):
  #       MUST emit the symlink `pins` warning and terminate cleanly without
  #       infinite `chunk_evicted` retry loops in `reap_one_worker`.
  SYM_WS="$TMP_DIR/ws_sympins"
  SYM_CAS="$TMP_DIR/cas_sympins"
  cp -R "$WS_DIR" "$SYM_WS"
  if [ -n "$NOEXEC_CAS" ] && [ -d "$NOEXEC_CAS" ]; then
    rm -rf "$SYM_CAS"
    cp -R "$NOEXEC_CAS" "$SYM_CAS"
  else
    mkdir -p "$SYM_CAS"
  fi
  PION_CACHE_DIR="$SYM_CAS" "$PIONC" build --jobs 4 -o "$TMP_DIR/ws_sym1" "$SYM_WS/app"
  SYM_OUT1="$("$TMP_DIR/ws_sym1" | strip_cr)"
  python3 -S - "$SYM_CAS/obj" <<'PY'
import os, sys
objs = [f for f in os.listdir(sys.argv[1]) if f.endswith(".objs")]
assert len(objs) >= 2, f"expected >=2 split .objs manifests in primed CAS, got {objs}"
PY
  gen 91 0 "$DOLLAR_LOCAL_SYM" "caller" > "$SYM_WS/big_a/src/lib.pion"
  gen 29 0 "$DOLLAR_LOCAL_SYM" "provider" > "$SYM_WS/big_b/src/lib.pion"
  mv "$SYM_CAS/pins" "$TMP_DIR/sym_real_pins"
  ln -s "$TMP_DIR/sym_real_pins" "$SYM_CAS/pins"
  python3 -S - "$PIONC" "$SYM_CAS" "$TMP_DIR/ws_sym2" "$SYM_WS/app" <<'PY'
import os, subprocess, sys
pionc, cas, out_bin, app_dir = sys.argv[1:5]
env = dict(os.environ)
env["PION_CACHE_DIR"] = cas
try:
    cp = subprocess.run(
        [pionc, "build", "--jobs", "4", "-o", out_bin, app_dir],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
except subprocess.TimeoutExpired as e:
    raise SystemExit(f"FAIL: symlinked pins chunked rebuild hung (>30s): {e}")
if cp.returncode != 0:
    raise SystemExit(f"FAIL: symlinked pins chunked rebuild failed rc={cp.returncode}: {cp.stderr}")
if "warning: CAS pins path" not in cp.stderr or "symlink" not in cp.stderr:
    raise SystemExit(f"FAIL: missing symlink pins warning in stderr: {cp.stderr!r}")
PY
  SYM_OUT2="$("$TMP_DIR/ws_sym2" | strip_cr)"
  [ -n "$SYM_OUT2" ] && [ "$SYM_OUT2" != "$SYM_OUT1" ] || fail "ws symlinked pins rebuild did not reflect edits ($SYM_OUT1 -> $SYM_OUT2)"
  echo "ws warm chunked rebuild with symlinked pins (no chunk_evicted loop): PASS"
  fi
# 6j4. POSIX-only: no-main multi-file library delivery contract:
#      - Writable CAS succeeds and its returned `.o` path exists and is readable.
#      - Unpinnable CAS (`pins` regular file) fails cleanly on `--jobs 1` and `--jobs 4`
#        instead of exiting 0 after deleting the returned object, leaving 0 stage leaks.
if [ "$IS_WIN" -eq 0 ]; then
  LIB_WR_CAS="$TMP_DIR/cas_lib_writable"
  mkdir -p "$LIB_WR_CAS"
  PION_CACHE_DIR="$LIB_WR_CAS" "$PIONC" build --jobs 4 "$LIB_DIR"
  unit_recs_open "$LIB_WR_CAS"
  python3 -S - "$LIB_WR_CAS/obj" "$FIX_DIR" "$LIB_WR_CAS.recs" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import parse_objs_v2
obj, recs = sys.argv[1], sys.argv[3]
mans = sorted(f for f in os.listdir(recs) if f.endswith(".objs"))
assert len(mans) == 2, f"expected 2 unit manifests in writable library CAS, got {mans}"
for m in mans:
    _uk, rows = parse_objs_v2(os.path.join(recs, m), expect_unit_key=m[:-5])
    assert len(rows) == 1, f"expected 1 object per library unit, got {rows}"
    op = os.path.join(obj, rows[0][0] + ".o")
    assert os.path.isfile(op) and os.path.getsize(op) >= 64, f"writable no-main library object missing/unreadable: {op}"
PY
  LIB_RO_CAS="$TMP_DIR/cas_lib_unpinnable"
  mkdir -p "$LIB_RO_CAS"
  printf 'not-a-dir' > "$LIB_RO_CAS/pins"
  for _j in 1 4; do
    if PION_CACHE_DIR="$LIB_RO_CAS" "$PIONC" build --jobs "$_j" "$LIB_DIR" >"$TMP_DIR/lib_ro_${_j}.out" 2>"$TMP_DIR/lib_ro_${_j}.err"; then
      fail "unpinnable no-main multi-file library unexpectedly exited 0 on --jobs $_j"
    fi
  done
  python3 -S - "$LIB_RO_CAS" <<'PY'
import os, sys
cas = sys.argv[1]
pdir = os.path.join(cas, "priv_obj")
if os.path.isdir(pdir):
    left = [f for f in os.listdir(pdir) if f != ".gc.lock"]
    assert left == [], f"unpinnable failed library leaked priv_obj stage: {left}"
PY
  echo "no-main multi-file library delivery contract: PASS"
fi

}
if [ "$IS_WIN" -eq 0 ]; then
  e2e_pair s2_half_a s2_half_b
fi
fi # shard_has 2

if shard_has 3; then
if [ "$IS_WIN" -eq 0 ] && command -v mkfifo >/dev/null 2>&1; then
  setup_ws 12345 77
  [ -n "$WS_EXPECTED_EARLY" ] || WS_EXPECTED_EARLY="$(expected_ws_out 12345 77)"
  setup_cc_barrier
  # Pre-warm big_a (12345, 77) once for the warm/republish cases (6j5 WARM_RO_CAS,
  # 6j6 PUB_CAS, and RACE_CAS). Cold-fallback FB_CAS (6j5b) and small SM_CAS (6j5c)
  # stay completely isolated on empty CAS directories.
  REAL_QBE="${PION_QBE:-}"
  if [ -z "$REAL_QBE" ] && [ -x "$(dirname "$PIONC")/qbe" ]; then
    REAL_QBE="$(dirname "$PIONC")/qbe"
  fi
  SEED_QBE_WRAP=""
  if [ -n "$REAL_QBE" ] && [ -x "$REAL_QBE" ]; then
    SEED_QBE_WRAP="$FIX_DIR/qbe_pub_barrier.sh"
    cat > "$SEED_QBE_WRAP" <<QBEWRAP
#!/bin/sh
"$REAL_QBE" "\$@"
_rc=\$?
if [ "\$_rc" -eq 0 ] && [ -n "\${QBE_PUB_BARRIER:-}" ] && [ ! -f "\$QBE_PUB_BARRIER/fired" ]; then
  : > "\$QBE_PUB_BARRIER/fired"
  printf '%s\n' "\$\$" > "\$QBE_PUB_BARRIER/ready.fifo"
  cat "\$QBE_PUB_BARRIER/release.fifo" > /dev/null
fi
exit \$_rc
QBEWRAP
    chmod +x "$SEED_QBE_WRAP"
  fi
  SEED_CAS="$FIX_DIR/cas_seed_big_a"
  SEED_AR_A="$FIX_DIR/seed_big_a.a"
  mkdir -p "$SEED_CAS"
  if [ -n "$SEED_QBE_WRAP" ]; then
    PION_QBE="$SEED_QBE_WRAP" PION_CACHE_DIR="$SEED_CAS" \
      "$PIONC" build --jobs 4 --emit-staticlib "$SEED_AR_A" "$WS_DIR/big_a"
  else
    PION_CACHE_DIR="$SEED_CAS" \
      "$PIONC" build --jobs 4 --emit-staticlib "$SEED_AR_A" "$WS_DIR/big_a"
  fi
  s3_half_a() {
    [ "$TMP_DIR" = "$FIX_DIR" ] || trap p144_sub_cleanup EXIT
  # 6j5. Warm CAS -> unpinnable `pins`:
  #      (a) Warm `--emit-staticlib` paused at `ar` survives concurrent 1 MiB
  #          `cache prune` that evicts shared `obj/` chunks (warm hits copied into
  #          locked `priv_obj/` stage with canonical `<chunk_key>.o` basenames).
  #      (b) Repeated private-fallback `--emit-staticlib` builds produce
  #          byte-identical archives matching the writable-CAS archive SHA-256
  #          with zero `.tmp.` member names.
  #      (c) Killing an in-flight private-fallback build leaves 0 `.tmp.` in
  #          `obj/` and `pionc cache prune --json` reclaims the crashed `priv_obj/`
  #          stage with non-zero `orphans_removed` and `orphan_bytes_removed`.
  WARM_RO_CAS="$TMP_DIR/cas_warm_ro"
  AR_WRAP_DIR="$TMP_DIR/ar_wrap_bin"
  AR_BAR="$TMP_DIR/ar_bar"
  mkdir -p "$AR_WRAP_DIR" "$AR_BAR"
  cp -R "$SEED_CAS" "$WARM_RO_CAS"
  cp "$SEED_AR_A" "$TMP_DIR/ref_writable.a"
  mkfifo "$AR_BAR/ready.fifo" "$AR_BAR/release.fifo"
  REAL_AR="$(command -v ar)"
  cat > "$AR_WRAP_DIR/ar" <<ARWRAP
#!/bin/sh
if [ -n "\${AR_BARRIER_DIR:-}" ] && [ ! -f "\$AR_BARRIER_DIR/fired" ]; then
  : > "\$AR_BARRIER_DIR/fired"
  printf '%s\n' "\$\$" > "\$AR_BARRIER_DIR/ready.fifo"
  read -r _ar_cmd < "\$AR_BARRIER_DIR/release.fifo" || exit 1
  [ "\$_ar_cmd" = "abort" ] && exit 1
fi
exec "$REAL_AR" "\$@"
ARWRAP
  chmod +x "$AR_WRAP_DIR/ar"
  # Replace writable pins/ with regular file (unpinnable, root-safe) while warm obj/ remains.
  rm -rf "$WARM_RO_CAS/pins"
  printf 'not-a-dir' > "$WARM_RO_CAS/pins"
  if [ -n "$SEED_QBE_WRAP" ]; then
    PION_QBE="$SEED_QBE_WRAP" AR="$AR_WRAP_DIR/ar" AR_BARRIER_DIR="$AR_BAR" PION_CACHE_DIR="$WARM_RO_CAS" \
      "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/warm_ro_1.a" "$WS_DIR/big_a" >"$TMP_DIR/warm_ro_1.out" 2>"$TMP_DIR/warm_ro_1.err" &
  else
    AR="$AR_WRAP_DIR/ar" AR_BARRIER_DIR="$AR_BAR" PION_CACHE_DIR="$WARM_RO_CAS" \
      "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/warm_ro_1.a" "$WS_DIR/big_a" >"$TMP_DIR/warm_ro_1.out" 2>"$TMP_DIR/warm_ro_1.err" &
  fi
  WRO_PID="$!"
  ACTIVE_FIFO_RELEASE="$AR_BAR/release.fifo"
  ACTIVE_BG_PID="$WRO_PID"
  _WRO="$(p144_wait_fifo "$AR_BAR/ready.fifo" "$WRO_PID")" || fail "warm unpinnable staticlib build failed before ar barrier"
  # Evict shared obj/ chunks while warm private build is paused right before `ar`!
  PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$WARM_RO_CAS" "$PIONC" cache prune > /dev/null
  printf 'go\n' > "$AR_BAR/release.fifo"
  ACTIVE_FIFO_RELEASE=""
  if ! wait "$WRO_PID"; then
    ACTIVE_BG_PID=""
    cat "$TMP_DIR/warm_ro_1.err" >&2
    fail "warm unpinnable --emit-staticlib failed after concurrent prune evicted shared obj/"
  fi
  ACTIVE_BG_PID=""
  # Second private-fallback staticlib (now cold/partial after prune) MUST match byte-for-byte!
  if [ -n "$SEED_QBE_WRAP" ]; then
    PION_QBE="$SEED_QBE_WRAP" AR="$AR_WRAP_DIR/ar" PION_CACHE_DIR="$WARM_RO_CAS" "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/warm_ro_2.a" "$WS_DIR/big_a"
  else
    AR="$AR_WRAP_DIR/ar" PION_CACHE_DIR="$WARM_RO_CAS" "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/warm_ro_2.a" "$WS_DIR/big_a"
  fi
  python3 -S - "$TMP_DIR/ref_writable.a" "$TMP_DIR/warm_ro_1.a" "$TMP_DIR/warm_ro_2.a" "$REAL_AR" <<'PY'
import hashlib, subprocess, sys
ref_p, a1_p, a2_p, ar_bin = sys.argv[1:5]
def sha(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()
h_ref, h1, h2 = sha(ref_p), sha(a1_p), sha(a2_p)
assert h1 == h_ref, f"warm unpinnable archive diverged from writable ref: {h1} vs {h_ref}"
assert h2 == h_ref, f"repeated private-fallback archive diverged from writable ref: {h2} vs {h_ref}"
members = subprocess.check_output([ar_bin, "t", a2_p], text=True).splitlines()
assert len(members) >= 2, f"expected multi-member chunk archive, got {members}"
for m in members:
    assert ".tmp." not in m, f"private-fallback archive member leaked .tmp. name: {m}"
PY
  # Aborted private-fallback build: kill -9 at `ar`, then verify `cache prune --json` reclaims priv_obj/!
  AR_BAR2="$TMP_DIR/ar_bar2"
  mkdir -p "$AR_BAR2"
  mkfifo "$AR_BAR2/ready.fifo" "$AR_BAR2/release.fifo"
  AR="$AR_WRAP_DIR/ar" AR_BARRIER_DIR="$AR_BAR2" PION_CACHE_DIR="$WARM_RO_CAS" \
    "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/aborted.a" "$WS_DIR/big_a" >"$TMP_DIR/aborted.out" 2>"$TMP_DIR/aborted.err" &
  AB_PID="$!"
  ACTIVE_FIFO_RELEASE="$AR_BAR2/release.fifo"
  ACTIVE_BG_PID="$AB_PID"
  _AB_AR_PID="$(p144_wait_fifo "$AR_BAR2/ready.fifo" "$AB_PID")" || fail "aborted private-fallback build failed before ar barrier"
  kill -9 "$AB_PID" "$_AB_AR_PID" >/dev/null 2>&1 || true
  wait "$AB_PID" >/dev/null 2>&1 || true
  ACTIVE_FIFO_RELEASE=""
  ACTIVE_BG_PID=""
  PRUNE_JSON="$(PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$WARM_RO_CAS" "$PIONC" cache prune --json)"
  python3 -S - "$WARM_RO_CAS" "$PRUNE_JSON" <<'PY'
import json, os, sys
cas, raw = sys.argv[1], sys.argv[2]
j = json.loads(raw)
assert j.get("ok") is True, f"prune failed: {j}"
assert j.get("orphans_removed", 0) >= 2, f"prune did not reclaim crashed priv_obj objects: {j}"
assert j.get("orphan_bytes_removed", 0) > 1024, f"prune reported 0 reclaimed bytes for crashed priv_obj: {j}"
obj_d = os.path.join(cas, "obj")
if os.path.isdir(obj_d):
    tmps = [f for f in os.listdir(obj_d) if ".tmp." in f]
    assert tmps == [], f"aborted private build left .tmp. files in obj/: {tmps}"
pdir = os.path.join(cas, "priv_obj")
if os.path.isdir(pdir):
    left = [f for f in os.listdir(pdir) if f != ".gc.lock"]
    assert left == [], f"prune left crashed priv_obj stage behind: {left}"
PY
  echo "warm unpinnable staticlib + reproducible members + crash prune reclaim: PASS"

  # 6j5b. System-temp fallback `priv_obj` stage (`pins` AND `priv_obj` both regular
  #       files): aborted build falls back to `$TEMP/pion_priv_obj_<hash>`, and
  #       `pionc cache prune --json` on the same `PION_CACHE_DIR` reclaims it —
  #       both when `index.tsv` is writable AND when `index.tsv.lock` is blocked
  #       (read-only CAS).
  FB_CAS="$TMP_DIR/cas_fb_priv"
  FB_TMP="$TMP_DIR/fb_sys_tmp"
  FB_BAR="$TMP_DIR/fb_bar"
  mkdir -p "$FB_CAS" "$FB_TMP" "$FB_BAR"
  printf 'not-a-dir' > "$FB_CAS/pins"
  printf 'not-a-dir' > "$FB_CAS/priv_obj"
  mkfifo "$FB_BAR/ready.fifo" "$FB_BAR/release.fifo"
  TEMP="$FB_TMP" TMP="$FB_TMP" TMPDIR="$FB_TMP" AR="$AR_WRAP_DIR/ar" AR_BARRIER_DIR="$FB_BAR" PION_CACHE_DIR="$FB_CAS" \
    "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/fb_aborted.a" "$WS_DIR/big_a" >"$TMP_DIR/fb_ab.out" 2>"$TMP_DIR/fb_ab.err" &
  FB_PID="$!"
  ACTIVE_FIFO_RELEASE="$FB_BAR/release.fifo"
  ACTIVE_BG_PID="$FB_PID"
  _FB_AR_PID="$(p144_wait_fifo "$FB_BAR/ready.fifo" "$FB_PID")" || fail "fallback priv_obj build failed before ar barrier"
  kill -9 "$FB_PID" "$_FB_AR_PID" >/dev/null 2>&1 || true
  wait "$FB_PID" >/dev/null 2>&1 || true
  ACTIVE_FIFO_RELEASE=""
  ACTIVE_BG_PID=""
  python3 -S - "$FB_TMP" <<'PY'
import os, sys
objs = [f for _, _, fs in os.walk(sys.argv[1]) for f in fs if f.endswith(".o")]
assert len(objs) >= 2, f"expected >= 2 crashed .o files in fallback TEMP dir before prune, got {objs}"
PY
  FB_PRUNE_JSON="$(TEMP="$FB_TMP" TMP="$FB_TMP" TMPDIR="$FB_TMP" PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$FB_CAS" "$PIONC" cache prune --json)"
  python3 -S - "$FB_TMP" "$FB_PRUNE_JSON" <<'PY'
import json, os, sys
fb_tmp, raw = sys.argv[1], sys.argv[2]
j = json.loads(raw)
assert j.get("ok") is True, f"fallback prune failed: {j}"
assert j.get("orphans_removed", 0) >= 2, f"fallback prune did not reclaim crashed temp priv_obj: {j}"
assert j.get("orphan_bytes_removed", 0) > 1024, f"fallback prune reported 0 bytes: {j}"
objs = [f for _, _, fs in os.walk(fb_tmp) for f in fs if f.endswith(".o")]
assert objs == [], f"fallback prune left .o behind in {fb_tmp}: {objs}"
PY
  # Same fallback reclaim when the shared CAS index lock itself is unavailable (read-only CAS).
  FB_BAR2="$TMP_DIR/fb_bar2"
  mkdir -p "$FB_BAR2"
  rm -f "$FB_CAS/index.tsv.lock"
  mkdir -p "$FB_CAS/index.tsv.lock"
  mkfifo "$FB_BAR2/ready.fifo" "$FB_BAR2/release.fifo"
  TEMP="$FB_TMP" TMP="$FB_TMP" TMPDIR="$FB_TMP" AR="$AR_WRAP_DIR/ar" AR_BARRIER_DIR="$FB_BAR2" PION_CACHE_DIR="$FB_CAS" \
    "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/fb_aborted2.a" "$WS_DIR/big_a" >"$TMP_DIR/fb_ab2.out" 2>"$TMP_DIR/fb_ab2.err" &
  FB_PID2="$!"
  ACTIVE_FIFO_RELEASE="$FB_BAR2/release.fifo"
  ACTIVE_BG_PID="$FB_PID2"
  _FB_AR_PID2="$(p144_wait_fifo "$FB_BAR2/ready.fifo" "$FB_PID2")" || fail "ro-index fallback build failed before ar barrier"
  kill -9 "$FB_PID2" "$_FB_AR_PID2" >/dev/null 2>&1 || true
  wait "$FB_PID2" >/dev/null 2>&1 || true
  ACTIVE_FIFO_RELEASE=""
  ACTIVE_BG_PID=""
  python3 -S - "$FB_TMP" <<'PY'
import os, sys
objs = [f for _, _, fs in os.walk(sys.argv[1]) for f in fs if f.endswith(".o")]
assert len(objs) >= 2, f"expected >= 2 crashed .o files in fallback TEMP dir before ro-index prune, got {objs}"
PY
  if TEMP="$FB_TMP" TMP="$FB_TMP" TMPDIR="$FB_TMP" PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$FB_CAS" \
    "$PIONC" cache prune --json >"$TMP_DIR/fb_ro_prune.out" 2>"$TMP_DIR/fb_ro_prune.err"; then
    fail "expected cache prune to exit non-zero when index.tsv.lock is blocked"
  fi
  python3 -S - "$FB_TMP" <<'PY'
import os, sys
objs = [f for _, _, fs in os.walk(sys.argv[1]) for f in fs if f.endswith(".o")]
assert objs == [], f"ro-index prune failed to reclaim fallback TEMP priv_obj stages: {objs}"
PY
  echo "system-temp fallback priv_obj crash prune reclaim (writable + blocked index): PASS"

  }
  s3_half_b() {
    [ "$TMP_DIR" = "$FIX_DIR" ] || trap p144_sub_cleanup EXIT
  # 6j5c. Small single-object workspace package: warm CAS object truncated to 128 B
  #       (while `.cmeta` still records original size & SHA) + unpinnable `pins`
  #       MUST reject the corrupt hit, recompile cleanly, and link+run a real C consumer.
  SM_WS="$TMP_DIR/ws_small_cmeta"
  SM_CAS="$TMP_DIR/cas_small_cmeta"
  mkdir -p "$SM_WS/small/src" "$SM_CAS"
  cat > "$SM_WS/pion.toml" <<'TOML'
[workspace]
members = ["small"]
TOML
  cat > "$SM_WS/small/pion.toml" <<'TOML'
[package]
name = "small"
version = "0.1.0"
TOML
  cat > "$SM_WS/small/src/lib.pion" <<'PION'
pub extern "C" fn get_answer() -> Int {
  42
}
PION
  cat > "$TMP_DIR/use_small.c" <<'C'
#include <stdio.h>
extern int get_answer(void);
int main(void) {
  printf("%d\n", get_answer());
  return 0;
}
C
  PION_CACHE_DIR="$SM_CAS" "$PIONC" build --emit-staticlib "$TMP_DIR/libsmall_ok.a" "$SM_WS/small"
  "${CC:-cc}" "$TMP_DIR/use_small.c" "$TMP_DIR/libsmall_ok.a" -o "$TMP_DIR/use_small_ok"
  [ "$("$TMP_DIR/use_small_ok" | strip_cr)" = "42" ] || fail "small single-obj C consumer baseline failed"
  # Truncate the single cached .o to 128 B while keeping its .cmeta, and make pins unpinnable.
  python3 -S - "$SM_CAS/obj" <<'PY'
import os, sys
d = sys.argv[1]
objs = [f for f in os.listdir(d) if f.endswith(".o")]
assert len(objs) == 1, f"expected 1 cached small .o, got {objs}"
p = os.path.join(d, objs[0])
assert os.path.getsize(p) > 128
with open(p, "r+b") as f:
    f.truncate(128)
PY
  rm -rf "$SM_CAS/pins"
  printf 'not-a-dir' > "$SM_CAS/pins"
  PION_CAS_TRACE=1 PION_CACHE_DIR="$SM_CAS" "$PIONC" build --emit-staticlib "$TMP_DIR/libsmall_healed.a" "$SM_WS/small" 2>"$TMP_DIR/small_heal.err"
  grep -q "pkg=small MISS" "$TMP_DIR/small_heal.err" || fail "truncated single-obj unpinnable build did not MISS & recompile"
  "${CC:-cc}" "$TMP_DIR/use_small.c" "$TMP_DIR/libsmall_healed.a" -o "$TMP_DIR/use_small_healed"
  [ "$("$TMP_DIR/use_small_healed" | strip_cr)" = "42" ] || fail "healed single-obj staticlib failed C consumer link/run"
  echo "single-obj unpinnable truncated .o .cmeta self-heal + C link: PASS"

  # 6j6. Writable CAS: republishing an already-indexed truncated chunk key
  #      (a) Directly proves `drv_publish_unit_objs_pinned` serializes on
  #          `index.tsv.lock` (holding `index.tsv.lock` after QBE finishes keeps
  #          the old 128 B chunk untouched until the lock is released, after which
  #          the full chunk publishes cleanly and matches the cold staticlib).
  #      (b) Pauses before linking and runs 6 asserted `PION_CACHE_MAX_MB=1`
  #          `pionc cache prune` calls to verify pinned repair survival.
  if [ -n "$SEED_QBE_WRAP" ]; then
    PUB_CAS="$TMP_DIR/cas_pub_lock"
    PUB_BAR="$TMP_DIR/pub_lock_bar"
    mkdir -p "$PUB_BAR"
    cp -R "$SEED_CAS" "$PUB_CAS"
    cp "$SEED_AR_A" "$TMP_DIR/pub_ref.a"
    mkfifo "$PUB_BAR/ready.fifo" "$PUB_BAR/release.fifo"
    PUB_TARGET_CK="$(python3 -S - "$PUB_CAS/obj" "$FIX_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
obj = sys.argv[1]
mans = sorted(f for f in os.listdir(obj) if f.endswith(".objs"))
assert mans
ck = keys_of(os.path.join(obj, mans[0]))[0]
p = os.path.join(obj, ck + ".o")
assert os.path.getsize(p) > 128
with open(p, "r+b") as f:
    f.truncate(128)
print(ck)
PY
)"
    QBE_PUB_BARRIER="$PUB_BAR" PION_QBE="$SEED_QBE_WRAP" PION_CACHE_DIR="$PUB_CAS" \
      "$PIONC" build --jobs 4 --emit-staticlib "$TMP_DIR/pub_healed.a" "$WS_DIR/big_a" >"$TMP_DIR/pub_heal.out" 2>"$TMP_DIR/pub_heal.err" &
    PUB_PID="$!"
    ACTIVE_FIFO_RELEASE="$PUB_BAR/release.fifo"
    ACTIVE_BG_PID="$PUB_PID"
    _PUB_QBE_PID="$(p144_wait_fifo "$PUB_BAR/ready.fifo" "$PUB_PID")" || fail "publish-lock test build failed before QBE barrier"
    # Hold index.tsv.lock, release QBE so pionc flushes its pin and blocks on
    # index.tsv.lock inside drv_publish_unit_objs_pinned, then prove the 128 B
    # chunk stays untouched until index.tsv.lock is released.
    python3 -S - "$PUB_CAS" "$PUB_TARGET_CK" "$PUB_BAR/release.fifo" "$_PUB_QBE_PID" "$PUB_PID" <<'PY'
import fcntl, os, select, sys, time
cas, ck, rel_fifo, qbe_pid, pub_pid = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
lock_p = os.path.join(cas, "index.tsv.lock")
obj_p = os.path.join(cas, "obj", ck + ".o")
pins_d = os.path.join(cas, "pins")
fd = os.open(lock_p, os.O_CREAT | os.O_RDWR, 0o644)
try:
    fcntl.flock(fd, fcntl.LOCK_EX)
    with open(rel_fifo, "w") as rf:
        rf.write("go\n")
    deadline = time.monotonic() + 15.0
    qbe_done = False
    pin_seen = False
    while time.monotonic() < deadline and not (qbe_done and pin_seen):
        if not qbe_done:
            try:
                os.kill(qbe_pid, 0)
            except ProcessLookupError:
                qbe_done = True
        if os.path.isdir(pins_d):
            for fn in os.listdir(pins_d):
                if fn.endswith(".pin"):
                    try:
                        if ck in open(os.path.join(pins_d, fn)).read():
                            pin_seen = True
                            break
                    except OSError:
                        pass
        if not (qbe_done and pin_seen):
            select.select([], [], [], 0.01)
    assert qbe_done and pin_seen, f"timed out waiting for publisher pin flush (qbe_done={qbe_done}, pin_seen={pin_seen})"
    # Let publisher hit flock(index.tsv.lock) and verify it stays blocked without renaming.
    for _ in range(15):
        select.select([], [], [], 0.01)
    sz = os.path.getsize(obj_p)
    assert sz == 128, f"publisher renamed chunk while index.tsv.lock was held (size={sz})"
    os.kill(pub_pid, 0)
finally:
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)
PY
    ACTIVE_FIFO_RELEASE=""
    if ! wait "$PUB_PID"; then
      ACTIVE_BG_PID=""
      cat "$TMP_DIR/pub_heal.err" >&2
      fail "publish-lock serialized rebuild failed after releasing index.tsv.lock"
    fi
    ACTIVE_BG_PID=""
    cmp "$TMP_DIR/pub_ref.a" "$TMP_DIR/pub_healed.a" || fail "publish-lock healed archive differed from cold ref"
    echo "writable CAS publish-time index.tsv.lock serialization: PASS"
  fi
  RACE_CAS="$TMP_DIR/cas_repub_race"
  RACE_BAR="$TMP_DIR/race_bar"
  mkdir -p "$RACE_BAR"
  cp -R "$SEED_CAS" "$RACE_CAS"
  mkfifo "$RACE_BAR/ready.fifo" "$RACE_BAR/release.fifo"
  if [ -n "$SEED_QBE_WRAP" ]; then
    PION_QBE="$SEED_QBE_WRAP" PION_CACHE_DIR="$RACE_CAS" "$PIONC" build --jobs 4 -o "$TMP_DIR/race_ref" "$WS_DIR/app"
  else
    PION_CACHE_DIR="$RACE_CAS" "$PIONC" build --jobs 4 -o "$TMP_DIR/race_ref" "$WS_DIR/app"
  fi
  # Flip 1 byte in one indexed chunk of big_a (its key stays in index.tsv).
  python3 -S - "$RACE_CAS/obj" "$FIX_DIR" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[2])
from objs_helper import keys_of
obj = sys.argv[1]
mans = sorted(f for f in os.listdir(obj) if f.endswith(".objs"))
assert mans
ck = keys_of(os.path.join(obj, mans[0]))[0]
p = os.path.join(obj, ck + ".o")
data = bytearray(open(p, "rb").read())
data[len(data) // 2] ^= 0xFF
with open(p, "wb") as f:
    f.write(data)
PY
  PRUNE_RC_FILE="$TMP_DIR/race_prune_rc.txt"
  : > "$PRUNE_RC_FILE"
  rm -f "$RACE_CAS/bin"/*
  # Pause rebuild right before linking (after big_a repairs & republishes its
  # already-indexed bit-flipped chunk), run 6 deterministic low-quota prunes
  # asserting every prune exits 0, then release link and verify output.
  if [ -n "$SEED_QBE_WRAP" ]; then
    PION_NO_ELF_LINK=1 PION_QBE="$SEED_QBE_WRAP" \
    UNIT_CC_CAS="$RACE_CAS" \
    UNIT_CC_BARRIER="$RACE_BAR" \
    CC="$CC_BARRIER" \
    PION_CACHE_DIR="$RACE_CAS" \
      "$PIONC" build --jobs 4 -o "$TMP_DIR/race_healed" "$WS_DIR/app" >"$TMP_DIR/race_healed.out" 2>"$TMP_DIR/race_healed.err" &
  else
    PION_NO_ELF_LINK=1 UNIT_CC_CAS="$RACE_CAS" \
    UNIT_CC_BARRIER="$RACE_BAR" \
    CC="$CC_BARRIER" \
    PION_CACHE_DIR="$RACE_CAS" \
      "$PIONC" build --jobs 4 -o "$TMP_DIR/race_healed" "$WS_DIR/app" >"$TMP_DIR/race_healed.out" 2>"$TMP_DIR/race_healed.err" &
  fi
  RACE_PID="$!"
  ACTIVE_FIFO_RELEASE="$RACE_BAR/release.fifo"
  ACTIVE_BG_PID="$RACE_PID"
  _RACE_READY="$(p144_wait_fifo "$RACE_BAR/ready.fifo" "$RACE_PID")" || fail "republish race build failed before ready barrier"
  _n=0
  while [ "$_n" -lt 6 ]; do
    PION_CACHE_MAX_MB=1 PION_CACHE_DIR="$RACE_CAS" "$PIONC" cache prune >/dev/null
    printf 'ok\n' >> "$PRUNE_RC_FILE"
    _n=$((_n + 1))
  done
  printf 'go\n' > "$RACE_BAR/release.fifo"
  ACTIVE_FIFO_RELEASE=""
  if ! wait "$RACE_PID"; then
    ACTIVE_BG_PID=""
    cat "$TMP_DIR/race_healed.err" >&2
    fail "republishing indexed chunk under concurrent prune failed"
  fi
  ACTIVE_BG_PID=""
  [ "$(wc -l < "$PRUNE_RC_FILE" | tr -d ' ')" -eq 6 ] || fail "expected 6 successful prunes during republish race"
  RACE_REF_OUT="$("$TMP_DIR/race_ref" | strip_cr)"
  RACE_HEALED_OUT="$("$TMP_DIR/race_healed" | strip_cr)"
  [ "$RACE_REF_OUT" = "$WS_EXPECTED_EARLY" ] || fail "race_ref ($RACE_REF_OUT) != expected ($WS_EXPECTED_EARLY)"
  [ "$RACE_HEALED_OUT" = "$WS_EXPECTED_EARLY" ] || fail "race_healed ($RACE_HEALED_OUT) != expected ($WS_EXPECTED_EARLY)"
  [ "$RACE_HEALED_OUT" = "$RACE_REF_OUT" ] || fail "race_healed ($RACE_HEALED_OUT) != race_ref ($RACE_REF_OUT)"
  if [ -n "$WS_OUT_EARLY" ]; then
    [ "$RACE_HEALED_OUT" = "$WS_OUT_EARLY" ] || fail "race_healed output mismatch"
  fi
  echo "writable CAS indexed-chunk republish vs deterministic prune: PASS"
  }
  e2e_pair s3_half_a s3_half_b
fi
fi # shard_has 3

echo "[PASS] E2E p144_unit_chunk_action_cache (shard ${SHARD_IDX}/${SHARD_CNT})"
