#!/usr/bin/env bash
# Fast self-check for scripts/fuzz-qbe.sh:
#   1. Positive: --asm-vs-obj over 2 seeds x 300 = 600 random functions must exit 0.
#   2. Negative mutants (each must exit 1 and report f0 specifically):
#        - low-bit return value flip (asm mutation: xor 1)
#        - bit-63 return value flip (SSA mutation: xor -9223372036854775808)
#        - memory byte bit-7 flip (SSA mutation: buf[2047] ^= 128)
#   3. Stale/shared --out isolation regressions (must exit 2, preserve user files,
#      and keep concurrent exit codes independent).
#   4. Invalid CLI arguments / missing QBE / unsupported amd64_apple --asm-vs-obj must exit 2.
# Usage: bash scripts/test-fuzz-qbe.sh [qbe-bin]
set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
FUZZ="$SCRIPT_DIR/fuzz-qbe.sh"
QBE_RAW="${1:-$SCRIPT_DIR/../out/qbe}"

if [ -z "$QBE_RAW" ]; then
  echo "FAIL: empty qbe binary path" >&2
  exit 2
fi
case "$QBE_RAW" in
  /*)  QBE="$QBE_RAW" ;;
  */*) QBE="$PWD/$QBE_RAW" ;;
  *)
    QBE=$(command -v "$QBE_RAW" 2>/dev/null || true)
    ;;
esac
if [ -z "$QBE" ] || [ ! -f "$QBE" ] || [ ! -x "$QBE" ]; then
  echo "FAIL: QBE binary not found or not executable: $QBE_RAW" >&2
  exit 2
fi

if [ -n "${PION_PY3:-}" ]; then
  PY="$PION_PY3"
else
  PY="python3"
fi

TMPBASE="${TMPDIR:-/tmp}"
TMPBASE="${TMPBASE%/}"
TMP=$(mktemp -d "$TMPBASE/test-fuzz-qbe.XXXXXX")
trap 'rm -rf "$TMP"' EXIT INT TERM

HOST_OS=$(uname -s)
HOST_ARCH=$(uname -m)
case "$HOST_OS:$HOST_ARCH" in
  Darwin:arm64|Darwin:aarch64)  TARGET="arm64_apple"; ARCH="arm64" ;;
  Darwin:x86_64|Darwin:amd64)   TARGET="amd64_apple"; ARCH="x86_64" ;;
  Linux:x86_64|Linux:amd64)     TARGET="amd64_sysv";  ARCH="x86_64" ;;
  Linux:arm64|Linux:aarch64)    TARGET="arm64";       ARCH="arm64" ;;
  *)
    echo "FAIL: unsupported host $HOST_OS:$HOST_ARCH" >&2
    exit 2
    ;;
esac

echo "=== [1/4] fuzz-qbe positive (--asm-vs-obj, 2 x 300 = 600 functions, target=$TARGET) ==="
bash "$FUZZ" --asm-vs-obj "$QBE" --target "$TARGET" --arch "$ARCH" --seeds 1..2 --count 300

echo "=== [2/4] fuzz-qbe negative mutants (must exit 1 and report f0) ==="

check_mutant() {
  local label="$1"
  local wrapper="$2"
  local out rc
  set +e
  out=$(bash "$FUZZ" \
    --ref "$TARGET,$ARCH,$QBE" \
    --new "$TARGET,$ARCH,$wrapper" \
    --seed 1 --count 20 2>&1)
  rc=$?
  set -e
  echo "$out"
  if [ "$rc" -ne 1 ]; then
    echo "FAIL: mutant '$label' expected exit 1, got $rc" >&2
    exit 1
  fi
  if ! printf '%s\n' "$out" | grep -Fq 'seed 1: 20 functions, 1 wrong: f0 ('; then
    echo "FAIL: mutant '$label' output did not report 'seed 1: 20 functions, 1 wrong: f0 ('" >&2
    exit 1
  fi
  if ! printf '%s\n' "$out" | grep -Fq 'FAIL (1/20 wrong across 1/1 seed(s); first: seed 1 f0 ('; then
    echo "FAIL: mutant '$label' output did not report 'FAIL (1/20 wrong across 1/1 seed(s); first: seed 1 f0 ('" >&2
    exit 1
  fi
  echo "[PASS] mutant '$label' exited 1 and reported f0"
}

MUT_LOW="$TMP/qbe-mutant-low"
cat > "$MUT_LOW" <<EOF
#!/usr/bin/env bash
set -euo pipefail
REAL_QBE="$QBE"
PY_BIN="$PY"
out=""
tgt=""
prev=""
for arg in "\$@"; do
  case "\$prev" in
    -o) out="\$arg" ;;
    -t) tgt="\$arg" ;;
  esac
  prev="\$arg"
done
"\$REAL_QBE" "\$@"
if [ -n "\$out" ] && [ -f "\$out" ]; then
  "\$PY_BIN" - "\$out" "\$tgt" <<'PYEOF'
