#!/bin/sh
# E2E: Native host Linux fast linker (`ld.mold` / `ld.lld`) auto-selection,
# GCC/Clang version gating, opt-outs (`PION_NO_FAST_LD=1`, explicit `-fuse-ld=`,
# `COMPILER_PATH`), `build`/`test`/`bench`/`--emit-cdylib` coverage, and
# hermetic CAS link-context key isolation.
set -eu

# This suite explicitly tests host cc + ld.mold/ld.lld probing and invocation;
# disable the built-in ELF64 x86_64 linker so pure-Pion links stay on cc/ld.
export PION_NO_ELF_LINK=1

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
  let _ = unsafe { fast_ld_add(20, 22) }
}

test "fast_ld_unit" {
  if (unsafe { fast_ld_add(20, 22) }) != 42 {
    panic("bad sum")
  }
}

bench "fast_ld_bench" {
  let _ = unsafe { fast_ld_add(1, 2) }
}
EOF

# Build wrapper bin dirs.
LD_TRACE="$TMP_DIR/ld_trace.log"
: > "$LD_TRACE"
# The wrappers link with GNU ld, which has no `--icf=`: they drop it and record
# it as an `icf:<value>` line, so the cases below can count it.
STRIP_ICF="_n=\$#
while [ \"\$_n\" -gt 0 ]; do
  _a=\$1; shift; _n=\$((_n - 1))
  case \"\$_a\" in
    --icf=*) printf 'icf:%s\\n' \"\${_a#--icf=}\" >> \"$LD_TRACE\" ;;
    *) set -- \"\$@\" \"\$_a\" ;;
  esac
done"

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
$STRIP_ICF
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
$STRIP_ICF
exec "$REAL_LD" "\$@"
EOF
cat > "$BIN_MOLD/ld.lld" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  echo "LLD 19.1.7 (pion e2e wrapper)"
  exit 0
fi
printf 'lld\n' >> "$LD_TRACE"
$STRIP_ICF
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
if [ "$(count_tag icf:safe "$LD_TRACE")" -ne 1 ]; then
  echo "FAIL 1a: expected one --icf=safe on the lld link; trace: $(cat "$LD_TRACE")" >&2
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
if [ "$N_LLD_T" -ne 1 ] || [ "$(count_tag icf:safe "$LD_TRACE")" -ne 1 ]; then
  echo "FAIL 1d: expected pionc test to invoke ld.lld 1 time with --icf=safe, trace: $(cat "$LD_TRACE")" >&2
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
if [ "$N_LLD_SO" -ne 1 ] || [ "$(count_tag icf:safe "$LD_TRACE")" -ne 1 ]; then
  echo "FAIL 1e: expected --emit-cdylib to invoke ld.lld 1 time with --icf=safe, trace: $(cat "$LD_TRACE")" >&2
  exit 1
fi

# 1f. pionc bench -> invokes ld.lld; PION_NO_FAST_LD=1 does NOT invoke ld.lld.
: > "$LD_TRACE"
PION_CACHE_DIR="$CAS_DIR" PATH="$BIN_LLD:$PATH" \
  "$PIONC" bench --iters 1 --samples 1 --json "$PKG" > "$TMP_DIR/bench1.json"
N_LLD_B1="$(count_tag lld "$LD_TRACE")"
if [ "$N_LLD_B1" -ne 1 ] || [ "$(count_tag icf:safe "$LD_TRACE")" -ne 1 ]; then
  echo "FAIL 1f: expected pionc bench to invoke ld.lld 1 time with --icf=safe, trace: $(cat "$LD_TRACE")" >&2
  exit 1
fi
PION_CACHE_DIR="$CAS_DIR" PION_NO_FAST_LD=1 PATH="$BIN_LLD:$PATH" \
  "$PIONC" bench --iters 1 --samples 1 --json "$PKG" > "$TMP_DIR/bench2.json"
