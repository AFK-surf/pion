#!/bin/sh
# End-to-end verification of AOT Script Mode:
# 1. `pionc run -e '<code>'` / `--eval` (auto-wrap `fn main`, auto-print trailing expr,
#    Unit/io_println/world_args/stdin passthrough, explicit `fn main`, hot CAS HIT,
#    `--release`, `--target wasm32`, clean error diagnostics without wrapper leaks)
# 2. `pionc run -` (stdin: bare expr, multi-line statements, full program with shebang)
# 3. Line-1 Unix shebang (`#!/usr/bin/env -S ...`, `chmod +x` direct execution,
#    1-based line alignment, `pionc fmt --check` preservation/idempotency, `#![forbid_unsafe]` non-conflict)
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc}"
if [ ! -x "$PIONC" ]; then
  echo "missing pionc binary: $PIONC" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"

echo "=== E2E: aot_script_mode ==="

# 1. `-e` / `--eval`: expression auto-print (Int, String, Bool, multi-stmt)
OUT_INT="$("$PIONC" run -e '21 * 2')"
[ "$OUT_INT" = "42" ] || { echo "FAIL -e Int: '$OUT_INT'" >&2; exit 1; }

OUT_STR="$("$PIONC" run --eval '"hello " + "pion"')"
[ "$OUT_STR" = "hello pion" ] || { echo "FAIL --eval String: '$OUT_STR'" >&2; exit 1; }

OUT_BOOL="$("$PIONC" run --eval='let xs = [1, 2, 3]; xs.length() == 3')"
[ "$OUT_BOOL" = "true" ] || { echo "FAIL --eval= Bool: '$OUT_BOOL'" >&2; exit 1; }

# 2. `-e` Unit snippet with `world`, `world_args(world)`, and stdin passthrough
OUT_ARGS="$("$PIONC" run -e 'let a = world_args(world); io_println(world, a[1] + ":" + a[2])' alpha --beta)"
[ "$OUT_ARGS" = "alpha:--beta" ] || { echo "FAIL -e args: '$OUT_ARGS'" >&2; exit 1; }

OUT_STDIN_PASS="$(printf 'from_stdin\n' | "$PIONC" run -e 'match io_read_line(world) { Some(l) => io_println(world, "got:" + l); None => io_println(world, "eof") }')"
[ "$OUT_STDIN_PASS" = "got:from_stdin" ] || { echo "FAIL -e stdin passthrough: '$OUT_STDIN_PASS'" >&2; exit 1; }

# 3. `-e` with explicit `fn main`, leading top-level items (fn/struct/impl), anonymous closure expr, & empty snippet
OUT_MAIN="$("$PIONC" run -e 'fn sq(n : Int) -> Int { n * n }
fn main(w : World) -> Unit { io_println(w, sq(7).to_string()) }')"
[ "$OUT_MAIN" = "49" ] || { echo "FAIL -e explicit main: '$OUT_MAIN'" >&2; exit 1; }

OUT_HOIST_FN="$("$PIONC" run -e 'fn sq(n : Int) -> Int { n * n }
sq(7)')"
[ "$OUT_HOIST_FN" = "49" ] || { echo "FAIL -e hoisted fn: '$OUT_HOIST_FN'" >&2; exit 1; }

OUT_HOIST_GEN_INT="$("$PIONC" run -e 'fn id[T](x : T) -> T { x }
id(5)')"
[ "$OUT_HOIST_GEN_INT" = "5" ] || { echo "FAIL -e generic trailing Int: '$OUT_HOIST_GEN_INT'" >&2; exit 1; }

OUT_HOIST_GEN_STR="$("$PIONC" run -e 'fn id[T](x : T) -> T { x }
id("ok")')"
[ "$OUT_HOIST_GEN_STR" = "ok" ] || { echo "FAIL -e generic trailing String: '$OUT_HOIST_GEN_STR'" >&2; exit 1; }

OUT_HOIST_ASYNC="$("$PIONC" run -e 'fn nap(async k : () -> Unit) -> Unit { k() }
async fn sq(n : Int) -> Int { nap().await; n * n }
unsafe fn seven() -> Int { 7 }
unsafe async fn go() -> Int { sq(seven()).await }
unsafe { go(fn(v) { io_println(world, v.to_string()) }) }')"
[ "$OUT_HOIST_ASYNC" = "49" ] || { echo "FAIL -e hoisted async / unsafe fn: '$OUT_HOIST_ASYNC'" >&2; exit 1; }

OUT_HOIST_STRUCT="$("$PIONC" run -e 'struct Pair { a : Int, b : Int }
fn Pair::sum(self : Pair) -> Int { self.a + self.b }
let p = Pair::{ a: 19, b: 23 }
p.sum()')"
[ "$OUT_HOIST_STRUCT" = "42" ] || { echo "FAIL -e hoisted struct+method: '$OUT_HOIST_STRUCT'" >&2; exit 1; }