import sys
path, tgt = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    lines = f.readlines()
if tgt.startswith("arm64"):
    patch = "\teor\tx0, x0, #1\n"
elif tgt.startswith("amd64"):
    patch = "\txorq\t\$1, %rax\n"
elif tgt.startswith("rv64"):
    patch = "\txori\ta0, a0, 1\n"
else:
    sys.stderr.write(f"mutant: unsupported target {tgt}\n")
    sys.exit(98)
for i, line in enumerate(lines):
    if line == "\tret\n":
        lines.insert(i, patch)
        with open(path, "w", encoding="utf-8") as f:
            f.writelines(lines)
        sys.exit(0)
sys.stderr.write("mutant: no ret instruction found\n")
sys.exit(99)
PYEOF
fi
EOF
chmod +x "$MUT_LOW"
check_mutant "low-bit return flip" "$MUT_LOW"

make_ssa_mutant() {
  local path="$1"
  local mode="$2"
  cat > "$path" <<EOF
#!/usr/bin/env bash
set -euo pipefail
REAL_QBE="$QBE"
PY_BIN="$PY"
MODE="$mode"
TMP_SSA=\$(mktemp)
trap 'rm -f "\$TMP_SSA"' EXIT
args=()
patched=0
for arg in "\$@"; do
  case "\$arg" in
    *.ssa)
      "\$PY_BIN" - "\$arg" "\$TMP_SSA" "\$MODE" <<'PYEOF'
import re, sys
src, dst, mode = sys.argv[1], sys.argv[2], sys.argv[3]
with open(src, "r", encoding="utf-8") as f:
    lines = f.readlines()
in_f0 = False
done = False
out = []
for line in lines:
    if line.startswith("export function l \$f0("):
        in_f0 = True
    elif in_f0 and line.startswith("}"):
        in_f0 = False
    if in_f0 and not done:
        m = re.match(r"^\tret (%[A-Za-z0-9_]+)\n$", line)
        if m:
            rv = m.group(1)
            if mode == "high":
                out.append(f"\t%fuzz_hi =l xor {rv}, -9223372036854775808\n")
                out.append("\tret %fuzz_hi\n")
            elif mode == "memory":
                out.append("\t%fuzz_p =l add %p, 2047\n")
                out.append("\t%fuzz_b =w loadub %fuzz_p\n")
                out.append("\t%fuzz_x =w xor %fuzz_b, 128\n")
                out.append("\tstoreb %fuzz_x, %fuzz_p\n")
                out.append(line)
            else:
                sys.stderr.write(f"unknown mutant mode: {mode}\n")
                sys.exit(97)
            done = True
            continue
    out.append(line)
if not done:
    sys.stderr.write("mutant: failed to patch f0\n")
    sys.exit(99)
with open(dst, "w", encoding="utf-8") as f:
    f.writelines(out)
PYEOF
      args+=("\$TMP_SSA")
      patched=1
      ;;
    *)
      args+=("\$arg")
      ;;
  esac
done
if [ "\$patched" -ne 1 ]; then
  echo "mutant: no .ssa argument found" >&2
  exit 98
fi
"\$REAL_QBE" "\${args[@]}"
EOF
  chmod +x "$path"
}

MUT_HIGH="$TMP/qbe-mutant-high"
make_ssa_mutant "$MUT_HIGH" "high"
check_mutant "bit-63 return flip" "$MUT_HIGH"

MUT_MEM="$TMP/qbe-mutant-mem"
make_ssa_mutant "$MUT_MEM" "memory"
check_mutant "memory buf[2047] bit-7 flip" "$MUT_MEM"

echo "=== [3/4] fuzz-qbe stale --out reuse regressions (must exit 2) ==="
expect_exit2() {
  local label="$1"
  shift
  local out rc
  set +e
  out=$(bash "$FUZZ" "$@" 2>&1)
  rc=$?
  set -e
  if [ "$rc" -ne 2 ]; then
    echo "FAIL: error case '$label' expected exit 2, got $rc: $out" >&2
    exit 1
  fi
  echo "[PASS] exit 2: $label"
}

FAKE_TRUE="$TMP/fake-true"
FAKE_FALSE="$TMP/fake-false"
printf '#!/bin/sh\nexit 0\n' > "$FAKE_TRUE"
printf '#!/bin/sh\nexit 1\n' > "$FAKE_FALSE"
chmod +x "$FAKE_TRUE" "$FAKE_FALSE"

REUSED="$TMP/reused"
bash "$FUZZ" --asm-vs-obj "$QBE" --target "$TARGET" --arch "$ARCH" --seed 1 --count 8 --out "$REUSED" >/dev/null

# staleLog: replace s1.log with a directory, then fail QBE.
rm -f "$REUSED/s1.log"
mkdir "$REUSED/s1.log"
expect_exit2 "stale --out with s1.log directory + failing QBE" \
  --asm-vs-obj "$FAKE_FALSE" --target "$TARGET" --arch "$ARCH" --seed 1 --count 8 --out "$REUSED"

