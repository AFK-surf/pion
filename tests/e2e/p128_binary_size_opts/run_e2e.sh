#!/bin/sh
# P128: Opt-Track Z2 output-size changes (runtime/pion_rt.c,
# vendor/qbe/amd64/elf.c, compiler/src/core/wasm.pion; Lean:
# tests/lean/proofs/QbeBinarySizeOpts.lean).
#   1. Pooled runtime diagnostics: panics.pion traps (dev and --release) on a
#      string slice, a missing Map key and a negative Bytes length with exactly
#      `pion panic at pion_rt.c:<line>: <message>`, SIGABRT and the output
#      before the trap; pool.c reaches 14 of the 16 pooled texts through the
#      runtime ABI in 15 cases (string index, slice, Bytes length / null
#      destination / write to a read-only mmap, array get / set / pop, null
#      map, missing key on an empty and a non-empty map, scope_spawn, argv
#      index, container length, SIMD stride) the same way; in-bounds calls
#      return normally. Not reached: the non-owning-thread freeze and a
#      failing thread creation.
#   2. Function-level runtime GC: hello.pion (no file I/O), fileio.pion
#      (fs_write / fs_read), ptr.pion (Ptr, cstr_to_str, sha256_hex) and
#      uses.pion (Map, Channel across spawned threads, sha256_hex) build and
#      print the reference output. On Linux x86_64 libpionrt.a defines every
#      entry point runtime/pion_rt.h declares, and the `--emit-obj` objects are
#      linked with `--gc-sections`: each linked program holds the runtime's
#      host I/O path gate, map, channel, scope and SHA-256 functions exactly
#      when it uses them (hello none of them; uses.pion all but the I/O one).
#   3. Direct object writers (Linux x86_64 ELF64 + macOS arm64 Mach-O):
#      On Linux x86_64, the `--emit-obj` object of literals.pion (dev and
#      --release) shares every section name with the tail of its `.rela` name
#      in `.shstrtab` and refers to the `pion_str_<n>_hdr` / `pion_cstr_<n>`
#      literals through local section symbols (no named literal symbol, none
#      in `.strtab`). Each build below starts from its own empty
#      PION_CACHE_DIR: two direct-object builds are byte-identical; the direct
#      object and the `--emit-asm` build (assembled by `cc -c`) agree on
#      non-`.text` allocated sections and their relocations, match
#      instruction-by-instruction across every `.text` function after
#      normalizing only encoder/relocation representation details, reject a
#      1-instruction tamper in `.text`, and both link to executables printing
#      the reference output. The same direct-vs-`--emit-asm` `.text`
#      instruction-by-instruction check and 1-instruction tamper negative test
#      also run on macOS arm64 Mach-O.
#      lit_*.il (QBE IL) are partially linked with `ld -r` so their
#      `.data.pion_cstr_0` literals move to non-zero offsets: literals reached
#      only by S + A relocations use the section symbol, one also loaded via
#      `extern` (GOTPCREL) keeps its name, and lit_main.c reads every literal
#      exactly after the final link.
#   4. Wasm32: wasm_map.pion (Map[String, Int]) prints the reference output
#      under Node (dev and --release); its module (`--wasm-names`, no
#      wasm-opt) has no `__pion_map_hash` and every function body is reachable
#      from the exports, the start function and the table.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p128_binary_size_opts"
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
CC_BIN="${CC:-cc}"
RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
export PION_NO_WASM_OPT=1
mkdir -p "$PION_CACHE_DIR"
if ! command -v node >/dev/null 2>&1; then
  echo "FAIL: node is required for the Wasm32 leg of P128" >&2
  exit 1
fi
if [ ! -s "$RT_LIB" ]; then
  echo "FAIL: runtime archive $RT_LIB not found (set PION_RT_LIB)" >&2
  exit 1
fi
LINUX_X64=0
if [ "$(uname -s)" = "Linux" ] && [ "$(uname -m)" = "x86_64" ]; then
  LINUX_X64=1