N_LLD_B2="$(count_tag lld "$LD_TRACE")"
if [ "$N_LLD_B2" -ne 1 ]; then
  echo "FAIL 1f: expected bench with PION_NO_FAST_LD=1 not to invoke ld.lld, got $N_LLD_B2" >&2
  exit 1
fi

# 1g. PION_NO_ICF=1 -> still ld.lld, no --icf=, and its own CAS key (no
# cross-hit with the folded binary of 1a).
: > "$LD_TRACE"
PION_CACHE_DIR="$CAS_DIR" PION_CAS_TRACE=1 PION_NO_ICF=1 PATH="$BIN_LLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_noicf" "$PKG" 2> "$TMP_DIR/b4.err"
"$TMP_DIR/app_noicf"
K_NOICF="$(extract_bin_key "$TMP_DIR/b4.err")"
if [ "$(count_tag lld "$LD_TRACE")" -ne 1 ] || grep -q '^icf:' "$LD_TRACE"; then
  echo "FAIL 1g: PION_NO_ICF=1 must link with ld.lld and no --icf=; trace: $(cat "$LD_TRACE")" >&2
  exit 1
fi
if [ -z "$K_NOICF" ] || [ "$K_NOICF" = "$K_LLD" ] ||
  ! grep -q "\[cas\] bin=fast_ld_pkg MISS key=$K_NOICF" "$TMP_DIR/b4.err"; then
  echo "FAIL 1g: PION_NO_ICF=1 must miss under its own CAS key (lld=$K_LLD noicf=$K_NOICF)" >&2
  cat "$TMP_DIR/b4.err" >&2
  exit 1
fi

# 1h. --profile -> ld.lld without --icf= (every sampled frame keeps its name).
: > "$LD_TRACE"
PION_CACHE_DIR="$CAS_DIR" PATH="$BIN_LLD:$PATH" \
  "$PIONC" build --profile -o "$TMP_DIR/app_prof" "$PKG"
if [ "$(count_tag lld "$LD_TRACE")" -ne 1 ] || grep -q '^icf:' "$LD_TRACE"; then
  echo "FAIL 1h: --profile must link with ld.lld and no --icf=; trace: $(cat "$LD_TRACE")" >&2
  exit 1
fi

# 1i. A user `--icf=` link flag wins: pionc adds none of its own.
PKG_ICF="$TMP_DIR/pkg_icf"
mkdir -p "$PKG_ICF/src"
cat > "$PKG_ICF/pion.toml" <<'EOF'
[package]
name = "icf_pkg"
version = "0.1.0"

[link]
flags = ["-Wl,--icf=none"]
EOF
cp "$PKG/src/main.pion" "$PKG_ICF/src/main.pion"
: > "$LD_TRACE"
PION_CACHE_DIR="$CAS_DIR" PATH="$BIN_LLD:$PATH" \
  "$PIONC" build -o "$TMP_DIR/app_icf_user" "$PKG_ICF"
