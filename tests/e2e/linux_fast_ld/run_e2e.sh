#!/bin/sh
# E2E: Native host Linux fast linker (`ld.mold` / `ld.lld`) auto-selection,
# GCC/Clang version gating, opt-outs (`PION_NO_FAST_LD=1`, explicit `-fuse-ld=`,
# `COMPILER_PATH`), `build`/`test`/`bench`/`--emit-cdylib` coverage, and
# hermetic CAS link-context key isolation.
set -eu

if [ "$(uname -s)" != "Linux" ]; then
  echo "[PASS] linux_fast_ld skipped on non-Linux host ($(uname -s))"
  exit 0
fi

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(cd "$(dirname "$PIONC")" && pwd)/$(basename "$PIONC")" ;;
esac

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_linux_fast_ld.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

REAL_CC="$(command -v "${CC:-cc}")"
REAL_LD="$(command -v ld.bfd 2>/dev/null || command -v ld)"
CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"

# Shared minimal package with main, test, bench, and extern "C" cdylib symbol.
PKG="$TMP_DIR/pkg"
mkdir -p "$PKG/src"
cat > "$PKG/pion.toml" <<'EOF'
[package]
name = "fast_ld_pkg"
version = "0.1.0"
EOF
cat > "$PKG/src/main.pion" <<'EOF'
pub extern "C" fn fast_ld_add(a : Int, b : Int) -> Int {
  a + b
}

fn main() -> Unit {
  let _ = fast_ld_add(20, 22)
}

test "fast_ld_unit" {
  if fast_ld_add(20, 22) != 42 {
    panic("bad sum")
  }
}

bench "fast_ld_bench" {
  let _ = fast_ld_add(1, 2)
}
EOF

# Build wrapper bin dirs.
LD_TRACE="$TMP_DIR/ld_trace.log"
: > "$LD_TRACE"

# Dir 1: bogus ld.mold (should fall through!) + valid ld.lld wrapper.
BIN_LLD="$TMP_DIR/bin_lld"
mkdir -p "$BIN_LLD"
cat > "$BIN_LLD/ld.mold" <<'EOF'
#!/bin/sh
echo "not-a-mold-binary 0.0"
exit 0
EOF
cat > "$BIN_LLD/ld.lld" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  echo "LLD 19.1.7 (pion e2e wrapper)"
  exit 0
fi
printf 'lld\n' >> "$LD_TRACE"
exec "$REAL_LD" "\$@"
EOF
chmod +x "$BIN_LLD/ld.mold" "$BIN_LLD/ld.lld"

# Dir 2: valid ld.mold + valid ld.lld wrappers (tests mold > lld priority).
BIN_MOLD="$TMP_DIR/bin_mold"
mkdir -p "$BIN_MOLD"
cat > "$BIN_MOLD/ld.mold" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  echo "mold 2.30.0 (compatible with GNU ld)"
  exit 0
fi
printf 'mold\n' >> "$LD_TRACE"
exec "$REAL_LD" "\$@"
EOF
cat > "$BIN_MOLD/ld.lld" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  echo "LLD 19.1.7 (pion e2e wrapper)"
  exit 0
fi
printf 'lld\n' >> "$LD_TRACE"
exec "$REAL_LD" "\$@"
EOF
chmod +x "$BIN_MOLD/ld.mold" "$BIN_MOLD/ld.lld"

# Helper to count occurrences in trace file.
count_tag() {
  tag="$1"
  file="$2"
  awk -v t="$tag" '$0 == t { c++ } END { print c + 0 }' "$file"
}

extract_bin_key() {
  awk '/\[cas\] bin=fast_ld_pkg (MISS|HIT) key=/ { sub(/.*key=/, ""); print $1; exit }' "$1"
}

# --- Case 1: bogus ld.mold falls through to ld.lld; build/test/cdylib/bench + CAS separation ---
# Gate Case 1 & 2 on a host CC that supports `-fuse-ld=lld` (GCC >= 9 or Clang >= 4).
CC_VER_OUT="$("$REAL_CC" --version 2>&1 || true)"
if printf '%s\n' "$CC_VER_OUT" | grep -qE 'Free Software Foundation|clang version'; then
  HOST_SUPPORTS_LLD=1
else
  HOST_SUPPORTS_LLD=0
fi

if [ "$HOST_SUPPORTS_LLD" -eq 1 ]; then
# 1a. Cold build with BIN_LLD -> invokes ld.lld once, publishes CAS key K_LLD.
: > "$LD_TRACE"
PION_CACHE_DIR="$CAS_DIR" PION_CAS_TRACE=1 PATH="$BIN_LLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_lld" "$PKG" 2> "$TMP_DIR/b1.err"
"$TMP_DIR/app_lld"
N_LLD="$(count_tag lld "$LD_TRACE")"
if [ "$N_LLD" -ne 1 ]; then
  echo "FAIL 1a: expected ld.lld to be invoked 1 time, got $N_LLD" >&2
  cat "$TMP_DIR/b1.err" >&2
  exit 1