fi
DARWIN_ARM64=0
if [ "$(uname -s)" = "Darwin" ] && [ "$(uname -m)" = "arm64" ]; then
  DARWIN_ARM64=1
fi

fail() {
  echo "FAIL: p128 $*" >&2
  exit 1
}

# expect_trap <name> <message> <stdout-file> <stderr-file> <rc> <expected-stdout>
expect_trap() {
  [ "$5" -eq 134 ] || { cat "$4" >&2; fail "$1 exited $5, want 134 (SIGABRT)"; }
  [ "$(cat "$3")" = "$6" ] || { cat "$3" >&2; fail "$1 stdout differs"; }
  python3 -SE -c '
import re, sys
err = open(sys.argv[1], "rb").read()
want = rb"pion panic at pion_rt\.c:[0-9]+: " + re.escape(sys.argv[2].encode()) + rb"\n"
sys.exit(0 if re.fullmatch(want, err) else 1)
' "$4" "$2" || { cat "$4" >&2; fail "$1 diagnostic is not exactly '$2'"; }
  echo "p128 $1: SIGABRT, pion panic at pion_rt.c:<line>: $2"
}

# 1a. Pion programs reaching pooled diagnostics.
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  BIN="$TMP_DIR/panics_$MODE"
  "$PIONC" build $FLAG -o "$BIN" "$DIR/panics.pion"
  for CASE in "slice:string slice out of bounds" "map:map key not found" "bytes:negative bytes length"; do
    ARG=${CASE%%:*}
    MSG=${CASE#*:}
    set +e
    ( exec "$BIN" "$ARG" > "$TMP_DIR/p.out" 2> "$TMP_DIR/p.err" ) 2> /dev/null
    RC=$?
    set -e
    expect_trap "panics $MODE $ARG" "$MSG" "$TMP_DIR/p.out" "$TMP_DIR/p.err" "$RC" "mode $ARG"
  done
  OUT=$("$BIN" ok)
  [ "$OUT" = "$(printf 'mode ok\nbc 42 2')" ] || fail "panics $MODE ok printed '$OUT'"
  "$PIONC" build $FLAG --target wasm32 -o "$BIN.wasm" "$DIR/panics.pion"
  WOUT=$(node "$WASM_RT" "$BIN.wasm" ok)
  [ "$WOUT" = "$OUT" ] || fail "panics $MODE Wasm32 ok printed '$WOUT'"
  echo "p128 panics $MODE: in-bounds native and Wasm32 output 'bc 42 2'"
done

# 1b. Pooled panics through the runtime ABI (14 cases, 13 of the 15 texts).
"$CC_BIN" -std=c11 -O2 -I"$ROOT_DIR/runtime" "$DIR/pool.c" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/pool"
[ "$("$TMP_DIR/pool" ok)" = "ok 99 42 9 9" ] || fail "pool ok printed '$("$TMP_DIR/pool" ok)'"
N=0
for CASE in \
  "str_index:string index out of bounds" \
  "slice:string slice out of bounds" \
  "bytes_length:negative bytes length" \
  "bytes_dest:null dst in bytes_copy_to_ptr" \
  "arr_get:array index out of bounds" \
  "arr_set:array set index out of bounds" \
  "arr_pop:array pop on empty array" \
  "map_null:null map or key" \
  "map_empty:map key not found" \
  "map_miss:map key not found" \
  "spawn:invalid scope_spawn" \
  "argv_index:argv index out of bounds" \
  "length:container length exceeds maximum" \
  "mmap_write:cannot mutate read-only mmap Bytes"; do
  ARG=${CASE%%:*}
  MSG=${CASE#*:}
  set +e
  ( exec "$TMP_DIR/pool" "$ARG" > "$TMP_DIR/c.out" 2> "$TMP_DIR/c.err" ) 2> /dev/null
  RC=$?
  set -e
  expect_trap "pool $ARG" "$MSG" "$TMP_DIR/c.out" "$TMP_DIR/c.err" "$RC" ""
  N=$((N + 1))
done
[ "$N" -eq 14 ]

# 2. Programs with and without host file I/O (ptr: Ptr / C string / SHA-256
#    helpers, which are not host I/O).
"$PIONC" build --release -o "$TMP_DIR/hello" "$DIR/hello.pion"
[ "$("$TMP_DIR/hello")" = "hello, p128" ] || fail "hello output"
"$PIONC" build --release -o "$TMP_DIR/fileio" "$DIR/fileio.pion"
"$TMP_DIR/fileio" "$TMP_DIR/io.txt" > "$TMP_DIR/fileio.out"
cmp -s "$DIR/fileio.expected" "$TMP_DIR/fileio.out" || {
  diff -u "$DIR/fileio.expected" "$TMP_DIR/fileio.out" >&2 || true
  fail "fileio output differs from the reference"
}
[ "$(cat "$TMP_DIR/io.txt")" = "$(printf 'p128 line one\np128 line two')" ] || fail "fileio wrote the wrong file"
"$PIONC" build --release -o "$TMP_DIR/ptr" "$DIR/ptr.pion"
"$TMP_DIR/ptr" > "$TMP_DIR/ptr.out"
cmp -s "$DIR/ptr.expected" "$TMP_DIR/ptr.out" || {
  diff -u "$DIR/ptr.expected" "$TMP_DIR/ptr.out" >&2 || true
  fail "ptr output differs from the reference"
}
"$PIONC" build --release -o "$TMP_DIR/uses" "$DIR/uses.pion"
"$TMP_DIR/uses" > "$TMP_DIR/uses.out"
cmp -s "$DIR/uses.expected" "$TMP_DIR/uses.out" || {
  diff -u "$DIR/uses.expected" "$TMP_DIR/uses.out" >&2 || true
  fail "uses output differs from the reference"
}
echo "p128 hello / fileio / ptr / uses: reference output"
if [ "$LINUX_X64" -eq 1 ]; then
  # The archive defines every core runtime entry point that runtime/pion_rt.h
  # declares (runtime/pion_cli.c and optional runtime/pion_simd.c excluded).
  nm -g --defined-only "$RT_LIB" > "$TMP_DIR/rt.syms"
  python3 -SE - "$ROOT_DIR/runtime" "$TMP_DIR/rt.syms" <<'PY' || fail "runtime ABI incomplete"
import re, sys
rt = sys.argv[1]
h = open(rt + '/pion_rt.h').read()
cli = open(rt + '/pion_cli.c').read()
simd = '\n'.join(open(rt + '/' + f).read() for f in ('pion_simd.c', 'pion_simd_strip.c', 'pion_simd_f32.c', 'pion_simd_bytes.c', 'pion_simd_crc32.c', 'pion_simd_crc32c.c', 'pion_simd_blake3.c', 'pion_simd_teddy.c', 'pion_simd_csv.c'))
decl = set(re.findall(r'^[A-Za-z_][\w \*]*?\b(pion_[a-z0-9_]+)\s*\(', h, re.M))
decl = {n for n in decl if not re.search(r'^[^\n;]*\b%s\s*\([^;]*\{' % n, cli, re.M)
        and not re.search(r'^[^\n;]*\b%s\s*\([^;]*\{' % n, simd, re.M)}
syms = set()
for line in open(sys.argv[2]):
    f = line.split()
    if len(f) == 3 and f[1] in 'TDRB':
        syms.add(f[2])
missing = sorted(decl - syms)
if len(decl) < 145 or missing:
    print('declared %d, missing %r' % (len(decl), missing), file=sys.stderr)
    sys.exit(1)
print('p128 libpionrt.a: %d exported symbols, all %d declared core runtime entry points defined'
      % (len(syms), len(decl)))
PY
  # Per-function runtime sections: a linked program holds a runtime function
  # exactly when it reaches it. One representative per optional subsystem:
  # host I/O (the path gate), map, channel, scope / threads, SHA-256; and
  # functions no program here calls, so a coarse group linked whole (uses.pion
  # sets a map but never copies it or lists its keys) or core code kept as one
  # `.text` (no program splits a string) fails too.
  GC_SYMS="pion_fs_cpath pion_map_set pion_chan_new pion_chan_send pion_scope_spawn pion_sha256_hex pion_map_copy pion_map_keys pion_str_split"
  for PROG in hello fileio ptr uses; do
    "$PIONC" build --release --emit-obj "$TMP_DIR/$PROG.o" "$DIR/$PROG.pion"
    "$CC_BIN" "$TMP_DIR/$PROG.o" "$RT_LIB" -lm -lpthread -Wl,--gc-sections -Wl,--print-gc-sections \
      -o "$TMP_DIR/$PROG.gc" 2> "$TMP_DIR/$PROG.gc.log"
    grep -q "removing unused section '\.text\.main'" "$TMP_DIR/$PROG.gc.log" && fail "$PROG: entry collected"
    # The log is never empty: the runtime always has other unused sections.
    [ -s "$TMP_DIR/$PROG.gc.log" ] || fail "$PROG: empty --print-gc-sections log"
    case "$PROG" in
      hello) WANT="" ;;
      fileio) WANT="pion_fs_cpath" ;;
      ptr) WANT="pion_sha256_hex" ;;
      uses) WANT="pion_map_set pion_chan_new pion_chan_send pion_scope_spawn pion_sha256_hex" ;;
    esac
    nm "$TMP_DIR/$PROG.gc" > "$TMP_DIR/$PROG.gc.syms"
    for SYM in $GC_SYMS; do
      if grep -q " [Tt] $SYM\$" "$TMP_DIR/$PROG.gc.syms"; then HAS=kept; else HAS=removed; fi
      case " $WANT " in
        *" $SYM "*) [ "$HAS" = kept ] || fail "$PROG: uses $SYM but the linked program lacks it" ;;
        *) [ "$HAS" = removed ] || fail "$PROG: never reaches $SYM but the linked program holds it" ;;
      esac
    done
    if nm "$TMP_DIR/$PROG.gc" 2>/dev/null | grep -q '__cpu_model'; then
      fail "$PROG.gc unexpectedly links libgcc __cpu_model"
    fi
  done
  echo "p128 hello / fileio / ptr / uses: runtime functions linked exactly when used ($GC_SYMS) & no __cpu_model OK"
  [ "$("$TMP_DIR/hello.gc")" = "hello, p128" ] || fail "hello.gc output"
  "$TMP_DIR/fileio.gc" "$TMP_DIR/io2.txt" > "$TMP_DIR/fileio.gc.out"
  cmp -s "$DIR/fileio.expected" "$TMP_DIR/fileio.gc.out" || fail "fileio.gc output"
  "$TMP_DIR/ptr.gc" > "$TMP_DIR/ptr.gc.out"
  cmp -s "$DIR/ptr.expected" "$TMP_DIR/ptr.gc.out" || fail "ptr.gc output"
  "$TMP_DIR/uses.gc" > "$TMP_DIR/uses.gc.out"
  cmp -s "$DIR/uses.expected" "$TMP_DIR/uses.gc.out" || fail "uses.gc output"