if [ "$(count_tag icf:none "$LD_TRACE")" -ne 1 ] || [ "$(count_tag icf:safe "$LD_TRACE")" -ne 0 ]; then
  echo "FAIL 1i: user --icf=none must be the only --icf=; trace: $(cat "$LD_TRACE")" >&2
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
    -fuse-ld=mold|-fuse-ld=lld|-Wl,--icf=safe) ;;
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
grep -q -- "-fuse-ld=mold" "$CC_ARGS_LOG" && grep -q -- "-Wl,--icf=safe" "$CC_ARGS_LOG" || {
  echo "FAIL 3a: GCC 13 should select -fuse-ld=mold with -Wl,--icf=safe; args=$(cat "$CC_ARGS_LOG")" >&2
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
if grep -q -e "-fuse-ld=" -e "--icf=" "$CC_ARGS_LOG"; then
  echo "FAIL 3c: GCC 8 (GNU ld) must not pass -fuse-ld= or --icf=; args=$(cat "$CC_ARGS_LOG")" >&2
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
if grep -q -e "-fuse-ld=" -e "--icf=" "$CC_ARGS_LOG"; then
  echo "FAIL 3e: custom CC must not pass -fuse-ld= or --icf=; args=$(cat "$CC_ARGS_LOG")" >&2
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

# --- Case 5: `.llvm_addrsig` + `--icf=safe` with the real linkers ---
# Two identical private functions reached only through calls fold into one;
# two identical read-only literals (the `_words` of the two equal array
# constants) and two identical functions used as values (`physical_equal`
# tells them apart) keep their own addresses.
ICF_PKG="$TMP_DIR/icf_twins"
mkdir -p "$ICF_PKG/src"
cat > "$ICF_PKG/pion.toml" <<'EOF'
[package]
name = "icf_twins"
version = "0.1.0"
EOF
cat > "$ICF_PKG/src/main.pion" <<'EOF'
let TBL_A : Array[Int] = [11, 22, 33, 44, 55, 66, 77, 88]
let TBL_B : Array[Int] = [11, 22, 33, 44, 55, 66, 77, 88]

fn twin_a(n : Int) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < n {
    acc = acc * 31 + i * 7 + 3
    i = i + 1
  }
  acc
}

fn twin_b(n : Int) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < n {
    acc = acc * 31 + i * 7 + 3
    i = i + 1
  }
  acc
}

fn val_a(n : Int) -> Int {
  n * 7 + 1
}

fn val_b(n : Int) -> Int {
  n * 7 + 1
}

fn same_fn(f : (Int) -> Int, g : (Int) -> Int) -> Bool {
  physical_equal(f, g)
}

pub fn main(world : World) -> Int {
  io_println(world, "icf " + twin_a(9).to_string() + " " + twin_b(9).to_string() + " " + physical_equal(TBL_A, TBL_B).to_string() + " " + same_fn(val_a, val_b).to_string() + " " + same_fn(val_a, val_a).to_string())
  0
}
EOF
ICF_WANT="icf 2040404511 2040404511 false false true"
# Address of the symbol ending in `_<suffix>` ("" when the linker dropped it).
sym_addr() {
  nm "$1" | awk -v s="_$2" 'substr($3, length($3) - length(s) + 1) == s { print $1; exit }'
}
if command -v readelf >/dev/null 2>&1; then
  # Both ELF64 writers: one LLVM_ADDRSIG section, SHF_EXCLUDE, linked to .symtab.
  for ICF_TGT in amd64_sysv arm64; do
    PION_CACHE_DIR="$TMP_DIR/cas_icf" "$PIONC" build --target "$ICF_TGT" --emit-obj "$TMP_DIR/icf_$ICF_TGT.o" "$ICF_PKG"
    SECS="$(readelf -SW "$TMP_DIR/icf_$ICF_TGT.o")"
    SYMTAB_IDX="$(printf '%s\n' "$SECS" | sed -n 's/^ *\[ *\([0-9]*\)\] \.symtab .*/\1/p')"
    ADDRSIG="$(printf '%s\n' "$SECS" | grep ' \.llvm_addrsig ' || true)"
    printf '%s\n' "$ADDRSIG" | grep -qE '(LLVM_ADDRSIG|LOOS\+0xfff4c03) +0+ +[0-9a-f]+ +[0-9a-f]+ +00 +E +'"$SYMTAB_IDX"' +0 +1$' || {
      echo "FAIL 5a: $ICF_TGT object lacks .llvm_addrsig (E, link .symtab=$SYMTAB_IDX): $ADDRSIG" >&2
      printf '%s\n' "$SECS" >&2
      exit 1
    }
    LLVM_RE="$(command -v llvm-readelf 2>/dev/null || ls /usr/lib/llvm-*/bin/llvm-readelf 2>/dev/null | tail -1 || true)"
    if [ -n "$LLVM_RE" ]; then
      SIGS="$("$LLVM_RE" --addrsig "$TMP_DIR/icf_$ICF_TGT.o")"
      if ! printf '%s\n' "$SIGS" | grep -q '_const_TBL_A$' || ! printf '%s\n' "$SIGS" | grep -q '_words$' ||
        ! printf '%s\n' "$SIGS" | grep -q '_fn_val_b$' || printf '%s\n' "$SIGS" | grep -q '_fn_twin_'; then
        echo "FAIL 5a: $ICF_TGT .llvm_addrsig must list data and address-taken code, not called-only code: $SIGS" >&2
        exit 1
      fi
    fi
  done
  # GNU ld drops the SHF_EXCLUDE section without a word (older binutils print
  # LOOS+0xfff4c03 for the type above, and warn about an unrelated -z flag).
  PION_CACHE_DIR="$TMP_DIR/cas_icf" PION_NO_FAST_LD=1 "$PIONC" build -o "$TMP_DIR/icf_bfd" "$ICF_PKG" 2> "$TMP_DIR/icf_bfd.err"
  if [ "$("$TMP_DIR/icf_bfd")" != "$ICF_WANT" ] || grep -v 'keep-text-section-prefix ignored' "$TMP_DIR/icf_bfd.err" | grep -qi 'warning\|addrsig' ||
    readelf -SW "$TMP_DIR/icf_bfd" | grep -q addrsig; then
    echo "FAIL 5b: GNU ld link of addrsig objects: $(cat "$TMP_DIR/icf_bfd.err")" >&2
    exit 1
  fi