# staleRc: seed a passing s1.rc with read-only mode, then fail QBE.
rm -rf "$REUSED/s1.log"
printf '0\n' > "$REUSED/s1.rc"
chmod 400 "$REUSED/s1.rc"
expect_exit2 "stale --out with chmod 400 s1.rc + failing QBE" \
  --asm-vs-obj "$FAKE_FALSE" --target "$TARGET" --arch "$ARCH" --seed 1 --count 8 --out "$REUSED"

# noOutput: fake QBE exits 0 without writing .s/.o while reusing populated --out.
bash "$FUZZ" --asm-vs-obj "$QBE" --target "$TARGET" --arch "$ARCH" --seed 1 --count 8 --out "$REUSED" >/dev/null
expect_exit2 "stale --out with no-output QBE (exit 0)" \
  --asm-vs-obj "$FAKE_TRUE" --target "$TARGET" --arch "$ARCH" --seed 1 --count 8 --out "$REUSED"

# sentinel preservation: pre-existing files/dirs named s1/notes, s1.log, tab.c must stay untouched.
SENT="$TMP/sentinels"
mkdir -p "$SENT/s1/notes" "$SENT/s1.log" "$SENT/tab.c"
printf 'keep-notes\n' > "$SENT/s1/notes/keep.txt"
printf 'keep-log\n' > "$SENT/s1.log/keep.txt"
printf 'keep-tab\n' > "$SENT/tab.c/keep.txt"
expect_exit2 "sentinel --out with failing QBE" \
  --asm-vs-obj "$FAKE_FALSE" --target "$TARGET" --arch "$ARCH" --seed 1 --count 1 --out "$SENT"
if [ "$(cat "$SENT/s1/notes/keep.txt" 2>/dev/null || true)" != "keep-notes" ] \
   || [ "$(cat "$SENT/s1.log/keep.txt" 2>/dev/null || true)" != "keep-log" ] \
   || [ "$(cat "$SENT/tab.c/keep.txt" 2>/dev/null || true)" != "keep-tab" ]; then
  echo "FAIL: --out sentinel files were deleted or modified" >&2
  exit 1
fi
echo "[PASS] sentinel files preserved under reused --out"

# concurrent shared --out: failing run (exit 1) and passing run (exit 0) must not collide.
SHARED="$TMP/shared"
bash "$FUZZ" --ref "$TARGET,$ARCH,$QBE" --new "$TARGET,$ARCH,$MUT_HIGH" \
  --seeds 1..2 --count 20 --jobs 1 --out "$SHARED" >"$TMP/par_a.log" 2>&1 &
PID_A=$!
bash "$FUZZ" --asm-vs-obj "$QBE" --target "$TARGET" --arch "$ARCH" \
  --seeds 1..2 --count 20 --jobs 1 --out "$SHARED" >"$TMP/par_b.log" 2>&1 &
PID_B=$!
if wait "$PID_A"; then RC_A=0; else RC_A=$?; fi
if wait "$PID_B"; then RC_B=0; else RC_B=$?; fi
if [ "$RC_A" -ne 1 ] || [ "$RC_B" -ne 0 ]; then
  echo "FAIL: concurrent shared --out expected (A=1, B=0), got (A=$RC_A, B=$RC_B)" >&2
  cat "$TMP/par_a.log" >&2
  cat "$TMP/par_b.log" >&2
  exit 1
fi
echo "[PASS] concurrent shared --out preserved exit codes (A=1, B=0)"

echo "=== [4/4] fuzz-qbe error handling (invalid args / missing QBE must exit 2) ==="
expect_exit2 "unknown flag" --no-such-flag
expect_exit2 "missing --new" --ref "$TARGET,$ARCH,$QBE"
expect_exit2 "missing QBE binary" --asm-vs-obj "$TMP/does-not-exist-qbe"
expect_exit2 "malformed --ref spec" --ref "only-two,parts" --new "$TARGET,$ARCH,$QBE"
expect_exit2 "reversed --seeds range" --asm-vs-obj "$QBE" --seeds 5..2
expect_exit2 "non-positive --count" --asm-vs-obj "$QBE" --count 0
expect_exit2 "--seed range rejected" --asm-vs-obj "$QBE" --seed 8..9
expect_exit2 "empty --seed rejected" --asm-vs-obj "$QBE" --seed ""
expect_exit2 "empty --jobs rejected" --asm-vs-obj "$QBE" --jobs ""
expect_exit2 "mixed mode with empty --ref rejected" --asm-vs-obj "$QBE" --ref ""
expect_exit2 "invalid --arch rejected" --asm-vs-obj "$QBE" --arch badarch
expect_exit2 "amd64_apple rejected for --asm-vs-obj" --asm-vs-obj "$QBE" --target amd64_apple

echo "ALL fuzz-qbe SELF-CHECKS PASSED!"