OUT_HOIST_TRAIT="$("$PIONC" run -e 'struct Box1 { v : Int }
trait Val { fn get(self : Self) -> Int }
impl Val for Box1 { fn get(self : Box1) -> Int { self.v } }
let b = Box1::{ v: 99 }
b.get()')"
[ "$OUT_HOIST_TRAIT" = "99" ] || { echo "FAIL -e hoisted trait+impl: '$OUT_HOIST_TRAIT'" >&2; exit 1; }

OUT_CLO_EXPR="$("$PIONC" run -e 'let f = fn(x : Int) -> Int { x + 1 }; f(41)')"
[ "$OUT_CLO_EXPR" = "42" ] || { echo "FAIL -e closure expr: '$OUT_CLO_EXPR'" >&2; exit 1; }

OUT_EMPTY="$("$PIONC" run -e '')"
[ -z "$OUT_EMPTY" ] || { echo "FAIL -e empty: '$OUT_EMPTY'" >&2; exit 1; }

# 4. Hot CAS HIT on repeat `-e` (and zero files created in cwd!)
mkdir -p "$TMP_DIR/clean_cwd"
(
  cd "$TMP_DIR/clean_cwd"
  OUT_HIT="$(PION_CAS_TRACE=1 "$PIONC" run -e '21 * 2' 2>"$TMP_DIR/hit.err")"
  [ "$OUT_HIT" = "42" ] || { echo "FAIL -e repeat: '$OUT_HIT'" >&2; exit 1; }
  grep -q "HIT" "$TMP_DIR/hit.err" || { echo "FAIL -e repeat did not hit CAS: $(cat "$TMP_DIR/hit.err")" >&2; exit 1; }
  [ -z "$(ls -A "$TMP_DIR/clean_cwd")" ] || { echo "FAIL -e polluted cwd: $(ls -A "$TMP_DIR/clean_cwd")" >&2; exit 1; }
)

# 5. `--release` and `--target wasm32` with `-e`
OUT_REL="$("$PIONC" run --release -e '100 + 23')"
[ "$OUT_REL" = "123" ] || { echo "FAIL -e --release: '$OUT_REL'" >&2; exit 1; }

if command -v node >/dev/null 2>&1; then
  OUT_WASM="$("$PIONC" run --target wasm32 -e 'let a = 19; a + 23')"
  [ "$OUT_WASM" = "42" ] || { echo "FAIL -e wasm32: '$OUT_WASM'" >&2; exit 1; }
fi

# 6. `pionc run -` (stdin): bare expression, statements + args, and full program with shebang
OUT_STDIN_EXPR="$(printf 'let k = 6\nk * 7\n' | "$PIONC" run -)"
[ "$OUT_STDIN_EXPR" = "42" ] || { echo "FAIL run - expr: '$OUT_STDIN_EXPR'" >&2; exit 1; }

OUT_STDIN_ARGS="$(printf 'io_println(world, world_args(world)[1])\n' | "$PIONC" run - hello_arg)"
[ "$OUT_STDIN_ARGS" = "hello_arg" ] || { echo "FAIL run - args: '$OUT_STDIN_ARGS'" >&2; exit 1; }

OUT_STDIN_SHEBANG="$(printf '#!/usr/bin/env -S pionc run\nfn main(w : World) -> Unit {\n  io_println(w, "stdin_shebang_ok")\n}\n' | "$PIONC" run -)"
[ "$OUT_STDIN_SHEBANG" = "stdin_shebang_ok" ] || { echo "FAIL run - shebang: '$OUT_STDIN_SHEBANG'" >&2; exit 1; }

# 7. Clean error diagnostics, exact 1-based line numbers (no wrapper leak), and arg errors
if "$PIONC" run -e '1 + "bad"' > "$TMP_DIR/err.out" 2> "$TMP_DIR/err.err"; then
  echo "FAIL: invalid -e type error succeeded" >&2
  exit 1
fi
if grep -q "__pion_script_val" "$TMP_DIR/err.err"; then
  echo "FAIL: internal wrapper leaked into diagnostic: $(cat "$TMP_DIR/err.err")" >&2
  exit 1
fi
grep -q '"file":"<eval>","line":1' "$TMP_DIR/err.err" || { echo "FAIL: expected <eval> line 1 in diagnostic: $(cat "$TMP_DIR/err.err")" >&2; exit 1; }

if "$PIONC" run -e 'let a = 1
let b = 2
let c : Int = "bad"' > /dev/null 2> "$TMP_DIR/err3.err"; then
  echo "FAIL: 3-line -e type error succeeded" >&2
  exit 1