fi

# 3. Direct objects (Linux x86_64 ELF64 and macOS arm64 Mach-O).
if [ "$LINUX_X64" -eq 1 ]; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    B="$TMP_DIR/lit_$MODE"
    mkdir -p "$B.cas_obj" "$B.cas_obj2" "$B.cas_asm"
    PION_CACHE_DIR="$B.cas_obj" "$PIONC" build $FLAG --emit-obj "$B.o" "$DIR/literals.pion"
    python3 -SE "$DIR/check.py" elf "$B.o"
    PION_CACHE_DIR="$B.cas_obj2" "$PIONC" build $FLAG --emit-obj "$B.2.o" "$DIR/literals.pion"
    cmp "$B.o" "$B.2.o" || fail "literals $MODE: direct objects from two empty caches differ"
    PION_CACHE_DIR="$B.cas_asm" "$PIONC" build $FLAG --emit-asm "$B.s" "$DIR/literals.pion"
    [ -s "$B.s" ] || fail "literals $MODE: empty --emit-asm output"
    "$CC_BIN" -c "$B.s" -o "$B.gas.o"
    "$CC_BIN" "$B.o" "$RT_LIB" -lm -lpthread -Wl,--gc-sections -o "$B.direct"
    "$CC_BIN" "$B.gas.o" "$RT_LIB" -lm -lpthread -Wl,--gc-sections -o "$B.gas"
    python3 -SE "$DIR/check.py" objcmp "$B.o" "$B.gas.o"
    python3 -SE "$DIR/check.py" tamper "$B.o" "$B.tampered.o"
    if python3 -SE "$DIR/check.py" objcmp "$B.tampered.o" "$B.gas.o" > "$B.tamper.out" 2> "$B.tamper.err"; then
      fail "literals $MODE: objcmp failed to reject 1-instruction tamper"
    fi
    grep -q "instruction mismatch" "$B.tamper.err" || {
      cat "$B.tamper.err" >&2
      fail "literals $MODE: objcmp tamper failure did not report instruction mismatch"
    }
    for EXE in "$B.direct" "$B.gas"; do
      "$EXE" > "$EXE.out"
      cmp -s "$DIR/literals.expected" "$EXE.out" || {
        diff -u "$DIR/literals.expected" "$EXE.out" >&2 || true
        fail "literals $MODE ${EXE##*.} output differs from the reference"
      }
    done
    echo "p128 literals $MODE: direct object == --emit-asm object (data + .text insns, tamper rejected), reference output"
  done
