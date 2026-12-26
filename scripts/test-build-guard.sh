#!/bin/sh
# scripts/build-runtime.sh must not report success before its outputs exist.
# Its callers use the archives right away, and one Windows ARM64 run exited 0 in
# 2 s with no output and no archive; the build only failed later, at a link.
#
# For each STEP in the script, a copy that exits 0 right after it must fail and
# name that step. The full run, the early exits (--help, --print-flags,
# --zero-symdef-padding) and a failing compiler keep their own exit codes.
# scripts/need-built.sh covers a shell that dies without running its EXIT trap.
set -eu
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$TMP_DIR/repo/scripts" "$TMP_DIR/runs"
for d in runtime benchmarks compiler; do ln -s "$ROOT_DIR/$d" "$TMP_DIR/repo/$d"; done
for f in "$ROOT_DIR"/scripts/*; do
  [ "${f##*/}" = build-runtime.sh ] || ln -s "$f" "$TMP_DIR/repo/scripts/${f##*/}"
done
SRC="$ROOT_DIR/scripts/build-runtime.sh"
cp "$SRC" "$TMP_DIR/repo/scripts/build-runtime.sh"

# The compiles are not under test: a stand-in compiler copies one tiny object for
# every runtime source and hands everything else to the real one.
RUN_ARGS="--cli --no-size-gate"
REAL_CC="${CC:-cc}"
printf 'int pion_guard_test;\n' | "$REAL_CC" -x c -c - -o "$TMP_DIR/tiny.o"
cat > "$TMP_DIR/cc" <<EOF
#!/bin/sh
src=0 out="" prev=""
for a in "\$@"; do
  case "\$a" in */runtime/*.c) src=1 ;; esac
  [ "\$prev" != -o ] || out=\$a
  prev=\$a
done
[ "\$src" = 1 ] || exec $REAL_CC "\$@"
exec cp "$TMP_DIR/tiny.o" "\$out"
EOF
chmod +x "$TMP_DIR/cc"
export CC="$TMP_DIR/cc"

# run <name> <script> [args]: leaves runs/<name>.log and runs/<name>.rc.
run() {
  _n="$TMP_DIR/runs/$1"
  shift
  _rc=0
  sh "$@" > "$_n.log" 2>&1 || _rc=$?
  echo "$_rc" > "$_n.rc"
}

grep -n '^ *STEP="' "$SRC" | sed 's/^\([0-9]*\): *STEP="\(.*\)"$/\1 \2/' > "$TMP_DIR/steps"
STEPS=$(wc -l < "$TMP_DIR/steps")
[ "$STEPS" -ge 8 ] || fail "found only $STEPS STEP markers in build-runtime.sh"

i=0
while read -r line step; do
  i=$((i + 1))
  copy="$TMP_DIR/repo/scripts/stop-$i.sh"
  awk -v n="$line" '{ print } NR == n { print "exit 0" }' "$SRC" > "$copy"
  mkdir "$TMP_DIR/out-$i"
  case "$step" in
    "clearing archive index padding") run "stop-$i" "$copy" --zero-symdef-padding & ;;
    *) run "stop-$i" "$copy" --out-dir "$TMP_DIR/out-$i" $RUN_ARGS & ;;
  esac
done < "$TMP_DIR/steps"
RT="$TMP_DIR/repo/scripts/build-runtime.sh"
mkdir "$TMP_DIR/full" "$TMP_DIR/bad"
run full "$RT" --out-dir "$TMP_DIR/full" $RUN_ARGS &
( export CC=false; run bad "$RT" --out-dir "$TMP_DIR/bad" $RUN_ARGS ) &
run help "$RT" --help &
run flags "$RT" --print-flags &
run padding "$RT" --zero-symdef-padding &
wait

i=0
while read -r line step; do
  i=$((i + 1))
  log="$TMP_DIR/runs/stop-$i.log"
  [ "$(cat "$TMP_DIR/runs/stop-$i.rc")" = 1 ] ||
    { cat "$log" >&2; fail "exit 0 in step '$step' (line $line) ended with $(cat "$TMP_DIR/runs/stop-$i.rc"), not 1"; }
  grep -qF "stopped with exit status 0 before it was done (step: $step)" "$log" ||
    { cat "$log" >&2; fail "exit 0 in step '$step' (line $line) did not name the step"; }
done < "$TMP_DIR/steps"

for n in full help flags padding; do
  [ "$(cat "$TMP_DIR/runs/$n.rc")" = 0 ] || { cat "$TMP_DIR/runs/$n.log" >&2; fail "the '$n' run failed"; }
done
[ "$(cat "$TMP_DIR/runs/bad.rc")" != 0 ] || fail "a failing compiler ended with 0"
! grep -q 'stopped with exit status 0' "$TMP_DIR/runs/bad.log" ||
  fail "a failing compiler was reported as an exit with 0"

. "$ROOT_DIR/scripts/need-built.sh"
need_built build-runtime.sh "$TMP_DIR/full/libpionrt.a" "$TMP_DIR/full/libpionrt_cli.a" \
  "$TMP_DIR/full/libpionrt_simd.a" "$TMP_DIR/full/pion_cli.o"

# A killed shell runs no trap; need_built must stop its caller.
: > "$TMP_DIR/empty.a"
for f in missing.a empty.a; do
  _rc=0
  ( need_built killed.sh "$TMP_DIR/$f"; echo "went on" ) > "$TMP_DIR/nb.log" 2>&1 || _rc=$?
  [ "$_rc" = 1 ] && [ "$(cat "$TMP_DIR/nb.log")" = "FAIL: killed.sh exited 0 without producing $TMP_DIR/$f" ] ||
    { cat "$TMP_DIR/nb.log" >&2; fail "need_built let $f through"; }
done
echo "OK: build guard ($STEPS steps)"