fi
grep -q '"file":"<eval>","line":3' "$TMP_DIR/err3.err" || { echo "FAIL: expected <eval> line 3 in diagnostic: $(cat "$TMP_DIR/err3.err")" >&2; exit 1; }

if printf 'let a = 1\nlet b : Int = "bad"\n' | "$PIONC" run - > /dev/null 2> "$TMP_DIR/err_stdin.err"; then
  echo "FAIL: 2-line stdin type error succeeded" >&2
  exit 1
fi
grep -q '"file":"<stdin>","line":2' "$TMP_DIR/err_stdin.err" || { echo "FAIL: expected <stdin> line 2 in diagnostic: $(cat "$TMP_DIR/err_stdin.err")" >&2; exit 1; }

if printf '#!/usr/bin/env -S pionc run\nlet a = 1\nlet b : Int = "bad"\n' | "$PIONC" run - > /dev/null 2> "$TMP_DIR/err_stdin_sb.err"; then
  echo "FAIL: shebang stdin type error succeeded" >&2
  exit 1
fi
grep -q '"file":"<stdin>","line":3' "$TMP_DIR/err_stdin_sb.err" || { echo "FAIL: expected <stdin> line 3 in diagnostic: $(cat "$TMP_DIR/err_stdin_sb.err")" >&2; exit 1; }

if "$PIONC" run -e > /dev/null 2>&1; then
  echo "FAIL: bare -e without code succeeded" >&2
  exit 1
fi
if "$PIONC" run -p app -e '1' > /dev/null 2>&1; then
  echo "FAIL: -p combined with -e succeeded" >&2
  exit 1
fi
if "$PIONC" run -s -e '1' > /dev/null 2> "$TMP_DIR/err_s.err"; then
  echo "FAIL: -s -e succeeded" >&2
  exit 1
fi
grep -q "path does not exist: -s" "$TMP_DIR/err_s.err" || { echo "FAIL: expected path does not exist: -s, got: $(cat "$TMP_DIR/err_s.err")" >&2; exit 1; }

# 8. Executable Unix shebang file (`#!/usr/bin/env -S pionc run`, `chmod +x`),
#    works on both macOS (which rejects recursive #! script interpreters) and Linux.
mkdir -p "$TMP_DIR/bin"
ln -s "$PIONC" "$TMP_DIR/bin/pionc"

cat > "$TMP_DIR/tool.pion" <<'EOF'
#!/usr/bin/env -S pionc run
fn main(w : World) -> Unit {
  let args = world_args(w)
  let tail = if args.length() > 1 { args[1] } else { "none" }
  io_println(w, "shebang_exec:" + tail)
}
EOF
chmod +x "$TMP_DIR/tool.pion"

OUT_EXEC="$(PATH="$TMP_DIR/bin:$PATH" "$TMP_DIR/tool.pion" magic_arg)"
[ "$OUT_EXEC" = "shebang_exec:magic_arg" ] || { echo "FAIL shebang exec: '$OUT_EXEC'" >&2; exit 1; }

# `pionc fmt --check` passes on formatted shebang script (shebang preserved verbatim!)
"$PIONC" fmt --check "$TMP_DIR/tool.pion"

# Line numbers remain 1-based with shebang on line 1
cat > "$TMP_DIR/bad_line.pion" <<'EOF'
#!/usr/bin/env -S pionc run
fn main(w : World) -> Unit {
  let x : Int = "wrong"
}
EOF
if "$PIONC" check --json "$TMP_DIR/bad_line.pion" > "$TMP_DIR/bl.json" 2>&1; then
  echo "FAIL: bad_line.pion should fail typecheck" >&2
  exit 1
fi
grep -q '"line":3' "$TMP_DIR/bl.json" || { echo "FAIL: expected line 3 with shebang on line 1: $(cat "$TMP_DIR/bl.json")" >&2; exit 1; }

# `#![forbid_unsafe]` on line 1 is NOT skipped as a shebang
cat > "$TMP_DIR/inner_attr.pion" <<'EOF'
#![forbid_unsafe]
fn bad() -> Int {
  ptr_read_i32(ptr_null(), 0L)
}
EOF
if "$PIONC" check --json "$TMP_DIR/inner_attr.pion" > "$TMP_DIR/va.json" 2>&1; then
  echo "FAIL: #![forbid_unsafe] on line 1 was skipped as a shebang" >&2
  exit 1
fi
grep -q 'E_UNSAFE_FORBIDDEN' "$TMP_DIR/va.json" || { echo "FAIL: expected E_UNSAFE_FORBIDDEN: $(cat "$TMP_DIR/va.json")" >&2; exit 1; }

echo "PASS: aot_script_mode"