elif [ "$DARWIN_ARM64" -eq 1 ]; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    B="$TMP_DIR/lit_$MODE"
    mkdir -p "$B.cas_obj" "$B.cas_obj2" "$B.cas_asm"
    PION_CACHE_DIR="$B.cas_obj" "$PIONC" build $FLAG --emit-obj "$B.o" "$DIR/literals.pion"
    PION_CACHE_DIR="$B.cas_obj2" "$PIONC" build $FLAG --emit-obj "$B.2.o" "$DIR/literals.pion"
    cmp "$B.o" "$B.2.o" || fail "literals $MODE: direct Mach-O objects from two empty caches differ"
    PION_CACHE_DIR="$B.cas_asm" "$PIONC" build $FLAG --emit-asm "$B.s" "$DIR/literals.pion"
    [ -s "$B.s" ] || fail "literals $MODE: empty --emit-asm output"
    "$CC_BIN" -c "$B.s" -o "$B.gas.o"
    "$CC_BIN" "$B.o" "$RT_LIB" -lm -lpthread -o "$B.direct"
    "$CC_BIN" "$B.gas.o" "$RT_LIB" -lm -lpthread -o "$B.gas"
    python3 -SE "$DIR/check.py" objcmp "$B.o" "$B.gas.o"
    python3 -SE "$DIR/check.py" tamper "$B.o" "$B.tampered.o"
    if python3 -SE "$DIR/check.py" objcmp "$B.tampered.o" "$B.gas.o" > "$B.tamper.out" 2> "$B.tamper.err"; then
      fail "literals $MODE: Mach-O objcmp failed to reject 1-instruction tamper"
    fi
    grep -q "instruction mismatch" "$B.tamper.err" || {
      cat "$B.tamper.err" >&2
      fail "literals $MODE: Mach-O objcmp tamper failure did not report instruction mismatch"
    }
    for EXE in "$B.direct" "$B.gas"; do
      "$EXE" > "$EXE.out"
      cmp -s "$DIR/literals.expected" "$EXE.out" || {
        diff -u "$DIR/literals.expected" "$EXE.out" >&2 || true
        fail "literals $MODE ${EXE##*.} output differs from the reference"
      }
    done
    echo "p128 literals $MODE (Mach-O arm64): direct object == --emit-asm object (data + .text insns, tamper rejected), reference output"
  done