fi
K_LLD="$(extract_bin_key "$TMP_DIR/b1.err")"
if [ -z "$K_LLD" ]; then
  echo "FAIL 1a: missing CAS bin key in trace" >&2
  cat "$TMP_DIR/b1.err" >&2
  exit 1
fi

# 1b. Warm build with BIN_LLD -> HIT same key, 0 additional ld.lld invocations.
PION_CACHE_DIR="$CAS_DIR" PION_CAS_TRACE=1 PATH="$BIN_LLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_lld2" "$PKG" 2> "$TMP_DIR/b2.err"
grep -q "\[cas\] bin=fast_ld_pkg HIT key=$K_LLD" "$TMP_DIR/b2.err" || {
  echo "FAIL 1b: expected CAS HIT for key=$K_LLD" >&2
  cat "$TMP_DIR/b2.err" >&2
  exit 1
}
N_LLD2="$(count_tag lld "$LD_TRACE")"
if [ "$N_LLD2" -ne 1 ]; then
  echo "FAIL 1b: warm HIT should not invoke ld.lld, got $N_LLD2" >&2
  exit 1
fi

# 1c. PION_NO_FAST_LD=1 -> MUST NOT invoke ld.lld and MUST use a distinct CAS key!
PION_CACHE_DIR="$CAS_DIR" PION_CAS_TRACE=1 PION_NO_FAST_LD=1 PATH="$BIN_LLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_def" "$PKG" 2> "$TMP_DIR/b3.err"
"$TMP_DIR/app_def"
K_DEF="$(extract_bin_key "$TMP_DIR/b3.err")"
if [ -z "$K_DEF" ] || [ "$K_DEF" = "$K_LLD" ]; then
  echo "FAIL 1c: expected distinct CAS key under PION_NO_FAST_LD=1 (lld=$K_LLD def=$K_DEF)" >&2
  cat "$TMP_DIR/b3.err" >&2
  exit 1
fi
grep -q "\[cas\] bin=fast_ld_pkg MISS key=$K_DEF" "$TMP_DIR/b3.err" || {
  echo "FAIL 1c: expected CAS MISS under PION_NO_FAST_LD=1" >&2
  cat "$TMP_DIR/b3.err" >&2
  exit 1
}
N_LLD3="$(count_tag lld "$LD_TRACE")"
if [ "$N_LLD3" -ne 1 ]; then
  echo "FAIL 1c: PION_NO_FAST_LD=1 should not invoke ld.lld, got $N_LLD3" >&2
  exit 1
fi

# 1d. pionc test -> invokes ld.lld and passes.
: > "$LD_TRACE"
PION_CACHE_DIR="$CAS_DIR" PATH="$BIN_LLD:$PATH" \
  "$PIONC" test "$PKG" > "$TMP_DIR/t1.out"
N_LLD_T="$(count_tag lld "$LD_TRACE")"
if [ "$N_LLD_T" -ne 1 ]; then
  echo "FAIL 1d: expected pionc test to invoke ld.lld 1 time, got $N_LLD_T" >&2
  exit 1
fi

# 1e. pionc build --emit-cdylib -> invokes ld.lld with -Wl,-Bsymbolic.
: > "$LD_TRACE"
PION_CACHE_DIR="$CAS_DIR" PATH="$BIN_LLD:$PATH" \
  "$PIONC" build --emit-cdylib "$TMP_DIR/libfast_ld.so" "$PKG"
[ -s "$TMP_DIR/libfast_ld.so" ] || {
  echo "FAIL 1e: cdylib output missing" >&2
  exit 1
}
N_LLD_SO="$(count_tag lld "$LD_TRACE")"
if [ "$N_LLD_SO" -ne 1 ]; then
  echo "FAIL 1e: expected --emit-cdylib to invoke ld.lld 1 time, got $N_LLD_SO" >&2
  exit 1
fi

# 1f. pionc bench -> invokes ld.lld; PION_NO_FAST_LD=1 does NOT invoke ld.lld.
: > "$LD_TRACE"
PION_CACHE_DIR="$CAS_DIR" PATH="$BIN_LLD:$PATH" \
  "$PIONC" bench --iters 1 --samples 1 --json "$PKG" > "$TMP_DIR/bench1.json"
N_LLD_B1="$(count_tag lld "$LD_TRACE")"
if [ "$N_LLD_B1" -ne 1 ]; then
  echo "FAIL 1f: expected pionc bench to invoke ld.lld 1 time, got $N_LLD_B1" >&2
  exit 1