fi
if command -v readelf >/dev/null 2>&1 && (command -v ld.mold >/dev/null 2>&1 || command -v ld.lld >/dev/null 2>&1); then
  for ICF_MODE in icf noicf; do
    if [ "$ICF_MODE" = noicf ]; then ICF_ENV=1; else ICF_ENV=; fi
    PION_CACHE_DIR="$TMP_DIR/cas_icf" PION_NO_ICF="$ICF_ENV" "$PIONC" build -o "$TMP_DIR/icf_$ICF_MODE" "$ICF_PKG"
    GOT="$("$TMP_DIR/icf_$ICF_MODE")"
    [ "$GOT" = "$ICF_WANT" ] || {
      echo "FAIL 5c: $ICF_MODE output '$GOT', want '$ICF_WANT'" >&2
      exit 1
    }
    A="$(sym_addr "$TMP_DIR/icf_$ICF_MODE" fn_twin_a)"
    B="$(sym_addr "$TMP_DIR/icf_$ICF_MODE" fn_twin_b)"
    # The two read-only `_words` literals of TBL_A / TBL_B: two addresses.
    WORDS="$(nm "$TMP_DIR/icf_$ICF_MODE" | awk '$3 ~ /icf_utwins_.*_words$/ { print $1 }' | sort -u | wc -l)"
    if [ -z "$A" ] || [ "$WORDS" -ne 2 ]; then
      echo "FAIL 5c: $ICF_MODE: twin_a=$A, identical literals must keep two addresses (got $WORDS)" >&2
      nm "$TMP_DIR/icf_$ICF_MODE" | grep icf_utwins >&2 || :
      exit 1
    fi
    # Folded: lld points twin_b at twin_a, mold drops its symbol.
    if [ "$ICF_MODE" = icf ] && [ -n "$B" ] && [ "$B" != "$A" ]; then
      echo "FAIL 5c: --icf=safe must fold twin_b into twin_a ($A / $B)" >&2
      exit 1
    fi
    if [ "$ICF_MODE" = noicf ] && { [ -z "$B" ] || [ "$B" = "$A" ]; }; then
      echo "FAIL 5c: PION_NO_ICF=1 must keep twin_a and twin_b apart ($A / $B)" >&2
      exit 1
    fi
  done
fi

echo "[PASS] linux_fast_ld (lld/mold auto-probe, GCC/Clang gating, opt-outs, cdylib/test/bench, CAS isolation, .llvm_addrsig + --icf=safe)"