else
  "$PIONC" build --release -o "$TMP_DIR/literals" "$DIR/literals.pion"
  "$TMP_DIR/literals" > "$TMP_DIR/literals.out"
  cmp -s "$DIR/literals.expected" "$TMP_DIR/literals.out" || fail "literals output differs from the reference"
  echo "p128 literals: reference output (direct object checks run on Linux x86_64 and macOS arm64)"
fi

# 3b. Partial links (Linux x86_64): `ld -r` merges the three objects'
#     `.data.pion_cstr_0` input sections, so the literals of lit_direct.o and
#     lit_got.o move to non-zero offsets. S + A references through the
#     section symbol are rebased by the addend; the GOT-loaded literal keeps
#     its named symbol. The final program must read every literal exactly.
if [ "$LINUX_X64" -eq 1 ]; then
  QBE_BIN="${PION_QBE:-$ROOT_DIR/out/qbe}"
  [ -x "$QBE_BIN" ] || fail "QBE binary $QBE_BIN not found (set PION_QBE)"
  for F in lit_pad lit_direct lit_got; do
    "$QBE_BIN" -t amd64_sysv --obj -o "$TMP_DIR/$F.o" "$DIR/$F.il"
  done
  python3 -SE "$DIR/check.py" litsym "$TMP_DIR/lit_direct.o" section
  python3 -SE "$DIR/check.py" litsym "$TMP_DIR/lit_pad.o" section
  python3 -SE "$DIR/check.py" litsym "$TMP_DIR/lit_got.o" named
  LD_BIN="${LD:-ld}"
  "$LD_BIN" -r -o "$TMP_DIR/lit_merged.o" "$TMP_DIR/lit_pad.o" "$TMP_DIR/lit_direct.o" "$TMP_DIR/lit_got.o"
  "$CC_BIN" -std=c11 -O2 "$DIR/lit_main.c" "$TMP_DIR/lit_merged.o" -o "$TMP_DIR/lit_main"
  "$TMP_DIR/lit_main" > "$TMP_DIR/lit_main.out"
  cmp -s "$DIR/lit_main.expected" "$TMP_DIR/lit_main.out" || {
    diff -u "$DIR/lit_main.expected" "$TMP_DIR/lit_main.out" >&2 || true
    fail "ld -r merged literals resolve to the wrong bytes"
  }
  echo "p128 ld -r: merged section-symbol and GOT literal references read the exact literals"
fi

# 4. Wasm32 Map program without the dead hash helper.
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  W="$TMP_DIR/wasm_map_$MODE.wasm"
  "$PIONC" build $FLAG --target wasm32 --wasm-names -o "$W" "$DIR/wasm_map.pion"
  python3 -SE "$DIR/check.py" wasm "$W"
  node "$WASM_RT" "$W" > "$W.out"
  cmp -s "$DIR/wasm_map.expected" "$W.out" || {
    diff -u "$DIR/wasm_map.expected" "$W.out" >&2 || true
    fail "wasm_map $MODE Wasm32 output differs from the reference"
  }
  "$PIONC" build $FLAG -o "$TMP_DIR/wasm_map_$MODE" "$DIR/wasm_map.pion"
  "$TMP_DIR/wasm_map_$MODE" > "$TMP_DIR/wasm_map_$MODE.out"
  cmp -s "$DIR/wasm_map.expected" "$TMP_DIR/wasm_map_$MODE.out" || fail "wasm_map $MODE native output differs"
  echo "p128 wasm_map $MODE: Node and native output equal the reference"
done

echo "PASS: p128_binary_size_opts"