fi
PION_CACHE_DIR="$CAS_DIR" PION_NO_FAST_LD=1 PATH="$BIN_LLD:$PATH" \
  "$PIONC" bench --iters 1 --samples 1 --json "$PKG" > "$TMP_DIR/bench2.json"
N_LLD_B2="$(count_tag lld "$LD_TRACE")"
if [ "$N_LLD_B2" -ne 1 ]; then
  echo "FAIL 1f: expected bench with PION_NO_FAST_LD=1 not to invoke ld.lld, got $N_LLD_B2" >&2
  exit 1
fi

# --- Case 2: COMPILER_PATH set & explicit [link] flags (-fuse-ld=bfd) opt out cleanly ---
EMPTY_CP="$TMP_DIR/empty_cpath"
mkdir -p "$EMPTY_CP"
: > "$LD_TRACE"
PION_CACHE_DIR="$TMP_DIR/cas_cp" COMPILER_PATH="$EMPTY_CP" PATH="$BIN_LLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_cp" "$PKG"
"$TMP_DIR/app_cp"
if [ "$(count_tag lld "$LD_TRACE")" -ne 0 ]; then
  echo "FAIL 2a: COMPILER_PATH should bypass auto fast-ld" >&2
  exit 1
fi

PKG_BFD="$TMP_DIR/pkg_bfd"
mkdir -p "$PKG_BFD/src"
cat > "$PKG_BFD/pion.toml" <<'EOF'
[package]
name = "bfd_pkg"
version = "0.1.0"

[link]
flags = ["-fuse-ld=bfd"]
EOF
cp "$PKG/src/main.pion" "$PKG_BFD/src/main.pion"
: > "$LD_TRACE"
PION_CACHE_DIR="$TMP_DIR/cas_bfd" PATH="$BIN_LLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_bfd" "$PKG_BFD"
"$TMP_DIR/app_bfd"
if [ "$(count_tag lld "$LD_TRACE")" -ne 0 ]; then
  echo "FAIL 2b: explicit -fuse-ld=bfd should bypass auto fast-ld" >&2
  exit 1
fi
fi # HOST_SUPPORTS_LLD

# --- Case 3: Compiler version & family gating via mock CC wrappers (GCC 13/RHEL14 vs 11 vs 8 vs unknown) ---
CC_ARGS_LOG="$TMP_DIR/cc_args.log"
make_mock_cc() {
  out_sh="$1"
  ver_line1="$2"
  ver_line2="$3"
  cat > "$out_sh" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  printf '%s\n%s\n' "$ver_line1" "$ver_line2"
  exit 0
fi
printf '%s\n' "\$*" > "$CC_ARGS_LOG"
# Strip -fuse-ld=mold when delegating so test runs even on hosts with GCC < 12.
set -- "\$@"
args=""
for a in "\$@"; do
  case "\$a" in
    -fuse-ld=mold|-fuse-ld=lld) ;;
    *) args="\$args \"\$(printf '%s' "\$a" | sed 's/"/\\\\"/g')\"" ;;
  esac
done
eval exec "$REAL_CC" "\$args"
EOF
  chmod +x "$out_sh"
}

make_mock_cc "$TMP_DIR/gcc13.sh" "gcc (Ubuntu 13.3.0-6ubuntu2~24.04) 13.3.0" "Copyright (C) 2023 Free Software Foundation, Inc."
make_mock_cc "$TMP_DIR/gcc_rhel14.sh" "gcc (GCC) 14.2.1 20240912 (Red Hat 14.2.1-3)" "Copyright (C) 2024 Free Software Foundation, Inc."
make_mock_cc "$TMP_DIR/gcc11.sh" "gcc (Ubuntu 11.4.0-1ubuntu1~22.04) 11.4.0" "Copyright (C) 2021 Free Software Foundation, Inc."
make_mock_cc "$TMP_DIR/gcc8.sh"  "gcc (Ubuntu 8.4.0-1ubuntu1~18.04) 8.4.0" "Copyright (C) 2018 Free Software Foundation, Inc."
make_mock_cc "$TMP_DIR/clang18.sh" "Ubuntu clang version 18.1.3 (1ubuntu1)" "Target: x86_64-pc-linux-gnu"
make_mock_cc "$TMP_DIR/custom.sh" "custom-cc 1.0" "not gcc or clang"

# 3a. GCC 13 + BIN_MOLD -> picks -fuse-ld=mold over lld.
: > "$CC_ARGS_LOG"
PION_CACHE_DIR="$TMP_DIR/cas_g13" CC="$TMP_DIR/gcc13.sh" PATH="$BIN_MOLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_g13" "$PKG"
grep -q -- "-fuse-ld=mold" "$CC_ARGS_LOG" || {
  echo "FAIL 3a: GCC 13 should select -fuse-ld=mold; args=$(cat "$CC_ARGS_LOG")" >&2
  exit 1
}

# 3a2. RHEL/Fedora GCC 14 with trailing "(Red Hat ...)" paren group -> picks -fuse-ld=mold!
: > "$CC_ARGS_LOG"
PION_CACHE_DIR="$TMP_DIR/cas_rhel14" CC="$TMP_DIR/gcc_rhel14.sh" PATH="$BIN_MOLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_rhel14" "$PKG"
grep -q -- "-fuse-ld=mold" "$CC_ARGS_LOG" || {
  echo "FAIL 3a2: RHEL/Fedora GCC 14 should select -fuse-ld=mold; args=$(cat "$CC_ARGS_LOG")" >&2
  exit 1
}

# 3b. GCC 11 + BIN_MOLD -> MUST NOT pick mold (GCC < 12), MUST fall through to -fuse-ld=lld!
: > "$CC_ARGS_LOG"
PION_CACHE_DIR="$TMP_DIR/cas_g11" CC="$TMP_DIR/gcc11.sh" PATH="$BIN_MOLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_g11" "$PKG"
if grep -q -- "-fuse-ld=mold" "$CC_ARGS_LOG"; then
  echo "FAIL 3b: GCC 11 must not pass -fuse-ld=mold; args=$(cat "$CC_ARGS_LOG")" >&2
  exit 1
fi
grep -q -- "-fuse-ld=lld" "$CC_ARGS_LOG" || {
  echo "FAIL 3b: GCC 11 should fall through to -fuse-ld=lld; args=$(cat "$CC_ARGS_LOG")" >&2
  exit 1
}

# 3c. GCC 8 + BIN_MOLD -> neither mold nor lld!
: > "$CC_ARGS_LOG"
PION_CACHE_DIR="$TMP_DIR/cas_g8" CC="$TMP_DIR/gcc8.sh" PATH="$BIN_MOLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_g8" "$PKG"
if grep -q -- "-fuse-ld=" "$CC_ARGS_LOG"; then
  echo "FAIL 3c: GCC 8 must not pass -fuse-ld=; args=$(cat "$CC_ARGS_LOG")" >&2
  exit 1
fi

# 3d. Clang 18 + BIN_MOLD -> picks -fuse-ld=mold!
: > "$CC_ARGS_LOG"
PION_CACHE_DIR="$TMP_DIR/cas_c18" CC="$TMP_DIR/clang18.sh" PATH="$BIN_MOLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_c18" "$PKG"
grep -q -- "-fuse-ld=mold" "$CC_ARGS_LOG" || {
  echo "FAIL 3d: Clang 18 should select -fuse-ld=mold; args=$(cat "$CC_ARGS_LOG")" >&2
  exit 1
}

# 3e. Unknown custom CC + BIN_MOLD -> no -fuse-ld= injected!
: > "$CC_ARGS_LOG"
PION_CACHE_DIR="$TMP_DIR/cas_cust" CC="$TMP_DIR/custom.sh" PATH="$BIN_MOLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_cust" "$PKG"
if grep -q -- "-fuse-ld=" "$CC_ARGS_LOG"; then
  echo "FAIL 3e: custom CC must not pass -fuse-ld=; args=$(cat "$CC_ARGS_LOG")" >&2
  exit 1
fi

# --- Case 4: Real unwrapped ld.mold / ld.lld smoke (when installed on host) ---
if command -v readelf >/dev/null 2>&1 && (command -v ld.mold >/dev/null 2>&1 || command -v ld.lld >/dev/null 2>&1); then
  PION_CACHE_DIR="$TMP_DIR/cas_real" "$PIONC" build -o "$TMP_DIR/app_real" "$PKG"
  "$TMP_DIR/app_real"
  COMMENT_FAST="$(readelf -p .comment "$TMP_DIR/app_real" 2>/dev/null || true)"
  printf '%s\n' "$COMMENT_FAST" | grep -qE 'LLD|mold' || {
    echo "FAIL 4: real fast linker not reflected in .comment: $COMMENT_FAST" >&2
    exit 1
  }
  PION_CACHE_DIR="$TMP_DIR/cas_real" PION_NO_FAST_LD=1 "$PIONC" build -o "$TMP_DIR/app_real_def" "$PKG"
  "$TMP_DIR/app_real_def"
  COMMENT_DEF="$(readelf -p .comment "$TMP_DIR/app_real_def" 2>/dev/null || true)"
  if printf '%s\n' "$COMMENT_DEF" | grep -qE 'Linker: LLD|mold '; then
    echo "FAIL 4: PION_NO_FAST_LD=1 unexpectedly used fast linker: $COMMENT_DEF" >&2
    exit 1
  fi
fi

echo "[PASS] linux_fast_ld (lld/mold auto-probe, GCC/Clang gating, opt-outs, cdylib/test/bench, CAS isolation)"
